import Foundation

/// A committed audio boundary. Only completed windows enter this durable record.
struct FileTranscriptionCheckpoint: Codable, Sendable {
    var model: CaptionModel
    var nextSample: Int64
    var totalSamples: Int64
    var cues: [TranscriptCue]
    var detectedLanguage: String? = nil
    var inputRevision: String? = nil
    var committedWindows: Int? = nil
    var provisional: Bool? = nil
    func validate(revision: String) throws {
        if let inputRevision, inputRevision != revision {
            throw CaptionError.message("The source audio or model changed. Start a new transcription to use the new version.")
        }
    }
    var text: String { cues.map(\.text).joined(separator: "\n") }
    var fraction: Double { Double(nextSample) / Double(max(1, totalSamples)) }
}
enum FileCheckpointStore {
    private struct Index: Codable {
        let version: Int
        let model: CaptionModel
        let inputRevision: String
        let totalSamples: Int64
        let count: Int
        let previous: Int64
        let boundary: Int64
        let token: UUID
        var provisional: Bool? = nil
    }

    private static func index(in folder: URL) throws -> Index? {
        let url = folder.appendingPathComponent("index.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let value = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        guard value.version == 2, value.count > 0, value.previous >= 0,
              value.previous < value.boundary, value.boundary <= value.totalSamples,
              value.provisional != true || value.boundary < value.totalSamples,
              Int64(value.count) <= value.boundary else { throw invalidCheckpoint }
        return value
    }

    private static func indexedWindow(_ number: Int, in folder: URL, index: Index) throws -> Window? {
        let url = folder.appendingPathComponent("part-\(number).json")
        let window: Window
        do {
            window = try JSONDecoder().decode(Window.self, from: Data(contentsOf: url))
        } catch is DecodingError where number == index.count {
            return nil
        } catch let error as CocoaError where number == index.count && error.code == .fileReadNoSuchFile {
            return nil
        }
        guard window.model == index.model, window.inputRevision == index.inputRevision,
              (window.totalSamples == index.totalSamples || (number < index.count && window.provisional == true && window.nextSample < window.totalSamples)), window.sequence == number,
              window.token != nil, window.firstSample >= 0, window.nextSample > window.firstSample,
              window.nextSample <= index.totalSamples else { throw invalidCheckpoint }
        if number == index.count {
            // A retry may have replaced a corrupt tail just before a crash.
            guard window.token == index.token else { return nil }
            guard window.provisional == index.provisional, window.firstSample == index.previous, window.nextSample == index.boundary else { throw invalidCheckpoint }
        }
        return window
    }

    static func load(_ url: URL?, model: CaptionModel) throws -> FileTranscriptionCheckpoint? {
        guard let url, let isDirectory = directoryStatus(url) else { return nil }
        if !isDirectory {
            let state = try JSONDecoder().decode(FileTranscriptionCheckpoint.self, from: Data(contentsOf: url))
            guard state.model == model else { return nil }
            guard state.nextSample >= 0, state.totalSamples > 0, state.nextSample <= state.totalSamples else { throw invalidCheckpoint }
            return state
        }
        if let head = try index(in: url) {
            guard head.model == model else { return nil }
            var result = FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: head.totalSamples,
                cues: [], inputRevision: head.inputRevision, committedWindows: 0, provisional: head.provisional)
            for number in 1...head.count {
                try Task.checkCancellation()
                guard let part = try indexedWindow(number, in: url, index: head) else {
                    guard number == head.count, result.nextSample == head.previous else { throw invalidCheckpoint }
                    break
                }
                guard part.firstSample == result.nextSample else { throw invalidCheckpoint }
                result.cues.append(contentsOf: part.cues)
                result.nextSample = part.nextSample
                result.detectedLanguage = part.detectedLanguage
                result.committedWindows = number
            }
            return result
        }
        let decoder = JSONDecoder()
        var state: FileTranscriptionCheckpoint?
        for (boundary, file) in try windows(in: url) {
            let window = try decoder.decode(Window.self, from: Data(contentsOf: file))
            if state == nil {
                guard window.model == model else { return nil }
                state = FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: window.totalSamples, cues: [], inputRevision: window.inputRevision)
            }
            guard window.model == model, window.totalSamples == state?.totalSamples,
                  window.inputRevision == state?.inputRevision, window.firstSample == state?.nextSample, window.nextSample == boundary,
                  window.firstSample >= 0, boundary > window.firstSample, boundary <= window.totalSamples else { throw invalidCheckpoint }
            state?.cues.append(contentsOf: window.cues)
            state?.nextSample = boundary
            state?.detectedLanguage = window.detectedLanguage
        }
        return state
    }

    struct Position {
        let nextSample: Int64
        let totalSamples: Int64
        var fraction: Double { Double(nextSample) / Double(max(1, totalSamples)) }
    }

    static func complete(_ url: URL, model: CaptionModel) async -> Bool {
        guard let state = try? position(url, model: model) else { return false }
        return state.totalSamples > 0 && state.nextSample == state.totalSamples
    }

    static func position(_ url: URL, model: CaptionModel) throws -> Position? {
        guard let isDirectory = directoryStatus(url) else { return nil }
        if !isDirectory {
            return try load(url, model: model).map { Position(nextSample: $0.nextSample, totalSamples: $0.totalSamples) }
        }
        if let head = try index(in: url) {
            guard head.model == model else { return nil }
            let last = try indexedWindow(head.count, in: url, index: head)
            if last == nil {
                return try load(url, model: model).map { Position(nextSample: $0.nextSample, totalSamples: $0.totalSamples) }
            }
            return Position(nextSample: head.boundary, totalSamples: head.totalSamples)
        }
        guard let (boundary, file) = try windows(in: url).last else { return nil }
        let window = try JSONDecoder().decode(Window.self, from: Data(contentsOf: file))
        guard window.model == model else { return nil }
        guard window.nextSample == boundary, window.firstSample >= 0, boundary > window.firstSample,
              boundary <= window.totalSamples else { throw invalidCheckpoint }
        return Position(nextSample: boundary, totalSamples: window.totalSamples)
    }

    /// Each new checkpoint window atomically stores both its audio boundary and its cues.
    /// Existing single-file checkpoints can finish using their original format.
    struct Writer: Sendable {
        private let url: URL?
        private let segmented: Bool
        let indexed: Bool

        init(_ url: URL?, resume: FileTranscriptionCheckpoint, segmented: Bool) throws {
            self.url = url
            let existingDirectory = url.flatMap(FileCheckpointStore.directoryStatus)
            self.segmented = existingDirectory ?? segmented
            indexed = self.segmented && resume.inputRevision != nil &&
                (resume.committedWindows != nil || resume.nextSample == 0)
            if let url, existingDirectory == true, let head = try FileCheckpointStore.index(in: url) {
                guard head.model == resume.model, head.inputRevision == resume.inputRevision,
                      (head.provisional == true || head.totalSamples == resume.totalSamples), let count = resume.committedWindows,
                      (count == head.count && resume.nextSample == head.boundary) ||
                      (count == head.count - 1 && resume.nextSample == head.previous) else {
                    throw FileCheckpointStore.invalidCheckpoint
                }
            }
            if let url, existingDirectory == true, resume.nextSample == 0,
               !(try FileCheckpointStore.windows(in: url)).isEmpty {
                // A mismatched model must never erase another pass implicitly.
                throw FileCheckpointStore.invalidCheckpoint
            }
        }

        func save(_ state: FileTranscriptionCheckpoint, from firstSample: Int64, cues: [TranscriptCue]) throws {
            guard let url else { return }
            let files = FileManager.default
            let encoder = JSONEncoder()
            if segmented {
                try files.createDirectory(at: url, withIntermediateDirectories: true)
                let token = indexed ? UUID() : nil
                let window = Window(model: state.model, firstSample: firstSample, nextSample: state.nextSample,
                                    totalSamples: state.totalSamples, cues: cues, detectedLanguage: state.detectedLanguage, inputRevision: state.inputRevision,
                                    sequence: state.committedWindows, token: token, provisional: state.provisional)
                if let token, let count = state.committedWindows, let revision = state.inputRevision {
                    let part = url.appendingPathComponent("part-\(count).json")
                    try encoder.encode(window).write(to: part, options: FileCheckpointStore.writeOptions)
                    let head = Index(version: 2, model: state.model, inputRevision: revision, totalSamples: state.totalSamples,
                                     count: count, previous: firstSample, boundary: state.nextSample, token: token, provisional: state.provisional)
                    try encoder.encode(head).write(to: url.appendingPathComponent("index.json"), options: FileCheckpointStore.writeOptions)
                    return
                }
                try encoder.encode(window).write(to: url.appendingPathComponent("\(state.nextSample).json"), options: FileCheckpointStore.writeOptions)
            } else {
                try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoder.encode(state).write(to: url, options: FileCheckpointStore.writeOptions)
            }
        }
    }

    private struct Window: Codable {
        let model: CaptionModel
        let firstSample: Int64
        let nextSample: Int64
        let totalSamples: Int64
        let cues: [TranscriptCue]
        let detectedLanguage: String?
        let inputRevision: String?
        let sequence: Int?
        let token: UUID?
        var provisional: Bool? = nil
    }

    private static func directoryStatus(_ url: URL) -> Bool? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue
    }

    private static func windows(in url: URL) throws -> [(Int64, URL)] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .compactMap { file in
                guard file.pathExtension == "json", let boundary = Int64(file.deletingPathExtension().lastPathComponent) else { return nil }
                return (boundary, file)
            }
            .sorted { $0.0 < $1.0 }
    }

    private static var invalidCheckpoint: CaptionError {
        .message("The saved transcription checkpoint is invalid. Your original media is still safe.")
    }

    private static var writeOptions: Data.WritingOptions {
        #if !os(iOS)
        .atomic
        #else
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #endif
    }
}

