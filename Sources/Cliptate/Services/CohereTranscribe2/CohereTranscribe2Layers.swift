// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLXLMCommon
import Foundation
import MLX
import MLXAudioCore
import MLXFast
import MLXNN

// Cohere Transcribe 2 (`cohere_asr_v2`): a Conformer encoder with RoPE and RMSNorm, and a
// Transformer decoder with grouped-query self-attention and cross-attention, both with
// per-head q/k RMSNorm. Ported from mlx-audio's `cohere_asr_v2`.

final class CohereTranscribe2FeedForward: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(hiddenSize: Int, intermediateSize: Int, bias: Bool) {
        _gateProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: bias)
        _upProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: bias)
        _downProj.wrappedValue = Linear(intermediateSize, hiddenSize, bias: bias)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

/// Keys and values of the encoder output, projected once per utterance for each decoder layer.
final class CohereTranscribe2CrossCache {
    var keys: MLXArray?
    var values: MLXArray?
}

final class CohereTranscribe2Attention: Module {
    enum Kind { case encoder, decoderSelf, cross }

    let kind: Kind
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm
    let rope: RoPE?

    init(
        kind: Kind, hiddenSize: Int, heads: Int, kvHeads: Int, headDim: Int,
        attentionBias: Bool, eps: Float, ropeTheta: Float
    ) {
        self.kind = kind
        self.heads = heads
        self.kvHeads = kind == .decoderSelf ? kvHeads : heads
        self.headDim = headDim
        self.scale = pow(Float(headDim), -0.5)
        _qProj.wrappedValue = Linear(hiddenSize, heads * headDim, bias: attentionBias)
        _kProj.wrappedValue = Linear(hiddenSize, self.kvHeads * headDim, bias: attentionBias)
        _vProj.wrappedValue = Linear(hiddenSize, self.kvHeads * headDim, bias: attentionBias)
        _oProj.wrappedValue = Linear(heads * headDim, hiddenSize, bias: kind == .encoder || attentionBias)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: eps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: eps)
        rope = kind == .cross ? nil : RoPE(dimensions: headDim, traditional: false, base: ropeTheta)
    }

    private func project(_ linear: Linear, _ x: MLXArray, heads: Int) -> MLXArray {
        linear(x).reshaped(x.dim(0), x.dim(1), heads, headDim)
    }

    func callAsFunction(
        _ x: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none,
        cache: KVCache? = nil,
        memory: MLXArray? = nil,
        crossCache: CohereTranscribe2CrossCache? = nil
    ) -> MLXArray {
        let (b, t) = (x.dim(0), x.dim(1))
        var q = qNorm(project(qProj, x, heads: heads)).transposed(0, 2, 1, 3)
        var k: MLXArray
        var v: MLXArray
        if kind == .cross, let keys = crossCache?.keys, let values = crossCache?.values {
            (k, v) = (keys, values)
        } else {
            let source = kind == .cross ? memory! : x
            k = kNorm(project(kProj, source, heads: kvHeads)).transposed(0, 2, 1, 3)
            v = project(vProj, source, heads: kvHeads).transposed(0, 2, 1, 3)
            if kind == .cross, let crossCache {
                (crossCache.keys, crossCache.values) = (k, v)
            }
        }
        let y: MLXArray
        if let rope {
            let offset = cache?.offset ?? 0
            q = rope(q, offset: offset)
            k = rope(k, offset: offset)
            y = attentionWithCacheUpdate(queries: q, keys: k, values: v, cache: cache, scale: scale, mask: mask)
        } else {
            y = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
        }
        return oProj(y.transposed(0, 2, 1, 3).reshaped(b, t, -1))
    }
}

final class CohereTranscribe2Convolution: Module {
    @ModuleInfo(key: "pointwise_conv1") var pointwiseConv1: Conv1d
    @ModuleInfo(key: "depthwise_conv") var depthwiseConv: Conv1d
    @ModuleInfo(key: "norm") var norm: BatchNorm
    @ModuleInfo(key: "pointwise_conv2") var pointwiseConv2: Conv1d

    init(_ c: CohereTranscribe2EncoderConfig) {
        let d = c.hiddenSize
        let k = c.convKernelSize
        _pointwiseConv1.wrappedValue = Conv1d(inputChannels: d, outputChannels: 2 * d, kernelSize: 1, bias: c.convolutionBias)
        _depthwiseConv.wrappedValue = Conv1d(
            inputChannels: d, outputChannels: d, kernelSize: k, padding: k / 2, groups: d, bias: c.convolutionBias)
        _norm.wrappedValue = BatchNorm(featureCount: d, eps: 1e-5)
        _pointwiseConv2.wrappedValue = Conv1d(inputChannels: d, outputChannels: d, kernelSize: 1, bias: c.convolutionBias)
    }

