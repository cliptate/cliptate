import CliptateCore
import Foundation
import MLX
import MLXAudioSTT
import Testing

@testable import Cliptate

struct CohereTranscribe2Tests {
  @Test("Cohere 2 sends ISO language prompts and supports unload and reload")
  func chunks() async throws {
    let transcriber = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
      { _, language, mode, timing, _ in
        #expect(language == "zh")
        #expect(mode == .verbatim)
        #expect(!timing)
        return STTOutput(text: " 你好 ")
      }
    }
    for _ in 0..<2 {
      try await transcriber.warmUpModelWithProgress { _ in }
      let text = try await transcriber.transcribeChunk(
        samples: Array(repeating: 0.1, count: 1600), language: .chinese)
      #expect(text == "你好")
      transcriber.unload()
    }
  }
}

extension CohereTranscribe2Tests {
  private struct Speech: VADProvider {
    func detectSpeech(samples: [Float], totalDuration: Double) async throws -> [AudioTimeRange] {
      [.init(startTime: 40, endTime: 42, speakerId: 3)]
    }
  }

  @Test("Batch transcription preserves speaker and offsets native words exactly once")
  func nativeTiming() async throws {
    let engine = Cohere2Transcriber(model: .cohereTranscribe2_8bit) {
      { _, language, _, timing, _ in
        #expect(language == "auto")
        #expect(timing)
        return STTOutput(
          text: "Hi",
          segments: [
            [
              "text": "Hi", "start": 0.0, "end": 2.0,
              "words": [["word": "Hi", "start": 0.25, "end": 0.75]],
            ]
          ])
      }
    }
    try await engine.warmUpModelWithProgress { _ in }
    let asr = TranscriptionPipelineFactory.makeASRChunkProvider(transcriber: engine)
    let result = try await BatchASRTranscriptionPipeline(vad: Speech(), asr: asr).run(
      samples: Array(repeating: 0.1, count: 42 * 16000), totalDuration: 42, language: .auto,
      modelUsed: engine.model.rawValue, progressHandler: { _ in })
    let segment = try #require(result.segments.first)
    #expect(segment.speakerId == 3)
    #expect(segment.words == [WordTiming(word: "Hi", startTime: 40.25, endTime: 40.75)])
  }
}

extension CohereTranscribe2Tests {
  @MainActor @Test("Live dictation streams clean text without alignment")
  func live() throws {
    let engine = TranscriberType.cohere.createTranscriber(model: .cohereTranscribe2Nano8bit)
    let module = StreamingAudioCaptureModule(
      configuration: .init(chunkDuration: 2, levelCalculator: { _ in 0 }),
      callbacks: .init(onAudioLevel: { _ in }, onInterimText: { _ in }))
    let provider = try TranscriptionPipelineFactory.makeStreamingProvider(
      type: .cohere, transcriber: engine, streamingModule: module, vadModel: .sileroVAD,
      cohereMode: .clean)
    #expect(provider is UnifiedStreamingProvider)
  }
}

extension CohereTranscribe2Tests {
  @MainActor @Test("Cohere transcript mode survives snapshot and preset round trips")
  func modePersistence() throws {
    let config = AppConfiguration()
    config.transcriberType = .cohere
    config.modelVariant = .cohereTranscribe2Nano8bit
    config.cohereMode = .clean
    let data = try JSONEncoder().encode(config.makeSnapshot())
    let restored = AppConfiguration()
    restored.applySnapshot(try JSONDecoder().decode(AppConfiguration.Snapshot.self, from: data))
    #expect(restored.cohereMode == .clean)
    #expect(restored.modelVariant == .cohereTranscribe2Nano8bit)
    let store = ConfigPresetStore.shared
    let preset = try JSONEncoder().encode(store.payload(from: config))
    restored.cohereMode = .verbatim
    store.applyPayload(
      try JSONDecoder().decode(ConfigPreset.Payload.self, from: preset), to: restored)
    #expect(restored.cohereMode == .clean)
  }
}

extension CohereTranscribe2Tests {
  @Test("CLI carries a per-request mode and rejects invalid values")
  func cliMode() throws {
    guard
      case .transcribe(let options) = try CLICommand.parse([
        "transcribe", "file.wav", "--model", "cohere-transcribe-2.0-8bit", "--transcript-mode",
        "clean",
      ])
    else {
      Issue.record("Wrong operation")
      return
    }
    #expect(options.cohereMode == .clean)
    #expect(throws: CLIError.self) {
      try CLICommand.parse(["transcribe", "file.wav", "--transcript-mode", "invalid"])
    }
  }
}

