import Foundation
import SQLite3

protocol LibraryRow: Identifiable, Codable, Equatable, Sendable where ID == UUID {
    var searchableText: String { get }
}

/// One owner per local archive. Group zero is the active list, followed by
/// deletion batches. Ordering and undo boundaries live in one small ID list.
/// Audio, checkpoints and the interchange format remain independent.
@MainActor
final class IndexedArchive<Row: LibraryRow> {
    private var db: LibraryDatabase?
    private var previous: [UUID: Row] = [:]
    private var order: [[UUID]] = []
    private var revision: UInt64 = 0
    private var protected = false
    private var searchCache: (String, Set<UUID>)?
    #if DEBUG
    private var injected = false
    #endif

    func invalidate() { revision &+= 1; searchCache = nil }
    func protectUnreadableArchive() { protected = true; invalidate() }
    func requireWritable() throws { if protected { throw CocoaError(.fileReadCorruptFile) } }
    /// Close WAL handles before removing the local directory. If the reset
    /// fails partway through, reopen on relaunch before accepting any writes.
    func beginReset() { protectUnreadableArchive(); db = nil }
    func didReset() { invalidate(); db = nil; previous = [:]; order = []; protected = false }

    /// Never replace an unreadable database with legacy content. Migration
    /// happens in a private sibling, with a decoded round trip before promotion.
    func open(_ legacy: URL, migrate: () throws -> [[Row]]) throws -> [[Row]] {
        try requireWritable()
        do {
            let url = legacy.appendingPathExtension("sqlite3")
            let marker = url.appendingPathExtension("activated")
            if !FileManager.default.fileExists(atPath: url.path) {
                guard !FileManager.default.fileExists(atPath: marker.path) else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                let groups = try migrate()
                let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).migrating")
                defer { try? FileManager.default.removeItem(at: temp) }
                try Self.seed(groups, at: temp)
                #if os(iOS)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                       ofItemAtPath: temp.path)
                #endif
                try FileManager.default.moveItem(at: temp, to: url)
            }
            let connection = try LibraryDatabase(url, create: false)
            let groups = try Self.load(connection)
            let snapshot = try Self.prepare(groups, previous: [:], encoding: false)
            if !FileManager.default.fileExists(atPath: marker.path) {
                try Data("1".utf8).write(to: marker, options: .atomic)
            }
            order = snapshot.layout
            previous = snapshot.rows
            db = connection
            return groups
        } catch {
            protectUnreadableArchive()
            throw error
        }
    }

    private static func seed(_ groups: [[Row]], at url: URL) throws {
        let db = try LibraryDatabase(url, create: true)
        let plan = try prepare(groups, previous: [:])
        try db.commit(plan.changes, removing: [], order: JSONEncoder().encode(plan.layout), fail: false)
        guard try load(db) == groups else { throw CocoaError(.fileReadCorruptFile) }
    }

    private static func load(_ db: LibraryDatabase) throws -> [[Row]] {
        let layout = try JSONDecoder().decode([[UUID]].self, from: db.layout())
        let ids = layout.flatMap { $0 }
        guard !layout.isEmpty, Set(ids).count == ids.count, try db.count() == ids.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Bound temporary payloads to one row even for a very large queue.
        let decoder = JSONDecoder()
        decoder.userInfo[CodingUserInfoKey(rawValue: "iscribr.library.timing")!] = true
        return try layout.map { group in
            try group.map { id in
                let row = try decoder.decode(Row.self, from: db.payload(id))
                guard row.id == id else { throw CocoaError(.fileReadCorruptFile) }
                return row
            }
        }
    }

    private struct Plan: Sendable {
        var rows: [UUID: Row] = [:]
        var layout: [[UUID]] = []
        var changes: [LibraryDatabase.Change] = []
    }

    nonisolated private static func prepare(_ groups: [[Row]], previous: [UUID: Row], encoding: Bool = true) throws -> Plan {
        guard !groups.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        var plan = Plan()
        let encoder = JSONEncoder()
        encoder.userInfo[CodingUserInfoKey(rawValue: "iscribr.library.timing")!] = true
        for group in groups {
            plan.layout.append(group.map(\.id))
            for row in group {
                guard plan.rows.updateValue(row, forKey: row.id) == nil else { throw CocoaError(.fileReadCorruptFile) }
                if encoding && previous[row.id] != row {
                    plan.changes.append(.init(id: row.id, data: try encoder.encode(row), text: LibraryDatabase.fold(row.searchableText)))
                }
            }
        }
        return plan
    }

    private func commit(_ url: URL, _ plan: Plan, fail: Bool = false) throws {
        try requireWritable()
        let start = ProcessInfo.processInfo.systemUptime
        if db == nil {
            // A new empty store can be needed after the explicit local reset.
            _ = try open(url) { plan.layout.map { _ in [] } }
        }
        guard let db else { throw CocoaError(.fileWriteUnknown) }
        let layout = order == plan.layout ? nil : try JSONEncoder().encode(plan.layout)
        let removed = previous.keys.filter { plan.rows[$0] == nil }
        if layout != nil || !removed.isEmpty || !plan.changes.isEmpty || fail {
            try db.commit(plan.changes, removing: removed, order: layout, fail: fail)
        }
        order = plan.layout
        previous = plan.rows
        invalidate()
        if ProcessInfo.processInfo.arguments.contains("--trace-transcription") {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            print("Local transaction changed=\(plan.changes.count) removed=\(removed.count) seconds=\(elapsed)")
        }
    }

    func write(_ url: URL, _ groups: [[Row]]) throws {
        invalidate()
        try requireWritable()
        try commit(url, Self.prepare(groups, previous: previous))
    }

    func save(_ url: URL, snapshot: () throws -> [[Row]], finalizing: Bool = false,
              current: () -> Bool) async throws {
        while current() {
            try requireWritable()
            try Task.checkCancellation()
            let token = revision
            let groups = try snapshot()
            let base = previous
            let plan = try await Task.detached(priority: .userInitiated) {
                try Self.prepare(groups, previous: base)
            }.value
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            if revision != token { continue }
            var fail = false
            #if DEBUG
            if finalizing && !injected && ProcessInfo.processInfo.arguments.contains("--fail-final-save-once") {
                fail = true
                injected = true
            }
            #endif
            try commit(url, plan, fail: fail)
            return
        }
        throw CancellationError()
    }

    func edit(_ url: URL, snapshot: @escaping () -> [[Row]], current: @escaping () -> Bool,
              committed: @escaping () -> Void, failure: @escaping (Error) -> Void) -> Task<Bool, Never> {
        invalidate()
        return Task {
            do {
                try await save(url, snapshot: snapshot, current: current)
                guard current() else { return false }
                committed()
                return true
            } catch is CancellationError { return false }
            catch { failure(error); return false }
        }
    }

    func search(_ query: String) -> Set<UUID>? {
        guard !query.isEmpty, let db else { return nil }
        let term = LibraryDatabase.fold(query)
        if let cache = searchCache, cache.0 == term { return cache.1 }
        guard let ids = try? db.search(term) else { return nil }
        searchCache = (term, ids)
        return ids
    }
}

