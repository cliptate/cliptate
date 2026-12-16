// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLXAudioSTT
import MLXLMCommon
import Foundation
import MLX
import MLXAudioCore
import MLXNN
import Tokenizers

public struct CohereTranscribe2Options: Sendable {
    public enum TranscriptMode: String, Sendable { case verbatim, clean }
    public var transcriptMode: TranscriptMode
    public var wordTimestamps: Bool
    /// Sample rate of the input waveform, in Hz.
    public var inputSampleRate: Int

    public init(transcriptMode: TranscriptMode = .verbatim, wordTimestamps: Bool = false,
                inputSampleRate: Int = 16_000) {
        self.transcriptMode = transcriptMode
        self.wordTimestamps = wordTimestamps
        self.inputSampleRate = inputSampleRate
    }
}

/// Cohere Transcribe 2 (`cohere_asr_v2`): `CohereLabs/cohere-transcribe-2.0` and its Nano
/// variant, from MLX checkpoints such as `mlx-community/cohere-transcribe-2.0-8bit`.
///
/// Audio longer than 35 s is cut at the quietest point of the last 5 s before each 35 s mark
/// and the pieces are transcribed in turn, as the reference does. `generationParameters.language`
/// is one of `ar de el en es fr it ja ko nl pl pt vi zh`, or `auto` (the default) to detect it.
public final class CohereTranscribe2Model: Module {
    public static let languages = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    public let config: CohereTranscribe2Config
    public var sampleRate: Int { CohereTranscribe2Audio.sampleRate }

    @ModuleInfo(key: "model") var model: CohereTranscribe2Backbone
    @ModuleInfo(key: "proj_out") var projOut: Linear?
    @ModuleInfo(key: "word_timestamp_head") var wordTimestampHead: [Conv1d?]
    @ModuleInfo(key: "word_boundary_head") var wordBoundaryHead: CohereTranscribe2BoundaryHead?

    var tokenizer: (any Tokenizers.Tokenizer)?
    var wordAligner: CohereTranscribe2WordAligner?
    public var supportsWordTimestamps: Bool { wordBoundaryHead != nil && wordAligner != nil }
    /// Noise the feature extractor adds before pre-emphasis (`processor_config.json`).
    var dither: Float = 1e-5

    public var defaultGenerationParameters: STTGenerateParameters {
        STTGenerateParameters(maxTokens: 1024, temperature: 0, topP: 1, topK: 0, language: "auto")
    }

    public init(_ config: CohereTranscribe2Config) {
        self.config = config
        _model.wrappedValue = CohereTranscribe2Backbone(config)
        if let layer = config.alignment?.timestampLayer, let vocabSize = config.alignment?.vocabSize {
            _wordTimestampHead.wrappedValue = Array(repeating: nil, count: layer) + [Conv1d(
                inputChannels: config.encoder.hiddenSize, outputChannels: vocabSize, kernelSize: 1)]
        } else {
            _wordTimestampHead.wrappedValue = []
        }
        if let alignment = config.alignment, alignment.boundaryLayer != nil {
            _wordBoundaryHead.wrappedValue = CohereTranscribe2BoundaryHead(config, alignment: alignment)
        }
        if !config.tieWordEmbeddings {
            _projOut.wrappedValue = Linear(config.decoder.hiddenSize, config.vocabSize, bias: false)
        }
    }

    // MARK: Generation

    /// The decoder prompt: the start token, then context, transcript, punctuation, mode and language.
    public func promptTokens(language: String = "auto", transcriptMode: String = "verbatim") throws -> [Int] {
        guard let tokenizer else { throw STTError.modelNotInitialized("Cohere Transcribe 2 tokenizer is not loaded") }
        let language = language.lowercased()
        guard language == "auto" || Self.languages.contains(language) else {
            throw STTError.invalidInput("Cohere Transcribe 2 doesn't support language \"\(language)\"")
        }
        guard ["verbatim", "clean"].contains(transcriptMode) else {
            throw STTError.invalidInput("transcriptMode must be verbatim or clean")
        }
        let tags = ["startofcontext", "startoftranscript", "pnc", transcriptMode, language == "auto" ? "unklang" : language]
        return try [config.decoderStartTokenId] + tags.map { tag in
            guard let id = tokenizer.convertTokenToId("<|\(tag)|>") else {
                throw STTError.modelNotInitialized("The tokenizer has no <|\(tag)|> token")
            }
            return id
        }
    }