extension CohereTranscribe2Tests {
  @Test("Silent audio does not invoke inference and cancelled results are discarded")
  func silenceAndCancellation() async throws {
    let engine = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
      { _, _, _, _, _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return STTOutput(text: "incomplete")
      }
    }
    try await engine.warmUpModelWithProgress { _ in }
    let silent = try await engine.transcribeChunk(
      samples: Array(repeating: 0, count: 16000), language: .auto)
    #expect(silent.isEmpty)
    let task = Task {
      try await engine.transcribeChunk(
        samples: Array(repeating: 0.1, count: 16000), language: .auto)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test(
    "Real Cohere 2 Nano transcription with native words and streaming",
    .enabled(if: ProcessInfo.processInfo.environment["RUN_COHERE2_MODEL_TESTS"] == "1"))
  func realModelSmoke() async throws {
    let env = ProcessInfo.processInfo.environment
    if let path = env["COHERE2_TEST_METALLIB_PATH"] { GPU.metallib = URL(fileURLWithPath: path) }
    let path = try #require(env["COHERE2_TEST_AUDIO_PATH"])
    let engine = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit)
    defer { engine.unload() }
    let result = try await engine.transcribeWithProgress(audioPath: path, language: .english) { _ in
    }
    #expect(
      result.segments.map(\.text).joined(separator: " ").lowercased().contains("quick brown fox"))
    let words = result.segments.flatMap { $0.words ?? [] }
    #expect(!words.isEmpty)
    #expect(
      words.allSatisfy {
        $0.startTime >= 0 && $0.endTime >= $0.startTime && $0.endTime <= result.totalDuration
      })
    let audio = try await AudioProcessor.loadAndConvertAudio(url: URL(fileURLWithPath: path))
    var preview = ""
    let final = try engine.decode(audio, language: .auto, mode: .clean, timing: false) {
      preview += $0
    }
    #expect(preview == final.text)
    #expect(preview.lowercased().contains("lazy dog"))

    // Place speech on both sides of the decoder's 30–35 second split window.
    let secondStart = 36 * 16_000
    try #require(audio.count < 30 * 16_000)
    var longAudio = audio
    longAudio.append(contentsOf: repeatElement(Float.zero, count: secondStart - audio.count))
    longAudio.append(contentsOf: audio)
    let longFile = try AudioProcessor.saveToTemporaryFile(audioSamples: longAudio)
    defer { try? FileManager.default.removeItem(at: longFile) }
    let longResult = try await engine.transcribeWithProgress(
      audioPath: longFile.path, language: .auto
    ) { _ in }
    let early = longResult.segments.filter { $0.startTime < 30 }
    let late = longResult.segments.filter { $0.startTime >= 30 }
    for group in [early, late] {
      #expect(group.map(\.text).joined(separator: " ").lowercased().contains("quick brown fox"))
    }
    let lateWords = late.flatMap { $0.words ?? [] }
    #expect(lateWords.contains { $0.startTime >= 36 })
    #expect(lateWords.allSatisfy { $0.startTime >= 30 && $0.endTime <= longResult.totalDuration })
  }
}

#if DEBUG
  extension CohereTranscribe2Tests {
    @MainActor @Test("Streamed tokens and the final hypothesis are committed once per window")
    func previewAndCommit() async throws {
      let engine = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
        { samples, language, mode, timing, emit in
          #expect(mode == .clean)
          #expect(language == "en")
          #expect(!timing)
          let text = samples[0] > 0 ? "hello" : "world"
          emit?(String(text.prefix(2)))
          emit?(String(text.dropFirst(2)))
          return STTOutput(text: text)
        }
      }
      try await engine.warmUpModelWithProgress { _ in }
      var previews = [String]()
      let module = StreamingAudioCaptureModule(
        configuration: .init(chunkDuration: 2, levelCalculator: { _ in 0 }),
        callbacks: .init(onAudioLevel: { _ in }, onInterimText: { previews.append($0) }))
      module.testConfigure(engine: Cohere2Session(engine: engine, mode: .clean), language: .english)
      await module.testTranscribeAsync(samples: Array(repeating: 0.1, count: 16000))
      await module.testTranscribeAsync(samples: Array(repeating: -0.1, count: 16000))
      await module.testDrainPendingWork()
      #expect(previews.last == "hello world")
    }
  }
#endif

