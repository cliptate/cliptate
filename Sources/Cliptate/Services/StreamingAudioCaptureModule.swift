import CliptateCore
import AVFoundation
import CoreGraphics
import Foundation
import os.log

/// Unified streaming audio capture module that handles mic input, buffering,
/// resampling, VAD, and dispatches speech chunks to any `StreamingASREngine`.
///
/// Architecture: 2-stage pipeline
/// - **Stage 1**: mic tap → resample → ordered VAD feeds → growing speech windows + audio level callbacks
/// - **Stage 2 (background)**: revisable snapshots → ASR inference off main thread → preview delivered back to main
///
/// This ensures audio level updates and waveform rendering are never blocked by ASR inference.
@MainActor
final class StreamingAudioCaptureModule {
  struct FinalizedDictationCapture: Sendable {
    let samples: [Float]
    let duration: TimeInterval
  }

  struct Configuration {
    let chunkDuration: Double
    let maxSpeechWindowDuration: Double
    let requiredConsecutiveSilentChunks: Int
    let levelCalculator: ([Float]) -> CGFloat

    init(
      chunkDuration: Double,
      maxSpeechWindowDuration: Double = 2.0,
      requiredConsecutiveSilentChunks: Int = 1,
      levelCalculator: @escaping ([Float]) -> CGFloat
    ) {
      self.chunkDuration = chunkDuration
      self.maxSpeechWindowDuration = maxSpeechWindowDuration
      self.requiredConsecutiveSilentChunks = max(1, requiredConsecutiveSilentChunks)
      self.levelCalculator = levelCalculator
    }
  }

  struct Callbacks: Sendable {
    let onAudioLevel: @MainActor @Sendable (CGFloat) -> Void
    let onInterimText: @MainActor @Sendable (String) -> Void
  }

  private let audioEngine: AVAudioEngine
  private let logger: Logger
  private let configuration: Configuration
  private let callbacks: Callbacks

  private var engine: (any StreamingASREngine)?
  private var currentLanguage: Language = .auto
  private var dictionaryContext: String?

  private var audioBuffer: [Float] = []
  private var audioBufferHead: Int = 0
  private var samplesPerChunk: Int = 0
  private var currentFormat: AVAudioFormat?
  private var isTapInstalled = false
  private var chunkScratchBuffer: [Float] = []
  private var speechAccumulator: StreamingSpeechAccumulator

  private var accumulatedText: String = ""
  private var committedText: String = ""
  private var currentWindowText: String = ""
  private var speechWindowID: UInt64 = 0
  /// True while a background ASR task is in flight.
  private var isProcessing = false
  private var decodingTask: Task<Void, Never>?
  private var isActive = false
  private var streamingVAD: (any StreamingVADProvider)?
  private var recordingSink: StreamingAudioFileRecorder?
  private var sessionCaptureSamples: [Float] = []
  private var latestFinalizedDictationCapture: FinalizedDictationCapture?

  private struct SpeechWindow: Sendable {
    let id: UInt64
    let samples: [Float]
    let isComplete: Bool
  }

  /// Keep complete windows in order, but coalesce queued revisions of an open window.
  private var pendingSpeechWindows: [SpeechWindow] = []
  private var pendingVADChunks: [[Float]] = []
  private var captureProcessingTask: Task<Void, Never>?

  /// Session token to prevent stale completions from a previous session.
  private var sessionToken: UInt64 = 0

  /// Continuation used by `stop()` to wait for in-flight ASR work to drain.
  private var drainContinuation: CheckedContinuation<Void, Never>?

  private static let sampleRate: Double = 16000
  init(
    audioEngine: AVAudioEngine = AVAudioEngine(),
    logger: Logger = Logger(subsystem: "com.cliptate.app", category: "StreamingCapture"),
    configuration: Configuration,
    callbacks: Callbacks
  ) {
    self.audioEngine = audioEngine
    self.logger = logger
    self.configuration = configuration
    self.callbacks = callbacks
    self.speechAccumulator = StreamingSpeechAccumulator(
      maxBufferedSamples: Self.maxSpeechWindowSamples(for: configuration),
      requiredConsecutiveSilentChunks: configuration.requiredConsecutiveSilentChunks
    )
  }

