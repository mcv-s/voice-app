import Foundation

enum UploadPreferences {
    static let defaultModel: CaptionModel = .zipformerKroko
    static var model: CaptionModel { CaptionModel(rawValue: UserDefaults.standard.string(forKey: "uploadModel") ?? "") ?? defaultModel }
    static func migrateDefault() {
        guard !UserDefaults.standard.bool(forKey: "uploadDefaultWhisperSmallV1") else { return }
        if UserDefaults.standard.string(forKey: "uploadModel") == nil {
            UserDefaults.standard.set(defaultModel.rawValue, forKey: "uploadModel")
        }
        UserDefaults.standard.set(true, forKey: "uploadDefaultWhisperSmallV1")
    }
}

enum UploadStatus: String, Codable {
    case ready, queued, transcribing, paused, complete, failed
    var canPauseOrResume: Bool { self == .queued || self == .transcribing || self == .paused }
    var label: String {
        switch self {
        case .ready: return "Ready to transcribe"
        case .paused: return "Paused"
        case .queued: return "Queued"
        case .transcribing: return "Transcribing"
        case .complete: return "Ready to review"
        case .failed: return "Needs attention"
        }
    }
}
struct UploadJob: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var file: String
    var date = Date()
    var model: CaptionModel
    var status: UploadStatus = .ready
    var progress = 0.0
    var message: String?
    var transcript: Transcript?
    var savedNoteID: UUID?
    var duration = 0.0
    var importToken: String?
    var downloadSharedModel: Bool?
    var showSharedUntil: Date?
    var deletedAt: Date?
}
struct FileTranscription: Sendable {
    var text: String
    var cues: [TranscriptCue]
    var duration: Double
}

struct UploadImportRequest: Identifiable {
    let id = UUID()
    var batch: Bool
}

/// Persists each device's observed iCloud revisions alongside its local upload queue.
@MainActor
final class UploadCloudSync {
    private let directory: URL
    private let worker = ICloudFileWorker()
    private var entries: [UUID: CloudUploadRevision] = [:]
    private let indexWriter = ArchiveCommit()
    private var encoding: [UUID: UUID] = [:]
    private var indexed: [UUID: (revision: UUID, deleted: Bool, snapshot: UploadJob)] = [:]
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var pending = false
    private var suspended = false
    private var index: URL { directory.appendingPathComponent("icloud-uploads.json") }
    var restore: (([UploadJob], [UploadJob], Set<UUID>, Set<UUID>) -> Bool)?
    var onError: ((String) -> Void)?

