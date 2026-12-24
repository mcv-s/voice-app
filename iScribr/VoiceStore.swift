import SwiftUI
import AVFoundation
import Speech
import OSLog

enum RecordingRetention: String {
    case ask, alwaysKeep, alwaysDelete
    static let key = "recordingRetention"
}

@MainActor
final class RecordingMeter: ObservableObject {
    struct Reading: Equatable {
        var level: Float = 0
        var seconds = 0
        var hint = "Tap Start, then speak or tap your microphone."
    }

    @Published private(set) var reading = Reading()

    func update(level: Float, elapsed: TimeInterval, hint: String) {
        let next = Reading(level: level, seconds: Int(max(0, elapsed)), hint: hint)
        if reading != next { reading = next }
    }
}

@MainActor
final class VoiceStore: ObservableObject {
    @Published var text = ""
    @Published var captionBlocks: [LiveCaptionBlock] = []
    @Published var captionScrollVersion = 0
    private(set) var captionsSkipped = false
    private var timeline = CaptionTimeline()

    let uploads = UploadQueue()
    let cloudSync = ICloudSync(directory: VoiceStore.directory)
    @Published var recordings: [Transcript] = []
    @Published private(set) var preparingLiveCaptions = false
    @Published var recording = false
    @Published var busy = false { didSet { if !busy { uploads.resumeProcessing() } } }
    @Published private(set) var paused = false
    @Published private(set) var muted = false
    @Published var ambientListening = UserDefaults.standard.object(forKey: "ambientListening") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ambientListening, forKey: "ambientListening"); syncAudioControls() }
    }
    @Published var status = "Ready"
    @Published var error: String?
    let recordingMeter = RecordingMeter()
    private var elapsed: TimeInterval = 0
    @Published var selectedModel: CaptionModel = .fastConformer {
        didSet { UserDefaults.standard.set(selectedModel.rawValue, forKey: "captionModel") }
    }
    var recordingModel: CaptionModel? {
        guard selectedModel.isSpeechModel, !selectedModel.isFileOnly, selectedModel.isSupported, ModelCatalog.installed(selectedModel) else { return nil }
        return selectedModel
    }
    let models = ModelLibrary()
    let liveActivity = RecordingActivityController()
    private var finishBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    let notesAISettings = NotesAISettings()
    @Published var generatingNotesID: UUID?
    @Published var notesAIMessage = ""
    private let notesAI = NotesAI()
    private var notesAITask: Task<Void, Never>?
    private var attemptedNotes: Set<UUID> = []
    private var activeNotesModel: CaptionModel = .notesAI

    @Published var refiningID: UUID?
    @Published private(set) var lastProcessedRecordingID: UUID?
    @Published var refinementStatus = ""
    @Published private(set) var refinementProgress = 0.0
    private let refinementAudio = RefinementAudio()
    private var sessionRefinementModel: CaptionModel = .whisperBase
    private var refinementTask: Task<Void, Never>?
    @Published var lastSavedID: UUID?
    @Published private(set) var recordingAwaitingDecisionID: UUID?
    private var asksToKeepStoppedRecording = false
    @Published private(set) var activeRecordingID: UUID?
    private var sessionCaptionModel: CaptionModel = .zipformer
    private var lastCheckpoint = Date.distantPast
    private let checkpointWriter = RecordingCheckpoint(directory: VoiceStore.directory)
    private let recognizer = CaptionEngine()
    private let audio = AudioCapture()
    private var loop: Task<Void, Never>?
    private var meter: Task<Void, Never>?
    private var started = Date()
    private var interruption: NSObjectProtocol?
    nonisolated static let directory = AppStoragePaths.directory
    @Published private(set) var deletedRecordings: [Transcript] = []
    private var trashURL: URL { Self.directory.appendingPathComponent("recently-deleted.json") }
    private var historyURL: URL { Self.directory.appendingPathComponent("transcripts.json") }

    init() {
        selectedModel = CaptionModel(rawValue: UserDefaults.standard.string(forKey: "captionModel") ?? "") ?? .fastConformer
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            deletedRecordings = (try? JSONDecoder().decode([Transcript].self, from: Data(contentsOf: trashURL))) ?? []
            if dateLegacyDeletedRecordings() { _ = writeTrash(deletedRecordings) }
            if FileManager.default.fileExists(atPath: historyURL.path) {
                recordings = try JSONDecoder().decode([Transcript].self, from: Data(contentsOf: historyURL))
                let trashedIDs = Set(deletedRecordings.map(\.id))
                recordings.removeAll { trashedIDs.contains($0.id) }
                var recoveredLegacyRecording = false
                for index in recordings.indices where recordings[index].unfinished == true {
                    if let url = audioURL(for: recordings[index]), let audio = try? AVAudioFile(forReading: url) {
                        recordings[index].duration = Double(audio.length) / audio.processingFormat.sampleRate
                        recordings[index].unfinished = false
                        recoveredLegacyRecording = true
                    }
                }
                if recoveredLegacyRecording { persist() }
            }
            if applyClearedRecordings() { persist(); persistTrash() }
            recoverRecordingCheckpoints()
            recoverTemporaryAudio()
        } catch { self.error = "Couldn't read saved transcripts: \(error.localizedDescription)" }
        cloudSync.onRestore = { [weak self] recordings, deleted in
            guard let self else { return }
            // Never replace a recording while its audio and captions are changing.
            let active = self.recordings.first { $0.id == self.activeRecordingID }
            self.recordings = recordings.filter { $0.id != self.activeRecordingID }
            if let active { self.recordings.insert(active, at: 0) }
            self.deletedRecordings = deleted.filter { $0.id != self.activeRecordingID }
            self.dateLegacyDeletedRecordings()
            self.applyClearedRecordings()
            self.persist(); self.persistTrash()
            self.expireDeletedRecordings()
        }
        cloudSync.update(recordings: recordings, deleted: deletedRecordings)
        expireDeletedRecordings()
        cloudSync.start()
        uploads.connect(to: self)
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in self?.stop(reason: "Audio interruption began") }
        }
    }

    private func recoverRecordingCheckpoints() {
        let files = FileManager.default
        let folder = RecordingCheckpoint.folder(in: Self.directory)
        guard let items = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        var recovered: [URL] = []
        for url in items where url.pathExtension == "json" {
            do {
                var item = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: url))
                guard item.id.uuidString == url.deletingPathExtension().lastPathComponent,
                      let name = item.audioFile, name == item.id.uuidString + ".caf" else { continue }
                if cloudSync.isRecordingCleared(item.id) ||
                    deletedRecordings.contains(where: { $0.id == item.id }) ||
                    recordings.contains(where: { $0.id == item.id && $0.unfinished != true }) {
                    try? files.removeItem(at: url)
                    continue
                }
                if item.duration == 0, let audio = audioURL(for: item), !files.fileExists(atPath: audio.path) {
                    // Startup was interrupted before an audio file was created.
                    try? files.removeItem(at: url)
                    continue
                }
                let audio = try RecordingCheckpoint.promoteAudio(in: Self.directory, named: name)
                if let file = try? AVAudioFile(forReading: audio) {
                    item.duration = Double(file.length) / file.processingFormat.sampleRate
                }
                item.unfinished = false
                recordings.removeAll { $0.id == item.id }
                recordings.append(item)
                recovered.append(url)
            } catch { self.error = "Couldn't recover an interrupted recording: " + error.localizedDescription }
        }
        if !recovered.isEmpty {
            recordings.sort { $0.date > $1.date }
            if persist() {
                for url in recovered { try? files.removeItem(at: url) }
            }
        }
    }

    private func recoverTemporaryAudio() {
        let manager = FileManager.default
        guard let leftovers = try? manager.contentsOfDirectory(at: RefinementAudio.directory, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let audio = leftovers.filter { $0.pathExtension == "caf" }
        let whole = audio.filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
        let candidates = whole.isEmpty ? audio : whole
        for source in candidates {
            guard let file = try? AVAudioFile(forReading: source), file.length > 0 else { continue }
            let id = UUID(), name = id.uuidString + ".caf"
            let destination = Self.directory.appendingPathComponent("Recordings").appendingPathComponent(name)
            do {
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let created = (try? source.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                try manager.moveItem(at: source, to: destination)
                var transcript = Transcript(id: id, text: "", audioFile: name, generatedTitle: whole.isEmpty ? "Recovered audio fragment" : "Recovered recording", duration: Double(file.length) / file.processingFormat.sampleRate)
                transcript.date = created
                recordings.insert(transcript, at: 0)
            } catch { self.error = "Recoverable audio is still in temporary storage: " + error.localizedDescription }
        }
        if !whole.isEmpty {
            let archive = Self.directory.appendingPathComponent("RecoveredAudioFragments", isDirectory: true)
            try? manager.createDirectory(at: archive, withIntermediateDirectories: true)
            for fragment in audio where !whole.contains(fragment) { try? manager.moveItem(at: fragment, to: archive.appendingPathComponent(fragment.lastPathComponent)) }
        }
        // Never discard unknown or unreadable audio during recovery.
        if !candidates.isEmpty { persist() }
    }

    func start(saveAudio: Bool = true) async {
        guard !recording, !busy, recordingAwaitingDecisionID == nil else { return }
        preparingLiveCaptions = true
        busy = true
        await uploads.suspendForRecording()
        notesAITask?.cancel()
        await notesAITask?.value
        generatingNotesID = nil
        refinementTask?.cancel()
        await refinementTask?.value
        if refiningID != nil { refinementStatus = "Refinement cancelled · live transcript kept" }
        refiningID = nil
        defer {
            if !recording { preparingLiveCaptions = false }
            busy = false
        }
        let allowed: Bool
        #if DEBUG
        // Fixture capture never opens a microphone or an AVAudioSession.
        if ProcessInfo.processInfo.arguments.contains("--microphone-fixture") { allowed = true }
        else {
            allowed = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
            }
        }
        #else
        allowed = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
        }
        #endif
        guard allowed else {
            error = "Allow microphone access for iScribr in iOS Settings → Privacy & Security → Microphone, then try again."
            return
        }
        guard let sessionModel = recordingModel else {
            error = "Choose an installed voice model in Settings → Models first."
            return
        }
        sessionCaptionModel = sessionModel
        if sessionModel == .apple {
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard permission == .authorized else {
                error = "Allow speech recognition for iScribr in iOS Settings, or choose a downloaded voice model in Settings → Models."
                return
            }
        }
        var pendingID: UUID?
        do {
            status = "Loading captions…"
            try await recognizer.start(model: sessionModel, incremental: true)
            lastSavedID = nil
            timeline = CaptionTimeline(); captionBlocks = []; captionsSkipped = false
            let id = UUID()
            pendingID = id
            let name = id.uuidString + ".caf"
            let item = Transcript(id: id, text: "", audioFile: name, unfinished: true, duration: 0)
            _ = try await checkpointWriter.save(item, blocks: [], elapsed: 0)
            let destination = RecordingCheckpoint.stagedAudio(in: Self.directory, named: name)
            try await refinementAudio.start(at: destination)
            paused = false; muted = false; syncAudioControls()
            try audio.start(bufferedCaptions: !sessionModel.isLive, audioSink: { [refinementAudio] samples in refinementAudio.enqueue(samples) })
            activeRecordingID = id
            recordings.insert(item, at: 0)
            lastCheckpoint = Date()
            recordingMeter.update(level: 0, elapsed: 0, hint: "Speak or tap your microphone to test it.")
            text = ""; elapsed = 0; started = Date(); recording = true
            DisplaySleep.prevent(.recording, while: true)
            status = "Listening"
            await liveActivity.start(id: id)
            var lastSignal = Date()
            meter = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if let failure = self.refinementAudio.recordingError() { self.error = failure; self.stop(reason: "Audio file error"); return }
                    let input = self.audio.microphoneSnapshot()
                    guard !Task.isCancelled else { return }
                    self.elapsed = Double(input.convertedFrames) / 16000
                    let level = max(input.level, self.recordingMeter.reading.level * 0.75)
                    let hint: String
                    if input.decibels > -50 { lastSignal = Date() }
                    if self.paused { hint = "Paused" }
                    else if self.muted { hint = "Muted" }
                    else if Date().timeIntervalSince(self.started) > 2 && input.receivedBuffers == 0 {
                        hint = "No audio arriving. Check the microphone input and permissions."
                    } else if Date().timeIntervalSince(self.started) > 2 && input.convertedFrames == 0 {
                        hint = "Microphone connected, but audio isn't reaching captions."
                    } else if Date().timeIntervalSince(lastSignal) > 3 {
                        hint = "Input is quiet. Speak or tap the microphone to test it."
                    } else {
                        hint = "Microphone active"
                    }
                    self.recordingMeter.update(level: level, elapsed: self.elapsed, hint: hint)
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            loop = Task { [weak self] in await self?.process() }
        } catch {
            await recognizer.cancel()
            audio.stop()
            audio.clearBufferedAudio()
            _ = await refinementAudio.close()
            if let id = pendingID {
                let staged = RecordingCheckpoint.stagedAudio(in: Self.directory, named: id.uuidString + ".caf")
                if let file = try? AVAudioFile(forReading: staged), file.length > 0 {
                    recoverRecordingCheckpoints()
                } else {
                    try? FileManager.default.removeItem(at: staged)
                    try? FileManager.default.removeItem(at: RecordingCheckpoint.metadata(in: Self.directory, id: id))
                }
            }
            liveActivity.end(elapsed: elapsed, saved: false)
            self.error = error.localizedDescription; status = "Couldn't start"
        }
    }

    private func process() async {
        do {
            while recording {
                if let slice = try audio.takeLatest() { try await consume(slice) }
                else {
                    if let update = try await recognizer.poll() { apply(update) }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
            }
            while let tail = try audio.takeLatest(final: true) { try await consume(tail) }
            apply(try await recognizer.accept([], final: true))
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").error("Capture loop ended: \(error.localizedDescription, privacy: .public)")
            self.error = error.localizedDescription
            stop(reason: "Recognition error")
        }
        await recognizer.cancel()
        let closedAudio = await refinementAudio.close()
        if let failure = refinementAudio.recordingError() { error = failure }
        if let closedAudio, let file = try? AVAudioFile(forReading: closedAudio) {
            elapsed = Double(file.length) / file.processingFormat.sampleRate
        }
        audio.stop(); audio.clearBufferedAudio(); recording = false; meter?.cancel(); meter = nil
        recordingMeter.update(level: 0, elapsed: elapsed, hint: recordingMeter.reading.hint)
        DisplaySleep.prevent(.recording, while: false)
        let savedID = activeRecordingID
        await checkpoint(final: true)
        var promoted = false
        if let index = recordings.firstIndex(where: { $0.id == savedID }), let name = recordings[index].audioFile {
            do {
                _ = try RecordingCheckpoint.promoteAudio(in: Self.directory, named: name)
                recordings[index].unfinished = false
                promoted = true
            } catch { self.error = "Recording audio is still in local recovery: " + error.localizedDescription }
        }
        activeRecordingID = nil
        let saved = promoted && persist()
        if saved, let savedID { try? FileManager.default.removeItem(at: RecordingCheckpoint.metadata(in: Self.directory, id: savedID)) }
        let retention = UserDefaults.standard.string(forKey: RecordingRetention.key)
            .flatMap(RecordingRetention.init(rawValue:)) ?? .ask
        let stopChoice = asksToKeepStoppedRecording && saved ? retention : .alwaysKeep
        asksToKeepStoppedRecording = false
        status = saved ? "Saved" : "Recovery pending"
        switch stopChoice {
        case .ask: recordingAwaitingDecisionID = savedID
        case .alwaysKeep: lastSavedID = savedID
        case .alwaysDelete:
            if let savedID, !discardStoppedRecording(savedID) { lastSavedID = savedID }
        }
        liveActivity.end(elapsed: elapsed, saved: saved)
        endFinishingBackgroundTask()
        loop = nil
        busy = false
        if saved, let id = lastSavedID { generateNotes(id) }
    }
    private func checkpoint(final: Bool = false) async {
        guard let id = activeRecordingID, let index = recordings.firstIndex(where: { $0.id == id }), final || Date().timeIntervalSince(lastCheckpoint) >= 2 else { return }
        lastCheckpoint = Date()
        let recording = recordings[index]
        let blocks = timeline.blocks
        do {
            let snapshot = try await checkpointWriter.save(recording, blocks: blocks, elapsed: elapsed)
            updateRecordingSnapshot(snapshot)
        } catch {
            self.error = "Couldn't save recording checkpoint: " + error.localizedDescription
            if final {
                // The library save can still succeed after a checkpoint write fails.
                updateRecordingSnapshot(RecordingCheckpoint.snapshot(recording, blocks: blocks, elapsed: elapsed))
            }
        }
    }
    private func updateRecordingSnapshot(_ snapshot: Transcript) {
        guard let index = recordings.firstIndex(where: { $0.id == snapshot.id }) else { return }
        var recording = recordings[index]
        recording.text = snapshot.text
        recording.duration = snapshot.duration
        recording.cues = snapshot.cues
        recordings[index] = recording
        text = snapshot.text
    }
    private func consume(_ slice: LiveAudioSlice) async throws {
        if slice.skippedFrames > 0 || slice.restartStream { apply(try await recognizer.skip(to: Double(slice.startFrame) / 16000)) }
        try await consume(slice.samples)
    }
    private func consume(_ samples: [Float]) async throws {
        apply(try await recognizer.accept(samples))
        preparingLiveCaptions = false
        await checkpoint()
    }
    private func apply(_ result: CaptionResult) {
        guard !result.lines.isEmpty else { return }
        if !captionsSkipped { captionsSkipped = result.lines.contains { $0.id.hasPrefix("catchup-") } }
        let changes = timeline.update(result.lines, sentenceCase: sessionCaptionModel.usesSentenceCase)
        if changes.visible { captionBlocks = timeline.blocks }
        if changes.text { captionScrollVersion += 1 }
    }
    func copyableCaptionText() -> String {
        activeRecordingID == nil ? text : timeline.text
    }

    private func refine(_ transcript: Transcript, audioURL: URL, model: CaptionModel) {
        refiningID = transcript.id
        lastProcessedRecordingID = transcript.id
        refinementProgress = 0
        refinementStatus = "Processing recording…"
        refinementTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.refiningID == transcript.id { self.refiningID = nil; self.uploads.resumeProcessing() } }
            do {
                let result = try await FileTranscriber().transcribe(audioURL, model: model, recordedPCM: true) { [weak self] progress, _ in
                    await self?.updateRefinementProgress(progress, for: transcript.id)
                }
                guard !Task.isCancelled, self.refiningID == transcript.id,
                      let index = self.recordings.firstIndex(where: { $0.id == transcript.id }) else { return }
                guard self.recordings[index].text == transcript.text else {
                    self.refinementStatus = "The transcript was edited during processing. Your edits were kept."
                    return
                }
                guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.refinementStatus = "No speech was found. The previous transcript was kept."
                    return
                }
                self.recordings[index].originalText = self.recordings[index].originalText ?? transcript.text
                self.recordings[index].text = result.text
                self.recordings[index].cues = result.cues
                if !self.recording && self.text == transcript.text { self.text = result.text }
                self.persist()
                self.refinementProgress = 1
                self.refinementStatus = "Recording processed · original preserved"
                self.generateNotes(transcript.id)
            } catch is CancellationError {
                self.refinementStatus = "Processing cancelled · previous transcript kept"
            } catch { self.refinementStatus = error.localizedDescription }
        }
    }
    private func updateRefinementProgress(_ progress: Double, for id: UUID) {
        if refiningID == id { refinementProgress = progress }
    }

    func isSelected(_ model: CaptionModel) -> Bool {
        guard ModelCatalog.installed(model) else { return false }
        if model.isNotesAI { return notesAISettings.selectedModel == model }
        if model == .speakers { return selectedModel.spec?.family == "moonshine" && UserDefaults.standard.bool(forKey: "betaSpeakers") }
        return AppLayout.isDesktop || model.isFileOnly ? UploadPreferences.model == model : recordingModel == model
    }
    func modelInUse(_ model: CaptionModel) -> Bool {
        uploads.activeModel == model || (activeRecordingID != nil && (model == sessionCaptionModel || model == .speakers)) ||
        (refiningID != nil && (model == sessionRefinementModel || model == .speakers)) || (generatingNotesID != nil && model == activeNotesModel)
    }
    func selectModel(_ model: CaptionModel) {
        guard ModelCatalog.installed(model), model.isSupported, model != .speakers else { return }
        if model.isNotesAI {
            notesAISettings.selectedModel = model
        } else if !AppLayout.isDesktop && !model.isFileOnly {
            selectRecordingModel(model)
            return
        } else {
            UserDefaults.standard.set(model.id, forKey: "uploadModel")
        }
        models.prepareNeuralEngine(for: model)
        models.notice("Model is selected.")
    }

    func selectRecordingModel(_ model: CaptionModel) {
        guard model.isSpeechModel, !model.isFileOnly, model.isSupported, ModelCatalog.installed(model) else { return }
        selectedModel = model
        models.prepareNeuralEngine(for: model)
        models.notice(recording || busy ? "Model selected. This choice applies to the next recording." : "Model is selected.")
    }

    func refineRecording(_ id: UUID, model: CaptionModel) {
        guard !recording, !busy, uploads.activeModel == nil, refiningID == nil, generatingNotesID == nil else { error = "Wait for the current recording or processing to finish."; return }
        guard let item = recordings.first(where: { $0.id == id }), let audio = audioURL(for: item) else { error = "This recording has no saved audio to transcribe again."; return }
        guard ModelCatalog.installed(model), model.canTranscribeFiles else { error = "Download \(model.title) in Models before running this pass."; return }
        sessionRefinementModel = model
        refine(item, audioURL: audio, model: model)
    }
    func generateNotes(_ id: UUID, force: Bool = false, title: Bool? = nil, summary: Bool? = nil) {
        let wantsTitle = title ?? (force || notesAISettings.automaticTitles)
        let wantsSummary = summary ?? (force || notesAISettings.automaticSummaries)
        guard wantsTitle || wantsSummary else { return }
        guard notesAISettings.installed else { if force { error = "Download a local language model in Models → Titles & summaries first." }; return }
        guard !recording, !busy, uploads.activeModel == nil, (!force || refiningID == nil), force || !attemptedNotes.contains(id),
              let transcript = recordings.first(where: { $0.id == id }), !transcript.text.isEmpty else { return }
        let model = notesAISettings.selectedModel; activeNotesModel = model
        notesAITask?.cancel()
        let previous = notesAITask
        attemptedNotes.insert(id)
        generatingNotesID = id; notesAIMessage = wantsTitle && wantsSummary ? "Creating title and summary…" : wantsTitle ? "Creating title…" : "Creating summary…"
        notesAITask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if Task.isCancelled { if self.generatingNotesID == id { self.generatingNotesID = nil; self.uploads.resumeProcessing() }; self.attemptedNotes.remove(id); return }
            defer {
                if self.generatingNotesID == id { self.generatingNotesID = nil; self.uploads.resumeProcessing() }
                if !Task.isCancelled { self.resumePendingNotes() }
            }
            do {
                let result = try await self.notesAI.generate(text: transcript.text, model: model)
                guard !Task.isCancelled, let index = self.recordings.firstIndex(where: { $0.id == id }), self.recordings[index].text == transcript.text else { return }
                if wantsTitle && self.recordings[index].generatedTitle == transcript.generatedTitle { self.recordings[index].generatedTitle = result.title }
                if wantsSummary { self.recordings[index].summary = result.summary }
                self.persist(); self.notesAIMessage = ""
            } catch is CancellationError { self.notesAIMessage = ""; self.attemptedNotes.remove(id) }
            catch { self.notesAIMessage = error.localizedDescription }
        }
    }
    func cancelNotesAI() {
        notesAITask?.cancel(); generatingNotesID = nil; notesAIMessage = ""
    }
    func resumePendingNotes() {
        guard !recording, !busy, refiningID == nil, generatingNotesID == nil,
              let next = recordings.first(where: { $0.id != recordingAwaitingDecisionID && ((notesAISettings.automaticSummaries && $0.summary == nil) || (notesAISettings.automaticTitles && $0.generatedTitle == nil)) && !$0.text.isEmpty && !attemptedNotes.contains($0.id) }) else { return }
        generateNotes(next.id)
    }
    func rename(_ id: UUID, title: String) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].generatedTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)); persist()
    }
    func saveImported(_ transcript: Transcript) {
        guard !cloudSync.isRecordingCleared(transcript.id) else { return }
        recordings.removeAll { $0.id == transcript.id }
        deletedRecordings.removeAll { $0.id == transcript.id }
        recordings.insert(transcript, at: 0); persist(); persistTrash()
    }
    func update(_ id: UUID, text: String, cues: [TranscriptCue]? = nil) {
        if generatingNotesID == id { notesAITask?.cancel(); generatingNotesID = nil }
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        let old = recordings[index].text
        if recordings[index].originalText == nil { recordings[index].originalText = old }
        recordings[index].text = text
        recordings[index].cues = cues?.isEmpty == false ? cues?.map(\.validatingWordTiming) : nil
        recordings[index].summary = nil
        if !recording && self.text == old { self.text = text }
        persist()
    }
    private func syncAudioControls() { audio.setControls(paused: paused, muted: muted, ambient: ambientListening) }
    func togglePause() {
        guard recording else { return }
        paused.toggle(); syncAudioControls(); status = paused ? "Paused" : muted ? "Muted" : "Listening"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed)
    }
    func toggleMute() {
        guard recording else { return }
        muted.toggle(); syncAudioControls(); status = paused ? "Paused" : muted ? "Muted" : "Listening"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed)
    }
    func stop(reason: String = "Stop button", askToKeep: Bool = false) {
        guard recording else { return }
        asksToKeepStoppedRecording = askToKeep
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").notice("Stopping capture: \(reason, privacy: .public)")
        elapsed = Double(audio.microphoneSnapshot().convertedFrames) / 16000
        preparingLiveCaptions = false
        recording = false; busy = true; audio.stop(); meter?.cancel()
        recordingMeter.update(level: 0, elapsed: elapsed, hint: recordingMeter.reading.hint)
        status = "Finishing…"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed, phase: "Finishing")
        if finishBackgroundTask == .invalid {
            finishBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save recording") { [weak self] in
                Task { @MainActor in self?.endFinishingBackgroundTask() }
            }
        }
    }
    func finishRecordingDecision(_ id: UUID, keep: Bool) {
        guard recordingAwaitingDecisionID == id else { return }
        recordingAwaitingDecisionID = nil
        if keep {
            lastSavedID = id
            generateNotes(id)
        } else if !discardStoppedRecording(id) { lastSavedID = id }
    }
    private func discardStoppedRecording(_ id: UUID) -> Bool {
        delete(id)
        guard !recordings.contains(where: { $0.id == id }) else { return false }
        text = ""; captionBlocks = []; timeline = CaptionTimeline(); captionsSkipped = false
        status = "Ready"
        recordingMeter.update(level: 0, elapsed: 0, hint: RecordingMeter.Reading().hint)
        return true
    }
    private func endFinishingBackgroundTask() {
        guard finishBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(finishBackgroundTask); finishBackgroundTask = .invalid
    }
    func audioURL(for transcript: Transcript) -> URL? {
        guard let name = transcript.audioFile, name == URL(fileURLWithPath: name).lastPathComponent else { return nil }
        if transcript.unfinished == true {
            let staged = RecordingCheckpoint.stagedAudio(in: Self.directory, named: name)
            if FileManager.default.fileExists(atPath: staged.path) { return staged }
        }
        return Self.directory.appendingPathComponent("Recordings").appendingPathComponent(name)
    }
    func delete(_ id: UUID) {
        guard activeRecordingID != id else { error = "Stop this recording before deleting it."; return }
        guard var item = recordings.first(where: { $0.id == id }) else { return }
        item.deletedAt = .now
        let trash = [item] + deletedRecordings.filter { $0.id != id }
        guard writeTrash(trash) else { return }
        if refiningID == id { refinementTask?.cancel(); refiningID = nil }
        if generatingNotesID == id { notesAITask?.cancel(); generatingNotesID = nil }
        recordings.removeAll { $0.id == id }
        deletedRecordings = trash
        if lastSavedID == id { lastSavedID = nil }
        persist()
    }
    func undoDelete() {
        guard let id = deletedRecordings.first?.id else { return }
        restoreDeletedRecording(id)
    }
    func restoreDeletedRecording(_ id: UUID) {
        restoreDeletedRecordings([id])
    }
    func restoreDeletedRecordings(_ ids: Set<UUID>) {
        let restored = deletedRecordings.filter { ids.contains($0.id) }.map { item in
            var item = item
            item.deletedAt = nil
            return item
        }
        guard !restored.isEmpty else { return }
        let previous = recordings
        recordings.removeAll { ids.contains($0.id) }
        recordings.append(contentsOf: restored)
        recordings.sort { $0.date > $1.date }
        let trash = deletedRecordings.filter { !ids.contains($0.id) }
        guard persist(sync: false), writeTrash(trash) else {
            recordings = previous
            return
        }
        deletedRecordings = trash
        cloudSync.update(recordings: savedLibrary, deleted: trash)
    }
    func clearDeletedRecordings(_ ids: Set<UUID>? = nil) {
        let toClear = deletedRecordings.filter { ids?.contains($0.id) ?? true }
        guard !toClear.isEmpty else { return }
        do {
            try cloudSync.clearRecordings(toClear)
            applyClearedRecordings()
            persist()
            persistTrash()
        } catch { self.error = "Couldn't clear Recently Deleted: " + error.localizedDescription }
    }
    func expireDeletedRecordings(now: Date = .now) {
        let cutoff = now.addingTimeInterval(-RecentlyDeletedRetention.duration)
        clearDeletedRecordings(Set(deletedRecordings.filter { ($0.deletedAt ?? now) <= cutoff }.map(\.id)))
    }
    func expireRecentlyDeleted() {
        expireDeletedRecordings()
        uploads.expireDeletedUploads()
    }
    @discardableResult
    private func dateLegacyDeletedRecordings() -> Bool {
        let date = Date()
        var changed = false
        for index in deletedRecordings.indices where deletedRecordings[index].deletedAt == nil {
            deletedRecordings[index].deletedAt = cloudSync.recordingDeletionDate(deletedRecordings[index].id) ?? date
            changed = true
        }
        deletedRecordings.sort { ($0.deletedAt ?? date) > ($1.deletedAt ?? date) }
        return changed
    }
    @discardableResult
    private func applyClearedRecordings() -> Bool {
        let cleared = cloudSync.clearedRecordings
        guard !cleared.isEmpty else { return false }
        let previousCount = recordings.count + deletedRecordings.count
        recordings.removeAll { cloudSync.isRecordingCleared($0.id) }
        deletedRecordings.removeAll { cloudSync.isRecordingCleared($0.id) }
        let retainedAudio = Set((recordings + deletedRecordings).compactMap(\.audioFile))
        let files = FileManager.default
        for item in cleared {
            var urls = [RecordingCheckpoint.metadata(in: Self.directory, id: item.id)]
            if let name = item.audioFile, !retainedAudio.contains(name), let audio = audioURL(for: item) {
                urls.append(audio)
                urls.append(RecordingCheckpoint.stagedAudio(in: Self.directory, named: name))
            }
            for url in urls where files.fileExists(atPath: url.path) {
                do { try files.removeItem(at: url) }
                catch { self.error = "Couldn't remove deleted recording files: " + error.localizedDescription }
            }
        }
        return recordings.count + deletedRecordings.count != previousCount
    }
    private func persistTrash() {
        if writeTrash(deletedRecordings) {
            cloudSync.update(recordings: savedLibrary, deleted: deletedRecordings)
        }
    }
    private func writeTrash(_ trash: [Transcript]) -> Bool {
        do {
            try JSONEncoder().encode(trash).write(to: trashURL, options: .atomic)
            return true
        }
        catch { self.error = "Couldn't save deleted recording recovery: " + error.localizedDescription; return false }
    }
    func removeModel(_ model: CaptionModel) {
        guard model != .apple else { models.report("Apple manages its speech files in iOS Settings."); return }
        guard !modelInUse(model), models.downloading != model else { models.report("This model is in use. Wait for processing to finish before removing it."); return }
        if model.isSpeechModel && !model.isFileOnly {
            let alternatives = CaptionModel.speechModels.filter { !$0.isFileOnly && $0 != model && $0 != .apple && $0.isSupported && ModelCatalog.installed($0) }
            guard let fallback = alternatives.first else {
                models.report("Download another voice model before removing your only downloaded voice model.")
                return
            }
            if selectedModel == model { selectRecordingModel(alternatives.contains(.fastConformer) ? .fastConformer : fallback) }
        }
        if model.isNotesAI && notesAISettings.selectedModel == model { notesAISettings.enabled = false }
        if model == .speakers { UserDefaults.standard.set(false, forKey: "betaSpeakers") }
        models.remove(model)
    }
    func resetApp() async -> Bool {
        guard !recording, !busy else { error = "Stop recording before resetting."; return false }
        notesAITask?.cancel(); refinementTask?.cancel()
        await notesAITask?.value; await refinementTask?.value
        guard models.downloading == nil, !models.importingLinkedModel else { error = "Cancel the model download before resetting."; return false }
        await uploads.reset()
        do {
            await cloudSync.suspendForReset()
            await liveActivity.clearOrphans()
            if FileManager.default.fileExists(atPath: Self.directory.path) { try FileManager.default.removeItem(at: Self.directory) }
            if FileManager.default.fileExists(atPath: RefinementAudio.directory.path) { try FileManager.default.removeItem(at: RefinementAudio.directory) }
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: ModelCatalog.root, withIntermediateDirectories: true)
            for url in try FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil) where ["iScribrExport-", "VoiceAppExport-"].contains(where: { url.lastPathComponent.hasPrefix($0) }) { try FileManager.default.removeItem(at: url) }
            if let bundle = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: bundle) }
            UserDefaults.standard.set(false, forKey: "setupComplete")
            UserDefaults.standard.set(36.0, forKey: "captionSize")
            UserDefaults.standard.set("system", forKey: "appearanceMode")
            UserDefaults.standard.set(true, forKey: "bottomNavigation")
            selectedModel = .fastConformer; ambientListening = true
            notesAISettings.enabled = false; notesAISettings.selectedModel = .notesAI; recordings = []; deletedRecordings = []; attemptedNotes = []
            text = ""; captionBlocks = []; timeline = CaptionTimeline(); captionsSkipped = false
            elapsed = 0; recordingMeter.update(level: 0, elapsed: 0, hint: RecordingMeter.Reading().hint)
            lastSavedID = nil; error = nil
            generatingNotesID = nil; refiningID = nil; refinementStatus = ""; notesAIMessage = ""; status = "Ready"
            models.didReset(); persist(); persistTrash()
            cloudSync.resumeAfterReset()
            uploads.resumeCloudAfterReset()
            return true
        } catch { cloudSync.resumeAfterReset(); uploads.resumeCloudAfterReset(); self.error = "Reset couldn't finish: " + error.localizedDescription; return false }
    }
    private var savedLibrary: [Transcript] {
        recordings.filter { item in
            guard item.id != activeRecordingID else { return false }
            guard item.unfinished == true, let name = item.audioFile else { return true }
            return !FileManager.default.fileExists(atPath: RecordingCheckpoint.stagedAudio(in: Self.directory, named: name).path)
        }
    }

    @discardableResult
    private func persist(sync: Bool = true) -> Bool {
        do {
            let library = savedLibrary
            try JSONEncoder().encode(library).write(to: historyURL, options: .atomic)
            if sync { cloudSync.update(recordings: library, deleted: deletedRecordings) }
            return true
        }
        catch { self.error = "Couldn't save: \(error.localizedDescription). Copy the text before closing."; return false }
    }
}