  func start(
    engine: any StreamingASREngine,
    language: Language,
    dictionaryContext: String? = nil,
    streamingVAD: (any StreamingVADProvider)? = nil,
    vadModel: ModelVariant? = nil
  ) async throws {
    latestFinalizedDictationCapture = nil
    resetState(preservingRecordingSink: true)

    sessionToken &+= 1
    let startupToken = sessionToken
    isActive = true
    currentLanguage = language
    self.engine = engine
    self.dictionaryContext = dictionaryContext
    logger.notice("🎤 Streaming capture starting for \(String(describing: type(of: engine)))")

    if let vad = streamingVAD, let vadModel {
      do {
        try await vad.start(model: vadModel)
        guard isActive, sessionToken == startupToken else {
          await vad.stop()
          throw CancellationError()
        }
        self.streamingVAD = vad
        logger.notice("🎤 Streaming VAD enabled: \(vadModel.displayName)")
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        guard isActive, sessionToken == startupToken else { throw CancellationError() }
        self.streamingVAD = nil
        logger.error("🎤 VAD unavailable, falling back to fixed chunks: \(error.localizedDescription)")
      }
    }

    guard isActive, sessionToken == startupToken else { throw CancellationError() }
    try configureAudioPipeline()
  }

  func stop() async throws -> String? {
    isActive = false
    stopAudioCapture()

    if engine != nil {
      await processRemainingBuffer()
      await captureProcessingTask?.value
      if let trailingSpeech = speechAccumulator.flush() {
        enqueueForTranscription(trailingSpeech)
      }
    }

    // Drain in-flight ASR work before returning final text
    if isProcessing || !pendingSpeechWindows.isEmpty {
      await withCheckedContinuation { continuation in
        drainContinuation = continuation
      }
    }

    await streamingVAD?.stop()
    try await finishRecording()

    if !sessionCaptureSamples.isEmpty {
      latestFinalizedDictationCapture = FinalizedDictationCapture(
        samples: sessionCaptureSamples,
        duration: Double(sessionCaptureSamples.count) / Self.sampleRate
      )
    } else {
      latestFinalizedDictationCapture = nil
    }

    let finalText = accumulatedText.isEmpty ? nil : collapseWhitespace(accumulatedText)
    logger.notice("🎤 Streaming capture stopped. Final text length: \(finalText?.count ?? 0)")
    reset()
    return finalText
  }

  func beginRecording(to outputURL: URL) {
    recordingSink = StreamingAudioFileRecorder(outputURL: outputURL)
  }

  func finishRecording() async throws {
    guard let recordingSink else { return }
    self.recordingSink = nil
    try await recordingSink.finish()
  }

  func takeFinalizedDictationCapture() -> FinalizedDictationCapture? {
    defer { latestFinalizedDictationCapture = nil }
    return latestFinalizedDictationCapture
  }

  func reset() {
    resetState()
  }

  private func resetState(preservingRecordingSink: Bool = false) {
    sessionToken &+= 1
    isActive = false
    stopAudioCapture()

    audioBuffer.removeAll(keepingCapacity: false)
    audioBufferHead = 0
    samplesPerChunk = 0
    currentFormat = nil
    chunkScratchBuffer.removeAll(keepingCapacity: false)
    speechAccumulator = StreamingSpeechAccumulator(
      maxBufferedSamples: Self.maxSpeechWindowSamples(for: configuration),
      requiredConsecutiveSilentChunks: configuration.requiredConsecutiveSilentChunks
    )
    sessionCaptureSamples.removeAll(keepingCapacity: false)
    accumulatedText = ""
    committedText = ""
    currentWindowText = ""
    speechWindowID = 0
    decodingTask?.cancel()
    decodingTask = nil
    isProcessing = false
    pendingSpeechWindows.removeAll(keepingCapacity: false)
    pendingVADChunks.removeAll(keepingCapacity: false)
    captureProcessingTask = nil
    currentLanguage = .auto
    dictionaryContext = nil
    engine = nil
    streamingVAD = nil
    if !preservingRecordingSink {
      recordingSink = nil
    }
    // Resume any waiting drain continuation
    drainContinuation?.resume()
    drainContinuation = nil
  }