    func transcribe(
        _ audio: MLXArray, parameters p: STTGenerateParameters, options: CohereTranscribe2Options = .init(),
        emit: ((String) -> Void)?
    ) throws -> STTOutput {
        try Task.checkCancellation()
        guard let tokenizer else { throw STTError.modelNotInitialized("Cohere Transcribe 2 tokenizer is not loaded") }
        guard p.maxTokens > 0 else { throw STTError.invalidInput("maxTokens must be positive") }
        if options.wordTimestamps && !supportsWordTimestamps {
            throw STTError.invalidInput("This checkpoint does not contain word timestamp heads")
        }
        let start = Date()
        let waveform = try CohereTranscribe2Audio.prepareWaveform(audio, inputSampleRate: options.inputSampleRate)
        try Task.checkCancellation()
        guard waveform.size >= CohereTranscribe2Audio.hopLength else {
            return STTOutput(text: "", segments: [], language: p.language)
        }
        let language = (p.language ?? "auto").lowercased()
        let prompt = try promptTokens(language: language, transcriptMode: options.transcriptMode.rawValue)
        let budget = min(p.maxTokens, config.decoder.maxPositionEmbeddings - prompt.count)
        guard budget > 0 else { throw STTError.invalidInput("Decoder context is too short for the prompt") }
        let sampler: any LogitSampler = p.temperature == 0
            ? ArgMaxSampler() : TopPSampler(temperature: p.temperature, topP: p.topP, topK: p.topK)

        var transcript = ""
        var joiner = ChunkJoiner(language: language)
        var segments: [[String: Any]] = []
        var generated = 0
        let total = waveform.dim(0)
        var position = 0
        while position < total {
            try Task.checkCancellation()
            let end = Self.chunkEnd(waveform, from: position)
            var tokens: [Int] = []
            // The first chunk and explicit-language separators are known before decoding.
            // Auto mode uses one separator chosen from the entire recording.
            let separator = joiner.knownSeparator
            var emitted = ""
            let alignment = try decode(waveform[position ..< end], prompt: prompt, budget: budget, sampler: sampler,
                                       timestamps: options.wordTimestamps) { token in
                tokens.append(token)
                guard let emit, let separator else { return }
                let piece = tokenizer.decode(tokens: tokens, skipSpecialTokens: true)
                let shown = separator + piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if let delta = cohere2TranscriptDelta(from: emitted, to: shown) {
                    emit(delta)
                    emitted = shown
                }
            }
            let text = tokenizer.decode(tokens: tokens, skipSpecialTokens: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = joiner.append(text, isLast: end == total)
            transcript += suffix
            if let emit, let tail = cohere2TranscriptDelta(from: emitted, to: suffix, complete: true) {
                emit(tail)
            }
            if p.verbose && emit == nil { print(text) }
            var segment: [String: Any] = [
                "start": Double(position) / Double(sampleRate), "end": Double(end) / Double(sampleRate), "text": text,
            ]
            if let alignment, let wordAligner {
                let alignmentLanguage = language == "auto" && Self.scriptBalance(text) > 0 ? "zh" : language
                segment["words"] = try wordAligner.align(
                    text: text, language: alignmentLanguage, logits: alignment.ctc, boundaries: alignment.boundaries,
                    length: alignment.length, offset: Double(position) / Double(sampleRate),
                    subsamplingFactor: config.encoder.subsamplingFactor)
            }
            segments.append(segment)
            generated += tokens.count
            position = end
        }
        try Task.checkCancellation()
        let elapsed = Date().timeIntervalSince(start)
        let promptCount = prompt.count * segments.count
        Memory.clearCache()
        return STTOutput(
            text: transcript, segments: segments, language: p.language,
            promptTokens: promptCount, generationTokens: generated, totalTokens: promptCount + generated,
            promptTps: Double(promptCount) / max(elapsed, 0.001),
            generationTps: Double(generated) / max(elapsed, 0.001),
            totalTime: elapsed, peakMemoryUsage: Double(Memory.peakMemory) / 1e9)
    }

    /// Greedy (or sampled) decoding of one chunk; `onToken` gets each token before the end token.
    private func decode(
        _ chunk: MLXArray, prompt: [Int], budget: Int, sampler: any LogitSampler,
        timestamps: Bool, onToken: (Int) -> Void
    ) throws -> (ctc: MLXArray, boundaries: MLXArray, length: Int)? {
        let filters = CohereTranscribe2Audio.melFilterbank(numMels: config.encoder.numMelBins)
        let (rawFeatures, valid) = CohereTranscribe2Audio.features(chunk, filters: filters, dither: dither)
        // The encoder runs in its convolutions' dtype, which quantization leaves alone.
        let dtype = (model.encoder.subsampler.layers[0] as? Conv2d)?.weight.dtype ?? .float32
        let features = rawFeatures.asType(dtype)
        let alignment = timestamps ? config.alignment : nil
        let capture = Set([alignment?.timestampLayer, alignment?.boundaryLayer].compactMap { $0 })
        let (encoded, mask, states) = model.encoder.encode(features, lengths: MLXArray([Int32(valid)]), capture: capture)
        let memory = model.decoder.proj(encoded)
        let memoryMask = mask[0..., .newAxis, .newAxis, 0...]
        let cache: [KVCache] = model.decoder.layers.map { _ in KVCacheSimple() }
        let crossCache = model.decoder.layers.map { _ in CohereTranscribe2CrossCache() }
        var ids = MLXArray(prompt.map(Int32.init)).expandedDimensions(axis: 0)
        for _ in 0 ..< budget {
            try Task.checkCancellation()
            let hidden = model.decoder(ids, memory: memory, memoryMask: memoryMask, cache: cache, crossCache: crossCache)
            let logits = decoderLogits(hidden)
            let next = sampler.sample(logits: logits.asType(.float32))
            let token = next.item(Int.self)
            if token == config.eosTokenId { break }
            onToken(token)
            ids = MLXArray([Int32(token)]).reshaped(1, 1)
        }
        if let timestampLayer = alignment?.timestampLayer, let boundaryLayer = alignment?.boundaryLayer,
           let timestampHead = wordTimestampHead[timestampLayer], let wordBoundaryHead,
           let timestampState = states[timestampLayer], let boundaryState = states[boundaryLayer] {
            let frames = (valid + config.encoder.subsamplingFactor - 1) / config.encoder.subsamplingFactor
            let ctc = timestampHead(timestampState.asType(.float32))[0]
            let boundary = wordBoundaryHead(boundaryState[0..., ..<frames, 0...].asType(.float32),
                                            features: features[0..., ..<valid, 0...].asType(.float32))[0]
            return (ctc, boundary, valid)
        }
        return nil
    }

    func decoderLogits(_ hidden: MLXArray) -> MLXArray {
        // Match Python's prefill GEMM shape before selecting the last position.
        let projected = projOut.map { $0(hidden) } ?? model.decoder.embedTokens.asLinear(hidden)
        return projected[0..., -1, 0...]
    }

    // MARK: Long audio

    static let chunkSamples = 35 * 16000
    static let searchSamples = 5 * 16000
    static let energyWindow = 1600

    /// Where the chunk starting at `start` ends: 35 s on, or earlier at the quietest 0.1 s of the
    /// last 5 s before that.
    static func chunkEnd(_ waveform: MLXArray, from start: Int) -> Int {
        let total = waveform.dim(0)
        let end = min(start + chunkSamples, total)
        guard end < total else { return end }
        let searchStart = end - searchSamples
        var best = searchStart
        var lowest = Float.infinity
        for offset in stride(from: 0, to: searchSamples - energyWindow, by: energyWindow) {
            let position = searchStart + offset
            let energy = CohereTranscribe2AudioMath.powerOfTwo(waveform[position ..< position + energyWindow]).mean().item(Float.self)
            if energy < lowest { (lowest, best) = (energy, searchStart + offset) }
        }
        return best
    }

    struct ChunkJoiner {
        private let language: String
        private var first = true
        private var totalBalance = 0
        private var deferredChunks: [String] = []

        init(language: String) { self.language = language }

        var knownSeparator: String? {
            if first || language == "zh" || language == "ja" { return "" }
            return language == "auto" ? nil : " "
        }

        mutating func append(_ text: String, isLast: Bool) -> String {
            if language == "auto" { totalBalance += CohereTranscribe2Model.scriptBalance(text) }
            if let separator = knownSeparator {
                first = false
                return separator + text
            }
            deferredChunks.append(text)
            guard isLast else { return "" }
            let separator = totalBalance > 0 ? "" : " "
            return separator + deferredChunks.joined(separator: separator)
        }
    }

    /// Positive when Chinese ideographs and Japanese kana outnumber other letters.
    static func scriptBalance(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { balance, scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                return balance + (isChineseOrJapanese(scalar) ? 1 : -1)
            default:
                return balance
            }
        }
    }

