// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLXAudioSTT
import Foundation
import MLX
import MLXAudioCore
import MLXRandom

/// The Cohere Transcribe 2 feature extractor: dither, 0.97 pre-emphasis, a centered 512-point
/// STFT with a symmetric 400-sample Hann window and 160-sample hop, 128 Slaney mel filters,
/// natural log, then per-feature normalization over the complete hop frames (sample variance).
/// Frames past those are zeroed. Matches `CohereAsrFeatureExtractor` as mlx-audio runs it.
enum CohereTranscribe2Audio {
    static let sampleRate = 16000
    static let nFft = 512
    static let winLength = 400
    static let hopLength = 160
    static let preemphasis: Float = 0.97
    static let logGuard: Float = pow(2, -24)
    static let normalizeEps: Float = 1e-5

    static func prepareWaveform(_ audio: MLXArray, inputSampleRate: Int) throws -> MLXArray {
        guard inputSampleRate > 0 else { throw STTError.invalidInput("Input sample rate must be positive") }
        guard audio.ndim == 1 || audio.ndim == 2 else { throw STTError.invalidInput("Expected a mono or multichannel waveform") }
        if audio.size == 0 { return MLXArray([Float]()) }
        var waveform = audio.asType(.float32)
        if waveform.ndim == 2 {
            // The Python frontend recognizes [channels, samples] for up to eight channels.
            let channelsFirst = waveform.dim(0) <= 8 && waveform.dim(1) > waveform.dim(0)
            waveform = waveform.mean(axis: channelsFirst ? 0 : 1)
        }
        guard inputSampleRate != sampleRate else { return waveform }
        throw STTError.invalidInput("Cliptate supplies 16 kHz audio")
    }

    static func melFilterbank(numMels: Int) -> MLXArray {
        // Match the reference's float32 MLX operations and double-precision scalar constants.
        // CPU Float exp/linspace arithmetic can perturb BF16 features and CTC boundaries.
        let spacing = 200.0 / 3.0
        let logStep = log(6.4) / 27.0
        let minLogMel = 1000.0 / spacing
        let maxMel = minLogMel + log(Double(sampleRate) / 2000) / logStep
        let mels = MLX.linspace(Float(0), Float(maxMel), count: numMels + 2)
        let hz = MLX.where(mels .>= Float(minLogMel),
                           1000 * MLX.exp(Float(logStep) * (mels - Float(minLogMel))), Float(spacing) * mels)
        let frequencies = MLX.linspace(Float(0), Float(sampleRate / 2), count: nFft / 2 + 1)
        let differences = hz[1...] - hz[..<(numMels + 1)]
        let slopes = hz.expandedDimensions(axis: 0) - frequencies.expandedDimensions(axis: 1)
        let down = -slopes[0..., ..<numMels] / differences[..<numMels]
        let up = slopes[0..., 2...] / differences[1...]
        let bank = MLX.maximum(MLXArray(Float(0)), MLX.minimum(down, up))
        let normalization = 2 / (hz[2...] - hz[..<numMels])
        return (bank * normalization.expandedDimensions(axis: 0)).T
    }

    static func window() -> MLXArray {
        let left = (nFft - winLength) / 2
        return MLX.concatenated([
            MLXArray.zeros([left], type: Float.self),
            MLXArray((0..<winLength).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0) / Double(winLength - 1)))) }),
            MLXArray.zeros([nFft - winLength - left], type: Float.self),
        ])
    }

    /// Features `[1, frames, mels]` and the number of valid frames for a mono waveform.
    static func features(_ audio: MLXArray, filters: MLXArray, dither: Float = 1e-5) -> (MLXArray, Int) {
        var x = audio.asType(.float32)
        let count = x.dim(0)
        if dither > 0 {
            // A fixed key per length, as the reference does, so results are reproducible.
            x = x + dither * CohereTranscribe2AudioMath.normal(count: count)
        }
        if count > 1 {
            x = MLX.concatenated([x[0 ..< 1], x[1...] - preemphasis * x[..<(count - 1)]])
        }
        let spectrum = stft(audio: x, window: window(), nFft: nFft, hopLength: hopLength, padMode: .constant)
        // Keep [mel, time] through normalization, matching the reference's reduction order.
        var mel = CohereTranscribe2AudioMath.log(MLX.matmul(filters, MLX.abs(spectrum).square().T) + logGuard)
        let frames = mel.dim(1)
        let valid = min(count / hopLength, frames)
        if valid > 0 {
            let head = mel[0..., ..<valid]
            let mean = head.mean(axis: 1, keepDims: true)
            let variance = valid > 1
                // Python uses ** 2 here: Metal's power and square kernels round differently.
                ? (CohereTranscribe2AudioMath.powerOfTwo(head - mean).sum(axis: 1, keepDims: true) / Float(valid - 1))
                : MLXArray.zeros(like: mean)
            mel = (mel - mean) / (CohereTranscribe2AudioMath.sqrt(variance) + normalizeEps)
        }
        if valid < frames {
            let keep = MLXArray(0 ..< Int32(frames)) .< Int32(valid)
            mel = MLX.where(keep.expandedDimensions(axis: 0), mel, MLXArray(Float(0)))
        }
        return (mel.T.expandedDimensions(axis: 0), valid)
    }
}
