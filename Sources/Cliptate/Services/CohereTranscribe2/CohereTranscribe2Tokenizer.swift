// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import Foundation
import Hub
import Tokenizers

func loadCohere2Tokenizer(from directory: URL) async throws -> Tokenizer
{
    let configuration = LanguageModelConfigurationFromHub(modelFolder: directory)
    guard let config = try await configuration.tokenizerConfig else {
        throw TokenizerError.missingConfig
    }
    let data = try await configuration.tokenizerData
    guard var dictionary = data.dictionary() else {
        return try AutoTokenizer.from(tokenizerConfig: config, tokenizerData: data)
    }
    // Some published checkpoints keep audio and timestamp tokens only in the
    // Transformers configuration. Add them in memory without changing the cache.
    var tokens: [Int: Config] = [:]
    for token in data["added_tokens"].array(or: []) {
        if let id = token["id"].integer() { tokens[id] = token }
    }
    for (key, token) in config["added_tokens_decoder"].dictionary() ?? [:] {
        guard let id = Int(key.string), tokens[id] == nil, var fields = token.dictionary() else {
            continue
        }
        fields["id"] = Config(id)
        tokens[id] = Config(fields)
    }
    dictionary["added_tokens"] = Config(tokens.keys.sorted().compactMap { tokens[$0] })
    return try AutoTokenizer.from(tokenizerConfig: config, tokenizerData: Config(dictionary))
}

func cohere2TranscriptDelta(from previous: String, to current: String, complete: Bool = false) -> String? {
    let sent = previous.unicodeScalars, text = current.unicodeScalars
    guard !text.elementsEqual(sent) else { return nil }
    guard complete || (text.last != "\u{FFFD}" && !sent.starts(with: text)) else { return nil }
    guard text.starts(with: sent) else { return current }
    return String(String.UnicodeScalarView(text.dropFirst(sent.count)))
}