    private static func isChineseOrJapanese(_ scalar: Unicode.Scalar) -> Bool {
        let ranges: [ClosedRange<UInt32>] = [
            0x4E00 ... 0x9FFF, 0x3400 ... 0x4DBF, 0x20000 ... 0x2A6DF, 0x2A700 ... 0x2B73F, 0x2B740 ... 0x2B81F,
            0x2B820 ... 0x2CEAF, 0xF900 ... 0xFAFF, 0x2F800 ... 0x2FA1F,
            0x3040 ... 0x309F, 0x30A0 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F,
        ]
        return ranges.contains { $0.contains(scalar.value) }
    }

    // MARK: Loading

    /// Maps a checkpoint parameter key to the local module hierarchy, or `nil` if unused.
    static func sanitizedWeightKey(_ original: String, tieWordEmbeddings: Bool) -> String? {
        if original.hasPrefix("preprocessor.") || original.hasSuffix("num_batches_tracked")
            || (tieWordEmbeddings && original.hasPrefix("proj_out.")) { return nil }
        var key = original
        if key.hasPrefix("encoder.") {
            key = key.replacingOccurrences(of: "encoder.pre_encode.conv.", with: "encoder.subsampler.layers.")
                .replacingOccurrences(of: "encoder.pre_encode.out.", with: "encoder.subsampler.linear.")
                .replacingOccurrences(of: "encoder.final_norm.", with: "encoder.out_norm.")
            for (source, target) in [("linear_q", "q_proj"), ("linear_k", "k_proj"), ("linear_v", "v_proj"), ("linear_out", "o_proj")] {
                key = key.replacingOccurrences(of: ".self_attn.\(source).", with: ".self_attn.\(target).")
            }
            key = "model." + key.replacingOccurrences(of: ".conv.batch_norm.", with: ".conv.norm.")
        } else if key.hasPrefix("transf_decoder._decoder.") {
            key = key.replacingOccurrences(of: "transf_decoder._decoder.", with: "model.decoder.")
            for (source, target) in [("embedding.token_embedding", "embed_tokens"), ("encoder_bridge", "proj"),
                                     ("final_norm", "norm"), ("self_norm", "input_layernorm"), ("self_attention", "self_attn"),
                                     ("cross_norm", "post_attention_layernorm"), ("cross_attention", "encoder_attn"),
                                     ("ffn_norm", "final_layernorm"), ("ffn", "mlp")] {
                key = key.replacingOccurrences(of: ".\(source).", with: ".\(target).")
            }
        } else if key.hasPrefix("aux_ctc.heads.") {
            key = key.replacingOccurrences(of: #"aux_ctc\.heads\.(\d+)\.net\.1\."#,
                                           with: "word_timestamp_head.$1.", options: .regularExpression)
        } else if key.hasPrefix("aux_ctc.boundary_head.") {
            key = key.replacingOccurrences(of: "aux_ctc.boundary_head.", with: "word_boundary_head.")
            for (source, target) in [("enc_proj", "encoder_projection"), ("mel_proj", "mel_projection"),
                                     ("pw", "pointwise_conv"), ("out", "classifier")] {
                key = key.replacingOccurrences(of: ".\(source).", with: ".\(target).")
            }
            if key == "word_boundary_head.sub" { key = "word_boundary_head.subframe_embeddings" }
        }
        return key
    }