private final class LibraryDatabase {
    struct Change: Sendable { let id: UUID; let data: Data; let text: String }
    private let handle: OpaquePointer
    private var fullText = false
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    init(_ url: URL, create: Bool) throws {
        var pointer: OpaquePointer?
        let mode = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &pointer, mode, nil) == SQLITE_OK, let pointer else {
            sqlite3_close(pointer)
            throw CocoaError(.fileReadUnknown)
        }
        handle = pointer
        try run("PRAGMA synchronous=FULL")
        if create {
            try run("CREATE TABLE items(item INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, data BLOB NOT NULL, search TEXT NOT NULL)")
            try run("CREATE TABLE layout(id INTEGER PRIMARY KEY CHECK(id=1), data BLOB NOT NULL)")
            // Older SQLite builds can still serve exact substring queries.
            // Keep the text in items. The index only needs document IDs for
            // substring lookup, not a third copy of every transcript or offsets.
            try? run("CREATE VIRTUAL TABLE terms USING fts5(search, content='items', content_rowid='item', tokenize='trigram', detail=none)")
            try run("PRAGMA user_version=1")
        } else {
            guard try integer("PRAGMA user_version") == 1 else { throw CocoaError(.fileReadCorruptFile) }
            try query("PRAGMA journal_mode=WAL") { stmt in
                guard sqlite3_step(stmt) == SQLITE_ROW, let mode = sqlite3_column_text(stmt, 0),
                      String(cString: mode).lowercased() == "wal" else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        fullText = try integer("SELECT count(*) FROM sqlite_master WHERE name='terms'") == 1
    }

    deinit { sqlite3_close(handle) }

    private func error() -> Error {
        NSError(domain: "iScribr.SQLite", code: Int(sqlite3_errcode(handle)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
    }

    private func run(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func query<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error() }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func bind(_ text: String, _ index: Int32, _ stmt: OpaquePointer) throws {
        guard sqlite3_bind_text(stmt, index, text, Int32(text.utf8.count), copy) == SQLITE_OK else { throw error() }
    }

    private func bind(_ data: Data, _ index: Int32, _ stmt: OpaquePointer) throws {
        let status = data.withUnsafeBytes { sqlite3_bind_blob64(stmt, index, $0.baseAddress, UInt64(data.count), copy) }
        guard status == SQLITE_OK else { throw error() }
    }

    private func integer(_ sql: String) throws -> Int {
        try query(sql) { s in
            guard sqlite3_step(s) == SQLITE_ROW else { throw error() }
            return Int(sqlite3_column_int64(s, 0))
        }
    }

    func count() throws -> Int { try integer("SELECT count(*) FROM items") }
    func layout() throws -> Data { try read("SELECT data FROM layout WHERE id=1") }
    func payload(_ id: UUID) throws -> Data { try read("SELECT data FROM items WHERE id=?", id) }

    private func read(_ sql: String, _ id: UUID? = nil) throws -> Data {
        try query(sql) { stmt in
            if let id { try bind(id.uuidString, 1, stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
    }

    func search(_ term: String) throws -> Set<UUID> {
        // LIKE can use a detail-free trigram index. Wildcards and embedded
        // NUL must retain their literal meaning, so use instr for those.
        let indexed = fullText && term.count >= 3 && term.utf8.count < 4096 &&
            !term.contains("\0") && !term.contains("%") && !term.contains("_")
        let sql = indexed ? "SELECT id FROM items JOIN terms ON terms.rowid=items.rowid WHERE terms.search LIKE ?" :
            "SELECT id FROM items WHERE instr(search,?)>0"
        return try query(sql) { stmt in
            try bind(indexed ? "%" + term + "%" : term, 1, stmt)
            var ids = Set<UUID>()
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_DONE: return ids
                case SQLITE_ROW:
                    guard let text = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: text)) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    ids.insert(id)
                default: throw error()
                }
            }
        }
    }

    func commit(_ changes: [Change], removing: [UUID], order: Data?, fail: Bool) throws {
        try run("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? run("ROLLBACK") } }
        func execute(_ sql: String, id: UUID) throws {
            try query(sql) { s in
                try bind(id.uuidString, 1, s)
                guard sqlite3_step(s) == SQLITE_DONE else { throw error() }
            }
        }
        for id in removing + changes.map(\.id) {
            if fullText { try execute("DELETE FROM terms WHERE rowid=(SELECT rowid FROM items WHERE id=?)", id: id) }
        }
        for id in removing { try execute("DELETE FROM items WHERE id=?", id: id) }
        for change in changes {
            try query("INSERT INTO items(id,data,search) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data, search=excluded.search") { s in
                try bind(change.id.uuidString, 1, s)
                try bind(change.data, 2, s)
                try bind(change.text, 3, s)
                guard sqlite3_step(s) == SQLITE_DONE else { throw error() }
            }
            if fullText { try execute("INSERT INTO terms(rowid,search) SELECT rowid,search FROM items WHERE id=?", id: change.id) }
        }
        if let order {
            try query("INSERT OR REPLACE INTO layout VALUES(1,?)") { s in
                try bind(order, 1, s)
                guard sqlite3_step(s) == SQLITE_DONE else { throw error() }
            }
        }
        if fail { throw CocoaError(.fileWriteOutOfSpace) }
        try run("COMMIT")
        committed = true
    }
}

#if !ARCHIVE_TESTS
extension Transcript: LibraryRow {
    var searchableText: String { (generatedTitle ?? "") + "\n" + text }
}

extension UploadJob: LibraryRow {
    var searchableText: String { name + "\n" + (transcript?.text ?? "") }
}
#endif
