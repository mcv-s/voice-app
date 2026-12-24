import Foundation
import UniformTypeIdentifiers

@main
struct ShareInboxTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrShareTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent("Inputs")
        let inbox = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
        let file = inputs.appendingPathComponent("Interview.wav")
        let original = Data("original media bytes".utf8)
        try original.write(to: file)
        let provider = NSItemProvider(item: file as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let single = try await ShareInbox.receive([provider], in: inbox, reviewModelID: "whisperSmall")
        var pending = try ShareInbox.pending(in: inbox)
        precondition(single.files.count == 1 && pending.count == 1)
        let saved = pending[0].1.appendingPathComponent(single.files[0].filename!)
        let copied = try Data(contentsOf: saved)
        precondition(copied == original)
        precondition(single.files[0].displayName == "Interview.wav")
        let draft = pending[0].0.review!
        precondition(draft.modelID == "whisperSmall" && !draft.start)
        precondition(draft.shouldPresent(at: draft.updatedAt.addingTimeInterval(120)))
        precondition(!draft.shouldPresent(at: draft.updatedAt.addingTimeInterval(121)))
        try ShareInbox.updateReview(single.id, modelID: "moonshineTiny", start: false, in: inbox)
        let selected = try ShareInbox.pending(in: inbox).first?.0.review
        precondition(selected?.modelID == "moonshineTiny" && selected?.start == false)
        try ShareInbox.updateReview(single.id, modelID: "moonshineTiny", start: true, in: inbox)
        try ShareInbox.updateReview(single.id, modelID: "whisperSmall", start: false, in: inbox)
        let submitted = try ShareInbox.pending(in: inbox).first?.0.review
        precondition(submitted?.modelID == "moonshineTiny" && submitted?.start == true)
        let again = NSItemProvider(item: file as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let duplicate = NSItemProvider(item: file as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let batch = try await ShareInbox.receive([again, duplicate], in: inbox)
        precondition(batch.files.count == 2 && Set(batch.files.compactMap(\.filename)).count == 2)
        let link = URL(string: "https://example.com/meeting.mp4")!
        let web = NSItemProvider(item: link as NSURL, typeIdentifier: UTType.url.identifier)
        let remote = try await ShareInbox.receive([web], in: inbox)
        precondition(remote.files[0].remoteURL == link)
        let generic = NSItemProvider()
        generic.suggestedName = "Interview.wav"
        generic.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { callback in
            callback(file, false, nil)
            return nil
        }
        let genericBatch = try await ShareInbox.receive([generic], in: inbox)
        let genericFile = inbox.appendingPathComponent(genericBatch.id.uuidString)
            .appendingPathComponent(genericBatch.files[0].filename!)
        let genericBytes = try Data(contentsOf: genericFile)
        precondition(genericBatch.files[0].displayName == "Interview.wav" && genericBytes == original)
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent(".receiving-interrupted"), withIntermediateDirectories: true)
        pending = try ShareInbox.pending(in: inbox)
        precondition(pending.count == 4)
        let invalid = SharedImport(id: UUID(), date: Date(), files: [SharedImportFile(filename: "../escape.wav")])
        let folder = inbox.appendingPathComponent(invalid.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(invalid).write(to: folder.appendingPathComponent("import.json"))
        do { _ = try ShareInbox.pending(in: inbox); preconditionFailure("Unsafe paths must be rejected") }
        catch ShareInbox.Failure.invalid {}
        print("PASS: single and multiple shares, duplicate filenames, original bytes, original display names, URL shares, interrupted copy isolation, path validation, two-minute review window, and durable model/start intent")
    }
}
