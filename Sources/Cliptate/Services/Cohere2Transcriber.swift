import CliptateCore
import Foundation
import MLX
import MLXAudioSTT

/// A cached model may serve multiple sessions. Only the decoder is shared, never the mode.
final class Cohere2Transcriber: ChunkTranscriber, @unchecked Sendable {
  typealias Decode = ([Float], String, CohereTranscriptMode, Bool, ((String) -> Void)?) throws ->
    STTOutput
  let model: ModelVariant
  private let lock = NSLock()
  private let load: () async throws -> Decode
  private var decoder: Decode?
  private var loading: Task<Void, Error>?
  private var loadingToken: UInt64 = 0

  init(model: ModelVariant, loader: (() async throws -> Decode)? = nil) {
    precondition(model.isCohereTranscribe2Model)
    self.model = model
    load =
      loader ?? {
        let downloads = ModelDownloadManager.shared
        try await downloads.download(model: model) { _ in }
        guard let directory = await downloads.getModelDirectory(for: model) else {
          throw ModelPreparationError.modelNotDownloaded(model)
        }
        let network = try await CohereTranscribe2Model.fromModelDirectory(directory)
        return { samples, language, mode, timing, emit in
          try network.transcribe(
            MLXArray(samples),
            parameters: STTGenerateParameters(maxTokens: 1024, temperature: 0, language: language),
            options: .init(
              transcriptMode: mode == .clean ? .clean : .verbatim, wordTimestamps: timing),
            emit: emit)
        }
      }
  }

  func warmUpModelWithProgress(progressHandler: @escaping @Sendable (ModelDownloadProgress) -> Void)
    async throws
  {
    try Task.checkCancellation()
    let task = lock.withLock { () -> Task<Void, Error>? in
      if decoder != nil { return nil }
      if let loading { return loading }
      loadingToken &+= 1
      let token = loadingToken
      let task = Task<Void, Error> {
        do {
          let loaded = try await self.load()
          try self.lock.withLock {
            try Task.checkCancellation()
            guard self.loadingToken == token else { throw CancellationError() }
            self.decoder = loaded
            self.loading = nil
          }
        } catch {
          self.lock.withLock {
            if self.loadingToken == token {
              self.loading = nil
            }
          }
          throw error
        }
      }
      loading = task
      return task
    }
    guard let task else { return }
    progressHandler(.init(currentStep: model.displayName, progress: 0.1))
    try await task.value
    try Task.checkCancellation()
    ModelArtifactStatusNotifier.postChange(for: model)
    progressHandler(.init(currentStep: model.displayName, progress: 1))
  }

  func unload() {
    lock.withLock {
      loadingToken &+= 1
      loading?.cancel()
      loading = nil
      decoder = nil
    }
  }

  func decode(
    _ samples: [Float], language: Language, mode: CohereTranscriptMode,
    timing: Bool, emit: ((String) -> Void)? = nil
  ) throws -> STTOutput {
    try Task.checkCancellation()
    guard model.supportedLanguages.contains(language) else {
      throw STTError.invalidInput(language.rawValue)
    }
    guard samples.count >= 160, samples.contains(where: { $0 != 0 }) else {
      return STTOutput(text: "")
    }
    return try lock.withLock {
      try Task.checkCancellation()
      guard let decoder else { throw ModelPreparationError.modelNotDownloaded(model) }
      let result = try decoder(samples, language.rawValue, mode, timing, emit)
      try Task.checkCancellation()
      return result
    }
  }

  func transcribeChunk(samples: [Float], language: Language) async throws -> String {
    try decode(samples, language: language, mode: .verbatim, timing: false)
      .text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

extension Cohere2Transcriber {
  func transcribeWithProgress(
    audioPath: String, language: Language,
    progressHandler: @escaping @Sendable (TranscriptionProgress) -> Void
  ) async throws -> TranscriptionResult {
    try Task.checkCancellation()
    guard model.supportedLanguages.contains(language) else {
      throw STTError.invalidInput(language.rawValue)
    }
    let url = URL(fileURLWithPath: audioPath)
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let samples = try await AudioProcessor.loadAndConvertAudio(url: url)
    try await warmUpModelWithProgress { _ in }
    let start = Date()
    let duration = Double(samples.count) / 16000
    progressHandler(
      .init(
        currentSegments: [], progress: 0, statusMessage: model.displayName,
        estimatedTimeRemaining: nil))
    let segments = try Cohere2Session(engine: self).segments(
      samples, language: language,
      range: .init(startTime: 0, endTime: duration, speakerId: nil))
    progressHandler(
      .init(
        currentSegments: segments, progress: 1, statusMessage: model.displayName,
        estimatedTimeRemaining: 0))
    return .init(
      segments: segments, totalDuration: duration, processingTime: Date().timeIntervalSince(start),
      modelUsed: model.rawValue)
  }
}

struct Cohere2Session: ASRChunkProvider, StreamingASREngine {
  let engine: Cohere2Transcriber
  var mode: CohereTranscriptMode = .verbatim

  func transcribe(samples: [Float], language: Language) async throws -> String {
    try transcribeStreamingChunk(samples16k: samples, language: language, dictionaryContext: nil)
  }

  func transcribeStreamingChunk(samples16k: [Float], language: Language, dictionaryContext: String?)
    throws -> String
  {
    try engine.decode(samples16k, language: language, mode: mode, timing: false).text
  }

  func segments(_ samples: [Float], language: Language, range: AudioTimeRange) throws -> [Segment] {
    let output = try engine.decode(samples, language: language, mode: mode, timing: true)
    func time(_ seconds: Double) -> Double {
      min(range.endTime, range.startTime + max(0, seconds))
    }
    return (output.segments ?? []).compactMap { row in
      guard let text = row["text"] as? String, !text.isEmpty,
        let start = row["start"] as? Double, let end = row["end"] as? Double,
        time(end) > time(start)
      else { return nil }
      let words = (row["words"] as? [[String: Any]])?.compactMap { item -> WordTiming? in
        guard let rawWord = item["word"] as? String else { return nil }
        let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, let a = item["start"] as? Double,
          let b = item["end"] as? Double, a.isFinite, b.isFinite, b >= a
        else { return nil }
        return WordTiming(
          word: word, startTime: time(max(start, min(end, a))),
          endTime: time(max(start, min(end, b))))
      }
      return Segment(
        startTime: time(start), endTime: time(end), text: text,
        words: words?.isEmpty == false ? words : nil,
        speakerId: range.speakerId)
    }
  }
}
