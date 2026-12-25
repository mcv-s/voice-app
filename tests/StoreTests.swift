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