extension CohereTranscribe2Tests {
  @MainActor @Test("Snapshots from before Cohere 2 preserve the 03-2026 checkpoint")
  func legacySnapshot() throws {
    let config = AppConfiguration()
    config.transcriberType = .cohere
    config.modelVariant = .cohereTranscribe038bit
    let data = try JSONEncoder().encode(config.makeSnapshot())
    var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    fields.removeValue(forKey: "cohereMode")
    let legacy = try JSONSerialization.data(withJSONObject: fields)
    let restored = AppConfiguration()
    restored.applySnapshot(try JSONDecoder().decode(AppConfiguration.Snapshot.self, from: legacy))
    restored.normalizeModelSelections()
    #expect(restored.modelVariant == .cohereTranscribe038bit)
    #expect(restored.cohereMode == .verbatim)
  }
}

extension CohereTranscribe2Tests {
  @MainActor @Test("Restoring Cohere immediately corrects unsupported file and dictation languages")
  func restoredLanguages() {
    var snapshot = AppConfiguration.defaultSnapshot
    snapshot.transcriberType = .cohere
    snapshot.modelVariant = .cohereTranscribe2Nano8bit
    snapshot.language = .russian
    snapshot.voiceToTextLanguage = .turkish
    let config = AppConfiguration()
    config.applySnapshot(snapshot)
    #expect(config.language == .auto)
    #expect(config.voiceToTextLanguage == .auto)
    #expect(config.activeVoiceToTextModelVariant == .cohereTranscribe2Nano8bit)
  }
}

#if DEBUG
  extension CohereTranscribe2Tests {
    @MainActor
    @Test("Cohere Chinese previews join consecutive speech windows without inserting spaces")
    func chinesePreview() async throws {
      let engine = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
        { samples, _, _, _, _ in STTOutput(text: samples[0] > 0 ? "你好" : "世界") }
      }
      try await engine.warmUpModelWithProgress { _ in }
      for language in [Language.chinese, .auto] {
        var preview = ""
        let module = StreamingAudioCaptureModule(
          configuration: .init(chunkDuration: 2, levelCalculator: { _ in 0 }),
          callbacks: .init(onAudioLevel: { _ in }, onInterimText: { preview = $0 }))
        module.testConfigure(engine: Cohere2Session(engine: engine), language: language)
        await module.testTranscribeAsync(samples: Array(repeating: 0.1, count: 8000))
        await module.testTranscribeAsync(samples: Array(repeating: -0.1, count: 8000))
        await module.testDrainPendingWork()
        #expect(preview == "你好世界")
      }
    }
  }
#endif

