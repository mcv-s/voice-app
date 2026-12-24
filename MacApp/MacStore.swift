import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

struct WatchOrigin: Codable {
    var folderID: UUID
    var filename: String
    var fingerprint: String
}
struct MacUpload: Identifiable, Codable {
    var job: UploadJob
    var watch: WatchOrigin?
    var exported: [String] = []
    var exportIssue: String?
    var id: UUID { job.id }
}
private struct MacQueueArchive: Codable {
    var uploads: [MacUpload]
    var deleted: [[MacUpload]]
}
private struct LegacyQueueArchive: Codable { var jobs: [UploadJob]; var deletedBatches: [[UploadJob]] }

@MainActor
final class MacStore: ObservableObject {
    static let shared = MacStore()
    @Published private(set) var uploads: [MacUpload] = []
    @Published private(set) var deleted: [[MacUpload]] = []
    @Published var selection = Set<UUID>()
    @Published var paused = false
    @Published var issue: String?
    @Published var importing = false
    @Published var exportSelection: Set<UUID> = []
    @Published var showingExport = false
    let models = ModelLibrary()
    lazy var watcher = WatchFolderService(store: self)
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private let worker = FileTranscriber()
    private lazy var cloud = UploadCloudSync(directory: Self.directory)
    private var mutations = 0
    private var activity: NSObjectProtocol?
    nonisolated static let directory = AppStoragePaths.directory.appendingPathComponent("Uploads", isDirectory: true)
    private var manifest: URL { Self.directory.appendingPathComponent("mac-queue.json") }
    var active: MacUpload? { uploads.first { $0.job.status == .transcribing } }
    var pendingCount: Int { uploads.filter { $0.job.status == .queued || $0.job.status == .transcribing }.count }
    var selected: [MacUpload] { uploads.filter { selection.contains($0.id) } }
    var canUndoDelete: Bool { !deleted.isEmpty }

