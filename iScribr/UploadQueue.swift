import AVFoundation
import BackgroundTasks
import SwiftUI
import UniformTypeIdentifiers
import Speech

private struct UploadQueueArchive: Codable, Sendable {
    var jobs: [UploadJob]
    var deletedBatches: [[UploadJob]]
}

/// Owns work independently of navigation. Originals and queue state survive relaunch.
@MainActor
final class UploadQueue: ObservableObject {
    @Published private(set) var jobs: [UploadJob] = []
    @Published var issue: String?
    @Published var importRequest: UploadImportRequest?
    @Published private(set) var canUndoDelete = false
    @Published var requestedDetailID: UUID?
    @Published var requestedList = false
    @Published var requestUploads = false
    private var receivingShared = false
    private var shareImportWaiters: [CheckedContinuation<Void, Never>] = []
    private var sharedBackgroundTask: BGTask?
    private var queueMutations = 0
    @Published private var deletedBatches: [[UploadJob]] = []
    var deletedUploads: [UploadJob] { deletedBatches.flatMap { $0 } }
    var lastUploadDeletionDate: Date? { deletedUploads.compactMap(\.deletedAt).max() }
    @Published private(set) var importing = false
    @Published private(set) var paused = false
    private weak var store: VoiceStore?
    private var task: Task<Void, Never>?
    private var suspended = false
    private var generation = UUID()
    private let background = UploadBackgroundProcessing()
    @Published private(set) var backgroundStatus = ""
    private var completedJobs = 0
    private lazy var cloud = UploadCloudSync(directory: Self.directory)
    nonisolated static var directory: URL { VoiceStore.directory.appendingPathComponent("Uploads", isDirectory: true) }
    let preview = TranscriptionPreview()
    private let completionCommit = IndexedArchive<UploadJob>()
    func matching(_ query: String) -> Set<UUID>? { completionCommit.search(query) }
    private var manifest: URL { Self.directory.appendingPathComponent("queue.json") }
    var activeModel: CaptionModel? { jobs.first { $0.status == .transcribing }?.model }

