import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

struct WatchOrigin: Codable, Equatable, Sendable {
    var folderID: UUID
    var filename: String
    var fingerprint: String
}
struct MacUpload: LibraryRow {
    var searchableText: String { job.searchableText }
    var job: UploadJob
    var watch: WatchOrigin?
    var exported: [String] = []
    var exportIssue: String?
    var id: UUID { job.id }
}
private struct MacQueueArchive: Codable, Sendable {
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
    // The warm worker is scoped to one queue run, never the lifetime of the app.
    private lazy var cloud = UploadCloudSync(directory: Self.directory)
    private var mutations = 0
    private var activity: NSObjectProtocol?
    nonisolated static let directory = AppStoragePaths.directory.appendingPathComponent("Uploads", isDirectory: true)
    let preview = TranscriptionPreview()
    private let completionCommit = IndexedArchive<MacUpload>()
    func matching(_ query: String) -> Set<UUID>? { completionCommit.search(query) }
    private var manifest: URL { Self.directory.appendingPathComponent("mac-queue.json") }
    var active: MacUpload? { uploads.first { $0.job.status == .transcribing } }
    var pendingCount: Int { uploads.filter { $0.job.status == .queued || $0.job.status == .transcribing }.count }
    var selected: [MacUpload] { uploads.filter { selection.contains($0.id) } }
    var canUndoDelete: Bool { !deleted.isEmpty }

