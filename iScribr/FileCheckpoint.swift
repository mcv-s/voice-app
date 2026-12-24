import Foundation

/// A committed audio boundary. Only completed windows enter this durable record.
struct FileTranscriptionCheckpoint: Codable, Sendable {
    var model: CaptionModel
    var nextSample: Int64
    var totalSamples: Int64
    var cues: [TranscriptCue]
    var detectedLanguage: String? = nil
    var text: String { cues.map(\.text).joined(separator: "\n") }
    var fraction: Double { Double(nextSample) / Double(max(1, totalSamples)) }
}
enum FileCheckpointStore {
    static func load(_ url: URL?, model: CaptionModel) throws -> FileTranscriptionCheckpoint? {
        guard let url, let isDirectory = directoryStatus(url) else { return nil }
        if !isDirectory {
            let state = try JSONDecoder().decode(FileTranscriptionCheckpoint.self, from: Data(contentsOf: url))
            guard state.model == model else { return nil }
            guard state.nextSample >= 0, state.totalSamples > 0, state.nextSample <= state.totalSamples else { throw invalidCheckpoint }
            return state
        }
        let decoder = JSONDecoder()
        var state: FileTranscriptionCheckpoint?
        for (boundary, file) in try windows(in: url) {
            let window = try decoder.decode(Window.self, from: Data(contentsOf: file))
            if state == nil {
                guard window.model == model else { return nil }
                state = FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: window.totalSamples, cues: [])
            }
            guard window.model == model, window.totalSamples == state?.totalSamples,
                  window.firstSample == state?.nextSample, window.nextSample == boundary,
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

    static func position(_ url: URL, model: CaptionModel) throws -> Position? {
        guard let isDirectory = directoryStatus(url) else { return nil }
        if !isDirectory {
            return try load(url, model: model).map { Position(nextSample: $0.nextSample, totalSamples: $0.totalSamples) }
        }
        guard let (boundary, file) = try windows(in: url).last else { return nil }
        let window = try JSONDecoder().decode(Window.self, from: Data(contentsOf: file))
        guard window.model == model else { return nil }
        guard window.nextSample == boundary, window.firstSample >= 0, boundary > window.firstSample,
              boundary <= window.totalSamples else { throw invalidCheckpoint }
        return Position(nextSample: boundary, totalSamples: window.totalSamples)
    }

    /// Each new iPhone checkpoint window atomically stores both its audio boundary and its cues.
    /// Existing single-file checkpoints can finish using their original format.
    struct Writer: Sendable {
        private let url: URL?
        private let segmented: Bool

        init(_ url: URL?, resume: FileTranscriptionCheckpoint, segmented: Bool) throws {
            self.url = url
            let existingDirectory = url.flatMap(FileCheckpointStore.directoryStatus)
            self.segmented = existingDirectory ?? segmented
            if let url, existingDirectory == true, resume.nextSample == 0 {
                try FileManager.default.removeItem(at: url)
            }
        }

        func save(_ state: FileTranscriptionCheckpoint, from firstSample: Int64, cues: [TranscriptCue]) throws {
            guard let url else { return }
            let files = FileManager.default
            let encoder = JSONEncoder()
            if segmented {
                try files.createDirectory(at: url, withIntermediateDirectories: true)
                let window = Window(model: state.model, firstSample: firstSample, nextSample: state.nextSample,
                                    totalSamples: state.totalSamples, cues: cues, detectedLanguage: state.detectedLanguage)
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
        #if os(macOS)
        .atomic
        #else
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #endif
    }
}

struct FileTranscriptionProgress {
    private(set) var state: FileTranscriptionCheckpoint
    private(set) var text: String

    init(_ state: FileTranscriptionCheckpoint) {
        self.state = state
        text = state.text
    }

    mutating func commit(_ cues: [TranscriptCue], through boundary: Int64, language: String? = nil,
                         writer: FileCheckpointStore.Writer) throws {
        let first = state.nextSample
        guard boundary > first, boundary <= state.totalSamples else {
            throw CaptionError.message("Couldn't read the next transcription window.")
        }
        var needsSeparator = !state.cues.isEmpty
        state.nextSample = boundary
        state.cues.append(contentsOf: cues)
        if let language { state.detectedLanguage = language }
        try writer.save(state, from: first, cues: cues)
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