    /// Accept both original Cohere and converted MLX keys and convolution layouts.
    static func sanitize(_ weights: [String: MLXArray], tieWordEmbeddings: Bool,
                         expectedShapes: [String: [Int]] = [:]) -> [String: MLXArray] {
        var result: [String: MLXArray] = [:]
        for (original, array) in weights {
            guard let key = sanitizedWeightKey(original, tieWordEmbeddings: tieWordEmbeddings) else { continue }
            var value = array
            if let shape = expectedShapes[key], shape != value.shape {
                if value.ndim == 3 { value = value.transposed(0, 2, 1) }
                else if value.ndim == 4 { value = value.transposed(0, 2, 3, 1) }
            }
            if key.hasPrefix("word_boundary_head.") || key.hasPrefix("word_timestamp_head.") { value = value.asType(.float32) }
            result[key] = value
        }
        return result
    }

    public static func fromModelDirectory(_ directory: URL) async throws -> CohereTranscribe2Model {
        let config = try JSONDecoder().decode(
            CohereTranscribe2Config.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        if let alignment = config.alignment {
            let indices = [alignment.timestampLayer, alignment.boundaryLayer].compactMap { $0 }
            guard indices.allSatisfy((0..<config.encoder.numHiddenLayers).contains) else {
                throw STTError.invalidInput("Alignment layer index is outside the encoder")
            }
        }
        let model = CohereTranscribe2Model(config)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("model") && $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            throw STTError.modelNotInitialized("No Cohere Transcribe 2 safetensors in \(directory.path)")
        }
        var weights: [String: MLXArray] = [:]
        for file in files { weights.merge(try MLX.loadArrays(url: file)) { _, new in new } }
        let shapes = Dictionary(uniqueKeysWithValues: model.parameters().flattened().map { ($0.0, $0.1.shape) })
        weights = sanitize(weights, tieWordEmbeddings: config.tieWordEmbeddings, expectedShapes: shapes)
        if let quantization = config.perLayerQuantization {
            quantize(model: model) { path, _ in
                path.hasPrefix("word_boundary_head") || path.hasPrefix("word_timestamp_head")
                    || weights["\(path).scales"] == nil ? nil : quantization.quantization(layer: path)?.asTuple
            }
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
        model.tokenizer = try await loadCohere2Tokenizer(from: directory)
        if !model.wordTimestampHead.isEmpty, model.wordBoundaryHead != nil, let tokenizer = model.tokenizer {
            model.wordAligner = try CohereTranscribe2WordAligner(
                tokenizer: tokenizer, tokenizerJSON: Data(contentsOf: directory.appendingPathComponent("tokenizer.json")))
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("processor_config.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let extractor = json["feature_extractor"] as? [String: Any],
           let dither = extractor["dither"] as? NSNumber
        {
            model.dither = dither.floatValue
        }
        model.train(false)
        eval(model)
        return model
    }
}