    init() {
        UploadPreferences.migrateDefault()
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            let groups = try completionCommit.open(manifest) {
                if FileManager.default.fileExists(atPath: manifest.path) {
                    let saved = try JSONDecoder().decode(MacQueueArchive.self, from: Data(contentsOf: manifest))
                    return [saved.uploads] + saved.deleted
                }
                let legacy = Self.directory.appendingPathComponent("queue.json")
                guard FileManager.default.fileExists(atPath: legacy.path) else { return [[]] }
                let data = try Data(contentsOf: legacy)
                let saved = try? JSONDecoder().decode(LegacyQueueArchive.self, from: data)
                let active = try saved?.jobs ?? JSONDecoder().decode([UploadJob].self, from: data)
                return ([active] + (saved?.deletedBatches ?? [])).map { $0.map { MacUpload(job: $0) } }
            }
            uploads = groups[0]
            deleted = Array(groups.dropFirst())
            for index in uploads.indices {
                let job = uploads[index].job
                if job.status == .complete { removeWork(job.id) }
                if job.status == .transcribing { uploads[index].job.status = .queued }
                if uploads[index].job.status == .queued,
                   let saved = try? FileCheckpointStore.position(checkpoint(job.id), model: job.model) {
                    uploads[index].job.progress = saved.fraction
                }
            }
            for item in deleted.flatMap({ $0 }) where !uploads.contains(where: { $0.id == item.id }) { removeWork(item.id) }
        } catch { completionCommit.protectUnreadableArchive(); issue = "Couldn't restore the library: " + error.localizedDescription }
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
        completionCommit.invalidate()
        do { try completionCommit.requireWritable()
            try completionCommit.write(manifest, [uploads] + deleted)
            if notifyCloud { cloud.update(uploads.map(\.job), deleted: deleted.flatMap { $0 }.map(\.job), restoring: restoring) }
            return true
        }
        catch { issue = "Couldn't save the library: " + error.localizedDescription; return false }
    }
    @discardableResult private func change(_ id: UUID, _ update: (inout MacUpload) -> Void) -> Bool {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else { return false }
        update(&uploads[index])
        guard persist(notifyCloud: false) else { return false }
        cloud.update([uploads[index].job], deleted: [])
        return true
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
                let candidates = uploads.reversed().map(\.job).filter { $0.name == url.lastPathComponent && $0.file == URL(fileURLWithPath: $0.file).lastPathComponent }
                    .prefix(8).map { Self.directory.appendingPathComponent($0.file) }
                let job = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let id = UUID(), ext = url.pathExtension.isEmpty ? "bin" : url.pathExtension
                    let file = id.uuidString + "." + ext
                    try MediaImport.copy(url, to: Self.directory.appendingPathComponent(file), candidates: candidates)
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
        if item(id)?.job.model != model {
            removeWork(id); change(id) { $0.job.model = model; $0.job.progress = 0; $0.job.message = nil }
        }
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
            let worker = FileTranscriber(reusesModels: true)
            while !Task.isCancelled, !self.paused, self.generation == token,
                  let next = self.uploads.first(where: { $0.job.status == .queued }) {
                await InferenceCalibration.shared.drain()
                guard !Task.isCancelled, token == self.generation, self.item(next.id)?.job.status == .queued else { break }
                self.preview.reset()
                defer { self.preview.reset() }
                guard let starting = self.uploads.firstIndex(where: { $0.id == next.id }) else { break }
                self.uploads[starting].job.status = .transcribing
                self.uploads[starting].job.message = "Preparing audio…"
                do {
                    try await self.completionCommit.save(self.manifest, snapshot: {
                        [self.uploads] + self.deleted
                    }, current: {
                        token == self.generation && self.item(next.id)?.job.status == .transcribing
                    })
                } catch is CancellationError {
                    if token == self.generation, self.item(next.id)?.job.status == .transcribing {
                        self.change(next.id) { $0.job.status = .queued }
                    }
                    break
                } catch {
                    guard token == self.generation else { break }
                    self.issue = "Couldn’t save the queue. " + error.localizedDescription
                    if let index = self.uploads.firstIndex(where: { $0.id == next.id }) {
                        self.uploads[index].job.status = .failed
                        self.uploads[index].job.message = "Couldn’t save the queue. Free space and retry."
                    }
                    break
                }
                do {
                    let saveOnly = await FileCheckpointStore.complete(self.checkpoint(next.id), model: next.job.model)
                    try Task.checkCancellation()
                    guard token == self.generation, self.item(next.id)?.job.status == .transcribing else { break }
                    guard saveOnly || next.job.model.canTranscribeFiles else { throw CaptionError.message("Choose a transcription model.") }
                    if !saveOnly, !ModelCatalog.installed(next.job.model) {
                        if let index = self.uploads.firstIndex(where: { $0.id == next.id }) {
                            self.uploads[index].job.message = "Downloading " + next.job.model.title + "…"
                        }
                        await self.models.install(next.job.model)
                        try Task.checkCancellation()
                        guard ModelCatalog.installed(next.job.model) else { throw CaptionError.message(self.models.issue ?? "Model download didn't finish.") }
                    }
                    let relay = PreviewRelay { [weak self] progress, text in
                        self?.report(next.id, token: token, progress: progress, text: text)
                    }
                    defer { relay.close() }
                    let result = try await worker.transcribe(self.source(next), model: next.job.model, checkpointURL: self.checkpoint(next.id), normalizedCache: self.audioCache(next.id)) { progress, text in
                        relay.send(progress, text)
                    }
                    relay.flush()
                    try Task.checkCancellation()
                    guard token == self.generation, var finished = self.item(next.id) else { break }
                    finished.job.status = .complete
                    finished.job.progress = 1
                    finished.job.message = nil
                    finished.job.duration = result.duration
                    finished.job.downloadSharedModel = nil
                    finished.job.transcript = Transcript(id: next.id, text: result.text,
                        originalText: next.job.transcript?.text,
                        generatedTitle: URL(fileURLWithPath: next.job.name).deletingPathExtension().lastPathComponent,
                        cues: result.cues, duration: result.duration)
                    do {
                        try await self.completionCommit.save(self.manifest, snapshot: {
                            var entries = self.uploads
                            guard let index = entries.firstIndex(where: { $0.id == next.id }) else { throw CancellationError() }
                            entries[index] = finished
                            return [entries] + self.deleted
                        }, finalizing: true, current: {
                            token == self.generation && self.item(next.id)?.job.status == .transcribing
                        })
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        guard token == self.generation, let index = self.uploads.firstIndex(where: { $0.id == next.id }) else { break }
                        // Retry reads the fully committed checkpoint, without running inference again.
                        let message = "Couldn't save the transcript. Free space and retry. " + error.localizedDescription
                        self.uploads[index].job.status = .failed
                        self.uploads[index].job.message = message
                        self.issue = message
                        break
                    }
                    guard token == self.generation, let index = self.uploads.firstIndex(where: { $0.id == next.id }) else { break }
                    self.uploads[index] = finished
                    self.cloud.update([finished.job], deleted: [], deferredIndex: true)
                    self.removeWork(next.id)
                    if next.watch != nil { await self.exportWatched(next.id) }
                    if !Task.isCancelled { InferenceCalibration.shared.schedule(next.job.model) }
                } catch is CancellationError {
                    if token == self.generation { self.change(next.id) { $0.job.status = .queued; $0.job.message = "Progress saved" } }
                    break
                } catch {
                    if token == self.generation { self.change(next.id) { $0.job.status = .failed; $0.job.message = error.localizedDescription } }
                }
            }
        }
    }
    private func report(_ id: UUID, token: UUID, progress: Double, text: PreviewDelta) {
        guard token == generation, let index = uploads.firstIndex(where: { $0.id == id }), uploads[index].job.status == .transcribing else { return }
        if preview.receive(text, for: id, fraction: progress), uploads[index].job.progress != progress { uploads[index].job.progress = progress }
    }
    func saveEdit(_ id: UUID, text: String, cues: [TranscriptCue], urgent: Bool) -> Task<Bool, Never> {
        guard let index = uploads.firstIndex(where: { $0.id == id && $0.job.status == .complete }) else { return Task { false } }
        let validated = cues.map(\.validatingWordTiming)
        uploads[index].job.transcript?.text = text
        uploads[index].job.transcript?.cues = validated.isEmpty ? nil : validated
        if urgent {
            let result = persist(notifyCloud: false)
            if result { cloud.update([uploads[index].job], deleted: [], deferredIndex: true) }
            return Task { result }
        }
        return completionCommit.edit(manifest, snapshot: {
            [self.uploads] + self.deleted
        }, current: {
            guard let job = self.item(id)?.job, job.status == .complete else { return false }
            return job.transcript?.text == text && (job.transcript?.cues ?? []) == validated
        }, committed: {
            if let item = self.item(id) { self.cloud.update([item.job], deleted: [], deferredIndex: true) }
        }, failure: { self.issue = "Couldn't save your edits. " + $0.localizedDescription })
    }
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
        for id in ids where item(id) == nil { removeWork(id) }
    }
    func undoDelete() {
        guard let batch = deleted.popLast() else { return }
        let previous = uploads
        uploads.append(contentsOf: batch.filter { restored in !uploads.contains { $0.id == restored.id } })
        if !persist(restoring: Set(batch.map(\.id))) {
            uploads = previous
            deleted.append(batch)
        }
    }
    func prepareToQuit() async { NSApp.keyWindow?.makeFirstResponder(nil); await InferenceCalibration.shared.drain(); watcher.stop(); task?.cancel(); models.cancelDownload(); models.cancelLinkedModelImport(); await task?.value; persist() }
}
