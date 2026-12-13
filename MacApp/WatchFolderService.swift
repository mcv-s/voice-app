import AppKit
import Combine
import CryptoKit
import UniformTypeIdentifiers

struct WatchedFolder: Identifiable, Codable {
    var id = UUID()
    var path: String
    var bookmark: Data
    var enabled = true
    var model: CaptionModel = .whisperSmall
    var formats: Set<ExportFormat> = [.txt]
    var zip = false
    var processed: [String: String] = [:]
}
private struct WatchExportReceipt: Codable {
    var outputs: [String]
    var formats: Set<ExportFormat>
    var zip: Bool
    var complete = false
}
private struct WatchArchive: Codable {
    var folders: [WatchedFolder]
    var receipts: [String: WatchExportReceipt]
}
private struct WatchCandidate: Sendable {
    var url: URL
    var fingerprint: String
    var modified: Date
}

@MainActor
final class WatchFolderService: ObservableObject {
    @Published private(set) var folders: [WatchedFolder] = []
    @Published private(set) var status: [UUID: String] = [:]
    @Published var issue: String?
    private weak var store: MacStore?
    private var receipts: [String: WatchExportReceipt] = [:]
    private var stable: [String: (String, Date)] = [:]
    private var scoped: [UUID: URL] = [:]
    private var sources: [UUID: DispatchSourceFileSystemObject] = [:]
    private var timer: Task<Void, Never>?
    private var scanning = false
    private var exportTasks = Set<UUID>()
    private let archive = AppStoragePaths.directory.appendingPathComponent("watch-folders.json")
    init(store: MacStore) {
        self.store = store
        if let data = try? Data(contentsOf: archive), let saved = try? JSONDecoder().decode(WatchArchive.self, from: data) { folders = saved.folders; receipts = saved.receipts }
    }
    private func save() throws { try JSONEncoder().encode(WatchArchive(folders: folders, receipts: receipts)).write(to: archive, options: .atomic) }
    func start() {
        stop()
        for rule in folders where rule.enabled { observe(rule) }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scan()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
        for item in store?.uploads ?? [] where item.watch != nil && item.job.status == .complete && item.exported.isEmpty {
            Task { [weak store] in await store?.exportWatched(item.id) }
        }
    }
    func stop() {
        timer?.cancel(); timer = nil
        for source in sources.values { source.cancel() }; sources = [:]
        for url in scoped.values { url.stopAccessingSecurityScopedResource() }; scoped = [:]
    }
    private func resolve(_ rule: WatchedFolder) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: rule.bookmark, options: [.withSecurityScope, .withoutUI], bookmarkDataIsStale: &stale)
        if stale, let index = folders.firstIndex(where: { $0.id == rule.id }) {
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            folders[index].bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            folders[index].path = url.path; try save()
        }
        return url
    }
    private func observe(_ rule: WatchedFolder) {
        do {
            let url = try resolve(rule)
            let access = url.startAccessingSecurityScopedResource()
            if access { scoped[rule.id] = url }
            let descriptor = open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { throw CaptionError.message("Folder unavailable. Choose it again to restore access.") }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in Task { @MainActor in await self?.scan() } }
            source.setCancelHandler { close(descriptor) }; source.resume(); sources[rule.id] = source
            status[rule.id] = "Watching for new media"
        } catch { status[rule.id] = error.localizedDescription }
    }
    func chooseFolder(processExisting: Bool) {
        let panel = NSOpenPanel(); panel.title = "Watch a folder"; panel.prompt = "Watch Folder"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in do { try await self?.add(url, processExisting: processExisting) } catch { self?.issue = error.localizedDescription } }
        }
    }
    func add(_ url: URL, processExisting: Bool) async throws {
        guard !folders.contains(where: { URL(fileURLWithPath: $0.path).standardizedFileURL == url.standardizedFileURL }) else { throw CaptionError.message("This folder is already watched.") }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        var rule = WatchedFolder(path: url.path, bookmark: try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil), model: UploadPreferences.model)
        if !processExisting { rule.processed = Dictionary(uniqueKeysWithValues: try await Self.candidates(in: url).map { ($0.url.lastPathComponent, $0.fingerprint) }) }
        folders.append(rule); try save(); start()
    }
    func update(_ rule: WatchedFolder) {
        guard let index = folders.firstIndex(where: { $0.id == rule.id }), !rule.formats.isEmpty else { return }
        folders[index] = rule
        do { try save(); start() } catch { issue = error.localizedDescription }
    }
    func remove(_ id: UUID) {
        folders.removeAll { $0.id == id }
        do { try save(); start() } catch { issue = error.localizedDescription }
    }
    func reveal(_ id: UUID) {
        guard let rule = folders.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: rule.path)
    }
    func resetExport(_ id: UUID) {
        receipts.removeValue(forKey: id.uuidString)
        do { try save() } catch { issue = error.localizedDescription }
    }
    func scan() async {
        guard !scanning, let store else { return }; scanning = true; defer { scanning = false }
        for rule in folders where rule.enabled {
            do {
                let url = try resolve(rule)
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                for file in try await Self.candidates(in: url) {
                    guard let index = folders.firstIndex(where: { $0.id == rule.id }), folders[index].enabled else { break }
                    let name = file.url.lastPathComponent
                    guard folders[index].processed[name] != file.fingerprint else { continue }
                    let key = rule.id.uuidString + ":" + name
                    if let prior = stable[key], prior.0 == file.fingerprint, Date().timeIntervalSince(prior.1) >= 2, Date().timeIntervalSince(file.modified) >= 2 {
                        let ids = await store.importFiles([file.url], enqueue: true, model: rule.model, watch: WatchOrigin(folderID: rule.id, filename: name, fingerprint: file.fingerprint))
                        if !ids.isEmpty, let current = folders.firstIndex(where: { $0.id == rule.id }) {
                            folders[current].processed[name] = file.fingerprint; try save(); stable.removeValue(forKey: key)
                            status[rule.id] = "Added " + name
                        }
                    } else if stable[key]?.0 != file.fingerprint { stable[key] = (file.fingerprint, Date()) }
                }
            } catch { status[rule.id] = error.localizedDescription }
        }
    }
    private nonisolated static func candidates(in directory: URL) async throws -> [WatchCandidate] {
        try await Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]).compactMap { url in
                guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audio) || type.conforms(to: .movie) else { return nil }
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size > 0, let modified = values.contentModificationDate else { return nil }
                return WatchCandidate(url: url, fingerprint: "\(size):\(modified.timeIntervalSince1970)", modified: modified)
            }
        }.value
    }
    func export(_ upload: MacUpload) async throws -> [URL] {
        guard !exportTasks.contains(upload.id) else { return [] }
        exportTasks.insert(upload.id); defer { exportTasks.remove(upload.id) }
        guard let origin = upload.watch, let rule = folders.first(where: { $0.id == origin.folderID }), let transcript = upload.job.transcript else { throw CaptionError.message("The watch folder is no longer configured. Export this transcript manually.") }
        let folder = try resolve(rule)
        let access = folder.startAccessingSecurityScopedResource(); defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let formats = rule.formats.filter { !$0.isMedia }
        guard !formats.isEmpty else { throw CaptionError.message("Choose a transcript format for this watched folder.") }
        let zip = rule.zip && formats.count > 1
        let key = upload.id.uuidString
        if receipts[key] == nil {
            let basename = URL(fileURLWithPath: origin.filename).deletingPathExtension().lastPathComponent
            let extensions = zip ? ["zip"] : ExportFormat.allCases.filter { formats.contains($0) }.map(\.rawValue)
            let reserved = Set(receipts.values.flatMap(\.outputs))
            var number = 1, paths: [String] = []
            repeat {
                let stem = basename + (number == 1 ? "" : " (\(number))")
                paths = extensions.map { folder.appendingPathComponent(stem).appendingPathExtension($0).path }
                number += 1
            } while paths.contains(where: { FileManager.default.fileExists(atPath: $0) || reserved.contains($0) })
            receipts[key] = WatchExportReceipt(outputs: paths, formats: Set(formats), zip: zip); try save()
        }
        guard let receipt = receipts[key] else { throw CaptionError.message("Couldn't reserve the output filenames.") }
        let destinations = receipt.outputs.map { folder.appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent) }
        if destinations.map(\.path) != receipt.outputs { receipts[key]?.outputs = destinations.map(\.path); try save() }
        if receipt.complete { return destinations }
        let files = try await ExportBuilder().build(sources: [ExportSource(transcript: transcript, audio: nil)], formats: receipt.formats, zip: receipt.zip)
        guard files.count == destinations.count else { throw CaptionError.message("Watch-folder formats changed during export. Export this file manually.") }
        for (file, destination) in zipPairs(files, destinations) {
            if FileManager.default.fileExists(atPath: destination.path) {
                guard try await Self.sameContents(file, destination) else { throw CaptionError.message("An output file was changed outside iScribr. It was kept: " + destination.lastPathComponent) }
            } else { try FileManager.default.copyItem(at: file, to: destination) }
        }
        receipts[key]?.complete = true; try save(); status[rule.id] = "Saved " + destinations.map(\.lastPathComponent).joined(separator: ", ")
        return destinations
    }
    private func zipPairs(_ a: [URL], _ b: [URL]) -> [(URL, URL)] { Array(Swift.zip(a, b)) }
    private nonisolated static func sameContents(_ first: URL, _ second: URL) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            func hash(_ url: URL) throws -> SHA256.Digest {
                let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }; var sha = SHA256()
                while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { sha.update(data: data) }
                return sha.finalize()
            }
            return try hash(first) == hash(second)
        }.value
    }
}
