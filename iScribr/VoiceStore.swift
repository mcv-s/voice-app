import SwiftUI
import AVFoundation
import Speech
import OSLog


@MainActor
final class VoiceStore: ObservableObject {
    @Published var text = ""
    @Published var captionBlocks: [LiveCaptionBlock] = []
    @Published var captionScrollVersion = 0
    private var timeline = CaptionTimeline()

    let uploads = UploadQueue()
    let cloudSync = ICloudSync(directory: VoiceStore.directory)
    @Published var recordings: [Transcript] = []
    @Published var recording = false
    @Published var busy = false { didSet { if !busy { uploads.resumeProcessing() } } }
    @Published private(set) var paused = false
    @Published private(set) var muted = false
    @Published var ambientListening = UserDefaults.standard.bool(forKey: "ambientListening") {
        didSet { UserDefaults.standard.set(ambientListening, forKey: "ambientListening"); syncAudioControls() }
    }
    @Published var status = "Ready"
    @Published var error: String?
    @Published var level: Float = 0
    @Published var microphoneDB: Float = -60
    @Published var microphoneInput = "Microphone"
    @Published var microphoneHint = "Tap Start, then speak or tap your microphone."
    @Published var elapsed: TimeInterval = 0
    @Published var selectedModel: CaptionModel = .fastConformer {
        didSet { UserDefaults.standard.set(selectedModel.rawValue, forKey: "captionModel") }
    }
    var recordingModel: CaptionModel? {
        guard selectedModel.isLive, selectedModel.isSupported, ModelCatalog.installed(selectedModel) else { return nil }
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
    @Published private(set) var activeRecordingID: UUID?
    private var sessionCaptionModel: CaptionModel = .zipformer
    private var lastCheckpoint = Date.distantPast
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
            if FileManager.default.fileExists(atPath: historyURL.path) {
                recordings = try JSONDecoder().decode([Transcript].self, from: Data(contentsOf: historyURL))
                for index in recordings.indices where recordings[index].unfinished == true {
                    if let url = audioURL(for: recordings[index]), let audio = try? AVAudioFile(forReading: url) {
                        recordings[index].duration = Double(audio.length) / audio.processingFormat.sampleRate
                        recordings[index].unfinished = false
                    }
                }
                persist()
            }
            deletedRecordings = (try? JSONDecoder().decode([Transcript].self, from: Data(contentsOf: trashURL))) ?? []
            recoverTemporaryAudio()
        } catch { self.error = "Couldn't read saved transcripts: \(error.localizedDescription)" }
        cloudSync.onRestore = { [weak self] recordings, deleted in
            guard let self else { return }
            // Never replace a recording while its audio and captions are changing.
            let active = self.recordings.first { $0.id == self.activeRecordingID }
            self.recordings = recordings.filter { $0.id != self.activeRecordingID }
            if let active { self.recordings.insert(active, at: 0) }
            self.deletedRecordings = deleted.filter { $0.id != self.activeRecordingID }
            self.persist(); self.persistTrash()
        }
        cloudSync.update(recordings: recordings, deleted: deletedRecordings)
        cloudSync.start()
        uploads.connect(to: self)
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in self?.stop(reason: "Audio interruption began") }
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
        guard !recording, !busy else { return }
        busy = true
        await uploads.suspendForRecording()
        notesAITask?.cancel()
        await notesAITask?.value
        generatingNotesID = nil
        refinementTask?.cancel()
        await refinementTask?.value
        if refiningID != nil { refinementStatus = "Refinement cancelled · live transcript kept" }
        refiningID = nil
        defer { busy = false }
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
            error = "Choose an installed live model in Settings → Models first."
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
        do {
            status = "Loading captions…"
            try await recognizer.start(model: sessionModel)
            lastSavedID = nil
            timeline = CaptionTimeline(); captionBlocks = []
            let id = UUID()
            let name = id.uuidString + ".caf"
            let destination = Self.directory.appendingPathComponent("Recordings").appendingPathComponent(name)
            try await refinementAudio.start(at: destination)
            paused = false; muted = false; syncAudioControls()
            try audio.start(audioSink: { [refinementAudio] samples in refinementAudio.enqueue(samples) })
            activeRecordingID = id
            recordings.insert(Transcript(id: id, text: "", audioFile: name, unfinished: true, duration: 0), at: 0)
            persist(); lastCheckpoint = Date()
            microphoneHint = "Speak or tap your microphone to test it."; level = 0; microphoneDB = -60
            text = ""; elapsed = 0; started = Date(); recording = true
            UIApplication.shared.isIdleTimerDisabled = true
            status = "Listening"
            await liveActivity.start(id: id)
            var lastSignal = Date()
            meter = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if let failure = await self.refinementAudio.recordingError() { self.error = failure; self.stop(reason: "Audio file error"); return }
                    let input = self.audio.microphoneSnapshot()
                    self.level = max(input.level, self.level * 0.75)
                    self.microphoneDB = input.decibels
                    self.microphoneInput = input.inputName
                    self.elapsed = Double(input.convertedFrames) / 16000
                    if input.decibels > -50 { lastSignal = Date() }
                    if self.paused { self.microphoneHint = "Paused" }
                    else if self.muted { self.microphoneHint = "Muted" }
                    else if Date().timeIntervalSince(self.started) > 2 && input.receivedBuffers == 0 {
                        self.microphoneHint = "No audio arriving. Check the microphone input and permissions."
                    } else if Date().timeIntervalSince(self.started) > 2 && input.convertedFrames == 0 {
                        self.microphoneHint = "Microphone connected, but audio isn't reaching captions."
                    } else if Date().timeIntervalSince(lastSignal) > 3 {
                        self.microphoneHint = "Input is quiet. Speak or tap the microphone to test it."
                    } else {
                        self.microphoneHint = "Microphone active"
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            loop = Task { [weak self] in await self?.process() }
        } catch {
            await recognizer.cancel()
            audio.stop()
            if let url = await refinementAudio.close(), activeRecordingID == nil { try? FileManager.default.removeItem(at: url) }
            liveActivity.end(elapsed: elapsed, saved: false)
            self.error = error.localizedDescription; status = "Couldn't start"
        }
    }

    private func process() async {
        do {
            while recording {
                if let slice = try audio.takeLatest() { try await consume(slice) }
                else {
                    if let update = try await recognizer.poll() { await apply(update) }
                    try await Task.sleep(nanoseconds: 30_000_000)
                }
            }
            while let tail = try audio.takeLatest(final: true) { try await consume(tail) }
            await apply(try await recognizer.accept([], final: true))
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").error("Capture loop ended: \(error.localizedDescription, privacy: .public)")
            self.error = error.localizedDescription
            stop(reason: "Recognition error")
        }
        await recognizer.cancel()
        _ = await refinementAudio.close()
        if let index = recordings.firstIndex(where: { $0.id == activeRecordingID }) { recordings[index].unfinished = false }
        audio.stop(); recording = false; meter?.cancel(); level = 0
        UIApplication.shared.isIdleTimerDisabled = false
        checkpoint(final: true)
        let savedID = activeRecordingID
        activeRecordingID = nil
        lastSavedID = savedID
        status = "Saved"
        liveActivity.end(elapsed: elapsed)
        endFinishingBackgroundTask()
        busy = false
        if let id = savedID { generateNotes(id) }
    }
    private func checkpoint(final: Bool = false) {
        guard let id = activeRecordingID, let index = recordings.firstIndex(where: { $0.id == id }), final || Date().timeIntervalSince(lastCheckpoint) >= 2 else { return }
        recordings[index].text = text
        recordings[index].duration = elapsed
        recordings[index].cues = timeline.blocks.map { TranscriptCue(start: $0.start, end: max($0.start, min($0.end, elapsed)), text: $0.text, speaker: $0.speaker) }
        lastCheckpoint = Date(); persist()
    }
    private func consume(_ slice: LiveAudioSlice) async throws {
        if slice.skippedFrames > 0 || slice.restartStream { await apply(try await recognizer.skip(to: Double(slice.startFrame) / 16000)) }
        try await consume(slice.samples)
    }
    private func display(_ raw: String) -> String {
        sessionCaptionModel.usesSentenceCase ? CaptionFormatter.sentenceCase(raw) : raw
    }
    private func consume(_ samples: [Float]) async throws {
        await apply(try await recognizer.accept(samples))
        checkpoint()
    }
    private func apply(_ result: CaptionResult) async {
        if result.lines.isEmpty { text = display(result.text); return }
        let old = timeline.text
        timeline.update(result.lines, sentenceCase: sessionCaptionModel.usesSentenceCase)
        text = timeline.text; captionBlocks = timeline.blocks
        if old != text { captionScrollVersion += 1 }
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
                let result = try await FileTranscriber().transcribe(audioURL, model: model) { [weak self] progress, _ in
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
        return AppLayout.isDesktop ? UploadPreferences.model == model : recordingModel == model
    }
    func modelInUse(_ model: CaptionModel) -> Bool {
        uploads.activeModel == model || (activeRecordingID != nil && (model == sessionCaptionModel || model == .speakers)) ||
        (refiningID != nil && (model == sessionRefinementModel || model == .speakers)) || (generatingNotesID != nil && model == activeNotesModel)
    }
    func selectModel(_ model: CaptionModel) {
        guard ModelCatalog.installed(model), model.isSupported, model != .speakers else { return }
        if model.isNotesAI {
            notesAISettings.selectedModel = model
        } else if model.isLive && !AppLayout.isDesktop {
            selectRecordingModel(model)
            return
        } else {
            UserDefaults.standard.set(model.id, forKey: "uploadModel")
        }
        models.prepareNeuralEngine(for: model)
        models.notice("Model is selected.")
    }

    func selectRecordingModel(_ model: CaptionModel) {
        guard model.isLive, model.isSupported, ModelCatalog.installed(model) else { return }
        selectedModel = model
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
              let next = recordings.first(where: { ((notesAISettings.automaticSummaries && $0.summary == nil) || (notesAISettings.automaticTitles && $0.generatedTitle == nil)) && !$0.text.isEmpty && !attemptedNotes.contains($0.id) }) else { return }
        generateNotes(next.id)
    }
    func rename(_ id: UUID, title: String) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].generatedTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)); persist()
    }
    func saveImported(_ transcript: Transcript) {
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
    func stop(reason: String = "Stop button") {
        guard recording else { return }
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").notice("Stopping capture: \(reason, privacy: .public)")
        elapsed = Double(audio.microphoneSnapshot().convertedFrames) / 16000
        recording = false; busy = true; audio.stop(); meter?.cancel(); level = 0
        status = "Finishing…"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed, phase: "Finishing")
        if finishBackgroundTask == .invalid {
            finishBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save recording") { [weak self] in
                Task { @MainActor in self?.endFinishingBackgroundTask() }
            }
        }
    }
    private func endFinishingBackgroundTask() {
        guard finishBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(finishBackgroundTask); finishBackgroundTask = .invalid
    }
    func audioURL(for transcript: Transcript) -> URL? {
        guard let name = transcript.audioFile, name == URL(fileURLWithPath: name).lastPathComponent else { return nil }
        return Self.directory.appendingPathComponent("Recordings").appendingPathComponent(name)
    }
    func delete(_ id: UUID) {
        guard activeRecordingID != id else { error = "Stop this recording before deleting it."; return }
        let item = recordings.first { $0.id == id }
        if refiningID == id { refinementTask?.cancel(); refiningID = nil }
        if generatingNotesID == id { notesAITask?.cancel(); generatingNotesID = nil }
        recordings.removeAll { $0.id == id }
        if let item { deletedRecordings.insert(item, at: 0) }
        persist(); persistTrash()
    }
    func undoDelete() {
        guard !deletedRecordings.isEmpty else { return }
        let item = deletedRecordings.removeFirst()
        recordings.append(item); recordings.sort { $0.date > $1.date }; persist(); persistTrash()
    }
    private func persistTrash() {
        do {
            try JSONEncoder().encode(deletedRecordings).write(to: trashURL, options: .atomic)
            cloudSync.update(recordings: recordings, deleted: deletedRecordings)
        }
        catch { self.error = "Couldn't save deleted recording recovery: " + error.localizedDescription }
    }
    func removeModel(_ model: CaptionModel) {
        guard model != .apple else { models.report("Apple manages its speech files in iOS Settings."); return }
        guard !modelInUse(model), models.downloading != model else { models.report("This model is in use. Wait for processing to finish before removing it."); return }
        let alternatives = CaptionModel.allCases.filter { $0 != model && $0 != .apple && $0.isLive && $0.isSupported && ModelCatalog.installed($0) }
        if model.isLive && alternatives.isEmpty { models.report("You can't remove this model because it's your only downloaded live voice model. Download another live model first."); return }
        if selectedModel == model { selectedModel = alternatives.contains(.fastConformer) ? .fastConformer : alternatives[0] }
        if model.isNotesAI && notesAISettings.selectedModel == model { notesAISettings.enabled = false }
        if model == .speakers { UserDefaults.standard.set(false, forKey: "betaSpeakers") }
        models.remove(model)
    }
    func resetApp() async -> Bool {
        guard !recording, !busy else { error = "Stop recording before resetting."; return false }
        notesAITask?.cancel(); refinementTask?.cancel()
        await notesAITask?.value; await refinementTask?.value
        guard models.downloading == nil else { error = "Cancel the model download before resetting."; return false }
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
            selectedModel = .fastConformer; ambientListening = false
            notesAISettings.enabled = false; notesAISettings.selectedModel = .notesAI; recordings = []; deletedRecordings = []; attemptedNotes = []
            text = ""; captionBlocks = []; elapsed = 0; lastSavedID = nil; error = nil
            generatingNotesID = nil; refiningID = nil; refinementStatus = ""; notesAIMessage = ""; status = "Ready"
            models.didReset(); persist(); persistTrash()
            cloudSync.resumeAfterReset()
            uploads.resumeCloudAfterReset()
            return true
        } catch { cloudSync.resumeAfterReset(); uploads.resumeCloudAfterReset(); self.error = "Reset couldn't finish: " + error.localizedDescription; return false }
    }
    private func persist() {
        do {
            try JSONEncoder().encode(recordings).write(to: historyURL, options: .atomic)
            cloudSync.update(recordings: recordings, deleted: deletedRecordings)
        }
        catch { self.error = "Couldn't save: \(error.localizedDescription). Copy the text before closing." }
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
            report["real_download_and_selection"] = UploadPreferences.model == .whisperTiny && recordingModel == .moonshineTiny && !isSelected(.whisperTiny)
            let file = try AVAudioFile(forReading: docs.appendingPathComponent("streaming-fixture.wav"))
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            let turn = samples + [Float](repeating: 0, count: 48000)
            timeline = CaptionTimeline()
            try await recognizer.start(model: .moonshineSmall)
            for offset in stride(from: 0, to: turn.count, by: 1600) { try await consume(Array(turn[offset..<min(offset + 1600, turn.count)])) }
            await apply(try await recognizer.skip(to: Double(turn.count * 2) / 16000))
            for offset in stride(from: 0, to: turn.count, by: 1600) { try await consume(Array(turn[offset..<min(offset + 1600, turn.count)])) }
            await apply(try await recognizer.accept([], final: true))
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
