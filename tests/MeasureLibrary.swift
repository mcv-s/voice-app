import Foundation

/// Build with -O -D ARCHIVE_TESTS, IndexedArchive.swift and ArchiveCommit.swift.
private struct Entry: LibraryRow {
    let id: UUID
    var searchableText: String
}

@main
enum MeasureLibrary {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("queue.json")
        let baseline = dir.appendingPathComponent("baseline.json")
        let body = String(repeating: "A meeting transcript with ordinary words. ", count: 200)
        var entries = (0..<1000).map { Entry(id: UUID(), searchableText: body + "ending \($0)") }
        let input = try JSONEncoder().encode(entries)
        try input.write(to: url)
        let archive = IndexedArchive<Entry>()
        let legacy = ArchiveCommit()
        func clock() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        let t = clock()
        _ = try archive.open(url) { [try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))] }
        print("input bytes",input.count,"migration ms",clock()-t)
        var old = [Double](), new = [Double](), scan = [Double](), sql = [Double]()
        for i in 0..<12 {
            entries[999].searchableText += " edit"
            let start = clock()
            try await legacy.save(baseline, snapshot: { entries }, current: { true })
            let mid = clock()
            try await archive.save(url, snapshot: { [entries] }, current: { true })
            let end = clock()
            let query = "ending " + String(800 + i)
            let found = archive.search(query)
            let read = clock()
            let ids = Set(entries.filter { $0.searchableText.localizedCaseInsensitiveContains(query) }.map(\.id))
            let done = clock()
            precondition(found == ids && ids.count == 1)
            if i != 0 {
                old.append(mid-start)
                new.append(end-mid)
                sql.append(read-end)
                scan.append(done-read)
            }
        }
        let current = try IndexedArchive<Entry>().open(url) { preconditionFailure() }
        precondition(current == [entries])
        print("median ms JSON, SQLite, text scan, indexed search", [old,new,scan,sql].map { $0.sorted()[5] })
        for path in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            print(path.lastPathComponent,try path.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
    }
}
