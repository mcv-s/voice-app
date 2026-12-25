import Foundation
import Combine

/// Append-only revisions avoid replacing another device's library with an empty
/// library after reinstall. Revisions and audio are retained until Recently Deleted is cleared.
struct CloudRecording: Codable, Sendable {
    var transcript: Transcript
    var deleted: Bool
    var modified: Date
    var revision: UUID
    var cleared: Bool?

    func isNewer(than other: CloudRecording) -> Bool {
        if (cleared == true) != (other.cleared == true) { return cleared == true }
        return modified == other.modified ? revision.uuidString > other.revision.uuidString : modified > other.modified
    }

    static func payload(_ transcript: Transcript, deleted: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Payload(transcript: transcript, deleted: deleted))
    }
    private struct Payload: Encodable { var transcript: Transcript; var deleted: Bool }
}

@MainActor
final class ICloudSync: ObservableObject {
    @Published private(set) var status = "Checking iCloud…"
    @Published private(set) var syncing = false
    var onRestore: (([Transcript], [Transcript]) -> Void)?
    private var entries: [UUID: CloudRecording] = [:]
    private let indexWriter = ArchiveCommit()
    private let directory: URL
    private let worker = ICloudFileWorker()
    private let query = NSMetadataQuery()
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var requested = false
    private var suspended = false
    private var discovered: [URL] = []
    private var accountGeneration = 0
    private var stateURL: URL { directory.appendingPathComponent("icloud-state.json") }

    init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: stateURL), let saved = try? JSONDecoder().decode([CloudRecording].self, from: data) {
            for item in saved { entries[item.transcript.id] = item }
        }
    }

    func start() {
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*")
        for name in [NSNotification.Name.NSMetadataQueryDidFinishGathering, NSNotification.Name.NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.query.disableUpdates()
                    self.discovered = self.query.results.compactMap { ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemURLKey) as? URL }
                    self.query.enableUpdates()
                    self.syncNow()
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.accountGeneration += 1
                self.discovered = []; self.query.stop(); self.query.start(); self.syncNow()
            }
        })
        query.start()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncNow() }
        }
        syncNow()
    }

    func committed(_ item: Transcript) {
        guard !suspended, item.unfinished != true, !isRecordingCleared(item.id),
              entries[item.id]?.deleted != true else { return }
        entries[item.id] = CloudRecording(transcript: item, deleted: false, modified: .now, revision: UUID())
        indexWriter.schedule(stateURL, snapshot: { Array(self.entries.values) }) { [weak self] error in
            if let error { self?.status = "Couldn't prepare iCloud backup. " + error.localizedDescription }
            else { self?.syncNow() }
        }
    }

    func update(recordings: [Transcript], deleted: [Transcript]) {
        guard !suspended else { return }
        do {
            var changed = false
            for (items, removed) in [(recordings, false), (deleted, true)] {
                for item in items {
                    guard !isRecordingCleared(item.id) else { continue }
                    if let old = entries[item.id], try CloudRecording.payload(old.transcript, deleted: old.deleted) == CloudRecording.payload(item, deleted: removed) { continue }
                    entries[item.id] = CloudRecording(transcript: item, deleted: removed, modified: Date(), revision: UUID())
                    changed = true
                }
            }
            if changed { try saveState(); syncNow() }
        } catch { status = "Couldn't prepare iCloud backup: " + error.localizedDescription }
    }

    var clearedRecordings: [Transcript] {
        entries.values.filter { $0.cleared == true }.map(\.transcript)
    }

    func isRecordingCleared(_ id: UUID) -> Bool { entries[id]?.cleared == true }
    func recordingDeletionDate(_ id: UUID) -> Date? {
        guard let entry = entries[id], entry.deleted else { return nil }
        return entry.transcript.deletedAt ?? entry.modified
    }

    func clearRecordings(_ recordings: [Transcript]) throws {
        let previous = entries
        for item in recordings where !isRecordingCleared(item.id) {
            let marker = Transcript(id: item.id, text: "", audioFile: item.audioFile, duration: 0)
            entries[item.id] = CloudRecording(transcript: marker, deleted: true, modified: .now, revision: UUID(), cleared: true)
        }
        do { try saveState() }
        catch { entries = previous; throw error }
        syncNow()
    }

    private func saveState() throws {
        indexWriter.cancelPending()
        try JSONEncoder().encode(Array(entries.values)).write(to: stateURL, options: .atomic)
    }

    func reportUploadError(_ message: String) { status = message }

    func syncNow() {
        guard !suspended else { return }
        requested = true
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            // Coalesce live transcript checkpoints, without delaying local saves.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            while self.requested && !self.suspended {
                self.requested = false; self.syncing = true
                let snapshot = Array(self.entries.values)
                let account = self.accountGeneration
                do {
                    let result = try await self.worker.sync(snapshot, directory: self.directory, discovered: self.discovered, accountGeneration: account)
                    guard !self.suspended else { break }
                    guard account == self.accountGeneration else { self.requested = true; continue }
                    var restored = false
                    for incoming in result.entries {
                        if let current = self.entries[incoming.transcript.id], !incoming.isNewer(than: current) { continue }
                        self.entries[incoming.transcript.id] = incoming; restored = true
                    }
                    if restored {
                        try self.saveState()
                        let all = self.entries.values.filter { $0.cleared != true }
                            .sorted { ($0.deleted ? $0.modified : $0.transcript.date) > ($1.deleted ? $1.modified : $1.transcript.date) }
                        self.onRestore?(all.filter { !$0.deleted }.map(\.transcript), all.filter(\.deleted).map(\.transcript))
                    }
                    self.status = result.status
                } catch { self.status = "iCloud needs attention: " + error.localizedDescription + ". Files remain on this device; retry when connected." }
                self.syncing = false
            }
            self.syncing = false; self.task = nil
        }
    }

    func resumeAfterReset() {
        suspended = false
        syncNow()
    }

    /// Reset removes local data only. Never propagate an empty library to iCloud.
    func suspendForReset() async {
        suspended = true; requested = false
        indexWriter.cancelPending()
        await task?.value
        entries = [:]
        status = "Local data reset. Restoring iCloud recordings…"
    }
}