extension CohereTranscribe2Tests {
  @Test("CohereTranscribe2Config decodes nested and legacy alignment heads and validates vocab size")
  func configDecoding() throws {
    let nestedJSON = #"""
    {
      "encoder_config": {
        "hidden_size": 1024,
        "num_hidden_layers": 24,
        "num_attention_heads": 8,
        "intermediate_size": 4096
      },
      "decoder_config": {
        "vocab_size": 16384,
        "hidden_size": 1024,
        "num_hidden_layers": 8,
        "num_attention_heads": 8,
        "intermediate_size": 4096,
        "encoder_hidden_size": 1024
      },
      "alignment_head_config": {
        "word_timestamp_layer": 12,
        "vocab_size": 4096,
        "word_boundary_layer": 18,
        "hidden_size": 256,
        "kernel_size": 5,
        "word_boundary_dilations": [1, 2, 4]
      }
    }
    """#
    let nested = try JSONDecoder().decode(CohereTranscribe2Config.self, from: Data(nestedJSON.utf8))
    #expect(nested.modelType == "cohere_asr_v2")
    #expect(nested.vocabSize == 16384)
    #expect(nested.tieWordEmbeddings == true)
    #expect(nested.eosTokenId == 3)
    #expect(nested.decoderStartTokenId == 13764)
    #expect(nested.alignment?.timestampLayer == 12)
    #expect(nested.alignment?.vocabSize == 4096)
    #expect(nested.alignment?.boundaryLayer == 18)
    #expect(nested.alignment?.dilations == [1, 2, 4])

    let legacyJSON = #"""
    {
      "model_type": "cohere_asr_v2",
      "tie_word_embeddings": false,
      "encoder_config": {
        "hidden_size": 512,
        "num_hidden_layers": 12,
        "num_attention_heads": 8,
        "intermediate_size": 2048
      },
      "decoder_config": {
        "vocab_size": 16384,
        "hidden_size": 512,
        "num_hidden_layers": 4,
        "num_attention_heads": 8,
        "intermediate_size": 2048,
        "encoder_hidden_size": 512
      },
      "word_timestamp_layer": 8,
      "word_timestamp_vocab_size": 1024,
      "word_boundary_layer": 10
    }
    """#
    let legacy = try JSONDecoder().decode(CohereTranscribe2Config.self, from: Data(legacyJSON.utf8))
    #expect(legacy.tieWordEmbeddings == false)
    #expect(legacy.alignment?.timestampLayer == 8)
    #expect(legacy.alignment?.vocabSize == 1024)
    #expect(legacy.alignment?.boundaryLayer == 10)
    #expect(legacy.alignment?.hiddenSize == 256)

    let invalidJSON = #"""
    {
      "encoder_config": {
        "hidden_size": 512,
        "num_hidden_layers": 12,
        "num_attention_heads": 8,
        "intermediate_size": 2048
      },
      "decoder_config": {
        "vocab_size": 16384,
        "hidden_size": 512,
        "num_hidden_layers": 4,
        "num_attention_heads": 8,
        "intermediate_size": 2048,
        "encoder_hidden_size": 512
      },
      "alignment_head_config": {
        "word_timestamp_layer": 8,
        "vocab_size": 0
      }
    }
    """#
    #expect(throws: STTError.self) {
      try JSONDecoder().decode(CohereTranscribe2Config.self, from: Data(invalidJSON.utf8))
    }
  }

  @Test("CohereTranscribe2Model.sanitizedWeightKey maps checkpoints and drops unused keys")
  func weightSanitization() {
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey("preprocessor.featurizer.fb", tieWordEmbeddings: true)
        == nil)
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.conv.batch_norm.num_batches_tracked", tieWordEmbeddings: true) == nil)
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey("proj_out.weight", tieWordEmbeddings: true) == nil)
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey("proj_out.weight", tieWordEmbeddings: false)
        == "proj_out.weight")

    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.pre_encode.conv.0.weight", tieWordEmbeddings: true)
        == "model.encoder.subsampler.layers.0.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.pre_encode.out.weight", tieWordEmbeddings: true)
        == "model.encoder.subsampler.linear.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.self_attn.linear_q.weight", tieWordEmbeddings: true)
        == "model.encoder.layers.0.self_attn.q_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.self_attn.linear_k.weight", tieWordEmbeddings: true)
        == "model.encoder.layers.0.self_attn.k_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.self_attn.linear_v.weight", tieWordEmbeddings: true)
        == "model.encoder.layers.0.self_attn.v_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.self_attn.linear_out.weight", tieWordEmbeddings: true)
        == "model.encoder.layers.0.self_attn.o_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "encoder.layers.0.conv.batch_norm.weight", tieWordEmbeddings: true)
        == "model.encoder.layers.0.conv.norm.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey("encoder.final_norm.weight", tieWordEmbeddings: true)
        == "model.encoder.out_norm.weight")

    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.embedding.token_embedding.weight", tieWordEmbeddings: true)
        == "model.decoder.embed_tokens.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.self_norm.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.input_layernorm.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.self_attention.q_proj.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.self_attn.q_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.cross_norm.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.post_attention_layernorm.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.cross_attention.k_proj.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.encoder_attn.k_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.ffn_norm.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.final_layernorm.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.layers.0.ffn.gate_proj.weight", tieWordEmbeddings: true)
        == "model.decoder.layers.0.mlp.gate_proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.encoder_bridge.weight", tieWordEmbeddings: true)
        == "model.decoder.proj.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "transf_decoder._decoder.final_norm.weight", tieWordEmbeddings: true)
        == "model.decoder.norm.weight")

    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.heads.12.net.1.weight", tieWordEmbeddings: true)
        == "word_timestamp_head.12.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.boundary_head.enc_proj.weight", tieWordEmbeddings: true)
        == "word_boundary_head.encoder_projection.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.boundary_head.mel_proj.weight", tieWordEmbeddings: true)
        == "word_boundary_head.mel_projection.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.boundary_head.pw.weight", tieWordEmbeddings: true)
        == "word_boundary_head.pointwise_conv.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.boundary_head.out.weight", tieWordEmbeddings: true)
        == "word_boundary_head.classifier.weight")
    #expect(
      CohereTranscribe2Model.sanitizedWeightKey(
        "aux_ctc.boundary_head.sub", tieWordEmbeddings: true)
        == "word_boundary_head.subframe_embeddings")
  }

  @Test(
    "CohereTranscribe2Model.sanitize transposes convs and casts alignment heads to float32",
    .enabled(if: ProcessInfo.processInfo.environment["CLIPTATE_ENABLE_LIVE_MLX_TESTS"] == "1"))
  func weightTensorSanitization() {
    let weights: [String: MLXArray] = [
      "encoder.pre_encode.conv.0.weight": MLXArray.zeros([2, 1, 3, 3]),
      "aux_ctc.heads.12.net.1.weight": MLXArray.zeros([10, 1, 4], type: Float16.self),
      "aux_ctc.boundary_head.mel_proj.weight": MLXArray.zeros([4, 5, 8], type: Float16.self),
    ]
    let expectedShapes: [String: [Int]] = [
      "model.encoder.subsampler.layers.0.weight": [2, 3, 3, 1],
      "word_timestamp_head.12.weight": [10, 1, 4],
      "word_boundary_head.mel_projection.weight": [4, 5, 8],
    ]
    let sanitized = CohereTranscribe2Model.sanitize(
      weights, tieWordEmbeddings: true, expectedShapes: expectedShapes)
    #expect(sanitized["model.encoder.subsampler.layers.0.weight"]?.shape == [2, 3, 3, 1])
    #expect(sanitized["word_timestamp_head.12.weight"]?.dtype == .float32)
    #expect(sanitized["word_boundary_head.mel_projection.weight"]?.dtype == .float32)
  }

  @Test("ChunkJoiner, scriptBalance, and cohere2TranscriptDelta handle spacing and UTF-8 boundaries")
  func chunkJoiningAndDeltas() {
    var enJoiner = CohereTranscribe2Model.ChunkJoiner(language: "en")
    #expect(enJoiner.knownSeparator == "")
    #expect(enJoiner.append("hello", isLast: false) == "hello")
    #expect(enJoiner.knownSeparator == " ")
    #expect(enJoiner.append("world", isLast: true) == " world")

    var zhJoiner = CohereTranscribe2Model.ChunkJoiner(language: "zh")
    #expect(zhJoiner.append("你好", isLast: false) == "你好")
    #expect(zhJoiner.knownSeparator == "")
    #expect(zhJoiner.append("世界", isLast: true) == "世界")

    var autoCJK = CohereTranscribe2Model.ChunkJoiner(language: "auto")
    #expect(autoCJK.append("你好", isLast: false) == "你好")
    #expect(autoCJK.knownSeparator == nil)
    #expect(autoCJK.append("世界", isLast: false) == "")
    #expect(autoCJK.append("朋友", isLast: true) == "世界朋友")

    var autoLatin = CohereTranscribe2Model.ChunkJoiner(language: "auto")
    #expect(autoLatin.append("hello", isLast: false) == "hello")
    #expect(autoLatin.append("big", isLast: false) == "")
    #expect(autoLatin.append("world", isLast: true) == " big world")

    #expect(CohereTranscribe2Model.scriptBalance("你好世界 a") > 0)
    #expect(CohereTranscribe2Model.scriptBalance("hello 你") < 0)

    #expect(cohere2TranscriptDelta(from: "", to: "hello") == "hello")
    #expect(cohere2TranscriptDelta(from: "hello", to: "hello") == nil)
    #expect(cohere2TranscriptDelta(from: "hello", to: "hello\u{FFFD}") == nil)
    #expect(cohere2TranscriptDelta(from: "hello", to: "hello\u{FFFD}", complete: true) == "\u{FFFD}")
    #expect(cohere2TranscriptDelta(from: "hello", to: "hello world") == " world")
    #expect(cohere2TranscriptDelta(from: "hello", to: "he") == nil)
    #expect(cohere2TranscriptDelta(from: "hello", to: "hi") == "hi")
  }

  @Test("CohereTranscribe2WordAligner normalizes text/pieces and aligns CTC and boundary spans")
  func wordAlignerPrimitives() throws {
    #expect(CohereTranscribe2WordAligner.normalizeText("Hello, 3.14 World!") == "hello 3.14 world")
    #expect(CohereTranscribe2WordAligner.normalizeText("你好，世界！", language: "zh") == "你好世界")
    #expect(CohereTranscribe2WordAligner.normalizePiece("▁Hello,") == "▁hello")
    #expect(CohereTranscribe2WordAligner.normalizePiece("<0xE4>") == "<0xE4>")

    // 4 frames, 3 classes (labels 0, 1; blank = 2) for sequence [0, 0] (requires at least 3 frames).
    let logits: [Float] = [
      5, 0, 0,
      0, 0, 5,
      5, 0, 0,
      0, 0, 5,
    ]
    let spans = try CohereTranscribe2WordAligner.ctcSpans(
      logits: logits, classes: 3, labels: [0, 0], blank: 2)
    #expect(spans.count == 2)
    #expect(spans[0].0 == 0 && spans[0].1 == 1)
    #expect(spans[1].0 == 2 && spans[1].1 == 3)

    #expect(throws: STTError.self) {
      _ = try CohereTranscribe2WordAligner.ctcSpans(
        logits: Array(logits.prefix(6)), classes: 3, labels: [0, 0], blank: 2)
    }

    var startScores = [Double](repeating: -10, count: 30)
    var endScores = [Double](repeating: -10, count: 30)
    startScores[2] = 5
    endScores[10] = 5
    startScores[12] = 5
    endScores[20] = 5
    let placed = try CohereTranscribe2WordAligner.placeBoundaries(
      startScores: startScores, endScores: endScores, anchors: [(3, 9), (13, 19)], minDuration: 6)
    #expect(placed.count == 2)
    #expect(placed[0].0 == 2 && placed[0].1 == 10)
    #expect(placed[1].0 == 12 && placed[1].1 == 20)
  }
}

extension CohereTranscribe2Tests {
  private actor LoadState {
    var attempts = 0
    var active = 0
    var maxConcurrent = 0
    func begin() -> Int {
      attempts += 1
      active += 1
      maxConcurrent = max(maxConcurrent, active)
      return attempts
    }
    func end() { active -= 1 }
  }

  @Test("warmUpModelWithProgress shares concurrent load and recovers from failure and cancellation")
  func warmupRetryAndCancellation() async throws {
    let state = LoadState()
    let transcriber = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
      let attempt = await state.begin()
      do {
        if attempt == 1 {
          try await Task.sleep(for: .milliseconds(20))
          await state.end()
          throw CocoaError(.fileReadCorruptFile)
        }
        if attempt == 2 {
          try await Task.sleep(for: .milliseconds(20))
          await state.end()
          throw CancellationError()
        }
        if attempt == 4 {
          try await Task.sleep(for: .milliseconds(120))
          try Task.checkCancellation()
        } else {
          try await Task.sleep(for: .milliseconds(40))
        }
        await state.end()
        return { _, _, _, _, _ in STTOutput(text: "ok") }
      } catch {
        await state.end()
        throw error
      }
    }

    // Attempt 1 fails -> loading is cleared so attempt 2 runs.
    await #expect(throws: CocoaError.self) {
      try await transcriber.warmUpModelWithProgress { _ in }
    }

    // Attempt 2 throws CancellationError -> loading is cleared so attempt 3 runs.
    await #expect(throws: CancellationError.self) {
      try await transcriber.warmUpModelWithProgress { _ in }
    }

    // Concurrent attempt 3 shares a single load and succeeds.
    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<2 {
        group.addTask { try await transcriber.warmUpModelWithProgress { _ in } }
      }
      try await group.waitForAll()
    }
    #expect(await state.attempts == 3)
    #expect(await state.maxConcurrent == 1)
    #expect(
      try await transcriber.transcribeChunk(
        samples: Array(repeating: 0.1, count: 1600), language: .english) == "ok")

    // Attempt 4 is cancelled via unload() while in flight, and attempt 5 succeeds.
    transcriber.unload()
    let inflight = Task { try await transcriber.warmUpModelWithProgress { _ in } }
    try await Task.sleep(for: .milliseconds(20))
    transcriber.unload()
    await #expect(throws: CancellationError.self) { try await inflight.value }

    try await transcriber.warmUpModelWithProgress { _ in }
    #expect(await state.attempts == 5)
    #expect(
      try await transcriber.transcribeChunk(
        samples: Array(repeating: 0.1, count: 1600), language: .english) == "ok")
  }

  @Test("Unsupported languages fail validation and Cohere2Session normalizes aligned words")
  func languageValidationAndWordNormalization() async throws {
    let transcriber = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
      { _, _, _, _, _ in
        STTOutput(
          text: "Hello world",
          segments: [
            [
              "text": "Hello world", "start": 0.0, "end": 2.0,
              "words": [
                ["word": " Hello ", "start": -0.5, "end": 0.6],
                ["word": "   ", "start": 0.7, "end": 0.8],
                ["word": " world", "start": 0.9, "end": 5.0],
              ],
            ],
            [
              "text": "Empty words", "start": 1.0, "end": 2.0,
              "words": [["word": "  ", "start": 1.1, "end": 1.5]],
            ],
          ])
      }
    }
    try await transcriber.warmUpModelWithProgress { _ in }

    await #expect(throws: STTError.self) {
      _ = try await transcriber.transcribeChunk(
        samples: Array(repeating: 0.1, count: 1600), language: .russian)
    }

    let segments = try Cohere2Session(engine: transcriber, mode: .clean).segments(
      Array(repeating: 0.1, count: 1600), language: .english,
      range: AudioTimeRange(startTime: 10, endTime: 12, speakerId: 4))
    try #require(segments.count == 2)
    #expect(segments[0].speakerId == 4)
    #expect(segments[0].words == [
      WordTiming(word: "Hello", startTime: 10.0, endTime: 10.6),
      WordTiming(word: "world", startTime: 10.9, endTime: 12.0),
    ])
    #expect(segments[1].words == nil)
  }
}

extension CohereTranscribe2Tests {
  private struct StubBatchVAD: VADProvider {
    func detectSpeech(samples: [Float], totalDuration: Double) async throws -> [AudioTimeRange] {
      [AudioTimeRange(startTime: 1.0, endTime: 3.0, speakerId: 2)]
    }
  }

  private actor LeaseTracker {
    var releasedCount = 0
    func markReleased() { releasedCount += 1 }
  }

  private func makeFakeLease() -> ASRModelLease {
    unsafeBitCast(
      (ModelLifecycleKey(kind: .asr, identifier: "cohere2-test"), UUID()),
      to: ASRModelLease.self
    )
  }

  @Test("BatchTranscriptionService runs all workflows with Cohere 2 mode and native alignment without external aligner")
  func batchServiceWorkflows() async throws {
    let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    try Data("wav".utf8).write(to: audioURL)
    defer { try? FileManager.default.removeItem(at: audioURL) }

    for mode in [CohereTranscriptMode.clean, .verbatim] {
      let tracker = LeaseTracker()
      let engine = Cohere2Transcriber(model: .cohereTranscribe2_8bit) {
        { _, language, receivedMode, timing, _ in
          #expect(language == "en")
          #expect(receivedMode == mode)
          #expect(timing)
          return STTOutput(
            text: "Hello",
            segments: [
              [
                "text": "Hello", "start": 0.0, "end": 2.0,
                "words": [["word": " Hello", "start": 0.1, "end": 0.4]],
              ]
            ])
        }
      }
      try await engine.warmUpModelWithProgress { _ in }

      let service = BatchTranscriptionService(
        loadAudioSamples: { _ in Array(repeating: 0.1, count: 4 * 16_000) },
        loadDuration: { _ in 4.0 },
        acquireASRTranscriber: { _, _, _ in (engine, makeFakeLease()) },
        releaseASRLease: { _ in await tracker.markReleased() },
        acquireAlignTranscriber: { _, _ in
          Issue.record("Cohere Transcribe 2 must not load Qwen3ForcedAligner")
          return Qwen3ForcedAlignerTranscriber(model: .qwen3ForcedAligner)
        },
        makePostProcessor: { _ in
          TranscriptionPostProcessor(
            speakerPropagation: PlainASRSpeakerPropagation(
              vadModel: .sileroVAD,
              loadAudioSamples: { _ in [] },
              detectSpeakerRanges: { _, _ in [] }
            )
          )
        },
        makeSourceBookmark: { _ in nil },
        makeBatchPlan: { transcriber, aligner, dictionaryContext, _ in
          #expect(aligner == nil)
          return BatchTranscriptionPlan(
            vad: StubBatchVAD(),
            asr: TranscriptionPipelineFactory.makeASRChunkProvider(
              transcriber: transcriber, dictionaryContext: dictionaryContext),
            align: nil
          )
        }
      )

      for workflow in [
        BatchTranscriptionWorkflow.fileTranscription,
        .dictationHistoryReprocessing,
      ] {
        let output = try await service.transcribe(
          request: BatchTranscriptionRequest(
            sourceURL: audioURL,
            workflow: workflow,
            transcriberType: .cohere,
            asrModel: .cohereTranscribe2_8bit,
            vadModel: .sileroVAD,
            alignModel: .qwen3ForcedAligner,
            language: .english,
            dictionaryEntries: [],
            cohereMode: mode
          ),
          progressHandler: { _ in }
        )
        #expect(output.result.modelUsed == ModelVariant.cohereTranscribe2_8bit.rawValue)
        let segment = try #require(output.result.segments.first)
        #expect(segment.speakerId == 2)
        #expect(segment.words == [WordTiming(word: "Hello", startTime: 1.1, endTime: 1.4)])
      }

      let samplesOutput = try await service.transcribe(
        request: BatchTranscriptionSamplesRequest(
          audioSamples: Array(repeating: 0.1, count: 4 * 16_000),
          totalDuration: 4.0,
          workflow: .dictationFinalization,
          transcriberType: .cohere,
          asrModel: .cohereTranscribe2Nano8bit,
          vadModel: .sileroVAD,
          alignModel: .qwen3ForcedAligner,
          language: .english,
          dictionaryEntries: [],
          cohereMode: mode
        ),
        progressHandler: { _ in }
      )
      #expect(samplesOutput.result.modelUsed == ModelVariant.cohereTranscribe2Nano8bit.rawValue)
      #expect(samplesOutput.result.segments.first?.words == [
        WordTiming(word: "Hello", startTime: 1.1, endTime: 1.4)
      ])
      #expect(await tracker.releasedCount == 3)
    }
  }
}

#if DEBUG
  private final class StreamingDecodeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int {
      lock.withLock {
        value += 1
        return value
      }
    }
  }

  extension CohereTranscribe2Tests {
    @MainActor @Test("StreamingAudioCaptureModule preserves existing window hypothesis when decode fails")
    func streamingErrorPreservesHypothesis() async throws {
      let counter = StreamingDecodeCounter()
      let engine = Cohere2Transcriber(model: .cohereTranscribe2Nano8bit) {
        { _, _, _, _, emit in
          if counter.increment() == 1 {
            emit?("hello")
            return STTOutput(text: "hello")
          }
          throw STTError.invalidInput("transient")
        }
      }
      try await engine.warmUpModelWithProgress { _ in }
      var previews: [String] = []
      let module = StreamingAudioCaptureModule(
        configuration: .init(chunkDuration: 2, levelCalculator: { _ in 0 }),
        callbacks: .init(onAudioLevel: { _ in }, onInterimText: { previews.append($0) })
      )
      module.testConfigure(engine: Cohere2Session(engine: engine, mode: .clean), language: .english)
      await module.testTranscribeAsync(samples: Array(repeating: 0.1, count: 16000), isComplete: false)
      await module.testDrainPendingWork()
      #expect(previews.last == "hello")

      await module.testTranscribeAsync(samples: Array(repeating: 0.2, count: 16000), isComplete: false)
      await module.testDrainPendingWork()
      #expect(previews.last == "hello")
    }
  }
#endif

extension CohereTranscribe2Tests {
  private actor CLIBatchRecorder {
    private(set) var request: BatchTranscriptionRequest?
    func record(_ request: BatchTranscriptionRequest) { self.request = request }
  }

  @MainActor @Test("CLIRequestHandler forwards Cohere 2 mode and words and rejects non-Cohere-2 mode")
  func cliHandlerCohere2() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let bookmark = try url.bookmarkData(
      options: [], includingResourceValuesForKeys: nil, relativeTo: nil)

    let config = AppConfiguration()
    let originalModel = config.modelVariant
    let originalMode = config.cohereMode
    let recorder = CLIBatchRecorder()
    let expectedWord = WordTiming(word: "Clean", startTime: 0.1, endTime: 0.4)

    let handler = CLIRequestHandler(
      config: config,
      transcribe: { request, _ in
        await recorder.record(request)
        return BatchTranscriptionOutput(
          result: TranscriptionResult(
            segments: [
              Segment(
                id: "seg-1", startTime: 0, endTime: 1, text: "Clean",
                words: [expectedWord], speakerId: 1)
            ],
            totalDuration: 1,
            processingTime: 0.1,
            modelUsed: request.asrModel.rawValue
          ),
          speakerAnnotationApplied: true,
          sourceURLBookmark: nil
        )
      },
      ensureModel: { _, _, _ in }
    )

    let event = try await handler.execute(
      CLIRequest(
        operation: .transcribe,
        bookmark: bookmark,
        model: ModelVariant.cohereTranscribe2_8bit.rawValue,
        language: "en",
        cohereMode: .clean
      )
    )
    let captured = await recorder.request
    #expect(captured?.asrModel == .cohereTranscribe2_8bit)
    #expect(captured?.cohereMode == .clean)
    #expect(captured?.alignModel == nil)
    #expect(event.transcript?.segments.first?.words == [expectedWord])
    #expect(config.modelVariant == originalModel)
    #expect(config.cohereMode == originalMode)

    let rejecting = CLIRequestHandler(
      config: config,
      transcribe: { _, _ in
        Issue.record("Rejected CLI request must not invoke inference")
        throw CancellationError()
      },
      ensureModel: { _, _, _ in
        Issue.record("Rejected CLI request must not download models")
      }
    )
    for badModel in [ModelVariant.qwen3ASR.rawValue, ModelVariant.cohereTranscribe038bit.rawValue] {
      await #expect(throws: CLIError.self) {
        _ = try await rejecting.execute(
          CLIRequest(
            operation: .transcribe,
            bookmark: bookmark,
            model: badModel,
            cohereMode: .clean
          )
        )
      }
    }
  }
}