    init() {
        UploadPreferences.migrateDefault()
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: manifest.path) {
                let saved = try JSONDecoder().decode(MacQueueArchive.self, from: Data(contentsOf: manifest))
                uploads = saved.uploads; deleted = saved.deleted
            } else {
                let legacy = Self.directory.appendingPathComponent("queue.json")
                if let data = try? Data(contentsOf: legacy) {
                    if let saved = try? JSONDecoder().decode(LegacyQueueArchive.self, from: data) {
                        uploads = saved.jobs.map { MacUpload(job: $0) }; deleted = saved.deletedBatches.map { $0.map { MacUpload(job: $0) } }
                    } else if let jobs = try? JSONDecoder().decode([UploadJob].self, from: data) { uploads = jobs.map { MacUpload(job: $0) } }
                }
            }
            for index in uploads.indices where uploads[index].job.status == .transcribing { uploads[index].job.status = .queued }
            for item in deleted.flatMap({ $0 }) where !uploads.contains(where: { $0.id == item.id }) { removeWork(item.id) }
        } catch { issue = "Couldn't restore the library: " + error.localizedDescription }
    }
    func start() {
        models.prepareNeuralEngine(for: UploadPreferences.model)
        cloud.restore = { [weak self] in self?.restoreUploads($0, trashed: $1, removed: $2, cleared: $3) ?? false }
        cloud.onError = { [weak self] in self?.issue = $0 }
        cloud.update(uploads.map(\.job), deleted: deleted.flatMap { $0 }.map(\.job))
        cloud.start()
        watcher.start()
        resume()
    }

    private func restoreUploads(_ incoming: [UploadJob], trashed: [UploadJob], removed: Set<UUID>, cleared: Set<UUID>) -> Bool {
        let previous = uploads
        let previousTrash = deleted
        let ids = Set(incoming.map(\.id)).union(removed)
        let cancelsActive = active.map { ids.contains($0.id) } ?? false
        uploads.removeAll { ids.contains($0.id) }
        for job in incoming {
            var upload = previous.first { $0.id == job.id } ?? MacUpload(job: job)
            upload.job = job
            uploads.append(upload)
        }
        uploads.sort { $0.job.date < $1.job.date }
        let replaced = Set(incoming.map(\.id)).union(cleared).union(trashed.map(\.id))
        deleted = deleted.map { batch in batch.filter { !replaced.contains($0.id) } }.filter { !$0.isEmpty }
        if !trashed.isEmpty {
            let existing = previous + previousTrash.flatMap { $0 }
            deleted.append(trashed.map { job in
                var upload = existing.first { $0.id == job.id } ?? MacUpload(job: job)
                upload.job = job
                return upload
            })
        }
        guard persist(notifyCloud: false) else { uploads = previous; deleted = previousTrash; return false }
        selection.subtract(removed)
        if cancelsActive, let running = task {
            generation = UUID()
            running.cancel()
            Task {
                await running.value
                for id in removed where item(id) == nil { removeWork(id) }
                resume()
            }
        } else {
            for id in removed { removeWork(id) }
        }
        return true
    }
    func item(_ id: UUID) -> MacUpload? { uploads.first { $0.id == id } }
    func source(_ upload: MacUpload) -> URL { Self.directory.appendingPathComponent(upload.job.file) }
    private func checkpoint(_ id: UUID) -> URL { Self.directory.appendingPathComponent(id.uuidString + ".checkpoint.json") }
    private func audioCache(_ id: UUID) -> URL { Self.directory.appendingPathComponent(id.uuidString + ".audio.caf") }
    private func removeWork(_ id: UUID) {
        let audio = audioCache(id)
        for url in [checkpoint(id), audio, audio.deletingPathExtension().appendingPathExtension("preparing.caf"), audio.deletingPathExtension().appendingPathExtension("chunk.caf")] { try? FileManager.default.removeItem(at: url) }
    }
    @discardableResult func persist(notifyCloud: Bool = true, restoring: Set<UUID> = []) -> Bool {
        do { try JSONEncoder().encode(MacQueueArchive(uploads: uploads, deleted: deleted)).write(to: manifest, options: .atomic)
            if notifyCloud { cloud.update(uploads.map(\.job), deleted: deleted.flatMap { $0 }.map(\.job), restoring: restoring) }
            return true
        }
        catch { issue = "Couldn't save the library: " + error.localizedDescription; return false }
    }
    private func change(_ id: UUID, _ update: (inout MacUpload) -> Void) {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        update(&uploads[index]); persist()
    }
    func openFiles(queue: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = queue ? "Add files to queue" : "Import audio or video"
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.begin { [weak self] result in
            guard result == .OK else { return }
            Task { @MainActor in _ = await self?.importFiles(panel.urls, enqueue: queue || panel.urls.count > 1) }
        }
    }
    @discardableResult func importFiles(_ urls: [URL], enqueue: Bool, model: CaptionModel = UploadPreferences.model, watch: WatchOrigin? = nil) async -> [UUID] {
        importing = true; defer { importing = false }
        var ids: [UUID] = []
        for url in urls {
            if let watch, let existing = (uploads + deleted.flatMap { $0 }).first(where: { $0.watch?.folderID == watch.folderID && $0.watch?.filename == watch.filename && $0.watch?.fingerprint == watch.fingerprint }) { ids.append(existing.id); continue }
            do {
                let job = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let id = UUID(), ext = url.pathExtension.isEmpty ? "bin" : url.pathExtension
                    let file = id.uuidString + "." + ext
                    try FileManager.default.copyItem(at: url, to: Self.directory.appendingPathComponent(file))
                    return UploadJob(id: id, name: url.lastPathComponent, file: file, model: model, status: enqueue ? .queued : .ready)
                }.value
                uploads.append(MacUpload(job: job, watch: watch))
                guard persist() else { uploads.removeAll { $0.id == job.id }; continue }
                ids.append(job.id)
            } catch { issue = "Couldn't import \(url.lastPathComponent): " + error.localizedDescription }
        }
        if watch == nil { selection = ids.count == 1 ? Set(ids) : [] }
        resume(); return ids
    }
    func importLink(_ value: String) async {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { issue = "Enter a direct HTTP or HTTPS media-file URL."; return }
        importing = true
        do {
            let (file, response) = try await URLSession.shared.download(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CaptionError.message("The server couldn't provide that media file.") }
            let named = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: named) }
            let destination = named.appendingPathComponent(response.suggestedFilename ?? url.lastPathComponent)
            try FileManager.default.copyItem(at: file, to: destination)
            _ = await importFiles([destination], enqueue: false)
        } catch { issue = "Couldn't download the file: " + error.localizedDescription }
        importing = false
    }
    func setModel(_ model: CaptionModel, for id: UUID) {
        guard item(id)?.job.status != .transcribing else { return }
        UserDefaults.standard.set(model.rawValue, forKey: "uploadModel")
        removeWork(id); change(id) { $0.job.model = model; $0.job.progress = 0; $0.job.message = nil }
        models.prepareNeuralEngine(for: model)
    }
    func enqueue(_ ids: Set<UUID>) {
        for id in ids where item(id)?.job.status != .transcribing && item(id)?.job.status != .complete {
            let usePreference = item(id)?.watch == nil && item(id)?.job.status == .ready
            change(id) {
                if usePreference { $0.job.model = UploadPreferences.model }
                $0.job.status = .queued
                $0.job.message = nil
            }
        }
        resume()
    }
    func toggleTranscriptionPause(_ id: UUID) async {
        guard let status = item(id)?.job.status else { return }
        if status == .paused {
            enqueue([id])
            return
        }
        guard status == .queued || status == .transcribing else { return }
        change(id) { $0.job.status = .paused }
        if status == .transcribing, let running = task {
            generation = UUID()
            running.cancel()
            await running.value
        }
        resume()
    }

    func togglePause() { paused.toggle(); if !paused { resume() } }
    func transcribeAgain(_ ids: Set<UUID>, model: CaptionModel) {
        guard model.canTranscribeFiles else { return }
        UserDefaults.standard.set(model.rawValue, forKey: "uploadModel")
        for id in ids where item(id)?.job.status != .transcribing {
            removeWork(id); watcher.resetExport(id)
            change(id) { $0.job.model = model; $0.job.status = .queued; $0.job.progress = 0; $0.job.message = nil; $0.exported = []; $0.exportIssue = nil }
        }
        resume()
    }
    func resume() {
        guard task == nil, !paused, mutations == 0, uploads.contains(where: { $0.job.status == .queued }) else { return }
        let token = generation
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Transcribing imported media")
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.task = nil
                if let activity = self.activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
                if !Task.isCancelled { self.resume() }
            }
            while !Task.isCancelled, !self.paused, self.generation == token,
                  let next = self.uploads.first(where: { $0.job.status == .queued }) {
                self.change(next.id) { $0.job.status = .transcribing; $0.job.message = "Preparing audio…" }
                do {
                    guard next.job.model.canTranscribeFiles else { throw CaptionError.message("Choose a transcription model.") }
                    if !ModelCatalog.installed(next.job.model) {
                        self.change(next.id) { $0.job.message = "Downloading " + next.job.model.title + "…" }
                        await self.models.install(next.job.model)
                        try Task.checkCancellation()
                        guard ModelCatalog.installed(next.job.model) else { throw CaptionError.message(self.models.issue ?? "Model download didn't finish.") }
                    }
                    let result = try await self.worker.transcribe(self.source(next), model: next.job.model, checkpointURL: self.checkpoint(next.id), normalizedCache: self.audioCache(next.id)) { [weak self] progress, text in
                        await self?.report(next.id, token: token, progress: progress, text: text)
                    }
                    try Task.checkCancellation()
                    guard token == self.generation, self.item(next.id) != nil else { break }
                    self.change(next.id) {
                        $0.job.status = .complete; $0.job.progress = 1; $0.job.message = nil; $0.job.duration = result.duration
                        $0.job.transcript = Transcript(id: next.id, text: result.text, originalText: next.job.transcript?.text, generatedTitle: URL(fileURLWithPath: next.job.name).deletingPathExtension().lastPathComponent, cues: result.cues, duration: result.duration)
                    }
                    self.removeWork(next.id)
                    if next.watch != nil { await self.exportWatched(next.id) }
                } catch is CancellationError {
                    if token == self.generation { self.change(next.id) { $0.job.status = .queued; $0.job.message = "Progress saved" } }
                    break
                } catch {
                    if token == self.generation { self.change(next.id) { $0.job.status = .failed; $0.job.message = error.localizedDescription } }
                }
            }
        }
    }
    private func report(_ id: UUID, token: UUID, progress: Double, text: String) {
        guard token == generation, let index = uploads.firstIndex(where: { $0.id == id }), uploads[index].job.status == .transcribing else { return }
        uploads[index].job.progress = progress; uploads[index].job.message = text.isEmpty ? "Preparing audio…" : text
    }
    func update(_ id: UUID, text: String, cues: [TranscriptCue]) { change(id) { $0.job.transcript?.text = text; $0.job.transcript?.cues = cues.isEmpty ? nil : cues.map(\.validatingWordTiming) } }
    func export(_ ids: Set<UUID>) { NSApp.keyWindow?.makeFirstResponder(nil); exportSelection = ids; showingExport = !ids.isEmpty }
    func exportWatched(_ id: UUID) async {
        guard let upload = item(id) else { return }
        do {
            let urls = try await watcher.export(upload)
            change(id) { $0.exported = urls.map(\.path); $0.exportIssue = nil }
        } catch { change(id) { $0.exportIssue = error.localizedDescription } }
    }
    func confirmDelete(_ ids: Set<UUID>, undoManager: UndoManager? = nil) {
        guard !ids.isEmpty else { return }
        if uploads.contains(where: { ids.contains($0.id) && $0.job.status == .transcribing }) {
            let alert = NSAlert(); alert.messageText = "Stop transcription and delete?"
            alert.informativeText = "Deleting this upload will stop its current transcription. You can undo the deletion."
            alert.addButton(withTitle: "Stop and Delete"); alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await delete(ids); undoManager?.registerUndo(withTarget: self) { $0.undoDelete() }; undoManager?.setActionName("Delete Upload") }
    }
    func delete(_ ids: Set<UUID>) async {
        mutations += 1; defer { mutations -= 1; resume() }
        let prior = uploads, priorDeleted = deleted
        var removed = uploads.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        let active = removed.contains { $0.job.status == .transcribing }
        for index in removed.indices where removed[index].job.status == .queued || removed[index].job.status == .transcribing { removed[index].job.status = .ready; removed[index].job.progress = 0; removed[index].job.message = nil }
        deleted.append(removed); uploads.removeAll { ids.contains($0.id) }; selection.subtract(ids)
        guard persist() else { uploads = prior; deleted = priorDeleted; return }
        if active { generation = UUID(); task?.cancel(); models.cancelDownload(); await task?.value }
        for id in ids { removeWork(id) }
    }
    func undoDelete() {
        guard let batch = deleted.popLast() else { return }
        uploads.append(contentsOf: batch.filter { restored in !uploads.contains { $0.id == restored.id } }); persist(restoring: Set(batch.map(\.id)))
    }
    func prepareToQuit() async { watcher.stop(); task?.cancel(); models.cancelDownload(); models.cancelLinkedModelImport(); await task?.value; persist() }
}