/// Only a draft is replaceable. A recording or queue observer can always rebuild
/// its view from the resume event followed by committed windows in order.
enum PreviewDelta: Sendable {
    case resume([String]), commit([String]), draft(String)
}

/// One scheduled UI delivery per job. Committed rows accumulate once while
/// the main actor is busy. Only the most recent draft and fraction survive.
final class PreviewRelay: @unchecked Sendable {
    typealias Delivery = @MainActor @Sendable (Double, PreviewDelta) -> Void
    private struct Batch {
        var fraction = 0.0
        var rows: [String] = []
        var resume = false
        var committed = false
        var draft: String?
    }
    private let lock = NSLock()
    private var batch = Batch()
    private var scheduled = false
    private var closed = false
    private let deliver: Delivery

    init(deliver: @escaping Delivery) { self.deliver = deliver }

    func send(_ fraction: Double, _ delta: PreviewDelta) {
        let schedule = lock.withLock { () -> Bool in
            guard !closed else { return false }
            switch delta {
            case .resume(let lines): batch = Batch(rows: lines, resume: true)
            case .commit(let lines):
                batch.rows.append(contentsOf: lines)
                batch.committed = true
                batch.draft = nil
            case .draft(let text): batch.draft = text
            }
            batch.fraction = fraction
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if schedule { Task { @MainActor [weak self] in self?.flush() } }
    }

    @MainActor func flush() {
        let next = lock.withLock { () -> Batch? in
            guard scheduled, !closed else { return nil }
            scheduled = false
            defer { batch = Batch() }
            return batch
        }
        guard let next else { return }
        if next.resume { deliver(next.fraction, .resume(next.rows)) }
        else if next.committed { deliver(next.fraction, .commit(next.rows)) }
        if let draft = next.draft { deliver(next.fraction, .draft(draft)) }
    }

    @MainActor func close() {
        lock.withLock { closed = true; batch = Batch() }
    }
}

struct PreviewDocument {
    private(set) var pages: [String] = []
    private(set) var draft = ""
    private(set) var revision: UInt64 = 0
    mutating func apply(_ delta: PreviewDelta) {
        switch delta {
        case .resume(let lines):
            pages = []
            append(lines)
        case .commit(let lines):
            guard !lines.isEmpty || !draft.isEmpty else { return }
            append(lines)
        case .draft(let text):
            guard draft != text else { return }
            draft = text
        }
        revision &+= 1
    }
    private mutating func append(_ lines: [String]) {
        draft = ""
        for line in lines where !line.isEmpty {
            if pages.isEmpty || pages[pages.count - 1].utf8.count >= 2048 {
                pages.append(line)
            } else {
                pages[pages.count - 1].append("\n" + line)
            }
        }
    }
}

struct FileTranscriptionProgress {
    private(set) var state: FileTranscriptionCheckpoint
    private(set) var text: String