  // MARK: - Audio Pipeline

  private func configureAudioPipeline() throws {
    stopAudioCapture()
    audioEngine.reset()

    let inputNode = audioEngine.inputNode
    let preferredOutputFormat = inputNode.outputFormat(forBus: 0)
    let hardwareInputFormat = inputNode.inputFormat(forBus: 0)
    let tapFormat = Self.resolvedTapFormat(
      preferredOutputFormat: preferredOutputFormat,
      hardwareInputFormat: hardwareInputFormat
    )
    currentFormat = tapFormat

    let computedSamples = Int(configuration.chunkDuration * tapFormat.sampleRate)
    samplesPerChunk = max(1, computedSamples)

    audioBuffer.removeAll(keepingCapacity: true)
    audioBuffer.reserveCapacity(samplesPerChunk * 2)
    audioBufferHead = 0
    chunkScratchBuffer = Array(repeating: 0, count: samplesPerChunk)

    removeInputTapIfNeeded()
    installInputTap(on: inputNode, format: tapFormat, sessionToken: sessionToken)
    isTapInstalled = true

    audioEngine.prepare()
    try audioEngine.start()
    if tapFormat.sampleRate != preferredOutputFormat.sampleRate || tapFormat.channelCount != preferredOutputFormat.channelCount {
      logger.notice(
        "🎤 Using hardware-compatible tap format (\(tapFormat.sampleRate, format: .fixed(precision: 0)) Hz, \(tapFormat.channelCount) ch) instead of preferred output format (\(preferredOutputFormat.sampleRate, format: .fixed(precision: 0)) Hz, \(preferredOutputFormat.channelCount) ch)"
      )
    }
    logger.notice("🎤 Audio pipeline started (chunk=\(String(format: "%.1f", self.configuration.chunkDuration))s)")
  }

