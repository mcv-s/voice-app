import Foundation

private struct Entry: LibraryRow {
    let id: UUID
    var searchableText: String
    var date = Date()
}

@main
enum StoreTests {
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("queue.json")
        let source = (0..<1000).map { Entry(id: UUID(), searchableText: "Café speaker \($0)") }
        let legacy = try JSONEncoder().encode(source)
        try legacy.write(to: url)
        let store = IndexedArchive<Entry>()
        let loaded = try store.open(url) { [try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))] }
        precondition(loaded == [source])
        precondition(store.search("AFE speaker 999") == [source[999].id])
        precondition(store.search("fé")?.count == source.count && store.search("\"")?.isEmpty == true)
        precondition(store.search("spe%ker")?.isEmpty == true && store.search("spe_ker")?.isEmpty == true)
        precondition(store.search("e s")?.count == source.count && store.search("ker 999") == [source[999].id])
        print("PASS 1,000-item migration, ordered read and literal Unicode search")

        func reopened() throws -> [[Entry]] {
            try IndexedArchive<Entry>().open(url) { preconditionFailure("Unexpected stale JSON restore") }
        }
        var changed = source
        changed[999].searchableText = "a meeting with Alice"
        do {
            try await store.save(url, snapshot: { [changed] }, finalizing: true, current: { true })
            preconditionFailure("Expected injected disk failure")
        } catch let failure as CocoaError { precondition(failure.code == .fileWriteOutOfSpace) }
        let afterFailure = try reopened()
        precondition(afterFailure == loaded && store.search("Alice")?.isEmpty == true)
        try await store.save(url, snapshot: { [changed] }, finalizing: true, current: { true })
        let edited = try reopened()
        precondition(edited == [changed] && store.search("lice") == [source[999].id])
        precondition(store.search("speaker 999")?.isEmpty == true)
        print("PASS atomic content and search rollback, edit, retry, reopen")

        let trashed = [Array(changed.dropFirst()), [changed[0]]]
        try store.write(url, trashed)
        let deleted = try reopened()
        precondition(deleted == trashed)
        let rollback = dir.appendingPathComponent("rollback")
        let export = Process()
        export.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        export.arguments = ["python3", "scripts/export-legacy-archive.py", url.path + ".sqlite3", rollback.path]
        try export.run()
        export.waitUntilExit()
        precondition(export.terminationStatus == 0)
        struct Legacy: Decodable { let jobs: [Entry]; let deletedBatches: [[Entry]] }
        let exported = try JSONDecoder().decode(Legacy.self, from: Data(contentsOf: rollback.appendingPathComponent("queue.json")))
        precondition([exported.jobs] + exported.deletedBatches == trashed)
        print("PASS read-only rollback export captures latest WAL edits and trash batches")
        try store.write(url, [changed])
        let restored = try reopened()
        precondition(restored == [changed])
        var valid = true
        do {
            try await store.save(url, snapshot: { valid = false; return [[]] }, current: { valid })
            preconditionFailure("Unexpected late commit")
        } catch is CancellationError {}
        let final = try reopened()
        let backup = try Data(contentsOf: url)
        precondition(final == restored && backup == legacy)
        print("PASS deletion batches, undo, stale edit invalidation and original backup")

        store.beginReset()
        do { try store.write(url, [[]]); preconditionFailure() } catch {}
        try FileManager.default.removeItem(at: url.appendingPathExtension("sqlite3"))
        do { _ = try reopened(); preconditionFailure() } catch let error as CocoaError {
            precondition(error.code == .fileReadNoSuchFile)
        }
        try FileManager.default.removeItem(at: url.appendingPathExtension("sqlite3.activated"))
        store.didReset()
        try store.write(url, [[], []])
        let empty = try reopened()
        precondition(empty == [[], []])
        print("PASS reset closes handles, missing database rejects stale legacy restore, two empty lists survive reset")

        let bad = dir.appendingPathComponent("corrupt.json")
        let db = bad.appendingPathExtension("sqlite3")
        try Data("invalid".utf8).write(to: db)
        let unreadable = IndexedArchive<Entry>()
        do { _ = try unreadable.open(bad) { [[]] }; preconditionFailure() } catch {}
        do { try unreadable.write(bad, [[]]); preconditionFailure() } catch {}
        let intact = try Data(contentsOf: db)
        precondition(intact == Data("invalid".utf8))
        print("PASS unreadable database cannot be overwritten")
    }
}
