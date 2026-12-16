// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLXAudioSTT
// Copyright © 2026 Neywa Labs Inc.
// Adapted from the Apache-2.0 Cohere ASR v2 alignment implementation in MLX Audio.

import Foundation
import MLX
import MLXNN
import Tokenizers

final class CohereTranscribe2BoundaryBlock: Module {
    let norm: GroupNorm
    let conv: Conv1d
    @ModuleInfo(key: "pointwise_conv") var pointwiseConv: Conv1d

    init(dimensions: Int, kernelSize: Int, dilation: Int) {
        norm = GroupNorm(groupCount: 1, dimensions: dimensions, eps: 1e-5, pytorchCompatible: true)
        conv = Conv1d(inputChannels: dimensions, outputChannels: dimensions, kernelSize: kernelSize,
                      padding: dilation * (kernelSize / 2), dilation: dilation)
        _pointwiseConv.wrappedValue = Conv1d(inputChannels: dimensions, outputChannels: dimensions, kernelSize: 1)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        x + pointwiseConv(gelu(conv(norm(x))))
    }
}

final class CohereTranscribe2BoundaryHead: Module {
    @ModuleInfo(key: "encoder_projection") var encoderProjection: Linear
    @ParameterInfo(key: "subframe_embeddings") var subframeEmbeddings: MLXArray
    @ModuleInfo(key: "mel_projection") var melProjection: Conv1d
    let blocks: [CohereTranscribe2BoundaryBlock]
    let classifier: Conv1d

    init(_ config: CohereTranscribe2Config, alignment: CohereTranscribe2AlignmentConfig) {
        let d = alignment.hiddenSize
        _encoderProjection.wrappedValue = Linear(config.encoder.hiddenSize, d)
        _subframeEmbeddings.wrappedValue = .zeros([config.encoder.subsamplingFactor, d])
        _melProjection.wrappedValue = Conv1d(inputChannels: config.encoder.numMelBins, outputChannels: d,
                                           kernelSize: 5, padding: 2)
        blocks = alignment.dilations.map {
            CohereTranscribe2BoundaryBlock(dimensions: d, kernelSize: alignment.kernelSize, dilation: $0)
        }
        classifier = Conv1d(inputChannels: d, outputChannels: 2, kernelSize: 1)
    }

    func callAsFunction(_ states: MLXArray, features: MLXArray) -> MLXArray {
        var x = encoderProjection(states).expandedDimensions(axis: 2) + subframeEmbeddings
        x = x.reshaped(x.dim(0), -1, x.dim(-1))
        if x.dim(1) < features.dim(1) {
            x = padded(x, widths: [.init(0), .init((0, features.dim(1) - x.dim(1))), .init(0)])
        }
        x = x[0..., ..<features.dim(1), 0...] + melProjection(features)
        for block in blocks { x = block(x) }
        return classifier(x)
    }
}

struct CohereTranscribe2WordAligner {
    let tokenizer: any Tokenizer
    let vocabulary: [String: Int]

    init(tokenizer: any Tokenizer, tokenizerJSON: Data) throws {
        self.tokenizer = tokenizer
        guard let json = try JSONSerialization.jsonObject(with: tokenizerJSON) as? [String: Any],
              let model = json["model"] as? [String: Any], let vocab = model["vocab"] as? [String: Int]
        else { throw STTError.invalidInput("Cohere alignment requires the checkpoint's BPE tokenizer") }
        let added = json["added_tokens"] as? [[String: Any]] ?? []
        let special = Set(added.filter { ($0["special"] as? Bool) == true }.compactMap { $0["content"] as? String })
        let count = max(vocab.values.max() ?? -1, added.compactMap { $0["id"] as? Int }.max() ?? -1) + 1
        var vocabulary = ["<unk>": 0]
        for id in 0..<count {
            guard let piece = tokenizer.convertIdToToken(id), !special.contains(piece) else { continue }
            let normalized = Self.normalizePiece(piece)
            if !normalized.isEmpty && vocabulary[normalized] == nil { vocabulary[normalized] = vocabulary.count }
        }
        self.vocabulary = vocabulary
    }