    func callAsFunction(_ x: MLXArray, valid: MLXArray) -> MLXArray {
        let parts = split(pointwiseConv1(x), parts: 2, axis: -1)
        let gated = parts[0] * sigmoid(parts[1]) * valid.expandedDimensions(axis: -1).asType(x.dtype)
        return pointwiseConv2(silu(norm(depthwiseConv(gated))))
    }
}

/// Strided 2D convolutions over (time, mel) that shorten time by `subsampling_factor`.
final class CohereTranscribe2Subsampler: Module {
    @ModuleInfo(key: "layers") var layers: [Module]
    @ModuleInfo(key: "linear") var linear: Linear
    /// Each layer's time stride; 0 for the activations.
    let strides: [Int]

    init(_ c: CohereTranscribe2EncoderConfig) {
        let (k, s, d) = (c.subsamplingConvKernelSize, c.subsamplingConvStride, c.subsamplingConvChannels)
        let count = Int(log2(Double(c.subsamplingFactor)))
        var layers: [Module] = [
            Conv2d(inputChannels: 1, outputChannels: d, kernelSize: .init(k), stride: .init(s), padding: .init(k / 2)),
            SiLU(),
        ]
        var strides = [s, 0]
        for _ in 0 ..< max(0, count - 1) {
            layers += [
                Conv2d(inputChannels: d, outputChannels: d, kernelSize: .init(k), stride: .init(s), padding: .init(k / 2), groups: d),
                Conv2d(inputChannels: d, outputChannels: d, kernelSize: .init(1)),
                SiLU(),
            ]
            strides += [s, 1, 0]
        }
        var mels = c.numMelBins
        for _ in 0 ..< count { mels = (mels + 2 * (k / 2) - k) / s + 1 }
        _layers.wrappedValue = layers
        _linear.wrappedValue = Linear(d * mels, c.hiddenSize)
        self.strides = strides
    }

    /// `features` is `[B, T, mels]`; returns `[B, T', hidden]` and the valid length of each.
    func callAsFunction(_ features: MLXArray, lengths: MLXArray) -> (MLXArray, MLXArray) {
        func mask(_ length: Int, _ lengths: MLXArray) -> MLXArray {
            MLXArray(0 ..< Int32(length)).expandedDimensions(axis: 0) .< lengths.expandedDimensions(axis: 1)
        }
        var lengths = lengths
        var x = features * mask(features.dim(1), lengths).expandedDimensions(axis: -1).asType(features.dtype)
        x = x.expandedDimensions(axis: -1)
        for (layer, stride) in zip(layers, strides) {
            x = (layer as! UnaryLayer)(x)
            guard stride > 0 else { continue }
            // Floor division: `/` on integer arrays divides exactly.
            if stride != 1 { lengths = floorDivide(lengths - 1, stride) + 1 }
            x = x * mask(x.dim(1), lengths)[0..., 0..., .newAxis, .newAxis].asType(x.dtype)
        }
        // Flatten channel-major within each time step, as PyTorch does.
        x = x.transposed(0, 1, 3, 2).reshaped(x.dim(0), x.dim(1), -1)
        return (linear(x), lengths)
    }
}

final class CohereTranscribe2EncoderLayer: Module {
    @ModuleInfo(key: "feed_forward1") var feedForward1: CohereTranscribe2FeedForward
    @ModuleInfo(key: "feed_forward2") var feedForward2: CohereTranscribe2FeedForward
    @ModuleInfo(key: "self_attn") var selfAttn: CohereTranscribe2Attention
    @ModuleInfo(key: "conv") var conv: CohereTranscribe2Convolution
    @ModuleInfo(key: "norm_feed_forward1") var normFeedForward1: RMSNorm
    @ModuleInfo(key: "norm_feed_forward2") var normFeedForward2: RMSNorm
    @ModuleInfo(key: "norm_self_att") var normSelfAtt: RMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: RMSNorm