    init(_ state: FileTranscriptionCheckpoint) {
        self.state = state
        text = state.text
    }

    mutating func updateLength(_ total: Int64, provisional: Bool) {
        state.totalSamples = total
        state.provisional = provisional ? true : nil
    }

    mutating func commit(_ cues: [TranscriptCue], through boundary: Int64, language: String? = nil,
                         writer: FileCheckpointStore.Writer) throws {
        let first = state.nextSample
        guard boundary > first, boundary <= state.totalSamples else {
            throw CaptionError.message("Couldn't read the next transcription window.")
        }
        var needsSeparator = !state.cues.isEmpty
        let previousLanguage = state.detectedLanguage
        let previousCount = state.committedWindows
        if writer.indexed { state.committedWindows = (previousCount ?? 0) + 1 }
        state.nextSample = boundary
        state.cues.append(contentsOf: cues)
        if let language { state.detectedLanguage = language }
        do { try writer.save(state, from: first, cues: cues) }
        catch {
            state.cues.removeLast(cues.count)
            state.nextSample = first
            state.detectedLanguage = previousLanguage
            state.committedWindows = previousCount
            throw error
        }
        for cue in cues {
            if needsSeparator { text.append("\n") }
            text.append(cue.text)
            needsSeparator = true
        }
    }

