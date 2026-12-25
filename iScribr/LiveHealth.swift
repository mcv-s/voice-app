import Foundation

enum LiveBuffer {
    static let rate = 16_000
    static let slice = rate / 10
    static let capacity = 12 * rate

    static func discard(_ unread: Int) -> Int {
        unread > capacity ? unread - capacity / 2 : 0
    }
}

/// Use separate thresholds so a single slow prediction can't repeatedly start
/// and cancel a second model. A skip discards the old correction context.
struct CorrectionGate {
    private(set) var suspended = false
    private var consecutive = 0
    mutating func update(backlog: Int, interrupted: Bool, constrained: Bool) {
        if interrupted || constrained || backlog >= LiveBuffer.rate / 2 {
            suspended = true
            consecutive = 0
        } else if suspended {
            consecutive = backlog <= LiveBuffer.slice ? consecutive + 1 : 0
            if consecutive >= 10 { suspended = false }
        }
    }
}

/// A capture gap is explicit metadata. Punctuation in actual speech or user
/// edits must never cause reprocessing. Keep all other cue timing intact.
enum GapRepair {
    static func apply(to source: Transcript, replacements: [Int: String]) -> FileTranscription? {
        guard var cues = source.cues else { return nil }
        var lines = source.text.components(separatedBy: "\n")
        var changed = false
        for i in cues.indices {
            guard let line = cues[i].gapLine, lines.indices.contains(line), lines[line] == "…",
                  cues[i].text == "…", cues[i].start >= 0, cues[i].end > cues[i].start,
                  cues[i].end <= source.duration, let value = replacements[i] else { continue }
            let clean = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard clean.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            lines[line] = clean
            cues[i].text = clean
            cues[i].words = nil
            cues[i].gapLine = nil
            changed = true
        }
        guard changed else { return nil }
        return FileTranscription(text: lines.joined(separator: "\n"), cues: cues, duration: source.duration)
    }
}

struct CaptureHealth: Sendable {
    var suspended = false
    private(set) var skipped = 0
    private(set) var restarts = 0
    private(set) var peak = 0
    private(set) var frames = 0
    private(set) var decodeTime = 0.0
    var throughput: Double? {
        guard frames >= LiveBuffer.rate, decodeTime > 0 else { return nil }
        return Double(frames) / Double(LiveBuffer.rate) / decodeTime
    }
    mutating func record(frames: Int, seconds: Double, skipped: Int, restart: Bool, backlog: Int) {
        self.frames += frames
        decodeTime += max(0, seconds)
        self.skipped += skipped
        if skipped > 0 || restart { restarts += 1 }
        peak = max(peak, backlog)
    }
}
