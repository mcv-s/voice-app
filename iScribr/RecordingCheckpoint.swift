import Foundation

/// Each active recording has a local checkpoint and a staged CAF. Sync only
/// sees the audio after the writer closes it and it moves into Recordings.
actor RecordingCheckpoint {
    let directory: URL

    init(directory: URL) { self.directory = directory }

    nonisolated static func folder(in directory: URL) -> URL {
        directory.appendingPathComponent("RecordingCheckpoints", isDirectory: true)
    }

    nonisolated static func stagedAudio(in directory: URL, named name: String) -> URL {
        folder(in: directory).appendingPathComponent(name)
    }

    nonisolated static func metadata(in directory: URL, id: UUID) -> URL {
        folder(in: directory).appendingPathComponent(id.uuidString + ".json")
    }

    func save(_ recording: Transcript, blocks: [LiveCaptionBlock], elapsed: TimeInterval) throws -> Transcript {
        let snapshot = Self.snapshot(recording, blocks: blocks, elapsed: elapsed)
        let url = Self.metadata(in: directory, id: recording.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try JSONEncoder().encode(snapshot).write(to: url, options: options)
        return snapshot
    }

    nonisolated static func snapshot(_ recording: Transcript, blocks: [LiveCaptionBlock], elapsed: TimeInterval) -> Transcript {
        var snapshot = recording
        snapshot.text = blocks.map(\.text).joined(separator: "\n")
        snapshot.duration = elapsed
        snapshot.cues = blocks.map {
            TranscriptCue(start: $0.start, end: max($0.start, min($0.end, elapsed)), text: $0.text, speaker: $0.speaker)
        }
        return snapshot
    }

    nonisolated static func promoteAudio(in directory: URL, named name: String) throws -> URL {
        let source = stagedAudio(in: directory, named: name)
        let destination = directory.appendingPathComponent("Recordings", isDirectory: true).appendingPathComponent(name)
        let files = FileManager.default
        if !files.fileExists(atPath: source.path), files.fileExists(atPath: destination.path) { return destination }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: source, to: destination)
        return destination
    }
}