    func result(duration: Double) -> FileTranscription {
        FileTranscription(text: text, cues: state.cues, duration: duration)
    }
}

/// One producer (the media reader), one consumer (the recognizer). Retain
/// two seconds behind the current window for overlap and a CPU retry. Neither
/// task blocks a cooperative executor thread while the other is busy.
actor SpeechPipe {
    private let capacity: Int
    private var blocks: [[Float]] = []
    private var start: Int64 = 0
    private var end: Int64 = 0
    private var closed = false
    private var failure: Error?
    private var producer: CheckedContinuation<Void, Never>?
    private var consumer: CheckedContinuation<Void, Never>?

    init(capacity: Int = 40 * 16000) { self.capacity = capacity }

    func append(_ block: [Float]) async throws {
        guard !block.isEmpty else { return }
        while end - start >= capacity && !closed {
            await withCheckedContinuation { producer = $0 }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        blocks.append(block)
        end += Int64(block.count)
        consumer?.resume()
        consumer = nil
    }

    func finish(_ error: Error? = nil) {
        guard !closed else { return }
        failure = error
        closed = true
        producer?.resume()
        producer = nil
        consumer?.resume()
        consumer = nil
    }

    func read(from first: Int64, count: Int64) async throws -> (samples: [Float], total: Int64?) {
        guard first >= start, count > 0, count + 32000 < capacity else {
            throw CaptionError.message("Invalid audio window.")
        }
        let limit = first + count
        while true {
            try Task.checkCancellation()
            if let failure { throw failure }
            while let block = blocks.first, start + Int64(block.count) <= first - 32000 {
                start += Int64(block.count)
                blocks.removeFirst()
            }
            producer?.resume()
            producer = nil
            // One extra frame distinguishes an exact window at EOF from a
            // provisional duration. EOF is published only after the CAF closes.
            if closed || end > limit { break }
            await withCheckedContinuation { consumer = $0 }
        }
        guard end > first else { throw CaptionError.message("No audio at this position.") }
        var samples: [Float] = []
        samples.reserveCapacity(Int(min(end, limit) - first))
        var position = start
        for block in blocks {
            let last = position + Int64(block.count)
            if last > first {
                let offset = Int(max(first - position, 0))
                samples.append(contentsOf: block[offset..<Int(min(last, limit) - position)])
            }
            if last >= limit { break }
            position = last
        }
        return (samples, closed ? end : nil)
    }
}

/// Discard only sustained near-digital silence. Keep a quarter second
/// around possible speech and preserve the original sample coordinates.
enum SpeechActivity {
    static func range(_ samples: [Float]) -> Range<Int> {
        let padding = 4000
        let quiet: Float = 0.00001
        guard let first = samples.firstIndex(where: { abs($0) > quiet }),
              let last = samples.lastIndex(where: { abs($0) > quiet }) else { return 0..<0 }
        var lower = first >= 16000 ? first - padding : 0
        var upper = samples.count - last >= 16000 ? last + padding + 1 : samples.count
        // Keep short gaps and uncertain quiet material. Only trim sustained,
        // very quiet broadband hiss whose 20 ms energy stays nearly constant.
        // Stop at any tonal, transient or speech-like frame, even a faint one.
        func noiseLength(from start: Int, step: Int) -> Int {
            var i = start, reference: Float = 0, accepted = 0
            while i >= lower && i + 320 <= upper {
                var energy: Float = 0, crossings = 0
                var previous = samples[i]
                for j in i..<(i + 320) {
                    let sample = samples[j]
                    if abs(sample) > 0.003 { return accepted }
                    if sample.sign != previous.sign { crossings += 1 }
                    energy += sample * sample
                    previous = sample
                }
                guard crossings > 115, energy < 0.00032, energy > 0 else { break }
                if accepted == 0 { reference = energy }
                guard energy > reference * 0.70, energy < reference * 1.40 else { break }
                accepted += 320
                i += step
            }
            return accepted
        }
        if upper - lower >= 2 * 16000 {
            let leading = noiseLength(from: lower, step: 320)
            if leading == upper - lower { return 0..<0 }
            let trailing = noiseLength(from: upper - 320, step: -320)
            if leading + trailing > upper - lower { return lower..<upper }
            if leading >= 32000 { lower += leading - 8000 }
            if trailing >= 32000 { upper -= trailing - 8000 }
        }
        return lower..<max(lower, upper)
    }
}
