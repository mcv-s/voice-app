import Foundation

// Keep the fixture independent of model downloads and Apple speech frameworks.
enum CaptionModel: String, Codable, Sendable { case zipformerKroko, whisperSmall }

@main
struct UploadIndexTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("icloud-uploads.json")
        let index = UploadCloudSync(directory: root)
        // No restore callback and no timer. This exercises local persistence only.
        var job = UploadJob(name: "test", file: "local.caf", model: .zipformerKroko, status: .complete,
                            transcript: Transcript(text: "draft", duration: 2))
        func load() throws -> CloudUploadRevision {
            try JSONDecoder().decode([CloudUploadRevision].self, from: Data(contentsOf: url))[0]
        }
        index.update([job], deleted: [], deferredIndex: true)
        job.transcript?.text = "latest"
        index.update([job], deleted: [], deferredIndex: true)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let local = try load()
        let copy = try JSONDecoder().decode(UploadJob.self, from: local.payload!)
        precondition(copy.transcript?.text == "latest")
        job.transcript?.text = "in flight"
        index.update([job], deleted: [], deferredIndex: true)
        index.update([], deleted: [job])
        try await Task.sleep(nanoseconds: 100_000_000)
        let removed = try load()
        precondition(removed.payload == nil && removed.trashPayload != nil)
        index.update([job], deleted: [], restoring: [job.id])
        let restored = try load()
        precondition(restored.payload != nil && restored.restoredDeletion == removed.modified)
        index.update([job], deleted: [], deferredIndex: true)
        await index.suspendForReset()
        try await Task.sleep(nanoseconds: 100_000_000)
        let last = try load()
        precondition(last.revision == restored.revision)
        print("PASS async upload payload ordering, deletion, explicit undo and reset")
    }
}