struct CloudSyncResult {
    var entries: [CloudRecording]
    var status: String
}

actor ICloudFileWorker {
    private let manager = FileManager.default
    static let containerIdentifier = "iCloud.com.iscribr.app"
    private var historyDirectory: URL?
    private var historyAccountGeneration = 0
    private var readRevisions: Set<URL> = []
    private var newestRemote: [UUID: CloudRecording] = [:]

    func sync(_ local: [CloudRecording], directory: URL, discovered: [URL], testRoot: URL? = nil,
              accountGeneration: Int = 0) throws -> CloudSyncResult {
        guard let root = testRoot ?? manager.url(forUbiquityContainerIdentifier: Self.containerIdentifier)?.appendingPathComponent("Documents", isDirectory: true) else {
            return CloudSyncResult(entries: [], status: "iCloud unavailable. Turn on iCloud Drive for iScribr in iOS Settings. Files are saved on this device.")
        }
        let records = root.appendingPathComponent("History", isDirectory: true)
        let audio = root.appendingPathComponent("Recordings", isDirectory: true)
        try manager.createDirectory(at: records, withIntermediateDirectories: true)
        try manager.createDirectory(at: audio, withIntermediateDirectories: true)
        var pending = false
        // Query results include files that have not yet materialized on disk.
        let visible = try manager.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        let urls = Set((visible + discovered.filter { $0.path.hasPrefix(records.path + "/") })
            .map(materialURL).filter { $0.pathExtension == "json" })
        // Revision paths are immutable. Keep only each recording's winning
        // revision in memory, and retry unavailable files on the next sync.
        if historyDirectory != records || historyAccountGeneration != accountGeneration || !readRevisions.isSubset(of: urls) {
            historyDirectory = records
            historyAccountGeneration = accountGeneration
            readRevisions = []
            newestRemote = [:]
        }
        for url in urls.subtracting(readRevisions) {
            guard try cloudFileReady(url) else { pending = true; continue }
            let entry = try JSONDecoder().decode(CloudRecording.self, from: read(url))
            readRevisions.insert(url)
            if let old = newestRemote[entry.transcript.id], !entry.isNewer(than: old) { continue }
            newestRemote[entry.transcript.id] = entry
        }
        var latest = newestRemote
        for entry in local {
            if let old = latest[entry.transcript.id], old.cleared == true, !entry.isNewer(than: old) { continue }
            // Each revision has a unique path; concurrent edits never overwrite files.
            let url = records.appendingPathComponent(entry.transcript.id.uuidString + "-" + entry.revision.uuidString + ".json")
            if !urls.contains(url), !cloudFileExists(url) { try write(JSONEncoder().encode(entry), to: url) }
            if let old = latest[entry.transcript.id], !entry.isNewer(than: old) { continue }
            latest[entry.transcript.id] = entry
        }
        // Readable files live beside the lossless JSON revision history in Files.
        let transcripts = root.appendingPathComponent("Transcripts", isDirectory: true)
        try manager.createDirectory(at: transcripts, withIntermediateDirectories: true)
        let retainedAudio = Set(latest.values.filter { $0.cleared != true }.compactMap { $0.transcript.audioFile })
        var clearedAudio = Set<String>()
        let revisionURLs = Dictionary(grouping: urls) { UUID(uuidString: String($0.lastPathComponent.prefix(36))) }
        for entry in latest.values {
            let url = transcripts.appendingPathComponent(entry.transcript.id.uuidString + ".md")
            if entry.cleared == true {
                // The marker is already on disk. Older revisions may arrive later from an offline device.
                let markerName = entry.transcript.id.uuidString + "-" + entry.revision.uuidString + ".json"
                for old in revisionURLs[entry.transcript.id, default: []] where old.lastPathComponent != markerName {
                    try removeCloudFile(old)
                }
                try removeCloudFile(url)
                if let name = entry.transcript.audioFile, name == URL(fileURLWithPath: name).lastPathComponent,
                   !retainedAudio.contains(name) {
                    clearedAudio.insert(name)
                    try removeCloudFile(audio.appendingPathComponent(name))
                    try removeCloudFile(directory.appendingPathComponent("Recordings").appendingPathComponent(name))
                }
                continue
            }
            let data = Data(Self.markdown(entry).utf8)
            if manager.fileExists(atPath: url.path) {
                guard try available(url) else { pending = true; continue }
                if try read(url) != data { try write(data, to: url) }
            } else { try write(data, to: url) }
        }
        // Preserve every closed audio file, including orphaned recovery fragments.
        // Active CAF files must finish closing before being copied to iCloud.
        let active = Set(local.filter { $0.transcript.unfinished == true }.compactMap { $0.transcript.audioFile })
        for folder in ["Recordings", "RecoveredAudioFragments"] {
            let source = directory.appendingPathComponent(folder, isDirectory: true)
            let destination = root.appendingPathComponent(folder, isDirectory: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            if manager.fileExists(atPath: source.path) {
                for url in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey]) {
                    guard !active.contains(url.lastPathComponent),
                          folder != "Recordings" || !clearedAudio.contains(url.lastPathComponent),
                          try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                    let target = destination.appendingPathComponent(url.lastPathComponent)
                    if !discovered.contains(target), !manager.fileExists(atPath: target.path), !manager.fileExists(atPath: destination.appendingPathComponent("." + url.lastPathComponent + ".icloud").path) { try coordinated(target, writing: true) { try self.copyAtomically(from: url, to: $0) } }
                }
            }
            let remote = try manager.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            let known = Set(remote + discovered.filter { $0.deletingLastPathComponent().path == destination.path })
            for url in known where !url.lastPathComponent.hasPrefix(".") {
                guard folder != "Recordings" || !clearedAudio.contains(url.lastPathComponent) else { continue }
                let target = source.appendingPathComponent(url.lastPathComponent)
                guard !manager.fileExists(atPath: target.path) else { continue }
                guard try available(url) else { pending = true; continue }
                try manager.createDirectory(at: source, withIntermediateDirectories: true)
                try coordinated(url, writing: false) { try self.copyAtomically(from: $0, to: target) }
            }
        }
        for entry in latest.values where entry.cleared != true {
            if let name = entry.transcript.audioFile, name == URL(fileURLWithPath: name).lastPathComponent,
               !manager.fileExists(atPath: directory.appendingPathComponent("Recordings").appendingPathComponent(name).path) { pending = true }
        }
        // A file in the ubiquitous directory is queued, not necessarily uploaded.
        if testRoot == nil, let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey, .ubiquitousItemDownloadingErrorKey]) {
            for case let url as URL in enumerator where !url.lastPathComponent.hasPrefix(".") {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey, .ubiquitousItemDownloadingErrorKey])
                if let error = values.ubiquitousItemUploadingError ?? values.ubiquitousItemDownloadingError { throw error }
                if values.isRegularFile == true && values.ubiquitousItemIsUploaded != true { pending = true }
            }
        }
        let activeRecording = !active.isEmpty
        return CloudSyncResult(entries: Array(latest.values), status: pending ? "iCloud transfer pending. Keep iCloud Drive enabled and wait for uploads before uninstalling." : activeRecording ? "Saved transcripts synced. Audio uploads after recording stops." : "Synced · iCloud Drive → iScribr")
    }

    static func markdown(_ entry: CloudRecording) -> String {
        let item = entry.transcript
        var lines = ["# " + item.title, "", "Recorded: " + ISO8601DateFormatter().string(from: item.date), "Duration: \(item.duration) seconds", "Recording ID: " + item.id.uuidString]
        if let audio = item.audioFile { lines.append("Audio: ../Recordings/" + audio) }
        if entry.deleted { lines.append("Status: Recently deleted (recoverable in iScribr)") }
        if item.unfinished == true { lines.append("Status: Recording in progress; audio has not finished uploading") }
        if let summary = item.summary { lines += ["", "## Summary", "", summary] }
        lines += ["", "## Transcript", "", item.text]
        if let original = item.originalText { lines += ["", "## Original transcript", "", original] }
        return lines.joined(separator: "\n") + "\n"
    }

    // A cancelled/interrupted transfer must never leave a partial final file that
    // subsequent syncs would mistake for the complete immutable recording.
    private func copyAtomically(from source: URL, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".transfer-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staging)
        try manager.moveItem(at: staging, to: destination)
    }

    private func available(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values.isUbiquitousItem == true && values.ubiquitousItemDownloadingStatus != .current {
            try manager.startDownloadingUbiquitousItem(at: url)
            return false
        }
        return true
    }

    private func read(_ url: URL) throws -> Data {
        var data = Data()
        try coordinated(url, writing: false) { data = try Data(contentsOf: $0) }
        return data
    }
    private func write(_ data: Data, to url: URL) throws {
        try coordinated(url, writing: true) { try data.write(to: $0, options: .atomic) }
    }
    private func coordinated(_ url: URL, writing: Bool, action: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var operationError: Error?
        let accessor: (URL) -> Void = { path in do { try action(path) } catch { operationError = error } }
        let coordinator = NSFileCoordinator()
        if writing { coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor) }
        else { coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor) }
        if let error = operationError ?? coordinationError { throw error }
    }
}

