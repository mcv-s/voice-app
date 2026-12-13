import Foundation

/// A committed audio boundary. Only completed windows enter this durable record.
struct FileTranscriptionCheckpoint: Codable, Sendable {
    var model: CaptionModel
    var nextSample: Int64
    var totalSamples: Int64
    var cues: [TranscriptCue]
    var text: String { cues.map(\.text).joined(separator: "\n") }
    var fraction: Double { Double(nextSample) / Double(max(1, totalSamples)) }
}
enum FileCheckpointStore {
    static func load(_ url: URL?, model: CaptionModel) throws -> FileTranscriptionCheckpoint? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let state = try JSONDecoder().decode(FileTranscriptionCheckpoint.self, from: Data(contentsOf: url))
        guard state.model == model else { return nil }
        guard state.nextSample >= 0, state.totalSamples > 0, state.nextSample <= state.totalSamples else {
            throw CaptionError.message("The saved transcription checkpoint is invalid. Your original media is still safe.")
        }
        return state
    }
    static func save(_ state: FileTranscriptionCheckpoint, to url: URL?) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(macOS)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        #else
        try JSONEncoder().encode(state).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #endif
    }
}