#if DEBUG
extension VoiceStore {
    func runRecordFixesTestIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--record-fixes-test") else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var report: [String: Any] = [:]
        let previous = selectedModel, previousFile = UserDefaults.standard.string(forKey: "uploadModel")
        defer { selectedModel = previous; UserDefaults.standard.set(previousFile, forKey: "uploadModel"); recording = false; busy = false; activeRecordingID = nil }
        do {
            report["continuous_audio_latest_buffer"] = try await AudioCapture.backlogRecordingSmokeTest()
            report["ambient_pause_mute"] = try await AudioCapture.controlSmokeTest()
            sessionCaptionModel = .moonshineSmall; recording = true; generatingNotesID = UUID()
            selectRecordingModel(.moonshineTiny)
            report["selection_works_while_busy"] = selectedModel == .moonshineTiny && sessionCaptionModel == .moonshineSmall && models.message.contains("next recording")
            recording = false; generatingNotesID = nil
            if !ModelCatalog.installed(.whisperTiny) { await models.install(.whisperTiny) }
            guard ModelCatalog.installed(.whisperTiny) else { throw CaptionError.message(models.message) }
            selectModel(.whisperTiny)
            report["real_download_and_selection"] = recordingModel == .whisperTiny && isSelected(.whisperTiny) &&
                UserDefaults.standard.string(forKey: "uploadModel") == previousFile
            let file = try AVAudioFile(forReading: docs.appendingPathComponent("streaming-fixture.wav"))
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            let turn = samples + [Float](repeating: 0, count: 48000)
            timeline = CaptionTimeline()
            try await recognizer.start(model: .moonshineSmall, incremental: true)
            for offset in stride(from: 0, to: turn.count, by: 1600) { try await consume(Array(turn[offset..<min(offset + 1600, turn.count)])) }
            apply(try await recognizer.skip(to: Double(turn.count * 2) / 16000))
            for offset in stride(from: 0, to: turn.count, by: 1600) { try await consume(Array(turn[offset..<min(offset + 1600, turn.count)])) }
            apply(try await recognizer.accept([], final: true))
            report["latest_caption_after_gap"] = timeline.blocks.contains { $0.start >= Double(turn.count * 2) / 16000 && $0.text.lowercased().contains("good morning") }
            report["speaker_beta_default_off"] = !UserDefaults.standard.bool(forKey: "betaSpeakers")
            report["summaries_beta_default_off"] = !notesAISettings.enabled
            report["passed"] = ["continuous_audio_latest_buffer", "ambient_pause_mute", "selection_works_while_busy", "real_download_and_selection", "latest_caption_after_gap", "speaker_beta_default_off", "summaries_beta_default_off"].allSatisfy { report[$0] as? Bool == true }
        } catch { report["passed"] = false; report["error"] = error.localizedDescription }
        await recognizer.cancel()
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: docs.appendingPathComponent("record-fixes-result.json"), options: .atomic) }
    }
}
#endif

