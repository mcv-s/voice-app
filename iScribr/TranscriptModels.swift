import Foundation

struct Transcript: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var date = Date()
    var text: String
    var audioFile: String?
    var originalText: String?
    var generatedTitle: String?
    var summary: String?
    var cues: [TranscriptCue]?
    var unfinished: Bool?
    var deletedAt: Date?
    var duration: TimeInterval
    var title: String {
        if let generatedTitle, !generatedTitle.isEmpty { return generatedTitle }
        let words = text.split(whereSeparator: { $0.isWhitespace }).drop(while: { token in
            !token.contains(where: { $0.isLetter || $0.isNumber })
        })
        return words.isEmpty ? "Audio recording" : words.prefix(7).joined(separator: " ")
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
        var previous = 0.0
        let cues = source.enumerated().map { index, cue in
            let start = max(previous, max(0, cue.start))
            let end = max(start + 0.001, cue.end)
            previous = end
            let text = cue.text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let spoken = cue.speaker.map { "<v Speaker \($0 + 1)>\(text)</v>" } ?? text
            return "\(index + 1)\n\(timestamp(start)) --> \(timestamp(end))\n\(spoken)\n"
        }
        return "WEBVTT\n\n" + cues.joined(separator: "\n")
    }
    static func markdown(_ transcript: Transcript) -> String {
        let title = transcript.title.replacingOccurrences(of: "\n", with: " ")
        let summary = transcript.summary.map { "## Summary\n\n\($0)\n\n## Transcript\n\n" } ?? ""
        return "# \(title)\n\n\(summary)\(transcript.text)\n"
    }
    static func filename(_ transcript: Transcript) -> String {
        let safe = transcript.title.map { $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : "_" }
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
        case .txt: return Data(transcript.text.utf8)
        case .md: return Data(markdown(transcript).utf8)
        case .vtt: return Data(vtt(transcript).utf8)
        case .srt: return Data(srt(transcript).utf8)
        case .json:
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(transcript)
        default: throw CaptionError.message("Choose a transcript file type.")
        }
    }
    static func srt(_ transcript: Transcript) -> String {
        let cues = transcript.cues?.isEmpty == false ? transcript.cues! : [TranscriptCue(start: 0, end: max(0.001, transcript.duration), text: transcript.text)]
        var previous = 0.0
        return cues.enumerated().map { index, cue in
            let start = max(previous, max(0, cue.start)), end = max(start + 0.001, cue.end)
            previous = end
            let speaker = cue.speaker.map { "Speaker \($0 + 1): " } ?? ""
            return "\(index + 1)\n\(srtTimestamp(start)) --> \(srtTimestamp(end))\n\(speaker)\(cue.text)\n"
        }.joined(separator: "\n")
    }
    private static func srtTimestamp(_ seconds: Double) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
