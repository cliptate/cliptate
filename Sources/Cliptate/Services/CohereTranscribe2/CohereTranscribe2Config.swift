// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLXAudioSTT
import MLXLMCommon
import Foundation
import MLXAudioCore

public struct CohereTranscribe2EncoderConfig: Decodable, Sendable {
    public var hiddenSize: Int
    public var numHiddenLayers: Int
    public var numAttentionHeads: Int
    public var intermediateSize: Int
    public var attentionBias: Bool
    public var mlpBias: Bool
    public var rmsNormEps: Float
    public var ropeTheta: Float
    public var convolutionBias: Bool
    public var convKernelSize: Int
    public var subsamplingFactor: Int
    public var subsamplingConvChannels: Int
    public var subsamplingConvKernelSize: Int
    public var subsamplingConvStride: Int
    public var numMelBins: Int

    public var headDim: Int

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case headDim = "head_dim"
        case intermediateSize = "intermediate_size"
        case attentionBias = "attention_bias"
        case mlpBias = "mlp_bias"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case convolutionBias = "convolution_bias"
        case convKernelSize = "conv_kernel_size"
        case subsamplingFactor = "subsampling_factor"
        case subsamplingConvChannels = "subsampling_conv_channels"
        case subsamplingConvKernelSize = "subsampling_conv_kernel_size"
        case subsamplingConvStride = "subsampling_conv_stride"
        case numMelBins = "num_mel_bins"
    }

    public init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        numHiddenLayers = try c.decode(Int.self, forKey: .numHiddenLayers)
        numAttentionHeads = try c.decode(Int.self, forKey: .numAttentionHeads)
        headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? hiddenSize / numAttentionHeads
        intermediateSize = try c.decode(Int.self, forKey: .intermediateSize)
        attentionBias = try c.decodeIfPresent(Bool.self, forKey: .attentionBias) ?? false
        mlpBias = try c.decodeIfPresent(Bool.self, forKey: .mlpBias) ?? true
        rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
        ropeTheta = try c.decodeIfPresent(CohereTranscribe2RopeParameters.self, forKey: .ropeParameters)?.ropeTheta ?? 10_000
        convolutionBias = try c.decodeIfPresent(Bool.self, forKey: .convolutionBias) ?? true
        convKernelSize = try c.decodeIfPresent(Int.self, forKey: .convKernelSize) ?? 9
        subsamplingFactor = try c.decodeIfPresent(Int.self, forKey: .subsamplingFactor) ?? 8
        subsamplingConvChannels = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvChannels) ?? 256
        subsamplingConvKernelSize = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvKernelSize) ?? 3
        subsamplingConvStride = try c.decodeIfPresent(Int.self, forKey: .subsamplingConvStride) ?? 2
        numMelBins = try c.decodeIfPresent(Int.self, forKey: .numMelBins) ?? 128
    }
}

public struct CohereTranscribe2DecoderConfig: Decodable, Sendable {
    public var vocabSize: Int
    public var hiddenSize: Int
    public var numHiddenLayers: Int
    public var numAttentionHeads: Int
    public var numKeyValueHeads: Int
    public var headDim: Int
    public var intermediateSize: Int
    public var attentionBias: Bool
    public var mlpBias: Bool
    public var rmsNormEps: Float
    public var ropeTheta: Float
    public var maxPositionEmbeddings: Int
    public var encoderHiddenSize: Int

    enum CodingKeys: String, CodingKey {
        case vocabSize = "vocab_size"
        case hiddenSize = "hidden_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case intermediateSize = "intermediate_size"
        case attentionBias = "attention_bias"
        case mlpBias = "mlp_bias"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case maxPositionEmbeddings = "max_position_embeddings"
        case encoderHiddenSize = "encoder_hidden_size"
    }

    public init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vocabSize = try c.decode(Int.self, forKey: .vocabSize)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        numHiddenLayers = try c.decode(Int.self, forKey: .numHiddenLayers)
        numAttentionHeads = try c.decode(Int.self, forKey: .numAttentionHeads)
        numKeyValueHeads = try c.decodeIfPresent(Int.self, forKey: .numKeyValueHeads) ?? numAttentionHeads
        headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? hiddenSize / numAttentionHeads
        intermediateSize = try c.decode(Int.self, forKey: .intermediateSize)
        attentionBias = try c.decodeIfPresent(Bool.self, forKey: .attentionBias) ?? false
        mlpBias = try c.decodeIfPresent(Bool.self, forKey: .mlpBias) ?? false
        rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
        ropeTheta = try c.decodeIfPresent(CohereTranscribe2RopeParameters.self, forKey: .ropeParameters)?.ropeTheta ?? 10_000
        maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 4096
        encoderHiddenSize = try c.decode(Int.self, forKey: .encoderHiddenSize)
    }
}