    static func normalizeText(_ text: String, keepSpaces: Bool = true, language: String? = nil) -> String {
        let keepSpaces = keepSpaces && language != "zh" && language != "ja"
        let scalars = Array(text.precomposedStringWithCompatibilityMapping.unicodeScalars)
        var output = ""
        var lastWasSpace = false
        let punctuation: Set<Unicode.GeneralCategory> = [
            .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
            .initialPunctuation, .finalPunctuation, .otherPunctuation,
            .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol,
        ]
        let controls: Set<Unicode.GeneralCategory> = [.control, .format, .surrogate, .privateUse, .unassigned]
        for (index, scalar) in scalars.enumerated() {
            if scalar.properties.isWhitespace {
                if keepSpaces && !output.isEmpty && !lastWasSpace { output += " "; lastWasSpace = true }
                continue
            }
            lastWasSpace = false
            if controls.contains(scalar.properties.generalCategory) { continue }
            if punctuation.contains(scalar.properties.generalCategory) {
                let betweenDigits = index > 0 && index + 1 < scalars.count
                    && [.decimal, .digit].contains(scalars[index - 1].properties.numericType)
                    && [.decimal, .digit].contains(scalars[index + 1].properties.numericType)
                if (scalar == "." || scalar == "٫") && (betweenDigits || !keepSpaces) { output += "." }
                continue
            }
            output += String(scalar).folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fallbackByte(_ piece: String) -> UInt8? {
        guard piece.utf8.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        let digits = piece.dropFirst(3).dropLast()
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        return UInt8(digits, radix: 16)
    }

    static func normalizePiece(_ piece: String) -> String {
        if fallbackByte(piece) != nil { return piece }
        let prefix = piece.hasPrefix("▁") ? "▁" : ""
        let body = normalizeText(String(piece.dropFirst(prefix.count)), keepSpaces: false)
        return body.isEmpty ? "" : prefix + body
    }

    /// Full Viterbi CTC alignment. Ties prefer staying, then advancing one, then two states.
    static func ctcSpans(logits: [Float], classes: Int, labels: [Int], blank: Int) throws -> [(Int, Int)] {
        guard !labels.isEmpty else { return [] }
        guard classes > 0, logits.count % classes == 0 else { throw STTError.invalidInput("Invalid CTC logits shape") }
        let frames = logits.count / classes
        let repeats = zip(labels, labels.dropFirst()).filter { $0 == $1 }.count
        guard frames >= labels.count + repeats, blank >= 0, blank < classes,
              labels.allSatisfy({ $0 >= 0 && $0 < classes && $0 != blank })
        else { throw STTError.invalidInput("Not enough audio frames for the transcript's CTC labels") }
        var targets = [Int](repeating: blank, count: labels.count * 2 + 1)
        for (index, label) in labels.enumerated() { targets[index * 2 + 1] = label }
        let states = targets.count
        var previous = [Double](repeating: -.infinity, count: states)
        previous[0] = Double(logits[blank]); previous[1] = Double(logits[labels[0]])
        var back = [UInt8](repeating: 0, count: frames * states)
        if frames > 1 {
            for frame in 1..<frames {
                var next = [Double](repeating: -.infinity, count: states)
                for state in 0..<states {
                    var best = previous[state]
                    var step: UInt8 = 0
                    if state > 0 && previous[state - 1] > best { best = previous[state - 1]; step = 1 }
                    if state > 1 && targets[state] != blank && targets[state] != targets[state - 2]
                        && previous[state - 2] > best { best = previous[state - 2]; step = 2 }
                    back[frame * states + state] = step
                    next[state] = best + Double(logits[frame * classes + targets[state]])
                }
                previous = next
            }
        }
        var state = previous[states - 1] >= previous[states - 2] ? states - 1 : states - 2
        guard previous[state].isFinite else { throw STTError.invalidInput("No feasible CTC alignment") }
        var spans = [(Int, Int)](repeating: (frames, 0), count: labels.count)
        for frame in stride(from: frames - 1, through: 0, by: -1) {
            if state % 2 == 1 {
                let label = state / 2
                spans[label].0 = min(spans[label].0, frame)
                spans[label].1 = max(spans[label].1, frame + 1)
            }
            if frame > 0 { state -= Int(back[frame * states + state]) }
        }
        return spans
    }

    /// Refine CTC anchors with the boundary head, preserving ordered, non-overlapping words.
    static func placeBoundaries(startScores: [Double], endScores: [Double], anchors: [(Int, Int)],
                                window: Int = 48, penalty: Double = 0.05, minDuration: Int = 6) throws -> [(Int, Int)] {
        guard !anchors.isEmpty else { return [] }
        guard !startScores.isEmpty, startScores.count == endScores.count else {
            throw STTError.invalidInput("Invalid word boundary scores")
        }
        var previous: [Double] = []
        var previousLow = 0
        var lows: [Int] = []
        var pointers: [[Int]] = []
        for boundary in 0..<(anchors.count * 2) {
            let anchor = boundary % 2 == 0 ? anchors[boundary / 2].0 : anchors[boundary / 2].1
            let low = max(0, anchor - window), high = min(startScores.count - 1, anchor + window)
            guard low <= high else { throw STTError.invalidInput("No feasible word boundary alignment") }
            var best = previous
            var bestIndex = Array(previous.indices)
            if previous.count > 1 {
                for index in 1..<previous.count {
                    if previous[index] < best[index - 1] { best[index] = best[index - 1]; bestIndex[index] = bestIndex[index - 1] }
                }
            }
            var values: [Double] = [], back: [Int] = []
            let gap = boundary % 2 == 1 ? minDuration : 0
            for position in low...high {
                let score = (boundary % 2 == 0 ? startScores[position] : endScores[position])
                    - penalty * Double(abs(position - anchor))
                if previous.isEmpty { values.append(score); back.append(0); continue }
                let latest = min(position - gap - previousLow, previous.count - 1)
                values.append(latest >= 0 ? score + best[latest] : -.infinity)
                back.append(latest >= 0 ? previousLow + bestIndex[latest] : 0)
            }
            guard values.contains(where: \.isFinite) else { throw STTError.invalidInput("No feasible word boundary alignment") }
            previous = values; previousLow = low; lows.append(low); pointers.append(back)
        }
        var position = previousLow + previous.firstIndex(of: previous.max()!)!
        var path = [position]
        for boundary in stride(from: pointers.count - 1, through: 1, by: -1) {
            position = pointers[boundary][position - lows[boundary]]
            path.append(position)
        }
        path.reverse()
        return anchors.indices.map { (path[2 * $0], path[2 * $0 + 1]) }
    }

    func align(text: String, language: String, logits: MLXArray, boundaries: MLXArray,
               length: Int, offset: Double, subsamplingFactor: Int) throws -> [[String: Any]] {
        let ids = tokenizer.encode(text: text, addSpecialTokens: false)
        var groups: [[Int]] = []
        for id in ids {
            let piece = tokenizer.convertIdToToken(id) ?? ""
            let startsWord: Bool
            if language == "zh" || language == "ja" {
                // The tokenizer emits one or more UTF-8 bytes for out-of-vocabulary characters.
                // A continuation byte belongs to the same character as its leading byte.
                startsWord = Self.fallbackByte(piece).map { $0 & 0xC0 != 0x80 } ?? true
            } else {
                startsWord = piece.hasPrefix("▁")
            }
            if groups.isEmpty || startsWord { groups.append([id]) }
            else { groups[groups.count - 1].append(id) }
        }
        var words: [(String, [Int])] = []
        for group in groups {
            let word = tokenizer.decode(tokens: group, skipSpecialTokens: false)
            let normalized = Self.normalizeText(word, language: language)
            var labels: [Int] = []
            for id in normalized.isEmpty ? [] : tokenizer.encode(text: normalized, addSpecialTokens: false) {
                let raw = tokenizer.convertIdToToken(id) ?? "<unk>"
                let piece = raw == "<unk>" ? raw : Self.normalizePiece(raw)
                if let label = vocabulary[piece] { labels.append(label) }
                else if !piece.isEmpty { throw STTError.invalidInput("Piece outside CTC vocabulary: \(piece)") }
            }
            if !labels.isEmpty { words.append((word, labels)) }
        }
        let labels = words.flatMap { $0.1 }
        guard !labels.isEmpty else { return [] }
        guard logits.dim(-1) == vocabulary.count + 1 else {
            throw STTError.invalidInput("Tokenizer and word timestamp vocabulary do not match")
        }
        let frames = (length + subsamplingFactor - 1) / subsamplingFactor
        let spans = try Self.ctcSpans(logits: logits[..<frames].asType(.float32).reshaped(-1).asArray(Float.self),
                                      classes: vocabulary.count + 1, labels: labels, blank: vocabulary.count)
        var labelIndex = 0
        let anchors: [(Int, Int)] = words.map { word in
            let start = spans[labelIndex].0 * subsamplingFactor
            labelIndex += word.1.count
            return (start, spans[labelIndex - 1].1 * subsamplingFactor)
        }
        let raw = boundaries[..<length].asType(.float32).reshaped(-1).asArray(Float.self)
        guard length > 0, raw.count == length * 2 else { throw STTError.invalidInput("Empty word boundary scores") }
        func logSigmoid(_ x: Float) -> Double { let x = Double(x); return min(x, 0) - log1p(exp(-abs(x))) }
        var starts = (0..<length).map { logSigmoid(raw[$0 * 2]) }
        var ends = (0..<length).map { logSigmoid(raw[$0 * 2 + 1]) }
        starts.append(starts.last!); ends.append(ends.last!)
        let placed = try Self.placeBoundaries(startScores: starts, endScores: ends, anchors: anchors)
        return zip(words, placed).map { word, span in
            ["word": word.0, "text": word.0,
             "start": ((offset + Double(span.0) * 0.01) * 1000).rounded() / 1000,
             "end": ((offset + Double(span.1) * 0.01) * 1000).rounded() / 1000]
        }
    }
}
