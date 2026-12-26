import Foundation

/// Streaming attention masks are fixed at export. Only the middle frames
/// advance the decoder. Each encoder frame covers 80 ms of 16 kHz PCM.
struct UnifiedWindow: Sendable {
    static let parakeet = Self(chunk: 7, right: 7)
    static let nemotron = Self(chunk: 2, right: 5)
    let left = 70
    let chunk: Int
    let right: Int
    var history: Int { left * 1280 }
    var step: Int { chunk * 1280 }
    var padding: Int { (chunk + right) * 1280 }
    var samples: Int { history + padding }
    var melFrames: Int { samples / 160 + 1 }
    var encoderName: String { "encoder_streaming_\(left)_\(chunk)_\(right)_int8" }
}

/// SentencePiece byte fallback, shared by waveform and streaming adapters.
struct SpeechVocabulary: Sendable {
    private struct Manifest: Decodable {
        struct Lexicon: Decodable { let vocab: [String: Int] }
        struct Extra: Decodable { let id: Int; let special: Bool; let content: String }
        let model: Lexicon
        let added_tokens: [Extra]
    }
    private let pieces: [Int: String]
    private let ignored: Set<Int>

    init(ctc data: Data) throws {
        let doc = try JSONDecoder().decode(Manifest.self, from: data)
        var entries: [Int: String] = [:]
        for (piece, id) in doc.model.vocab {
            guard entries.updateValue(piece, forKey: id) == nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        for token in doc.added_tokens { entries[token.id] = token.content }
        pieces = entries
        ignored = Set(doc.added_tokens.filter(\.special).map(\.id)).union([0])
    }

    init(sentencePieces data: Data, excluding: Set<Int>) throws {
        pieces = try JSONDecoder().decode([Int: String].self, from: data)
        ignored = excluding
    }

    func decode(_ ids: [Int], ctc: Bool) throws -> String {
        var bytes: [UInt8] = []
        var previous = -1
        for id in ids {
            defer { previous = id }
            if ignored.contains(id) || (ctc && id == previous) { continue }
            guard let token = pieces[id] else { throw CocoaError(.fileReadCorruptFile) }
            if token.count == 6, token.hasPrefix("<0x"), token.hasSuffix(">"),
               let byte = UInt8(token.dropFirst(3).prefix(2), radix: 16) {
                bytes.append(byte)
            } else if ctc || !token.hasPrefix("<") || !token.hasSuffix(">") {
                bytes.append(contentsOf: token.replacingOccurrences(of: "▁", with: " ").utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
