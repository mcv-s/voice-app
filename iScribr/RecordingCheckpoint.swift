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

    // Keep the current minute of changes in a replaceable page. Older pages
    // are immutable. Late speaker revisions can still address earlier rows.
    private struct Page: Codable {
        let id: UUID
        var changes: [Int: LiveCaptionBlock] = [:]
        var elapsed: Double = 0
        var writtenFrames: Int64?
    }
    private var page: Page?
    private var writes = 0

    nonisolated static func pages(for metadata: URL) -> URL {
        metadata.deletingPathExtension().appendingPathExtension("pages")
    }

    func record(_ id: UUID, changes: [Int: LiveCaptionBlock], elapsed: Double, writtenFrames: Int64? = nil) throws {
        if page?.id != id { writes = 0; page = Page(id: id) }
        var next = writes % 30 == 0 ? Page(id: id) : (page ?? Page(id: id))
        next.changes.merge(changes) { _, new in new }
        next.elapsed = elapsed
        next.writtenFrames = writtenFrames
        let folder = Self.pages(for: Self.metadata(in: directory, id: id))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(String(writes / 30) + ".json")
        let payload = try JSONEncoder().encode(next)
        try payload.write(to: file, options: Self.options)
        if writes % 30 == 29 {
            guard try Data(contentsOf: file) == payload else { throw CocoaError(.fileReadCorruptFile) }
        }
        page = next
        writes += 1
    }

    nonisolated static func recover(_ url: URL) throws -> Transcript {
        let decoder = JSONDecoder()
        let base = try decoder.decode(Transcript.self, from: Data(contentsOf: url))
        let folder = pages(for: url)
        guard FileManager.default.fileExists(atPath: folder.path) else { return base }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
        guard !files.isEmpty else { return base }
        var elapsed = base.duration
        var blocks: [LiveCaptionBlock] = []
        for sequence in 0..<files.count {
            let data = try Data(contentsOf: folder.appendingPathComponent(String(sequence) + ".json"))
            let page = try decoder.decode(Page.self, from: data)
            guard page.id == base.id else { throw CocoaError(.fileReadCorruptFile) }
            for (index, block) in page.changes.sorted(by: { $0.key < $1.key }) {
                guard index >= 0, index <= blocks.count else { throw CocoaError(.fileReadCorruptFile) }
                if index == blocks.count { blocks.append(block) }
                else { blocks[index] = block }
            }
            elapsed = page.writtenFrames.map { Double($0) / 16000 } ?? page.elapsed
        }
        return snapshot(base, blocks: blocks, elapsed: elapsed)
    }

    nonisolated static func discard(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch { return }
        try? FileManager.default.removeItem(at: pages(for: url))
    }

    private nonisolated static var options: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        .atomic
        #endif
    }

    func save(_ recording: Transcript, blocks: [LiveCaptionBlock], elapsed: TimeInterval) throws -> Transcript {
        let snapshot = Self.snapshot(recording, blocks: blocks, elapsed: elapsed)
        let url = Self.metadata(in: directory, id: recording.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: Self.options)
        return snapshot
    }

    nonisolated static func snapshot(_ recording: Transcript, blocks: [LiveCaptionBlock], elapsed: TimeInterval) -> Transcript {
        var snapshot = recording
        snapshot.text = blocks.map(\.text).joined(separator: "\n")
        snapshot.duration = elapsed
        if blocks.contains(where: { $0.firstPass != nil }) {
            snapshot.originalText = blocks.map { $0.firstPass ?? $0.text }.joined(separator: "\n")
        }
        var line = 0
        snapshot.cues = blocks.flatMap { block -> [TranscriptCue] in
            defer { line += 1 + block.text.utf8.lazy.filter { $0 == 10 }.count }
            if let aligned = block.aligned, aligned.allSatisfy({ $0.end <= elapsed }) {
                return aligned.map { cue in
                    var tagged = cue
                    tagged.speaker = block.speaker
                    return tagged
                }
            }
            return [TranscriptCue(start: block.start, end: max(block.start, min(block.end, elapsed)),
                                  text: block.text, speaker: block.speaker,
                                  gapLine: block.id.hasPrefix("catchup-") ? line : nil)]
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