    init(_ c: CohereTranscribe2EncoderConfig) {
        _feedForward1.wrappedValue = CohereTranscribe2FeedForward(
            hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        _feedForward2.wrappedValue = CohereTranscribe2FeedForward(
            hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        _selfAttn.wrappedValue = CohereTranscribe2Attention(
            kind: .encoder, hiddenSize: c.hiddenSize, heads: c.numAttentionHeads, kvHeads: c.numAttentionHeads,
            headDim: c.headDim, attentionBias: c.attentionBias, eps: c.rmsNormEps, ropeTheta: c.ropeTheta)
        _conv.wrappedValue = CohereTranscribe2Convolution(c)
        _normFeedForward1.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _normFeedForward2.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _normSelfAtt.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _normConv.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, valid: MLXArray) -> MLXArray {
        var x = x + 0.5 * feedForward1(normFeedForward1(x))
        x = x + selfAttn(normSelfAtt(x), mask: .array(valid[0..., .newAxis, .newAxis, 0...]))
        x = x + conv(normConv(x), valid: valid)
        return x + 0.5 * feedForward2(normFeedForward2(x))
    }
}

final class CohereTranscribe2Encoder: Module {
    @ModuleInfo(key: "subsampler") var subsampler: CohereTranscribe2Subsampler
    @ModuleInfo(key: "layers") var layers: [CohereTranscribe2EncoderLayer]
    @ModuleInfo(key: "out_norm") var outNorm: RMSNorm

    init(_ c: CohereTranscribe2EncoderConfig) {
        _subsampler.wrappedValue = CohereTranscribe2Subsampler(c)
        _layers.wrappedValue = (0 ..< c.numHiddenLayers).map { _ in CohereTranscribe2EncoderLayer(c) }
        _outNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    /// Encoder states `[B, T', hidden]` and which of them are valid `[B, T']`.
    func callAsFunction(_ features: MLXArray, lengths: MLXArray) -> (MLXArray, MLXArray) {
        let (encoded, valid, _) = encode(features, lengths: lengths)
        return (encoded, valid)
    }

    func encode(_ features: MLXArray, lengths: MLXArray, capture: Set<Int> = []) -> (MLXArray, MLXArray, [Int: MLXArray]) {
        var (x, lengths) = subsampler(features, lengths: lengths)
        let valid = MLXArray(0 ..< Int32(x.dim(1))).expandedDimensions(axis: 0) .< lengths.expandedDimensions(axis: 1)
        var states: [Int: MLXArray] = [:]
        for (index, layer) in layers.enumerated() {
            x = layer(x, valid: valid)
            if capture.contains(index) { states[index] = x }
            // Evaluating layer by layer keeps the graph, and peak memory, small on long clips.
            eval(x)
        }
        return (outNorm(x), valid, states)
    }
}

final class CohereTranscribe2DecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: CohereTranscribe2Attention
    @ModuleInfo(key: "encoder_attn") var encoderAttn: CohereTranscribe2Attention
    @ModuleInfo(key: "mlp") var mlp: CohereTranscribe2FeedForward
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: RMSNorm
    @ModuleInfo(key: "final_layernorm") var finalLayernorm: RMSNorm

    init(_ c: CohereTranscribe2DecoderConfig) {
        func attention(_ kind: CohereTranscribe2Attention.Kind) -> CohereTranscribe2Attention {
            CohereTranscribe2Attention(
                kind: kind, hiddenSize: c.hiddenSize, heads: c.numAttentionHeads, kvHeads: c.numKeyValueHeads,
                headDim: c.headDim, attentionBias: c.attentionBias, eps: c.rmsNormEps, ropeTheta: c.ropeTheta)
        }
        _selfAttn.wrappedValue = attention(.decoderSelf)
        _encoderAttn.wrappedValue = attention(.cross)
        _mlp.wrappedValue = CohereTranscribe2FeedForward(
            hiddenSize: c.hiddenSize, intermediateSize: c.intermediateSize, bias: c.mlpBias)
        _inputLayernorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _postAttentionLayernorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _finalLayernorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(
        _ x: MLXArray, memory: MLXArray, memoryMask: MLXArray, cache: KVCache, crossCache: CohereTranscribe2CrossCache
    ) -> MLXArray {
        var x = x + selfAttn(inputLayernorm(x), mask: x.dim(1) > 1 ? .causal : .none, cache: cache)
        x = x + encoderAttn(
            postAttentionLayernorm(x), mask: .array(memoryMask), memory: memory, crossCache: crossCache)
        return x + mlp(finalLayernorm(x))
    }
}

final class CohereTranscribe2Decoder: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [CohereTranscribe2DecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm
    /// Maps encoder states to the decoder width.
    @ModuleInfo(key: "proj") var proj: Linear

    init(_ c: CohereTranscribe2DecoderConfig) {
        _embedTokens.wrappedValue = Embedding(embeddingCount: c.vocabSize, dimensions: c.hiddenSize)
        _layers.wrappedValue = (0 ..< c.numHiddenLayers).map { _ in CohereTranscribe2DecoderLayer(c) }
        _norm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _proj.wrappedValue = Linear(c.encoderHiddenSize, c.hiddenSize, bias: false)
    }

    func callAsFunction(
        _ ids: MLXArray, memory: MLXArray, memoryMask: MLXArray,
        cache: [KVCache], crossCache: [CohereTranscribe2CrossCache]
    ) -> MLXArray {
        var x = embedTokens(ids)
        for (i, layer) in layers.enumerated() {
            x = layer(x, memory: memory, memoryMask: memoryMask, cache: cache[i], crossCache: crossCache[i])
        }
        return norm(x)
    }
}

/// The encoder and decoder, under `model.` as in the checkpoints.
final class CohereTranscribe2Backbone: Module {
    @ModuleInfo(key: "encoder") var encoder: CohereTranscribe2Encoder
    @ModuleInfo(key: "decoder") var decoder: CohereTranscribe2Decoder

    init(_ config: CohereTranscribe2Config) {
        _encoder.wrappedValue = CohereTranscribe2Encoder(config.encoder)
        _decoder.wrappedValue = CohereTranscribe2Decoder(config.decoder)
    }
}