struct CohereTranscribe2RopeParameters: Decodable, Sendable {
    var ropeTheta: Float

    enum CodingKeys: String, CodingKey {
        case ropeTheta = "rope_theta"
    }
}

public struct CohereTranscribe2AlignmentConfig: Decodable, Sendable {
    public var timestampLayer: Int?
    public var vocabSize: Int?
    public var boundaryLayer: Int?
    public var hiddenSize: Int
    public var kernelSize: Int
    public var dilations: [Int]

    enum CodingKeys: String, CodingKey {
        case timestampLayer = "word_timestamp_layer", vocabSize = "vocab_size"
        case boundaryLayer = "word_boundary_layer", hiddenSize = "hidden_size"
        case kernelSize = "kernel_size", dilations = "word_boundary_dilations"
    }

    public init(from decoder: Swift.Decoder) throws {
        try self.init(decoder.container(keyedBy: CodingKeys.self), legacy: nil)
    }

    fileprivate init(_ nested: KeyedDecodingContainer<CodingKeys>?,
                     legacy: KeyedDecodingContainer<CohereTranscribe2Config.CodingKeys>?) throws {
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys,
                                 _ legacyKey: CohereTranscribe2Config.CodingKeys) throws -> T? {
            try nested?.decodeIfPresent(type, forKey: key) ?? legacy?.decodeIfPresent(type, forKey: legacyKey)
        }
        timestampLayer = try value(Int.self, .timestampLayer, .timestampLayer)
        vocabSize = try value(Int.self, .vocabSize, .timestampVocabSize)
        boundaryLayer = try value(Int.self, .boundaryLayer, .boundaryLayer)
        hiddenSize = try value(Int.self, .hiddenSize, .boundaryHiddenSize) ?? 256
        kernelSize = try value(Int.self, .kernelSize, .boundaryKernelSize) ?? 5
        dilations = try value([Int].self, .dilations, .boundaryDilations) ?? [1, 2, 4, 8]
        if timestampLayer != nil && (vocabSize ?? 0) < 1 {
            throw STTError.invalidInput("The word timestamp head requires a positive vocabulary size")
        }
    }
}

/// `config.json` of a Cohere Transcribe 2 (`cohere_asr_v2`) checkpoint.
public struct CohereTranscribe2Config: Decodable, Sendable {
    public var modelType: String
    public var vocabSize: Int
    public var tieWordEmbeddings: Bool
    public var eosTokenId: Int
    public var decoderStartTokenId: Int
    public var encoder: CohereTranscribe2EncoderConfig
    public var decoder: CohereTranscribe2DecoderConfig
    public var perLayerQuantization: BaseConfiguration.PerLayerQuantization?
    public var alignment: CohereTranscribe2AlignmentConfig?

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case vocabSize = "vocab_size"
        case tieWordEmbeddings = "tie_word_embeddings"
        case eosTokenId = "eos_token_id"
        case decoderStartTokenId = "decoder_start_token_id"
        case encoder = "encoder_config"
        case decoder = "decoder_config"
        case alignment = "alignment_head_config"
        case timestampLayer = "word_timestamp_layer", timestampVocabSize = "word_timestamp_vocab_size"
        case boundaryLayer = "word_boundary_layer", boundaryHiddenSize = "word_boundary_hidden_size"
        case boundaryKernelSize = "word_boundary_kernel_size", boundaryDilations = "word_boundary_dilations"
    }

    public init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "cohere_asr_v2"
        vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 16384
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? true
        eosTokenId = try c.decodeIfPresent(Int.self, forKey: .eosTokenId) ?? 3
        decoderStartTokenId = try c.decodeIfPresent(Int.self, forKey: .decoderStartTokenId) ?? 13764
        encoder = try c.decode(CohereTranscribe2EncoderConfig.self, forKey: .encoder)
        self.decoder = try c.decode(CohereTranscribe2DecoderConfig.self, forKey: .decoder)
        perLayerQuantization = (try? BaseConfiguration(from: decoder))?.perLayerQuantization
        var nested: KeyedDecodingContainer<CohereTranscribe2AlignmentConfig.CodingKeys>?
        if c.contains(.alignment), try !c.decodeNil(forKey: .alignment) {
            nested = try c.nestedContainer(keyedBy: CohereTranscribe2AlignmentConfig.CodingKeys.self, forKey: .alignment)
        }
        let heads = try CohereTranscribe2AlignmentConfig(nested, legacy: c)
        alignment = heads.timestampLayer == nil && heads.boundaryLayer == nil ? nil : heads
    }
}