/// Uploads have their own history. A tombstone carries no original or transcript.
struct CloudUploadRevision: Codable, Sendable {
    let id: UUID
    let file: String
    let payload: Data?
    let modified: Date
    let revision: UUID
    let restoredDeletion: Date?
    var trashPayload: Data?
    var cleared: Bool?

    private var deletionEpoch: Date { payload == nil ? modified : restoredDeletion ?? .distantPast }

    func supersedes(_ other: Self) -> Bool {
        if (cleared == true) != (other.cleared == true) { return cleared == true }
        // Compare deletion history before clocks. A device editing an older
        // copy cannot undo a deletion or replace a newer, explicit restore.
        if deletionEpoch != other.deletionEpoch { return deletionEpoch > other.deletionEpoch }
        if (payload == nil) != (other.payload == nil) { return payload != nil }
        return modified == other.modified ? revision.uuidString > other.revision.uuidString : modified > other.modified
    }
}

extension ICloudFileWorker {
    func syncUploads(_ local: [CloudUploadRevision], directory: URL,
                     testRoot: URL? = nil) throws -> [CloudUploadRevision] {
        guard let root = testRoot ?? manager.url(forUbiquityContainerIdentifier: Self.containerIdentifier)?
            .appendingPathComponent("Documents", isDirectory: true) else { return [] }
        let records = root.appendingPathComponent("Upload History", isDirectory: true)
        let media = root.appendingPathComponent("Uploads", isDirectory: true)
        for folder in [records, media, directory] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var remote: [UUID: [(URL, CloudUploadRevision)]] = [:]
        var pending = Set<UUID>()
        for listed in try manager.contentsOfDirectory(at: records, includingPropertiesForKeys: nil) {
            let url = materialURL(listed)
            guard url.pathExtension == "json",
                  let id = UUID(uuidString: String(url.lastPathComponent.prefix(36))) else { continue }
            guard try cloudFileReady(url) else { pending.insert(id); continue }
            let entry = try JSONDecoder().decode(CloudUploadRevision.self, from: read(url))
            guard entry.id == id, safeUploadName(entry) else { continue }
            remote[id, default: []].append((url, entry))
        }
        let localByID = Dictionary(uniqueKeysWithValues: local.filter(safeUploadName).map { ($0.id, $0) })
        var merged: [CloudUploadRevision] = []
        for id in Set(remote.keys).union(localByID.keys).subtracting(pending) {
            let revisions = remote[id, default: []]
            guard let winner = (revisions.map(\.1) + [localByID[id]].compactMap { $0 }).reduce(nil as CloudUploadRevision?, {
                if let current = $0, !$1.supersedes(current) { return current }
                return $1
            }) else { continue }
            let cloudFile = media.appendingPathComponent(winner.file)
            let localFile = directory.appendingPathComponent(winner.file)
            if winner.payload != nil || winner.trashPayload != nil {
                if !cloudFileExists(cloudFile), manager.fileExists(atPath: localFile.path) {
                    try coordinated(cloudFile, writing: true) { target in
                        if !self.cloudFileExists(target) { try self.copyAtomically(from: localFile, to: target) }
                    }
                }
                guard cloudFileExists(cloudFile) else { continue }
                if !manager.fileExists(atPath: localFile.path) {
                    guard try cloudFileReady(cloudFile) else { continue }
                    try coordinated(cloudFile, writing: false) { source in
                        if !self.manager.fileExists(atPath: localFile.path) { try self.copyAtomically(from: source, to: localFile) }
                    }
                }
            }
            let url = records.appendingPathComponent(id.uuidString + "-" + winner.revision.uuidString + ".json")
            if !cloudFileExists(url) { try write(JSONEncoder().encode(winner), to: url) }
            if winner.payload == nil && winner.trashPayload == nil {
                // Publish the deletion before purging older metadata and media.
                for file in Set(revisions.map { $0.1.file } + [winner.file]) {
                    try removeCloudFile(media.appendingPathComponent(file))
                }
                if winner.cleared == true { try removeCloudFile(localFile) }
                for (old, entry) in revisions where (entry.payload != nil || entry.trashPayload != nil) && winner.supersedes(entry) {
                    try removeCloudFile(old)
                }
            }
            merged.append(winner)
        }
        return merged
    }

    private func safeUploadName(_ entry: CloudUploadRevision) -> Bool {
        let file = entry.file
        return file == URL(fileURLWithPath: file).lastPathComponent &&
            (file == entry.id.uuidString || file.hasPrefix(entry.id.uuidString + "."))
    }

    private func materialURL(_ listed: URL) -> URL {
        let name = listed.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return listed }
        return listed.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7)))
    }

    private func cloudFileExists(_ url: URL) -> Bool {
        manager.fileExists(atPath: url.path) ||
            manager.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud").path)
    }

    private func cloudFileReady(_ url: URL) throws -> Bool {
        guard manager.fileExists(atPath: url.path) else {
            if cloudFileExists(url) { try manager.startDownloadingUbiquitousItem(at: url) }
            return false
        }
        return try available(url)
    }

    private func removeCloudFile(_ url: URL) throws {
        guard cloudFileExists(url) else { return }
        var coordinationError: NSError?
        var removalError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordinationError) { target in
            do { try manager.removeItem(at: target) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
            catch { removalError = error }
        }
        if let error = removalError ?? coordinationError { throw error }
    }
}
