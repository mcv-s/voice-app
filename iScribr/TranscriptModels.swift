import Foundation

enum ProfanityFilter {
    static let key = "filterCurseWords"
    static let defaultEnabled = true
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? defaultEnabled }
    static let mask = "****"

    // Match whole words, including common British and American variants. Keep punctuation intact.
    static let words = try! NSRegularExpression(
        pattern: #"""
        \b(?:
            (?:mother|mutha)?fuck(?:s|ed|ers?|ing|in|ups?|wits?|heads?|faces?)?
            | (?:bull|horse|dog|chicken|bat)?shit(?:s|ty|ting|ted|ters?|heads?|bags?)?
            | shite|shat|asses|arses|(?:ass|arse)(?:holes?|wipes?)?
            | bitch(?:es|y|ing|ed)?|bastards?|cunts?|twats?|wank(?:s|ed|ing|ers?)?
            | bollocks?|bugger(?:s|ed|ing)?|bloody|piss(?:es|ed|ing|y)?|crap(?:s|py|ped|ping)?
            | (?:god)?damn(?:s|ed|ing|it)?|hell|dick(?:s|heads?)?|pricks?|cocksuckers?
            | douchebags?|sluts?|whores?
        )\b
        """#,
        options: [.caseInsensitive, .allowCommentsAndWhitespace]
    )

    static func apply(_ text: String, enabled: Bool = ProfanityFilter.enabled) -> String {
        guard enabled, !text.isEmpty else { return text }
        return words.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: mask)
    }

    // A JSON share includes previous text and individual timed words as well as the visible transcript.
    static func forExport(_ source: Transcript) -> Transcript {
        guard enabled else { return source }
        var result = source
        func filtered(_ text: String) -> String { apply(text, enabled: true) }
        result.text = filtered(source.text)
        result.generatedTitle = source.generatedTitle.map(filtered)
        result.summary = source.summary.map(filtered)
        result.originalText = source.originalText.map(filtered)
        result.audioFile = source.audioFile.map(filtered)
        result.cues = source.cues?.map { cue in
            var copy = cue
            copy.text = filtered(cue.text)
            copy.words = cue.words?.map { word in
                var copy = word
                copy.text = filtered(word.text)
                return copy
            }
            return copy
        }
        return result
    }
}

struct Transcript: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var date = Date()
    var text: String
    var audioFile: String?
    var originalText: String?
    var generatedTitle: String?
    var summary: String?
    @StoredTiming var cues: [TranscriptCue]? = nil
    var unfinished: Bool?
    var deletedAt: Date?
    var duration: TimeInterval
    var title: String {
        if let generatedTitle, !generatedTitle.isEmpty { return generatedTitle }
        // A library row only needs the first seven words, even for a long meeting.
        var words = [Substring]()
        var rest = text[...]
        while words.count < 7, let start = rest.firstIndex(where: { !$0.isWhitespace }) {
            let end = rest[start...].firstIndex(where: { $0.isWhitespace }) ?? rest.endIndex
            let token = rest[start..<end]
            rest = rest[end...]
            if !words.isEmpty || token.contains(where: { $0.isLetter || $0.isNumber }) { words.append(token) }
        }
        return words.isEmpty ? "Audio recording" : words.joined(separator: " ")
    }
}

enum RecentlyDeletedRetention {
    static let duration: TimeInterval = 30 * 24 * 60 * 60
}


struct TranscriptWord: Codable, Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    var confidence: Double? = nil
}
struct TranscriptCue: Codable, Sendable, Equatable {
    var start: Double
    var end: Double
    var text: String
    var speaker: Int? = nil
    var words: [TranscriptWord]? = nil
    var gapLine: Int? = nil
    var validatingWordTiming: TranscriptCue {
        guard let words else { return self }
        let spoken = words.map(\.text).joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let displayed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard spoken == displayed, words.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }) else { var cue = self; cue.words = nil; return cue }
        return self
    }
}
enum TranscriptExports {
    static func vtt(_ transcript: Transcript) -> String {
        let source = transcript.cues?.isEmpty == false ? transcript.cues! : [TranscriptCue(start: 0, end: max(0.001, transcript.duration), text: transcript.text)]
        let filter = ProfanityFilter.enabled
        var previous = 0.0
        let cues = source.enumerated().map { index, cue in
            let start = max(previous, max(0, cue.start))
            let end = max(start + 0.001, cue.end)
            previous = end
            let text = ProfanityFilter.apply(cue.text, enabled: filter).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let spoken = cue.speaker.map { "<v Speaker \($0 + 1)>\(text)</v>" } ?? text
            return "\(index + 1)\n\(timestamp(start)) --> \(timestamp(end))\n\(spoken)\n"
        }
        return "WEBVTT\n\n" + cues.joined(separator: "\n")
    }
    static func markdown(_ transcript: Transcript) -> String {
        let title = transcript.title.replacingOccurrences(of: "\n", with: " ")
        let summary = transcript.summary.map { "## Summary\n\n\($0)\n\n## Transcript\n\n" } ?? ""
        return ProfanityFilter.apply("# \(title)\n\n\(summary)\(transcript.text)\n")
    }
    static func filename(_ transcript: Transcript) -> String {
        let safe = ProfanityFilter.apply(transcript.title).map { $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : "_" }
        return String(String(safe).prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Transcript" : String(String(safe).prefix(80))
    }
    private static func timestamp(_ seconds: Double) -> String {
        let milliseconds = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}


struct ExportSource: Identifiable {
    var transcript: Transcript
    var audio: URL?
    var uploadID: UUID? = nil
    var hasTranscript = true
    var id: UUID { transcript.id }
}
enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case txt, md, vtt, srt, json, m4a, original
    var id: String { rawValue }
    var title: String {
        switch self {
        case .txt: return "Plain text (.txt)"
        case .md: return "Markdown (.md)"
        case .vtt: return "WebVTT captions (.vtt)"
        case .srt: return "SubRip captions (.srt)"
        case .json: return "Transcript & timings (.json)"
        case .m4a: return "M4A audio (.m4a)"
        case .original: return "Original media"
        }
    }
    var isMedia: Bool { self == .m4a || self == .original }
}


extension TranscriptExports {
    static func data(_ transcript: Transcript, format: ExportFormat) throws -> Data {
        switch format {
        case .txt: return Data(ProfanityFilter.apply(transcript.text).utf8)
        case .md: return Data(markdown(transcript).utf8)
        case .vtt: return Data(vtt(transcript).utf8)
        case .srt: return Data(srt(transcript).utf8)
        case .json:
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(ProfanityFilter.forExport(transcript))
        default: throw CaptionError.message("Choose a transcript file type.")
        }
    }
    static func srt(_ transcript: Transcript) -> String {
        let cues = transcript.cues?.isEmpty == false ? transcript.cues! : [TranscriptCue(start: 0, end: max(0.001, transcript.duration), text: transcript.text)]
        let filter = ProfanityFilter.enabled
        var previous = 0.0
        return cues.enumerated().map { index, cue in
            let start = max(previous, max(0, cue.start)), end = max(start + 0.001, cue.end)
            previous = end
            let speaker = cue.speaker.map { "Speaker \($0 + 1): " } ?? ""
            return "\(index + 1)\n\(srtTimestamp(start)) --> \(srtTimestamp(end))\n\(speaker)\(ProfanityFilter.apply(cue.text, enabled: filter))\n"
        }.joined(separator: "\n")
    }
    private static func srtTimestamp(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

#if canImport(Compression) && canImport(CryptoKit)
import Compression
import CryptoKit
#endif

/// Only the private library encoder opts in. Shares, exports, cloud revisions,
/// recovery checkpoints and older JSON continue using ordinary cue arrays.
@propertyWrapper
struct StoredTiming: Codable, Sendable, Equatable {
    private var direct: [TranscriptCue]?
    private var lazyValue: TimingPayload?
    var wrappedValue: [TranscriptCue]? {
        get { direct ?? lazyValue?.read() }
        set { lazyValue = nil; direct = newValue }
    }

    init(wrappedValue: [TranscriptCue]?) { direct = wrappedValue }
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if decoder.userInfo[Self.local] as? Bool == true,
           let packed = try? value.decode(TimingPayload.Packet.self) {
            lazyValue = try TimingPayload(packed)
        } else {
            direct = try value.decode([TranscriptCue].self)
        }
    }

    static let local = CodingUserInfoKey(rawValue: "iscribr.library.timing")!
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        if encoder.userInfo[Self.local] as? Bool == true {
            if let lazyValue { try value.encode(lazyValue.packet); return }
            if let direct, direct.count > 24, let compact = try TimingPayload.pack(direct) {
                try value.encode(compact)
                return
            }
        }
        if let lazyValue, lazyValue.read() == nil { throw CocoaError(.fileReadCorruptFile) }
        try value.encode(wrappedValue)
    }
    var absent: Bool { direct == nil && lazyValue == nil }
    static func == (a: Self, b: Self) -> Bool {
        if a.lazyValue === b.lazyValue { return a.direct == b.direct }
        if let x = a.lazyValue, let y = b.lazyValue, x.packet == y.packet { return true }
        return a.wrappedValue == b.wrappedValue
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: StoredTiming.Type, forKey key: Key) throws -> StoredTiming {
        try decodeIfPresent(type, forKey: key) ?? StoredTiming(wrappedValue: nil)
    }
}
extension KeyedEncodingContainer {
    mutating func encode(_ timing: StoredTiming, forKey key: Key) throws {
        if !timing.absent { try timing.encode(to: superEncoder(forKey: key)) }
    }
}

private final class TimingPayload: @unchecked Sendable {
    struct Packet: Codable, Equatable, Sendable {
        let deflateV1: Data
        let bytes: Int
        let digest: Data
    }
    let packet: Packet
    private let lock = NSLock()
    private var decoded: [TranscriptCue]?
    private var raw: Data?
    private static let maxBytes = 64 * 1024 * 1024

    static func pack(_ cues: [TranscriptCue]) throws -> Packet? {
        #if canImport(Compression) && canImport(CryptoKit)
        let data = try JSONEncoder().encode(cues)
        guard (4096...maxBytes).contains(data.count) else { return nil }
        var output = Data(count: data.count / 2)
        let count = output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count > 0 else { return nil }
        return Packet(deflateV1: output.prefix(count), bytes: data.count, digest: Data(SHA256.hash(data: data)))
        #else
        return nil
        #endif
    }

    init(_ packet: Packet) throws {
        self.packet = packet
        #if canImport(Compression) && canImport(CryptoKit)
        guard (4096...Self.maxBytes).contains(packet.bytes), !packet.deflateV1.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var data = Data(count: packet.bytes + 1)
        let n = data.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            packet.deflateV1.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == packet.bytes else { throw CocoaError(.fileReadCorruptFile) }
        data.removeLast()
        guard Data(SHA256.hash(data: data)) == packet.digest else { throw CocoaError(.fileReadCorruptFile) }
        raw = data
        #else
        throw CocoaError(.fileReadCorruptFile)
        #endif
    }

    func read() -> [TranscriptCue]? {
        lock.withLock {
            if let raw {
                decoded = try? JSONDecoder().decode([TranscriptCue].self, from: raw)
                self.raw = nil
            }
            return decoded
        }
    }
}