    init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: index),
           let saved = try? JSONDecoder().decode([CloudUploadRevision].self, from: data) {
            for entry in saved { entries[entry.id] = entry }
        }
    }

    func start() {
        guard timer == nil else { sync(); return }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sync() }
        }
        sync()
    }

    func update(_ uploads: [UploadJob], deleted: [UploadJob], restoring: Set<UUID> = [], deferredIndex: Bool = false) {
        guard !suspended else { return }
        for item in uploads { encoding[item.id] = nil }
        for item in deleted { encoding[item.id] = nil }
        if deferredIndex, uploads.count == 1, let job = uploads.first, deleted.isEmpty, restoring.isEmpty {
            let token = UUID()
            encoding[job.id] = token
            Task { [weak self] in
                let payload = await Self.encode(job)
                guard let self, !self.suspended, self.encoding[job.id] == token else { return }
                self.encoding[job.id] = nil
                switch payload {
                case .success(let data):
                    self.merge([job], deleted: [], restoring: [], prepared: data)
                case .failure(let error):
                    self.onError?("Couldn’t prepare uploads for iCloud. " + error.localizedDescription)
                }
            }
            return
        }
        merge(uploads, deleted: deleted, restoring: restoring, prepared: nil)
    }

    private nonisolated static func encode(_ job: UploadJob) async -> Result<Data, Error> {
        Result {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(job.cloudSnapshot)
        }
    }

    private func merge(_ uploads: [UploadJob], deleted: [UploadJob], restoring: Set<UUID>, prepared: Data?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            var changed = false
            let activeIDs = Set(uploads.map(\.id))
            for (items, removed) in [(uploads, false), (deleted.filter { !activeIDs.contains($0.id) }, true)] {
                for item in items {
                    let previous = entries[item.id]
                    guard previous?.cleared != true else { continue }
                    if !removed, let previous, previous.payload == nil, !restoring.contains(item.id) { continue }
                    let snapshot = item.cloudSnapshot
                    if let previous, let last = indexed[item.id], last.revision == previous.revision,
                       last.deleted == removed, last.snapshot == snapshot { continue }
                    let data = try prepared ?? encoder.encode(snapshot)
                    let payload = removed ? nil : data
                    let trashPayload = removed ? data : nil
                    if let previous, previous.payload == payload, previous.trashPayload == trashPayload {
                        indexed[item.id] = (previous.revision, removed, snapshot)
                        continue
                    }
                    // Explicit undo sees a tombstone locally. An offline edit to a
                    // live job still loses to a deletion it hasn't observed.
                    let restored = previous?.payload == nil ? previous?.modified : previous?.restoredDeletion
                    let modified = max(Date(), (previous?.modified ?? .distantPast).addingTimeInterval(0.001))
                    entries[item.id] = CloudUploadRevision(id: item.id, file: item.file, payload: payload,
                                                          modified: modified, revision: UUID(), restoredDeletion: restored,
                                                          trashPayload: trashPayload)
                    if let entry = entries[item.id] { indexed[item.id] = (entry.revision, removed, snapshot) }
                    changed = true
                }
            }
            guard changed else { return }
            if prepared != nil {
                indexWriter.schedule(index, snapshot: { Array(self.entries.values) }) { [weak self] error in
                    if let error { self?.onError?("Couldn’t prepare uploads for iCloud. " + error.localizedDescription) }
                    else { self?.sync() }
                }
            } else { try save(); sync() }
        } catch { onError?("Couldn’t prepare uploads for iCloud: " + error.localizedDescription) }
    }

    func deletionDate(_ id: UUID) -> Date? {
        guard let entry = entries[id], entry.payload == nil else { return nil }
        return entry.modified
    }

    var clearedUploads: [CloudUploadRevision] { entries.values.filter { $0.cleared == true } }

    func clear(_ uploads: [UploadJob]) throws {
        let previous = entries
        for job in uploads {
            encoding[job.id] = nil
            indexed[job.id] = nil
            let modified = max(Date(), (entries[job.id]?.modified ?? .distantPast).addingTimeInterval(0.001))
            entries[job.id] = CloudUploadRevision(id: job.id, file: job.file, payload: nil, modified: modified,
                                                 revision: UUID(), restoredDeletion: nil, cleared: true)
        }
        do { try save() }
        catch { entries = previous; throw error }
        sync()
    }

    func suspendForReset() async {
        suspended = true
        encoding.removeAll()
        indexWriter.cancelPending()
        pending = false
        await task?.value
        entries.removeAll()
        indexed.removeAll()
    }

    func resumeAfterReset() {
        suspended = false
        sync()
    }

    private func save() throws {
        indexWriter.cancelPending()
        try JSONEncoder().encode(Array(entries.values)).write(to: index, options: .atomic)
    }

    private func sync() {
        guard !suspended, restore != nil else { return }
        pending = true
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            while self.pending && !self.suspended {
                self.pending = false
                do {
                    let incoming = try await self.worker.syncUploads(Array(self.entries.values), directory: self.directory)
                    guard !self.suspended else { break }
                    var merged: [CloudUploadRevision] = []
                    var jobs: [UploadJob] = []
                    var trashed: [UploadJob] = []
                    var removed = Set<UUID>()
                    var cleared = Set<UUID>()
                    for entry in incoming {
                        // The next sync reconciles against the newly committed local payload.
                        if self.encoding[entry.id] != nil { continue }
                        if let current = self.entries[entry.id], !entry.supersedes(current) { continue }
                        if let payload = entry.payload {
                            let job = try JSONDecoder().decode(UploadJob.self, from: payload)
                            guard job.id == entry.id, job.file == entry.file else { continue }
                            jobs.append(job.cloudSnapshot)
                        } else {
                            if let payload = entry.trashPayload {
                                var job = try JSONDecoder().decode(UploadJob.self, from: payload)
                                guard job.id == entry.id, job.file == entry.file else { continue }
                                job.deletedAt = job.deletedAt ?? entry.modified
                                trashed.append(job.cloudSnapshot)
                            }
                            removed.insert(entry.id)
                            if entry.cleared == true { cleared.insert(entry.id) }
                        }
                        merged.append(entry)
                    }
                    if !merged.isEmpty, self.restore?(jobs, trashed, removed, cleared) == true {
                        for entry in merged {
                            self.indexed[entry.id] = nil
                            self.entries[entry.id] = entry
                        }
                        try self.save()
                    }
                } catch { self.onError?("Couldn’t sync uploads with iCloud: " + error.localizedDescription) }
            }
        }
    }
}

private extension UploadJob {
    var cloudSnapshot: Self {
        var copy = self
        if copy.status != .complete {
            copy.status = .ready
            copy.progress = 0
            copy.message = nil
        }
        copy.importToken = nil
        copy.downloadSharedModel = nil
        copy.showSharedUntil = nil
        return copy
    }
}