    init() {
        UploadPreferences.migrateDefault()
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: Self.directory.path)
            let groups = try completionCommit.open(manifest) {
                guard FileManager.default.fileExists(atPath: manifest.path) else { return [[]] }
                let data = try Data(contentsOf: manifest)
                if let archive = try? JSONDecoder().decode(UploadQueueArchive.self, from: data) {
                    return [archive.jobs] + archive.deletedBatches
                }
                return [try JSONDecoder().decode([UploadJob].self, from: data)]
            }
            jobs = groups[0]
            deletedBatches = Array(groups.dropFirst())
            canUndoDelete = !deletedBatches.isEmpty
            if !jobs.isEmpty || canUndoDelete {
                dateLegacyDeletedUploads()
                if applyClearedUploads() { persist(notifyCloud: false) }
                for index in jobs.indices {
                    if jobs[index].status == .complete { removeWorkFiles(jobs[index].id) }
                    if jobs[index].status == .transcribing { jobs[index].status = .queued }
                    if jobs[index].status == .queued, let state = try? FileCheckpointStore.position(checkpointURL(jobs[index].id), model: jobs[index].model) {
                        jobs[index].progress = state.fraction
                        jobs[index].message = "Resuming from " + mediaTime(Double(state.nextSample) / 16000)
                    }
                }
                for deleted in deletedBatches.flatMap({ $0 }) where !jobs.contains(where: { $0.id == deleted.id }) { removeWorkFiles(deleted.id) }
                expireDeletedUploads()
            }
        } catch { completionCommit.protectUnreadableArchive(); issue = "Couldn't restore the upload queue: " + error.localizedDescription }
    }
    func requestImport(batch: Bool) { importRequest = UploadImportRequest(batch: batch) }
    func connect(to store: VoiceStore) {
        self.store = store
        cloud.restore = { [weak self] in self?.restoreUploads($0, trashed: $1, removed: $2, cleared: $3) ?? false }
        cloud.onError = { [weak store] in store?.cloudSync.reportUploadError($0) }
        cloud.update(jobs, deleted: deletedBatches.flatMap { $0 })
        cloud.start()
        resumeProcessing()
    }
    private func restoreUploads(_ incoming: [UploadJob], trashed: [UploadJob], removed: Set<UUID>, cleared: Set<UUID>) -> Bool {
        let previous = jobs, previousTrash = deletedBatches
        let ids = Set(incoming.map(\.id)).union(removed)
        let cancelsActive = jobs.contains { ids.contains($0.id) && $0.status == .transcribing }
        jobs.removeAll { ids.contains($0.id) }
        jobs.append(contentsOf: incoming)
        jobs.sort { $0.date < $1.date }
        removeFromTrash(Set(incoming.map(\.id)).union(cleared).union(trashed.map(\.id)))
        if !trashed.isEmpty { deletedBatches.append(trashed) }
        canUndoDelete = !deletedBatches.isEmpty
        guard persist(notifyCloud: false) else {
            jobs = previous; deletedBatches = previousTrash; canUndoDelete = !deletedBatches.isEmpty
            return false
        }
        if cancelsActive, let running = task {
            generation = UUID()
            running.cancel()
            Task {
                await running.value
                for id in removed where job(id) == nil { removeWorkFiles(id) }
                resumeProcessing()
            }
        } else {
            for id in removed { removeWorkFiles(id) }
        }
        return true
    }
    func source(_ job: UploadJob) -> URL { Self.directory.appendingPathComponent(job.file) }
    func checkpointURL(_ id: UUID) -> URL { Self.directory.appendingPathComponent(id.uuidString + ".checkpoint.json") }
    private func normalizedURL(_ id: UUID) -> URL { Self.directory.appendingPathComponent(id.uuidString + ".audio.caf") }
    private func removeWorkFiles(_ id: UUID) {
        let audio = normalizedURL(id)
        for url in [checkpointURL(id), audio, audio.deletingPathExtension().appendingPathExtension("preparing.caf"), audio.deletingPathExtension().appendingPathExtension("chunk.caf")] {
            try? FileManager.default.removeItem(at: url)
        }
    }
    func job(_ id: UUID) -> UploadJob? { jobs.first { $0.id == id } }
    @discardableResult private func change(_ id: UUID, _ body: (inout UploadJob) -> Void) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return false }
        body(&jobs[index])
        guard persist(notifyCloud: false) else { return false }
        cloud.update([jobs[index]], deleted: [])
        return true
    }
    @discardableResult private func persist(notifyCloud: Bool = true, restoring: Set<UUID> = []) -> Bool {
        completionCommit.invalidate()
        do { try completionCommit.requireWritable()
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try completionCommit.write(manifest, [jobs] + deletedBatches)
            if notifyCloud { cloud.update(jobs, deleted: deletedBatches.flatMap { $0 }, restoring: restoring) }
            return true
        }
        catch { issue = "Couldn't save the upload queue: " + error.localizedDescription; return false }
    }
    @discardableResult
    func openDocuments(_ urls: [URL]) async -> [UUID] {
        var media: [URL] = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            if tracks?.isEmpty == false { media.append(url) }
        }
        let ids = await importFiles(media, model: UploadPreferences.model, enqueue: media.count > 1)
        if media.count == 1, let id = ids.first {
            requestedList = false
            requestedDetailID = id
        } else if !ids.isEmpty {
            requestedDetailID = nil
            requestedList = true
        }
        if media.count != urls.count, issue == nil {
            issue = "iScribr could not read audio from one or more of the selected files."
        }
        return ids
    }

    func importFiles(_ urls: [URL], model: CaptionModel, enqueue: Bool, batchID: UUID? = nil) async -> [UUID] {
        importing = true
        defer { importing = false }
        var ids: [UUID] = []
        for (index, url) in urls.enumerated() {
            let token = batchID.map { $0.uuidString + ":" + String(index) }
            if let token, let existing = (jobs + deletedBatches.flatMap { $0 }).first(where: { $0.importToken == token }) {
                ids.append(existing.id); continue
            }
            do {
                let candidates = jobs.reversed().filter { $0.name == url.lastPathComponent && $0.file == URL(fileURLWithPath: $0.file).lastPathComponent }
                    .prefix(8).map { Self.directory.appendingPathComponent($0.file) }
                var job = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let id = UUID()
                    let ext = url.pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }
                    let file = id.uuidString + (ext.isEmpty ? "" : "." + ext)
                    try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                    let destination = Self.directory.appendingPathComponent(file)
                    if access {
                        var coordinationError: NSError?
                        var copyError: Error?
                        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                            do { try MediaImport.copy(source, to: destination, candidates: candidates) }
                            catch { copyError = error }
                        }
                        if let error = copyError ?? coordinationError { throw error }
                    } else {
                        try MediaImport.copy(url, to: destination, candidates: candidates)
                    }
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
                    return UploadJob(id: id, name: url.lastPathComponent, file: file, model: model, status: enqueue ? .queued : .ready)
                }.value
                job.importToken = token
                jobs.append(job)
                guard persist() else { jobs.removeAll { $0.id == job.id }; throw CaptionError.message("The imported file couldn't be saved. Try again.") }
                ids.append(job.id)
            } catch { issue = "Couldn't import \(url.lastPathComponent): \(error.localizedDescription)" }
        }
        resumeProcessing(); return ids
    }
    func importLink(_ value: String, model: CaptionModel, importToken: String? = nil) async -> UUID? {
        if let importToken, let existing = (jobs + deletedBatches.flatMap { $0 }).first(where: { $0.importToken == importToken }) { return existing.id }
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            issue = "Enter a direct HTTP or HTTPS link to an audio or video file."; return nil
        }
        importing = true
        defer { importing = false }
        do {
            let (temp, response) = try await URLSession.shared.download(from: url)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw CaptionError.message("The link couldn't be downloaded. Check that it opens a file directly.")
            }
            let name = URL(fileURLWithPath: response.suggestedFilename ?? url.lastPathComponent).lastPathComponent
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let local = folder.appendingPathComponent(name.isEmpty ? "Upload" : name)
            try FileManager.default.moveItem(at: temp, to: local)
            let id = await importFiles([local], model: model, enqueue: false).first
            if let id, let importToken { change(id) { $0.importToken = importToken } }
            return id
        } catch { issue = "Couldn't download this link: " + error.localizedDescription; return nil }
    }
    func receiveSharedImports(from supplied: URL? = nil, submittedOnly: Bool = false) async {
        while receivingShared {
            guard submittedOnly, !Task.isCancelled else { return }
            await withCheckedContinuation { shareImportWaiters.append($0) }
        }
        guard !Task.isCancelled else { return }
        receivingShared = true
        defer {
            receivingShared = false
            let waiters = shareImportWaiters
            shareImportWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let backgroundOnly = submittedOnly || (supplied == nil && UIApplication.shared.applicationState == .background)
        do {
            for (batch, folder) in try ShareInbox.pending(in: supplied) {
                try Task.checkCancellation()
                let review = batch.review
                if backgroundOnly, review?.start != true { continue }
                let selected = review.flatMap { CaptionModel(rawValue: $0.modelID) }
                let model = selected.flatMap { $0.canTranscribeFiles ? $0 : nil } ?? UploadPreferences.model
                let local = batch.files.filter { $0.filename != nil }
                let multiple = batch.files.count > 1
                var ids = await importFiles(local.compactMap { $0.filename.map { folder.appendingPathComponent($0) } },
                                            model: model, enqueue: false, batchID: batch.id)
                guard ids.count == local.count else { continue }
                for (entry, id) in zip(local, ids) {
                    if let name = entry.displayName { change(id) { $0.name = name } }
                }
                for (index, file) in batch.files.enumerated() {
                    if let url = file.remoteURL,
                       let id = await importLink(url.absoluteString, model: model, importToken: batch.id.uuidString + ":url:" + String(index)) {
                        ids.append(id)
                    }
                }
                guard ids.count == batch.files.count, !Task.isCancelled else { continue }

                // Save the selected model and start intent before deleting the inbox copy.
                let previous = jobs
                let reviewDeadline = review.map { $0.updatedAt.addingTimeInterval(120) }
                for id in ids {
                    guard let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].status == .ready else { continue }
                    jobs[index].model = model
                    if review?.start == true || (review == nil && multiple) {
                        jobs[index].status = .queued
                        jobs[index].message = nil
                        jobs[index].downloadSharedModel = review?.start
                    }
                    if !multiple { jobs[index].showSharedUntil = reviewDeadline }
                }
                guard persist() else { jobs = previous; continue }
                try FileManager.default.removeItem(at: folder)
                if !backgroundOnly, review?.shouldPresent() ?? true {
                    requestUploads = true
                    if multiple { requestedList = true }
                    else if let id = ids.first, job(id) != nil { requestedDetailID = id }
                }
            }
        } catch is CancellationError {
        } catch { issue = "Couldn't receive the shared files: " + error.localizedDescription }

        if !backgroundOnly { presentPendingSharedReview() }
        if !submittedOnly { resumeProcessing() }
    }

    private func presentPendingSharedReview() {
        let now = Date()
        let waiting = jobs.indices.filter { jobs[$0].showSharedUntil != nil }
        if requestedDetailID == nil,
           let index = waiting.filter({ (jobs[$0].showSharedUntil ?? .distantPast) >= now })
            .max(by: { jobs[$0].date < jobs[$1].date }) {
            requestUploads = true
            requestedDetailID = jobs[index].id
        }
        guard !waiting.isEmpty else { return }
        for index in waiting { jobs[index].showSharedUntil = nil }
        persist()
    }

    func runSharedBackgroundProcessing(_ execution: BGTask) async -> Bool {
        guard sharedBackgroundTask == nil else { return false }
        sharedBackgroundTask = execution
        defer { sharedBackgroundTask = nil }
        await withTaskCancellationHandler {
            await receiveSharedImports(submittedOnly: true)
            if !Task.isCancelled {
                resumeProcessing()
                await task?.value
            }
        } onCancel: {
            Task { @MainActor in self.task?.cancel() }
        }
        let pendingLocal = jobs.filter { $0.downloadSharedModel == true && ($0.status == .queued || $0.status == .transcribing) }
        let pendingInbox = (try? ShareInbox.pending().contains { $0.0.review?.start == true }) ?? false
        if pendingInbox || pendingLocal.contains(where: canProcess) {
            try? await ShareProcessingRequest.submit()
        }
        return !Task.isCancelled && pendingLocal.isEmpty && !pendingInbox
    }
    func selectModel(_ model: CaptionModel, for id: UUID) {
        guard model.canTranscribeFiles, job(id)?.status != .transcribing else { return }
        UserDefaults.standard.set(model.rawValue, forKey: "uploadModel")
        if job(id)?.model != model { try? FileManager.default.removeItem(at: checkpointURL(id)); change(id) { $0.progress = 0; $0.message = nil } }
        change(id) { $0.model = model }
        store?.models.prepareNeuralEngine(for: model)
    }
    func enqueue(_ ids: Set<UUID>) {
        for id in ids where job(id)?.status != .transcribing && job(id)?.status != .complete {
            let usePreference = job(id)?.status == .ready
            change(id) {
                if usePreference { $0.model = UploadPreferences.model }
                $0.status = .queued
                $0.message = nil
            }
        }
        resumeProcessing()
    }
    func toggleTranscriptionPause(_ id: UUID) async {
        guard let status = job(id)?.status else { return }
        if status == .paused {
            enqueue([id])
            return
        }
        guard status == .queued || status == .transcribing else { return }
        change(id) { $0.status = .paused }
        if status == .transcribing, let running = task {
            generation = UUID()
            running.cancel()
            await running.value
        }
        resumeProcessing()
    }

    func togglePause() { paused.toggle(); if !paused { resumeProcessing() } }
    func transcribeAgain(_ ids: Set<UUID>, model: CaptionModel) {
        guard model.canTranscribeFiles else { return }
        UserDefaults.standard.set(model.rawValue, forKey: "uploadModel")
        for id in ids where job(id)?.status != .transcribing {
            removeWorkFiles(id)
            change(id) { $0.model = model; $0.status = .queued; $0.progress = 0; $0.message = nil }
        }
        resumeProcessing()
    }
    func suspendForRecording() async {
        suspended = true
        task?.cancel(); await task?.value; task = nil
    }
    private func ensureBackgroundExecution() {
        if sharedBackgroundTask != nil {
            backgroundStatus = "Continues in the background"
            return
        }
        let current = jobs.first { $0.status == .transcribing } ?? jobs.first(where: canProcess)
        if current?.downloadSharedModel == true && !background.hasExecution {
            backgroundStatus = "Background processing scheduled"
            return
        }
        let count = jobs.filter { $0.status == .queued || $0.status == .transcribing }.count
        background.begin(title: jobs.first(where: { $0.status == .transcribing || $0.status == .queued })?.name ?? "Transcription queue", jobs: max(1, count)) { [weak self] in self?.task?.cancel() }
        backgroundStatus = background.message
    }
    private func canProcess(_ job: UploadJob) -> Bool {
        // An authorization prompt must be presented with the containing app active.
        job.status == .queued && (job.model != .apple || UIApplication.shared.applicationState != .background ||
                                 SFSpeechRecognizer.authorizationStatus() != .notDetermined)
    }

    func resumeProcessing() {
        suspended = store?.recording == true || store?.busy == true
        guard !suspended, !paused, store?.recordingAwaitingDecisionID == nil, queueMutations == 0 else { return }
        if let running = task {
            if running.isCancelled {
                Task { [weak self] in await running.value; self?.resumeProcessing() }
            } else { ensureBackgroundExecution() }
            return
        }
        guard store?.refiningID == nil, store?.generatingNotesID == nil,
              jobs.contains(where: canProcess) else { return }
        if !AppLayout.isDesktop, UIApplication.shared.applicationState == .background, !background.hasExecution, sharedBackgroundTask == nil { return }
        completedJobs = 0; ensureBackgroundExecution()
        let token = generation
        task = Task { [weak self] in
            guard let self else { return }
            let worker = FileTranscriber(reusesModels: !AppLayout.isDesktop)
            let memoryWarnings = Task {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                    await worker.releaseModel()
                }
            }
            var savedAllResults = true
            defer {
                memoryWarnings.cancel()
                self.task = nil
                self.background.finish(success: savedAllResults && !Task.isCancelled)
            }
            while !Task.isCancelled, !self.paused, !self.suspended, token == self.generation,
                  let next = self.jobs.first(where: self.canProcess) {
                await InferenceCalibration.shared.drain()
                guard !Task.isCancelled, token == self.generation, self.job(next.id)?.status == .queued else { break }
                self.preview.reset()
                defer { self.preview.reset() }
                guard let starting = self.jobs.firstIndex(where: { $0.id == next.id }) else { break }
                self.jobs[starting].status = .transcribing
                self.jobs[starting].message = "Preparing audio…"
                do {
                    try await self.completionCommit.save(self.manifest, snapshot: {
                        [self.jobs] + self.deletedBatches
                    }, current: {
                        token == self.generation && self.job(next.id)?.status == .transcribing
                    })
                } catch is CancellationError {
                    if token == self.generation, self.job(next.id)?.status == .transcribing {
                        self.change(next.id) { $0.status = .queued }
                    }
                    break
                } catch {
                    guard token == self.generation else { break }
                    self.issue = "Couldn’t save the queue. " + error.localizedDescription
                    savedAllResults = false
                    if let index = self.jobs.firstIndex(where: { $0.id == next.id }) {
                        self.jobs[index].status = .failed
                        self.jobs[index].message = "Couldn’t save the queue. Free space and retry."
                    }
                    break
                }
                do {
                    await worker.releaseModel(unless: next.model)
                    try Task.checkCancellation()
                    let saveOnly = await FileCheckpointStore.complete(self.checkpointURL(next.id), model: next.model)
                    try Task.checkCancellation()
                    guard token == self.generation, self.job(next.id)?.status == .transcribing else { break }
                    if !saveOnly, next.downloadSharedModel == true, next.model.canTranscribeFiles, !ModelCatalog.installed(next.model), let store = self.store {
                        await worker.releaseModel()
                        if let index = self.jobs.firstIndex(where: { $0.id == next.id }) {
                            self.jobs[index].message = "Downloading " + next.model.title + "…"
                        }
                        await store.models.install(next.model)
                        try Task.checkCancellation()
                    }
                    guard saveOnly || (next.model.canTranscribeFiles && ModelCatalog.installed(next.model)) else {
                        throw CaptionError.message("Download \(next.model.title) or choose an installed transcription model.")
                    }
                    let relay = PreviewRelay { [weak self] progress, text in
                        self?.report(next.id, generation: token, progress: progress, text: text)
                    }
                    defer { relay.close() }
                    let result = try await worker.transcribe(self.source(next), model: next.model, checkpointURL: self.checkpointURL(next.id), normalizedCache: self.normalizedURL(next.id)) { progress, text in
                        relay.send(progress, text)
                    }
                    relay.flush()
                    try Task.checkCancellation()
                    guard token == self.generation, var finished = self.job(next.id) else { break }
                    finished.status = .complete
                    finished.progress = 1
                    finished.message = nil
                    finished.duration = result.duration
                    finished.downloadSharedModel = nil
                    finished.transcript = Transcript(id: next.id, text: result.text,
                        originalText: next.transcript?.text,
                        generatedTitle: URL(fileURLWithPath: next.name).deletingPathExtension().lastPathComponent,
                        cues: result.cues, duration: result.duration)
                    do {
                        try await self.completionCommit.save(self.manifest, snapshot: {
                            var entries = self.jobs
                            guard let index = entries.firstIndex(where: { $0.id == next.id }) else { throw CancellationError() }
                            entries[index] = finished
                            return [entries] + self.deletedBatches
                        }, finalizing: true, current: {
                            token == self.generation && self.job(next.id)?.status == .transcribing
                        })
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        guard token == self.generation, let index = self.jobs.firstIndex(where: { $0.id == next.id }) else { break }
                        // Retry reads the fully committed checkpoint, without running inference again.
                        let message = "Couldn't save the transcript. Free space and retry. " + error.localizedDescription
                        self.jobs[index].status = .failed
                        self.jobs[index].message = message
                        self.issue = message
                        savedAllResults = false
                        break
                    }
                    guard token == self.generation, let index = self.jobs.firstIndex(where: { $0.id == next.id }) else { break }
                    self.jobs[index] = finished
                    self.cloud.update([finished], deleted: [], deferredIndex: true)
                    InferenceCalibration.shared.schedule(next.model)
                    self.completedJobs += 1
                    try? FileManager.default.removeItem(at: self.checkpointURL(next.id))
                    try? FileManager.default.removeItem(at: self.normalizedURL(next.id))
                } catch {
                    guard token == self.generation else { break }
                    if Task.isCancelled || error is CancellationError {
                        let checkpoint = try? FileCheckpointStore.position(self.checkpointURL(next.id), model: next.model)
                        self.change(next.id) { $0.status = .queued; $0.message = "Progress saved"; $0.progress = checkpoint?.fraction ?? 0 }
                        break
                    }
                    await worker.releaseModel()
                    guard token == self.generation else { break }
                    self.change(next.id) { $0.status = .failed; $0.message = error.localizedDescription }
                }
            }
            await worker.releaseModel()
        }
    }
    private func report(_ id: UUID, generation token: UUID, progress: Double, text: PreviewDelta) {
        guard token == generation, let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].status == .transcribing else { return }
        if preview.receive(text, for: id, fraction: progress), jobs[index].progress != progress {
            jobs[index].progress = progress
        }
        if sharedBackgroundTask == nil, background.hasExecution, backgroundStatus != background.message {
            backgroundStatus = background.message
        }
        background.report(file: jobs[index].name, fraction: progress, completed: completedJobs,
                          remaining: jobs.filter { $0.status == .queued || $0.status == .transcribing }.count)
    }
    func saveEdit(_ id: UUID, text: String, cues: [TranscriptCue], urgent: Bool) -> Task<Bool, Never> {
        if urgent {
            let saved = update(id, cues: cues, text: text)
            return Task { saved }
        }
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.status == .complete }) else { return Task { false } }
        let validated = cues.map(\.validatingWordTiming)
        jobs[index].transcript?.text = text
        jobs[index].transcript?.cues = validated.isEmpty ? nil : validated
        let write = completionCommit.edit(manifest, snapshot: {
            [self.jobs] + self.deletedBatches
        }, current: {
            guard let job = self.job(id), job.status == .complete else { return false }
            return job.transcript?.text == text && (job.transcript?.cues ?? []) == validated
        }, committed: {
            if let job = self.job(id) { self.cloud.update([job], deleted: [], deferredIndex: true) }
        }, failure: { self.issue = "Couldn't save your edits. " + $0.localizedDescription })
        if let note = jobs[index].savedNoteID, let store, store.recordings.contains(where: { $0.id == note }) {
            let copy = store.saveEdit(note, text: text, cues: validated, urgent: false)
            return Task {
                let savedBoth = await copy.value
                let savedFile = await write.value
                return savedBoth && savedFile
            }
        }
        return write
    }
    @discardableResult func update(_ id: UUID, cues: [TranscriptCue], text: String) -> Bool {
        let cues = cues.map(\.validatingWordTiming)
        guard change(id, { $0.transcript?.text = text; $0.transcript?.cues = cues.isEmpty ? nil : cues }) else { return false }
        if let note = job(id)?.savedNoteID, let store, store.recordings.contains(where: { $0.id == note }) {
            return store.update(note, text: text, cues: cues)
        }
        return true
    }
    func saveToNotes(_ ids: Set<UUID>) async throws {
        guard let store else { throw CaptionError.message("The recordings library isn’t available.") }
        for id in ids {
            try Task.checkCancellation()
            guard let job = job(id), job.status == .complete, var transcript = job.transcript else {
                throw CaptionError.message("This upload is no longer ready to save.")
            }
            if let saved = job.savedNoteID, store.recordings.contains(where: { $0.id == saved }) {
                guard store.update(saved, text: transcript.text, cues: transcript.cues) else {
                    throw CaptionError.message("Couldn’t update the saved recording. Free space and retry.")
                }
                continue
            }
            transcript.id = job.savedNoteID ?? transcript.id
            if store.cloudSync.isRecordingCleared(transcript.id) || store.deletedRecordings.contains(where: { $0.id == transcript.id }) {
                transcript.id = UUID()
            }
            let mediaID = transcript.id == job.transcript?.id ? id : transcript.id
            let filename = mediaID.uuidString + "-upload." + (source(job).pathExtension.isEmpty ? "bin" : source(job).pathExtension)
            let destination = VoiceStore.directory.appendingPathComponent("Recordings").appendingPathComponent(filename)
            let original = source(job)
            try await Task.detached(priority: .userInitiated) {
                let files = FileManager.default
                try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !files.fileExists(atPath: destination.path) {
                    let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pending")
                    defer { try? files.removeItem(at: staging) }
                    try files.copyItem(at: original, to: staging)
                    try files.moveItem(at: staging, to: destination)
                }
                let size = try original.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size > 0, try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
                    throw CaptionError.message("The saved copy of the audio is incomplete. The original upload was kept.")
                }
            }.value
            transcript.audioFile = filename
            let item = transcript
            try await store.saveImported(item) {
                guard let current = self.job(id), current.status == .complete else { return false }
                return current.transcript?.text == item.text && current.transcript?.cues == item.cues &&
                    current.savedNoteID == job.savedNoteID
            }
            guard change(id, { $0.savedNoteID = item.id }) else {
                throw CaptionError.message("The recording was saved, but the upload link could not be saved. Retry to link it.")
            }
        }
    }
    func delete(_ ids: Set<UUID>) async {
        queueMutations += 1
        defer { queueMutations -= 1; resumeProcessing() }
        let previousJobs = jobs, previousDeleted = deletedBatches
        var removed = jobs.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        let active = removed.contains { $0.status == .transcribing }
        let deletedAt = Date()
        for index in removed.indices { removed[index].deletedAt = deletedAt }
        for index in removed.indices where removed[index].status == .queued || removed[index].status == .transcribing {
            removed[index].status = .ready; removed[index].progress = 0; removed[index].message = nil
        }
        deletedBatches.append(removed); canUndoDelete = true
        jobs.removeAll { ids.contains($0.id) }
        // Commit removal before waiting for native inference to unwind. A kill at
        // any later point must restore the deletion, never the running upload.
        guard persist() else {
            jobs = previousJobs; deletedBatches = previousDeleted; canUndoDelete = !deletedBatches.isEmpty
            return
        }
        if active {
            generation = UUID()
            let cancelled = task
            cancelled?.cancel()
            await cancelled?.value
        }
        for id in ids where job(id) == nil { removeWorkFiles(id) }
    }
    func undoDelete() {
        guard let date = lastUploadDeletionDate,
              let batch = deletedBatches.last(where: { $0.contains { $0.deletedAt == date } }) else { return }
        restoreDeletedUploads(Set(batch.filter { $0.deletedAt == date }.map(\.id)))
    }
    func restoreDeletedUploads(_ ids: Set<UUID>) {
        let restored = deletedUploads.filter { ids.contains($0.id) }
        guard !restored.isEmpty else { return }
        let previousJobs = jobs, previousTrash = deletedBatches
        for var item in restored where job(item.id) == nil {
            item.deletedAt = nil
            jobs.append(item)
        }
        jobs.sort { $0.date < $1.date }
        removeFromTrash(ids)
        if !persist(restoring: Set(restored.map(\.id))) {
            jobs = previousJobs; deletedBatches = previousTrash; canUndoDelete = !deletedBatches.isEmpty
        }
    }
    func clearDeletedUploads(_ ids: Set<UUID>) {
        let cleared = deletedUploads.filter { ids.contains($0.id) }
        guard !cleared.isEmpty else { return }
        do {
            try cloud.clear(cleared)
            applyClearedUploads()
            persist(notifyCloud: false)
        } catch { issue = "Couldn't clear deleted uploads: " + error.localizedDescription }
    }
    func expireDeletedUploads(now: Date = .now) {
        let cutoff = now.addingTimeInterval(-RecentlyDeletedRetention.duration)
        clearDeletedUploads(Set(deletedUploads.filter { ($0.deletedAt ?? now) <= cutoff }.map(\.id)))
    }
    private func dateLegacyDeletedUploads() {
        let now = Date()
        var migrated = false
        for batch in deletedBatches.indices {
            for item in deletedBatches[batch].indices where deletedBatches[batch][item].deletedAt == nil {
                let id = deletedBatches[batch][item].id
                deletedBatches[batch][item].deletedAt = cloud.deletionDate(id) ?? now
                migrated = true
            }
        }
        if migrated { persist(notifyCloud: false) }
    }
    private func removeFromTrash(_ ids: Set<UUID>) {
        deletedBatches = deletedBatches.map { $0.filter { !ids.contains($0.id) } }.filter { !$0.isEmpty }
        canUndoDelete = !deletedBatches.isEmpty
    }
    @discardableResult
    private func applyClearedUploads() -> Bool {
        let cleared = cloud.clearedUploads
        guard !cleared.isEmpty else { return false }
        let previousCount = jobs.count + deletedUploads.count
        let ids = Set(cleared.map(\.id))
        jobs.removeAll { ids.contains($0.id) }
        removeFromTrash(ids)
        let files = FileManager.default
        for entry in cleared where entry.file == URL(fileURLWithPath: entry.file).lastPathComponent {
            let url = Self.directory.appendingPathComponent(entry.file)
            if files.fileExists(atPath: url.path) {
                do { try files.removeItem(at: url) }
                catch { issue = "Couldn't remove deleted upload files: " + error.localizedDescription }
            }
        }
        return jobs.count + deletedUploads.count != previousCount
    }
    #if DEBUG
    func backgroundTestSnapshot(_ id: UUID) -> [String: Any] {
        let item = job(id)
        let checkpoint = item.flatMap { try? FileCheckpointStore.load(checkpointURL(id), model: $0.model) }
        return ["id": id.uuidString, "status": item?.status.rawValue ?? "missing", "progress": item?.progress ?? 0,
                "checkpointSeconds": Double(checkpoint?.nextSample ?? 0) / 16000,
                "continuedTaskActive": background.continuedTaskActive,
                "applicationState": UIApplication.shared.applicationState.rawValue,
                "backgroundStatus": backgroundStatus, "timestamp": Date().timeIntervalSince1970]
    }
    #endif
    func refreshCloud() { cloud.start() }
    func resumeCloudAfterReset(completed: Bool = false) {
        if completed { completionCommit.didReset() }
        cloud.resumeAfterReset()
    }
    func reset() async {
        await cloud.suspendForReset()
        generation = UUID(); task?.cancel(); await task?.value; task = nil
        completionCommit.beginReset()
        jobs = []; deletedBatches = []; canUndoDelete = false; paused = false
    }
}

