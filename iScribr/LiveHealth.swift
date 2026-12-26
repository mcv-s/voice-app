import Foundation

enum LiveBuffer {
    static let rate = 16_000
    static let slice = rate / 10
    static let capacity = 12 * rate

    // First-time Core ML specialization may take a minute. Retain up to
    // two minutes of 16 kHz mono Float audio (7.68 MB) until caught up.
    static let startupCapacity = 120 * rate

    static func discard(_ unread: Int, limit: Int = capacity) -> Int {
        unread > limit ? unread - limit / 2 : 0
    }

    static func caughtUp(consumed: Int, unread: Int) -> Bool {
        // A buffered recognizer takes its first window at six seconds.
        consumed > 6 * rate && unread <= rate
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
    enum WindowEvent: Sendable {
        case started, waiting
        case finished(frames: Int, seconds: Double)
        case silence(frames: Int)
    }
    // Only the primary recording task reports windows. File and correction
    // passes may use the same recognizer implementations concurrently.
    @TaskLocal static var windowEvent: (@Sendable (WindowEvent) async -> Void)?
    var loadingSince: Double?
    var loadSeconds: Double?
    var decodingSince: Double?
    var lastWindowSeconds: Double?
    var windows = 0
    var buffered = false
    var bufferedFrames = 0
    var incomplete = 0
    mutating func window(_ event: WindowEvent, now: Double) {
        switch event {
        case .started:
            decodingSince = now
        case .waiting:
            decodingSince = nil
        case let .finished(count, seconds):
            decodingSince = nil
            // Flushing an exact chunk boundary can take time without
            // contributing additional audio or a new window.
            decodeTime += seconds
            if count == 0 {
                if let lastWindowSeconds { self.lastWindowSeconds = lastWindowSeconds + seconds }
                return
            }
            windows += 1
            lastWindowSeconds = seconds
            frames += count
            bufferedFrames -= count
        case let .silence(count):
            bufferedFrames -= count
        }
    }

    var suspended = false
    private(set) var skipped = 0
    private(set) var restarts = 0
    private(set) var peak = 0
    private(set) var frames = 0
    private(set) var decodeTime = 0.0
    var throughput: Double? {
        guard (buffered ? windows > 0 : frames >= LiveBuffer.rate), decodeTime > 0 else { return nil }
        return Double(frames) / Double(LiveBuffer.rate) / decodeTime
    }
    mutating func record(frames: Int, seconds: Double, skipped: Int, restart: Bool, backlog: Int) {
        if buffered {
            bufferedFrames += frames
        } else {
            self.frames += frames
            decodeTime += max(0, seconds)
        }
        self.skipped += skipped
        if skipped > 0 || restart { restarts += 1 }
        peak = max(peak, backlog)
    }
}