  // AVFAudio invokes the tap on its own queue. Creating it outside MainActor
  // prevents an inherited actor check from trapping before the explicit hop below.
  private nonisolated func installInputTap(
    on inputNode: AVAudioNode, format: AVAudioFormat, sessionToken capturedToken: UInt64
  ) {
    inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
      // The audio thread reuses tap buffers; own the samples before handing them to an async task.
      guard let buffer = Self.copyPCMBuffer(buffer) else { return }
      Task { @MainActor [weak self] in
        guard let self, self.sessionToken == capturedToken else { return }
        await self.processBuffer(buffer, format: buffer.format)
      }
    }
  }

  private func processBuffer(_ buffer: AVAudioPCMBuffer, format: AVAudioFormat) async {
    guard isActive else { return }
    let capturedToken = sessionToken

    if let recordingSink {
      if let recordingBuffer = Self.copyPCMBuffer(buffer) {
        do {
          try await recordingSink.append(buffer: recordingBuffer)
        } catch {
          logger.error("🎤 Failed to write dictation recording: \(error.localizedDescription)")
          self.recordingSink = nil
        }
      } else {
        logger.error("🎤 Failed to copy captured audio for dictation recording")
        self.recordingSink = nil
      }
    }

    guard isActive, sessionToken == capturedToken else { return }

    if currentFormat?.sampleRate != format.sampleRate {
      currentFormat = format
      let computedSamples = Int(configuration.chunkDuration * format.sampleRate)
      samplesPerChunk = max(1, computedSamples)
      chunkScratchBuffer = Array(repeating: 0, count: samplesPerChunk)
    }

    guard let channelData = buffer.floatChannelData?[0] else { return }
    let frameLength = Int(buffer.frameLength)

    // Stage 1: Audio level callbacks — always immediate, never blocked by ASR
    if frameLength > 0 {
      let bufferSamples = Array(UnsafeBufferPointer(start: channelData, count: frameLength))
      let level = configuration.levelCalculator(bufferSamples)
      callbacks.onAudioLevel(level)
    }

    for index in 0..<frameLength {
      audioBuffer.append(channelData[index])
    }

    while isActive && (audioBuffer.count - audioBufferHead) >= samplesPerChunk {
      let start = audioBufferHead
      let end = start + samplesPerChunk

      guard loadScratchBuffer(from: start) else {
        audioBufferHead = end
        continue
      }
      audioBufferHead = end

      // Capture and levels stay responsive while the serial VAD worker is suspended.
      enqueueCapturedChunk(chunkScratchBuffer)
    }

    if audioBufferHead > 0 {
      audioBuffer.removeFirst(audioBufferHead)
      audioBufferHead = 0
    }
  }

  private func enqueueCapturedChunk(_ rawChunk: [Float]) {
    guard !rawChunk.isEmpty else { return }

    let samples = preparedSamples(from: rawChunk)
    guard !samples.isEmpty else { return }
    sessionCaptureSamples.append(contentsOf: samples)
    pendingVADChunks.append(samples)
    guard captureProcessingTask == nil else { return }
    let capturedToken = sessionToken
    captureProcessingTask = Task { [weak self] in
      guard let self else { return }
      while self.sessionToken == capturedToken, !self.pendingVADChunks.isEmpty {
        let chunk = self.pendingVADChunks.removeFirst()
        await self.processChunk(chunk, sessionToken: capturedToken)
      }
      guard self.sessionToken == capturedToken else { return }
      self.captureProcessingTask = nil
    }
  }

  private func processChunk(_ samples: [Float], sessionToken token: UInt64) async {
    if let vad = streamingVAD {
      do {
        let activity = try await vad.feed(samples: samples)
        guard sessionToken == token else { return }
        if let speechWindow = speechAccumulator.ingest(
          chunk: activity.samples ?? samples,
          speechSampleRanges: activity.speechSampleRanges
        ) {
          // Stage 2: Dispatch speech window to background ASR
          enqueueForTranscription(speechWindow)
        }
        while let speechWindow = speechAccumulator.takeFullWindow() {
          enqueueForTranscription(speechWindow)
        }
        // Re-decode the growing window so words can appear and be corrected before silence.
        if !activity.speechSampleRanges.isEmpty, speechAccumulator.hasPendingSpeech {
          enqueueForTranscription(speechAccumulator.pendingSpeech, isComplete: false)
        }
      } catch {
        guard sessionToken == token else { return }
        self.streamingVAD = nil
        logger.error("🎤 VAD chunk failed, switching to fixed chunks: \(error.localizedDescription)")
        if let speech = speechAccumulator.flush() {
          enqueueForTranscription(speech)
        }
        await vad.stop()
        guard sessionToken == token else { return }
        enqueueForTranscription(samples)
      }
      return
    }

    enqueueForTranscription(samples)
  }

  private func processRemainingBuffer() async {
    let remainingSamples = Array(audioBuffer.dropFirst(audioBufferHead))
    guard !remainingSamples.isEmpty else { return }

    audioBuffer.removeAll()
    audioBufferHead = 0

    let level = configuration.levelCalculator(remainingSamples)
    callbacks.onAudioLevel(level)

    enqueueCapturedChunk(remainingSamples)
  }

  // MARK: - Stage 2: Async ASR Dispatch

  /// Enqueue a speech window for background ASR. If ASR is already in flight,
  /// the window is queued and processed after the current inference completes.
  private func enqueueForTranscription(_ samples: [Float], isComplete: Bool = true) {
    guard !samples.isEmpty else { return }
    let window = SpeechWindow(id: speechWindowID, samples: samples, isComplete: isComplete)
    pendingSpeechWindows.removeAll { $0.id == window.id }
    if isComplete { speechWindowID &+= 1 }

    if isProcessing {
      pendingSpeechWindows.append(window)
      return
    }

    transcribeAsync(window: window)
  }

  /// Run ASR inference on a background thread, deliver results back to main.
  private func transcribeAsync(window: SpeechWindow) {
    guard let engine else { return }
    isProcessing = true
    let capturedToken = sessionToken
    let lang = currentLanguage
    let dict = dictionaryContext

    if let session = engine as? Cohere2Session {
      enum CohereStreamUpdate: Sendable {
        case preview(String)
        case completed(String?)
      }
      final class PreviewAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ delta: String) -> String {
          lock.withLock {
            text += delta
            return text
          }
        }
      }
      let (stream, continuation) = AsyncStream<CohereStreamUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
      let task = Task.detached {
        defer { continuation.finish() }
        let preview = PreviewAccumulator()
        do {
          let output = try await session.engine.decodeStream(window.samples, language: lang, mode: session.mode) { delta in
            continuation.yield(.preview(preview.append(delta)))
          }
          continuation.yield(.completed(output.text))
        } catch {
          continuation.yield(.completed(nil))
        }
      }
      decodingTask = task
      Task { [weak self] in
        var final: String?
        for await update in stream {
          guard let self, capturedToken == self.sessionToken else { return }
          switch update {
          case .preview(let text):
            let updated = self.joinedTranscript(self.committedText, self.collapseWhitespace(text))
            if updated != self.accumulatedText {
              self.accumulatedText = updated
              self.callbacks.onInterimText(updated)
            }
          case .completed(let text):
            final = text
            if let text {
              let updated = self.joinedTranscript(self.committedText, self.collapseWhitespace(text))
              if updated != self.accumulatedText {
                self.accumulatedText = updated
                self.callbacks.onInterimText(updated)
              }
            }
          }
        }
        self?.handleTranscriptionResult(text: final, window: window, sessionToken: capturedToken)
      }
      return
    }
    Task.detached { [weak self] in
      let text: String?
      do {
        let result = try engine.transcribeStreamingChunk(
          samples16k: window.samples,
          language: lang,
          dictionaryContext: dict
        )
        text = result
      } catch {
        text = nil
      }
      await self?.handleTranscriptionResult(text: text, window: window, sessionToken: capturedToken)
    }
  }

  /// Called on main thread when background ASR completes.
  private func handleTranscriptionResult(text: String?, window: SpeechWindow, sessionToken token: UInt64) {
    // Ignore results from a stale session
    guard token == sessionToken else { return }

    decodingTask?.cancel()
    decodingTask = nil
    isProcessing = false

    if let text { currentWindowText = collapseWhitespace(text) }
    if window.isComplete {
      committedText = joinedTranscript(committedText, currentWindowText)
      currentWindowText = ""
    }
    let updatedText = joinedTranscript(committedText, currentWindowText)
    if updatedText != accumulatedText {
      accumulatedText = updatedText
      callbacks.onInterimText(updatedText)
    }

    // Process queued speech window if any
    if !pendingSpeechWindows.isEmpty {
      let queued = pendingSpeechWindows.removeFirst()
      transcribeAsync(window: queued)
    } else if drainContinuation != nil {
      // No more work — resume drain
      drainContinuation?.resume()
      drainContinuation = nil
    }
  }

  // MARK: - Audio Capture Control

  private func stopAudioCapture() {
    if audioEngine.isRunning {
      audioEngine.stop()
    }
    removeInputTapIfNeeded()
  }

  private func removeInputTapIfNeeded() {
    guard isTapInstalled else { return }
    audioEngine.inputNode.removeTap(onBus: 0)
    isTapInstalled = false
  }

  // MARK: - Buffer Helpers

  private func loadScratchBuffer(from startIndex: Int) -> Bool {
    guard samplesPerChunk > 0 else { return false }
    if chunkScratchBuffer.count != samplesPerChunk {
      chunkScratchBuffer = Array(repeating: 0, count: samplesPerChunk)
    }
    return audioBuffer.withUnsafeBufferPointer { sourcePointer in
      chunkScratchBuffer.withUnsafeMutableBufferPointer { destinationPointer in
        guard let srcBase = sourcePointer.baseAddress,
              let destBase = destinationPointer.baseAddress else { return false }
        destBase.update(from: srcBase.advanced(by: startIndex), count: samplesPerChunk)
        return true
      }
    }
  }

  private nonisolated static func copyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard
      let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength)
    else {
      return nil
    }

    copy.frameLength = buffer.frameLength
    let channelCount = Int(buffer.format.channelCount)

    switch buffer.format.commonFormat {
    case .pcmFormatFloat32:
      guard let source = buffer.floatChannelData, let destination = copy.floatChannelData else {
        return nil
      }
      for channel in 0..<channelCount {
        destination[channel].update(from: source[channel], count: Int(buffer.frameLength))
      }
    case .pcmFormatInt16:
      guard let source = buffer.int16ChannelData, let destination = copy.int16ChannelData else {
        return nil
      }
      for channel in 0..<channelCount {
        destination[channel].update(from: source[channel], count: Int(buffer.frameLength))
      }
    case .pcmFormatInt32:
      guard let source = buffer.int32ChannelData, let destination = copy.int32ChannelData else {
        return nil
      }
      for channel in 0..<channelCount {
        destination[channel].update(from: source[channel], count: Int(buffer.frameLength))
      }
    default:
      return nil
    }

    return copy
  }

  // MARK: - Resampling

  private func preparedSamples(from samples: [Float]) -> [Float] {
    if let format = currentFormat, format.sampleRate != Self.sampleRate {
      return resampleTo16kHz(samples, fromRate: format.sampleRate)
    }
    return samples
  }

  private func resampleTo16kHz(_ samples: [Float], fromRate: Double) -> [Float] {
    guard fromRate != Self.sampleRate else { return samples }
    let ratio = Self.sampleRate / fromRate
    let newLength = Int(Double(samples.count) * ratio)
    guard newLength > 0 else { return [] }
    var resampled = [Float](repeating: 0, count: newLength)
    for i in 0..<newLength {
      let srcIndex = Double(i) / ratio
      let srcIndexInt = Int(srcIndex)
      let frac = Float(srcIndex - Double(srcIndexInt))
      if srcIndexInt + 1 < samples.count {
        resampled[i] = samples[srcIndexInt] * (1 - frac) + samples[srcIndexInt + 1] * frac
      } else if srcIndexInt < samples.count {
        resampled[i] = samples[srcIndexInt]
      }
    }
    return resampled
  }

  // MARK: - Text Helpers

  private func collapseWhitespace(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    return trimmed.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
  }

  private func joinedTranscript(_ base: String, _ addition: String) -> String {
    guard !addition.isEmpty else { return base }
    guard !base.isEmpty else { return addition }
    if engine is Cohere2Session {
      switch currentLanguage {
      case .chinese, .japanese:
        return base + addition
      case .auto where Self.cjkScriptBalance(String(base.suffix(12)) + addition) > 0:
        return base + addition
      default:
        break
      }
    }
    return base + " " + addition
  }

  private static func cjkScriptBalance(_ text: String) -> Int {
    let ranges: [ClosedRange<UInt32>] = [
      0x4E00 ... 0x9FFF, 0x3400 ... 0x4DBF, 0x20000 ... 0x2A6DF, 0x2A700 ... 0x2B73F,
      0x2B740 ... 0x2B81F, 0x2B820 ... 0x2CEAF, 0xF900 ... 0xFAFF, 0x2F800 ... 0x2FA1F,
      0x3040 ... 0x309F, 0x30A0 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F,
    ]
    return text.unicodeScalars.reduce(0) { balance, scalar in
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
        let isCJK = ranges.contains { $0.contains(scalar.value) }
        return balance + (isCJK ? 1 : -1)
      default:
        return balance
      }
    }
  }

  private static func maxSpeechWindowSamples(for configuration: Configuration) -> Int {
    Int(max(0.05, configuration.maxSpeechWindowDuration) * Self.sampleRate)
  }

  private static func resolvedTapFormat(
    preferredOutputFormat: AVAudioFormat,
    hardwareInputFormat: AVAudioFormat
  ) -> AVAudioFormat {
    guard
      preferredOutputFormat.sampleRate != hardwareInputFormat.sampleRate
        || preferredOutputFormat.channelCount != hardwareInputFormat.channelCount
        || preferredOutputFormat.commonFormat != .pcmFormatFloat32
        || preferredOutputFormat.isInterleaved
    else {
      return preferredOutputFormat
    }

    return AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: hardwareInputFormat.sampleRate,
      channels: hardwareInputFormat.channelCount,
      interleaved: false
    ) ?? hardwareInputFormat
  }

  // MARK: - Test Hooks

  #if DEBUG
  /// Feed samples directly into the async transcription pipeline for testing.
  func testTranscribeAsync(samples: [Float], isComplete: Bool = true) async {
    enqueueForTranscription(samples, isComplete: isComplete)
  }

  /// Trigger an audio level callback for testing.
  func testUpdateAudioLevel(samples: [Float]) {
    let level = configuration.levelCalculator(samples)
    callbacks.onAudioLevel(level)
  }

  /// Configure the module for testing without starting the audio pipeline.
  func testConfigure(
    engine: any StreamingASREngine,
    language: Language,
    dictionaryContext: String? = nil,
    streamingVAD: (any StreamingVADProvider)? = nil
  ) {
    sessionToken &+= 1
    isActive = true
    currentLanguage = language
    self.engine = engine
    self.dictionaryContext = dictionaryContext
    self.streamingVAD = streamingVAD
  }

  /// Exercise the same callback installed on the microphone input node.
  func testInstallInputTap(on node: AVAudioNode, format: AVAudioFormat) {
    installInputTap(on: node, format: format, sessionToken: sessionToken)
  }

  func testProcessBuffer(_ buffer: AVAudioPCMBuffer) async {
    currentFormat = buffer.format
    samplesPerChunk = max(1, Int(configuration.chunkDuration * buffer.format.sampleRate))
    await processBuffer(buffer, format: buffer.format)
  }

  /// Wait for captured chunks to pass through VAD without waiting for ASR inference.
  func testDrainCapturedAudio() async {
    await captureProcessingTask?.value
  }

  /// Wait for all in-flight and pending ASR work to complete.
  func testDrainPendingWork() async {
    await testDrainCapturedAudio()
    if isProcessing || !pendingSpeechWindows.isEmpty {
      await withCheckedContinuation { continuation in
        drainContinuation = continuation
      }
    }
  }

  /// Test accessor for isProcessing state.
  var testIsProcessingASR: Bool { isProcessing }

  /// Test accessor for configured live chunk duration.
  var testChunkDuration: Double { configuration.chunkDuration }

  /// Test accessor for configured speech-window duration.
  var testMaxSpeechWindowDuration: Double { configuration.maxSpeechWindowDuration }

  /// Test accessor for configured speech-window sample cap.
  var testMaxSpeechWindowSamples: Int {
    Self.maxSpeechWindowSamples(for: configuration)
  }

  /// Test accessor for configured silent chunk threshold.
  var testRequiredConsecutiveSilentChunks: Int {
    configuration.requiredConsecutiveSilentChunks
  }

  /// Feed a chunk with VAD activity directly to the accumulator for behavioral testing.
  /// Returns the emitted speech window if the accumulator threshold is reached, nil otherwise.
  func testIngestWithVAD(chunk: [Float], speechSampleRanges: [Range<Int>]) -> [Float]? {
    speechAccumulator.ingest(chunk: chunk, speechSampleRanges: speechSampleRanges)
  }

  func testPrepareForSessionStart() {
    resetState(preservingRecordingSink: true)
  }

  static func testResolvedTapFormat(
    preferredOutputFormat: AVAudioFormat,
    hardwareInputFormat: AVAudioFormat
  ) -> AVAudioFormat {
    resolvedTapFormat(
      preferredOutputFormat: preferredOutputFormat,
      hardwareInputFormat: hardwareInputFormat
    )
  }

  var testHasRecordingSink: Bool {
    recordingSink != nil
  }

  func testInjectNormalizedCaptureSamples(_ samples: [Float]) {
    sessionCaptureSamples.append(contentsOf: samples)
  }

  func testTakeFinalizedDictationCapture() -> FinalizedDictationCapture? {
    takeFinalizedDictationCapture()
  }
  #endif
}