#if DEBUG
extension VoiceStore {
    func runPreferencesTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--preferences-test"), Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        var report: [String: Any] = [:]
        report["automatic_titles_default_off"] = !notesAISettings.automaticTitles
        report["automatic_summaries_default_off"] = !notesAISettings.automaticSummaries
        report["parakeet_unified_offline"] = CaptionModel.parakeetUnified.spec?.family == "offlineTransducer" && !CaptionModel.parakeetUnified.isLive
        let id = UUID()
        recordings.insert(Transcript(id: id, text: "The community garden meeting is on Saturday at 10 AM. Alice will bring seeds. Ben will bring tools. The budget is $200.", duration: 12), at: 0)
        notesAISettings.selectedModel = .notesQwenSmall
        let started = Date()
        generateNotes(id, force: true, title: true, summary: false)
        for _ in 0..<900 where generatingNotesID != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        report["title_only_keeps_summary_empty"] = recordings.first(where: { $0.id == id })?.generatedTitle?.isEmpty == false && recordings.first(where: { $0.id == id })?.summary == nil
        rename(id, title: "Garden plan")
        generateNotes(id, force: true, title: false, summary: true)
        for _ in 0..<900 where generatingNotesID != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        let item = recordings.first(where: { $0.id == id })
        report["summary_only_preserves_title"] = item?.generatedTitle == "Garden plan" && item?.summary?.isEmpty == false
        report["summary"] = item?.summary ?? ""
        report["qwen_generation_seconds"] = Date().timeIntervalSince(started)
        report["automatic_options_stay_off"] = !notesAISettings.enabled
        report["passed"] = report.values.compactMap { $0 as? Bool }.allSatisfy { $0 }
        report["message"] = notesAIMessage
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: docs.appendingPathComponent("preferences-result.json")) }
    }
}
#endif
