import SwiftUI
import AVFoundation
import Speech
import OSLog
import CryptoKit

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
final class LiveCaptionDisplay: ObservableObject {
    @Published private(set) var blocks = CaptionPages()
    private(set) var scrollVersion = 0
    func reset() { blocks = CaptionPages(); scrollVersion = 0 }
    func apply(_ frame: LiveCaptionSession.Frame) {
        scrollVersion = frame.scrollVersion
        blocks = frame.blocks
    }
}

@MainActor
final class VoiceStore: ObservableObject {
    @Published var text = ""
    let captionDisplay = LiveCaptionDisplay()
    @Published private(set) var captionsSkipped = false
    private var liveSession: LiveCaptionSession?

    let uploads = UploadQueue()
    let cloudSync = ICloudSync(directory: VoiceStore.directory)
    @Published var recordings: [Transcript] = []
    @Published private(set) var preparingLiveCaptions = false
    @Published var recording = false
    @Published var busy = false { didSet { if !busy { uploads.resumeProcessing() } } }
    @Published private(set) var paused = false
    @Published private(set) var muted = false
    @Published var listeningProfile = ListeningProfile.saved() {
        didSet { UserDefaults.standard.set(listeningProfile.rawValue, forKey: "listeningProfile") }
    }
    @Published var status = "Ready"
    @Published var error: String?
    let recordingMeter = RecordingMeter()
    private var elapsed: TimeInterval = 0
    @Published var selectedModel: CaptionModel = .fastConformer {
        didSet { UserDefaults.standard.set(selectedModel.rawValue, forKey: "captionModel") }
    }
    var recordingModel: CaptionModel? {
        guard selectedModel.isSpeechModel, selectedModel.isSupported, ModelCatalog.installed(selectedModel) else { return nil }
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
    private var correctionModel: CaptionModel?
    private var correctionWorker: ProgressiveRecognizer?

    func releaseCorrectionResources() {
        guard let correctionWorker, let liveSession else { return }
        Task {
            await liveSession.discardPendingCorrections()
            await correctionWorker.release()
        }
    }
    private var sessionCaptionModel: CaptionModel = .zipformer
    private let libraryCommit = IndexedArchive<Transcript>()
    private let checkpointWriter = RecordingCheckpoint(directory: VoiceStore.directory)
    // A native call can outlive Stop. Never load a second live GGUF session
    // while the previous one is still releasing its model.
    private var pendingLiveDecode: Task<Void, Never>?
    private var pendingLiveID: UUID?
    private var pendingLiveModel: CaptionModel?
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
            let groups = try libraryCommit.open(historyURL) {
                func legacy(_ url: URL) throws -> [Transcript] {
                    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
                    return try JSONDecoder().decode([Transcript].self, from: Data(contentsOf: url))
                }
                let trash = try legacy(trashURL)
                let removed = Set(trash.map(\.id))
                return [try legacy(historyURL).filter { !removed.contains($0.id) }, trash]
            }
            guard groups.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
            recordings = groups[0]
            deletedRecordings = groups[1]
            let dated = dateLegacyDeletedRecordings()
            if !recordings.isEmpty {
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
            if applyClearedRecordings() || dated { persist() }
            recoverRecordingCheckpoints()
            recoverTemporaryAudio()
        } catch { libraryCommit.protectUnreadableArchive(); self.error = "Couldn't read saved transcripts: \(error.localizedDescription)" }
        cloudSync.onRestore = { [weak self] recordings, deleted in
            guard let self else { return }
            // Never replace a recording while its audio and captions are changing.
            let local = self.recordings.filter { $0.id == self.activeRecordingID || $0.unfinished == true }
            let pending = Set(local.map(\.id))
            self.recordings = local + recordings.filter { !pending.contains($0.id) }
            self.deletedRecordings = deleted.filter { !pending.contains($0.id) }
            self.dateLegacyDeletedRecordings()
            self.applyClearedRecordings()
            self.persist(); self.persistTrash()
            self.expireDeletedRecordings()
        }
        cloudSync.update(recordings: savedLibrary, deleted: deletedRecordings)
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
                var item = try RecordingCheckpoint.recover(url)
                guard item.id.uuidString == url.deletingPathExtension().lastPathComponent,
                      let name = item.audioFile, name == item.id.uuidString + ".caf" else { continue }
                if cloudSync.isRecordingCleared(item.id) ||
                    deletedRecordings.contains(where: { $0.id == item.id }) ||
                    recordings.contains(where: { $0.id == item.id && $0.unfinished != true }) {
                    RecordingCheckpoint.discard(url)
                    continue
                }
                if item.duration == 0, let audio = audioURL(for: item), !files.fileExists(atPath: audio.path) {
                    // Startup was interrupted before an audio file was created.
                    RecordingCheckpoint.discard(url)
                    continue
                }
                let audio = try RecordingCheckpoint.promoteAudio(in: Self.directory, named: name)
                let file = try AVAudioFile(forReading: audio)
                guard file.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
                item.duration = Double(file.length) / file.processingFormat.sampleRate
                item.unfinished = false
                recordings.removeAll { $0.id == item.id }
                recordings.append(item)
                recovered.append(url)
            } catch { self.error = "Couldn't recover an interrupted recording: " + error.localizedDescription }
        }
        if !recovered.isEmpty {
            recordings.sort { $0.date > $1.date }
            if persist() {
                for url in recovered { RecordingCheckpoint.discard(url) }
            } else {
                let pending = Set(recovered.map { $0.deletingPathExtension().lastPathComponent })
                for index in recordings.indices where pending.contains(recordings[index].id.uuidString) {
                    recordings[index].unfinished = true
                }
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
        let requestedAt = ProcessInfo.processInfo.systemUptime
        preparingLiveCaptions = true
        busy = true
        await uploads.suspendForRecording()
        await InferenceCalibration.shared.drain()
        notesAITask?.cancel()
        await notesAITask?.value
        generatingNotesID = nil
        refinementTask?.cancel()
        await refinementTask?.value
        if refiningID != nil { refinementStatus = "Refinement cancelled · live transcript kept" }
        refiningID = nil
        defer {
            if !recording { preparingLiveCaptions = false }
            if recording || activeRecordingID == nil { busy = false }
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
        let recognizer = CaptionEngine()
        let deferred = sessionModel.usesSeparateEncoder || sessionModel.spec?.family == "crispasr"
        var prepare: (@Sendable () async throws -> Void)?
        var pendingID: UUID?
        do {
            status = "Loading captions…"
            PerformanceTrace.shared.begin("Live", sessionModel)
            if deferred {
                let prior = pendingLiveDecode
                prepare = {
                    await prior?.value
                    try Task.checkCancellation()
                    try await recognizer.start(model: sessionModel, incremental: true)
                }
            } else {
                try await recognizer.start(model: sessionModel, incremental: true)
            }
            lastSavedID = nil
            captionDisplay.reset(); captionsSkipped = false
            let id = UUID()
            pendingID = id
            let name = id.uuidString + ".caf"
            let item = Transcript(id: id, text: "", audioFile: name, unfinished: true, duration: 0)
            _ = try await checkpointWriter.save(item, blocks: [], elapsed: 0)
            let destination = RecordingCheckpoint.stagedAudio(in: Self.directory, named: name)
            try await refinementAudio.start(at: destination)
            paused = false; muted = false; syncAudioControls()
            try audio.start(keepStartupAudio: sessionModel.usesSeparateEncoder, audioSink: { [refinementAudio] samples in refinementAudio.enqueue(samples) })
            let captureDelay = ProcessInfo.processInfo.systemUptime - requestedAt
            activeRecordingID = id
            recordings.insert(item, at: 0)
            let preferred = UserDefaults.standard.string(forKey: "progressiveModel") ?? ""
            var correction: LiveCaptionSession.SecondPass?
            correctionModel = nil
            if let model = CaptionModel(rawValue: preferred), model.supportsSecondPass, ModelCatalog.installed(model) {
                correctionModel = model
                let worker = ProgressiveRecognizer(model: model)
                correctionWorker = worker
                correction = { samples, block in
                    try await PerformanceTrace.$secondary.withValue(true) {
                        try await worker.decode(samples, block: block)
                    }
                }
            }
            PerformanceTrace.shared.started(after: captureDelay, correction: correctionModel)
            let session = LiveCaptionSession(id: id, audio: audio, recorder: refinementAudio,
                engine: recognizer, writer: checkpointWriter, sentenceCase: sessionModel.usesSentenceCase,
                buffered: deferred || !sessionModel.isLive, prepare: prepare,
                secondPass: correction, canRefine: { [audio] in audio.refinementAvailable },
                observe: { PerformanceTrace.shared.observe($0) })
            liveSession = session
            recordingMeter.update(level: 0, elapsed: 0, hint: "Speak or tap your microphone to test it.")
            text = ""; elapsed = 0; started = Date(); recording = true
            DisplaySleep.prevent(.recording, while: true)
            status = sessionModel.usesSeparateEncoder ? "Recording · Preparing speech encoder…" :
                (deferred ? "Recording · Loading captions…" : "Listening")
            loop = Task { [weak self] in await self?.process(session, recognizer: recognizer) }
            await liveActivity.start(id: id)
            guard recording else { return }
            var lastSignal = Date()
            meter = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if let failure = self.refinementAudio.recordingError() { self.error = failure; self.stop(reason: "Audio file error"); return }
                    let input = self.audio.microphoneSnapshot()
                    guard !Task.isCancelled else { return }
                    let backlog = self.audio.backlog
                    PerformanceTrace.shared.meter(input, backlog: backlog, microphone: self.audio.diagnosticInput)
                    if self.correctionModel != nil && backlog >= LiveBuffer.rate / 2 {
                        await session.checkPressure()
                        guard !Task.isCancelled else { return }
                    }
                    self.elapsed = Double(input.convertedFrames) / 16000
                    let level = max(input.level, self.recordingMeter.reading.level * 0.75)
                    let hint: String
                    if input.decibels > -50 { lastSignal = Date() }
                    if self.refinementAudio.lowSpace { hint = "Storage is low. Save this recording soon." }
                    else if self.paused { hint = "Paused" }
                    else if self.muted { hint = "Muted" }
                    else if Date().timeIntervalSince(self.started) > 2 && input.receivedBuffers == 0 {
                        hint = "No audio arriving. Check the microphone input and permissions."
                    } else if Date().timeIntervalSince(self.started) > 2 && input.convertedFrames == 0 {
                        hint = "Microphone connected, but audio isn't reaching captions."
                    } else if Date().timeIntervalSince(lastSignal) > 3 {
                        hint = "Input is quiet. Speak or tap the microphone to test it."
                    } else {
                        hint = input.inputName
                    }
                    self.recordingMeter.update(level: level, elapsed: self.elapsed, hint: hint)
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        } catch {
            PerformanceTrace.shared.finish()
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

    private func process(_ session: LiveCaptionSession, recognizer: CaptionEngine) async {
        let display = Task {
            for await frame in session.frames {
                captionDisplay.apply(frame)
                if preparingLiveCaptions {
                    preparingLiveCaptions = false
                    if recording && !paused && !muted { status = "Listening" }
                }
                if frame.skipped && !captionsSkipped { captionsSkipped = true }
                if let issue = frame.issue, issue != error { error = issue }
            }
        }
        do {
            try await session.run()
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").error("Capture loop ended: \(error.localizedDescription, privacy: .public)")
            self.error = error.localizedDescription
            stop(reason: "Recognition error")
        }
        await display.value
        PerformanceTrace.shared.finish()
        if let worker = await session.finishingWorker, let id = activeRecordingID {
            pendingLiveID = id
            pendingLiveModel = sessionCaptionModel
            pendingLiveDecode = Task { [weak self] in
                await worker.value
                await recognizer.cancel()
                guard let self, self.pendingLiveID == id else { return }
                self.pendingLiveID = nil
                self.pendingLiveModel = nil
                self.pendingLiveDecode = nil
                // If the user already kept this recording, resume its normal
                // recovery path. Otherwise the save decision will do that.
                guard self.lastSavedID == id, self.activeRecordingID == nil, !self.busy,
                      !self.recording, self.uploads.activeModel == nil else { return }
                self.repairIfNeeded(id)
                if self.refiningID == nil { self.generateNotes(id) }
            }
        } else {
            await recognizer.cancel()
        }
        let closedAudio = await refinementAudio.close()
        let audioFailure = refinementAudio.recordingError()
        if let audioFailure { error = audioFailure }
        if let closedAudio, let file = try? AVAudioFile(forReading: closedAudio) {
            elapsed = Double(file.length) / file.processingFormat.sampleRate
        }
        audio.stop(); audio.clearBufferedAudio(); recording = false; meter?.cancel(); meter = nil
        recordingMeter.update(level: 0, elapsed: elapsed, hint: recordingMeter.reading.hint)
        DisplaySleep.prevent(.recording, while: false)
        let savedID = activeRecordingID
        if let item = recordings.first(where: { $0.id == savedID }) {
            let (snapshot, failure) = await session.finish(item, elapsed: elapsed)
            updateRecordingSnapshot(snapshot)
            if let failure, audioFailure == nil { error = failure }
        }
        liveSession = nil
        correctionWorker = nil
        var saved = false
        if audioFailure == nil, closedAudio != nil, let id = savedID,
           let item = recordings.first(where: { $0.id == id }), let name = item.audioFile {
            do {
                _ = try RecordingCheckpoint.promoteAudio(in: Self.directory, named: name)
                try await libraryCommit.save(historyURL, snapshot: {
                    guard var finished = self.recordings.first(where: { $0.id == id }) else { throw CancellationError() }
                    finished.unfinished = false
                    return [[finished] + self.savedLibrary, self.deletedRecordings]
                }, finalizing: true, current: { self.activeRecordingID == id })
                if let index = recordings.firstIndex(where: { $0.id == id }) {
                    recordings[index].unfinished = false
                    saved = true
                    RecordingCheckpoint.discard(RecordingCheckpoint.metadata(in: Self.directory, id: id))
                }
            } catch { self.error = "Recording is still in local recovery. " + error.localizedDescription }
        }
        activeRecordingID = nil
        correctionModel = nil
        if saved, let item = recordings.first(where: { $0.id == savedID }) {
            cloudSync.committed(item)
        }
        let retention = UserDefaults.standard.string(forKey: RecordingRetention.key)
            .flatMap(RecordingRetention.init(rawValue:)) ?? .ask
        let stopChoice = asksToKeepStoppedRecording && saved ? retention : .alwaysKeep
        asksToKeepStoppedRecording = false
        status = saved ? "Saved" : "Recovery pending"
        switch stopChoice {
        case .ask: recordingAwaitingDecisionID = savedID
        case .alwaysKeep: lastSavedID = saved ? savedID : nil
        case .alwaysDelete:
            if let savedID, !discardStoppedRecording(savedID) { lastSavedID = savedID }
        }
        liveActivity.end(elapsed: elapsed, saved: saved)
        endFinishingBackgroundTask()
        loop = nil
        // Reserve the worker before unblocking the upload queue.
        if saved, stopChoice == .alwaysKeep, let id = savedID { repairIfNeeded(id) }
        busy = false
        if saved, let id = lastSavedID, refiningID == nil { generateNotes(id) }
    }
    func flushRecordingProgress() {
        if recording, let liveSession { Task { await liveSession.flush() } }
    }

    private func updateRecordingSnapshot(_ snapshot: Transcript) {
        guard let index = recordings.firstIndex(where: { $0.id == snapshot.id }) else { return }
        var recording = recordings[index]
        recording.originalText = snapshot.originalText
        recording.text = snapshot.text
        recording.duration = snapshot.duration
        recording.cues = snapshot.cues
        recordings[index] = recording
        text = snapshot.text
    }
    func copyableCaptionText() -> String {
        activeRecordingID == nil ? text : captionDisplay.blocks.map(\.text).joined(separator: "\n")
    }

    private nonisolated static func revision(_ source: Transcript, receipt: String) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var digest = SHA256()
        digest.update(data: Data(receipt.utf8))
        digest.update(data: try encoder.encode(source.cues))
        digest.update(data: Data(source.text.utf8))
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func repairIfNeeded(_ id: UUID) {
        guard refiningID == nil, let item = recordings.first(where: { $0.id == id && $0.unfinished != true }),
              item.cues?.contains(where: { $0.gapLine != nil }) == true,
              let url = audioURL(for: item) else { return }
        if pendingLiveID == id {
            PerformanceTrace.shared.recovery("Waiting for decoder")
            return
        }
        sessionRefinementModel = sessionCaptionModel
        refine(item, audioURL: url, model: sessionCaptionModel, gapsOnly: true)
    }

    private func refine(_ transcript: Transcript, audioURL: URL, model: CaptionModel, gapsOnly: Bool = false) {
        refiningID = transcript.id
        lastProcessedRecordingID = transcript.id
        refinementProgress = 0
        refinementStatus = gapsOnly ? "Recovering skipped speech…" : "Processing recording…"
        refinementTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.refiningID == transcript.id { self.refiningID = nil; self.uploads.resumeProcessing() } }
            do {
                await InferenceCalibration.shared.drain()
                try Task.checkCancellation()
                let recovery = Self.directory.appendingPathComponent("Reprocessing", isDirectory: true)
                    .appendingPathComponent(transcript.id.uuidString, isDirectory: true)
                let result: FileTranscription
                if gapsOnly {
                    PerformanceTrace.shared.begin("Gap recovery", model)
                    PerformanceTrace.shared.recovery("In progress")
                    defer { PerformanceTrace.shared.finish() }
                    guard let recovered = try await GapDecoder.recover(transcript, at: audioURL, using: model, progress: { [weak self] fraction in
                        await self?.updateRefinementProgress(fraction, for: transcript.id)
                    }) else {
                        guard !Task.isCancelled, self.refiningID == transcript.id else { return }
                        PerformanceTrace.shared.recovery("No speech recovered")
                        self.refinementStatus = "No speech recovered in the gaps. Original kept."
                        self.generateNotes(transcript.id)
                        return
                    }
                    PerformanceTrace.shared.recovery("Original kept")
                    result = recovered
                } else {
                    let revision = try await Self.revision(transcript, receipt: model.rawValue + (model.spec?.receipt ?? ""))
                    let checkpoint = recovery.appendingPathComponent(revision + ".checkpoint.json")
                    result = try await FileTranscriber().transcribe(audioURL, model: model, checkpointURL: checkpoint, recordedPCM: true) { [weak self] progress, _ in
                        await self?.updateRefinementProgress(progress, for: transcript.id)
                    }
                }
                guard !Task.isCancelled, self.refiningID == transcript.id,
                      let index = self.recordings.firstIndex(where: { $0.id == transcript.id }) else { return }
                guard self.recordings[index].text == transcript.text, self.recordings[index].cues == transcript.cues else {
                    self.refinementStatus = "The transcript was edited during processing. Your edits were kept."
                    return
                }
                guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.refinementStatus = "No speech was found. The previous transcript was kept."
                    return
                }
                func matchesSource(_ item: Transcript) -> Bool {
                    item.id == transcript.id && item.text == transcript.text && item.cues == transcript.cues &&
                        item.audioFile == transcript.audioFile && item.deletedAt == nil && item.unfinished != true
                }
                func applyingResult(to item: Transcript) -> Transcript {
                    var updated = item
                    updated.originalText = item.originalText ?? transcript.text
                    updated.text = result.text
                    updated.cues = result.cues
                    return updated
                }
                do {
                    try await self.libraryCommit.save(self.historyURL, snapshot: {
                        [self.savedLibrary.map { matchesSource($0) ? applyingResult(to: $0) : $0 }, self.deletedRecordings]
                    }, finalizing: true, current: {
                        self.refiningID == transcript.id && self.recordings.contains(where: matchesSource)
                    })
                } catch is CancellationError { throw CancellationError() }
                catch {
                    self.refinementStatus = "Couldn't save the result. Process again to retry."
                    return
                }
                guard !Task.isCancelled, self.refiningID == transcript.id,
                      let current = self.recordings.firstIndex(where: matchesSource) else { return }
                let updated = applyingResult(to: self.recordings[current])
                self.recordings[current] = updated
                self.cloudSync.committed(updated)
                if !gapsOnly { try? FileManager.default.removeItem(at: recovery) }
                let remaining = result.cues.contains { $0.gapLine != nil }
                if !self.recording && self.lastSavedID == transcript.id && self.text == transcript.text {
                    self.text = result.text
                    self.captionDisplay.reset()
                    self.captionsSkipped = remaining
                }
                self.refinementProgress = 1
                if gapsOnly { PerformanceTrace.shared.recovery(remaining ? "Partial" : "Completed") }
                self.refinementStatus = gapsOnly
                    ? (remaining ? "Some gaps remain. Original kept." : "Skipped speech recovered · original preserved")
                    : "Recording processed · original preserved"
                self.generateNotes(transcript.id)
            } catch is CancellationError {
                if gapsOnly { PerformanceTrace.shared.recovery("Cancelled") }
                self.refinementStatus = "Processing cancelled · previous transcript kept"
            } catch {
                if gapsOnly { PerformanceTrace.shared.recovery("Failed · original kept") }
                self.refinementStatus = error.localizedDescription
            }
        }
    }
    private func updateRefinementProgress(_ progress: Double, for id: UUID) {
        if refiningID == id { refinementProgress = progress }
    }

    var currentSpeechModel: CaptionModel? { AppLayout.isDesktop ? UploadPreferences.model : recordingModel }
    func modelInUse(_ model: CaptionModel) -> Bool {
        pendingLiveModel == model || uploads.activeModel == model || (activeRecordingID != nil && (model == sessionCaptionModel || model == correctionModel || model == .speakers)) ||
        (refiningID != nil && (model == sessionRefinementModel || model == .speakers)) || (generatingNotesID != nil && model == activeNotesModel)
    }
    func selectModel(_ model: CaptionModel) {
        guard ModelCatalog.installed(model), model.isSupported, model != .speakers else { return }
        if model.isNotesAI {
            notesAISettings.selectedModel = model
        } else if !AppLayout.isDesktop {
            selectRecordingModel(model)
            return
        } else {
            UserDefaults.standard.set(model.id, forKey: "uploadModel")
        }
        models.prepareNeuralEngine(for: model)
        models.notice("Model is selected.")
    }

    func selectRecordingModel(_ model: CaptionModel) {
        guard model.isSpeechModel, model.isSupported, ModelCatalog.installed(model) else { return }
        let canPrepare = !recording && !busy && pendingLiveDecode == nil && uploads.activeModel == nil && refiningID == nil
        NativeTransducer.prepareSelection(canPrepare ? model : nil)
        selectedModel = model
        models.prepareNeuralEngine(for: model)
        models.notice(recording || busy ? "Model selected. This choice applies to the next recording." : "Model is selected.")
    }

    func refineRecording(_ id: UUID, model: CaptionModel) {
        guard !recording, !busy, uploads.activeModel == nil, refiningID == nil, generatingNotesID == nil else { error = "Wait for the current recording or processing to finish."; return }
        guard let item = recordings.first(where: { $0.id == id && $0.unfinished != true }), let audio = audioURL(for: item) else { error = "This recording has no saved audio to transcribe again."; return }
        guard ModelCatalog.installed(model), model.canTranscribeFiles else { error = "Download \(model.title) in Models before running this pass."; return }
        sessionRefinementModel = model
        refine(item, audioURL: audio, model: model)
    }
    func generateNotes(_ id: UUID, force: Bool = false, title: Bool? = nil, summary: Bool? = nil) {
        let wantsTitle = title ?? (force || notesAISettings.automaticTitles)
        let wantsSummary = summary ?? (force || notesAISettings.automaticSummaries)
        guard pendingLiveID != id, wantsTitle || wantsSummary else { return }
        guard notesAISettings.installed else { if force { error = "Download a local language model in Models → Titles & summaries first." }; return }
        guard !recording, !busy, uploads.activeModel == nil, (!force || refiningID == nil), force || !attemptedNotes.contains(id),
              let transcript = recordings.first(where: { $0.id == id && $0.unfinished != true }), !transcript.text.isEmpty else { return }
        let model = notesAISettings.selectedModel; activeNotesModel = model
        notesAITask?.cancel()
        let previous = notesAITask
        attemptedNotes.insert(id)
        generatingNotesID = id; notesAIMessage = wantsTitle && wantsSummary ? "Creating title and summary…" : wantsTitle ? "Creating title…" : "Creating summary…"
        notesAITask = Task { [weak self] in
            await previous?.value
            await InferenceCalibration.shared.drain()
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
                if self.persist(sync: false) {
                    self.cloudSync.committed(self.recordings[index])
                    self.notesAIMessage = ""
                } else {
                    self.notesAIMessage = "Couldn't save the generated notes."
                }
            } catch is CancellationError { self.notesAIMessage = ""; self.attemptedNotes.remove(id) }
            catch { self.notesAIMessage = error.localizedDescription }
        }
    }
    func cancelNotesAI() {
        notesAITask?.cancel(); generatingNotesID = nil; notesAIMessage = ""
    }
    func resumePendingNotes() {
        guard !recording, !busy, refiningID == nil, generatingNotesID == nil,
              let next = recordings.first(where: { $0.unfinished != true && $0.id != recordingAwaitingDecisionID && ((notesAISettings.automaticSummaries && $0.summary == nil) || (notesAISettings.automaticTitles && $0.generatedTitle == nil)) && !$0.text.isEmpty && !attemptedNotes.contains($0.id) }) else { return }
        generateNotes(next.id)
    }
    func rename(_ id: UUID, title: String) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].generatedTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)); persist()
    }
    func saveImported(_ transcript: Transcript, current: () -> Bool) async throws {
        func allowed() -> Bool {
            current() && !cloudSync.isRecordingCleared(transcript.id) &&
                !deletedRecordings.contains(where: { $0.id == transcript.id })
        }
        // Retry a missing upload link without replacing any edits in Recordings.
        if let existing = recordings.first(where: { $0.id == transcript.id }) {
            guard allowed(), existing.audioFile == transcript.audioFile, existing.unfinished != true else {
                throw CaptionError.message("The recording changed. Review it before saving again.")
            }
            return
        }
        try await libraryCommit.save(historyURL, snapshot: {
            [[transcript] + self.savedLibrary, self.deletedRecordings]
        }, finalizing: true, current: {
            allowed() && !self.recordings.contains(where: { $0.id == transcript.id })
        })
        recordings.insert(transcript, at: 0)
        cloudSync.committed(transcript)
    }
    private func applyEdit(_ id: UUID, text: String, cues: [TranscriptCue]?) -> Bool {
        if generatingNotesID == id { notesAITask?.cancel(); generatingNotesID = nil }
        guard let index = recordings.firstIndex(where: { $0.id == id && $0.unfinished != true }) else { return false }
        let old = recordings[index].text
        if recordings[index].originalText == nil { recordings[index].originalText = old }
        recordings[index].text = text
        recordings[index].cues = cues?.isEmpty == false ? cues?.map(\.validatingWordTiming) : nil
        recordings[index].summary = nil
        if !recording && self.text == old { self.text = text }
        return true
    }
    func saveEdit(_ id: UUID, text: String, cues: [TranscriptCue], urgent: Bool) -> Task<Bool, Never> {
        if urgent {
            let saved = update(id, text: text, cues: cues)
            return Task { saved }
        }
        guard applyEdit(id, text: text, cues: cues), let item = recordings.first(where: { $0.id == id }),
              item.unfinished != true else { return Task { false } }
        return libraryCommit.edit(historyURL, snapshot: { [self.savedLibrary, self.deletedRecordings] }, current: {
            self.recordings.contains { $0.id == id && $0.text == text && $0.cues == item.cues && $0.unfinished != true }
        }, committed: {
            if let latest = self.recordings.first(where: { $0.id == id }) { self.cloudSync.committed(latest) }
        }, failure: { self.error = "Couldn't save your edits. " + $0.localizedDescription })
    }
    @discardableResult func update(_ id: UUID, text: String, cues: [TranscriptCue]? = nil) -> Bool {
        guard applyEdit(id, text: text, cues: cues), let index = recordings.firstIndex(where: { $0.id == id }),
              recordings[index].unfinished != true else { return false }
        guard persist(sync: false) else { return false }
        if recordings[index].unfinished != true {
            cloudSync.update(recordings: [recordings[index]], deleted: [])
        }
        return true
    }
    private func syncAudioControls() { audio.setControls(paused: paused, muted: muted, profile: listeningProfile) }
    func togglePause() {
        guard recording else { return }
        paused.toggle(); syncAudioControls()
        if paused { flushRecordingProgress(); if let liveSession { Task { await liveSession.discardPendingCorrections() } } }; status = paused ? "Paused" : muted ? "Muted" : "Listening"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed)
    }
    func toggleMute() {
        guard recording else { return }
        muted.toggle(); syncAudioControls()
        if muted, let liveSession { Task { await liveSession.discardPendingCorrections() } }
        status = paused ? "Paused" : muted ? "Muted" : "Listening"
        liveActivity.update(paused: paused, muted: muted, elapsed: elapsed)
    }
    func stop(reason: String = "Stop button", askToKeep: Bool = false) {
        guard recording else { return }
        asksToKeepStoppedRecording = askToKeep
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.iscribr.app", category: "capture").notice("Stopping capture: \(reason, privacy: .public)")
        preparingLiveCaptions = false
        recording = false; busy = true; audio.stop(); meter?.cancel()
        let finalInput = audio.microphoneSnapshot()
        elapsed = Double(finalInput.convertedFrames) / 16000
        PerformanceTrace.shared.meter(finalInput, backlog: audio.backlog, microphone: audio.diagnosticInput)
        if let liveSession { Task { await liveSession.stop(atFrame: finalInput.convertedFrames) } }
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
            repairIfNeeded(id)
            if refiningID == nil { generateNotes(id) }
        } else if !discardStoppedRecording(id) { lastSavedID = id }
        uploads.resumeProcessing()
    }
    private func discardStoppedRecording(_ id: UUID) -> Bool {
        delete(id)
        guard !recordings.contains(where: { $0.id == id }) else { return false }
        text = ""; captionDisplay.reset(); captionsSkipped = false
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
        if refiningID == id { refinementTask?.cancel(); refiningID = nil; uploads.resumeProcessing() }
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
        guard writeTrash(trash) else {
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
            let metadata = RecordingCheckpoint.metadata(in: Self.directory, id: item.id)
            var urls = [metadata, RecordingCheckpoint.pages(for: metadata),
                        Self.directory.appendingPathComponent("Reprocessing").appendingPathComponent(item.id.uuidString)]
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
            try libraryCommit.requireWritable()
            let removed = Set(trash.map(\.id))
            try libraryCommit.write(historyURL, [savedLibrary.filter { !removed.contains($0.id) }, trash])
            return true
        }
        catch { self.error = "Couldn't save deleted recording recovery: " + error.localizedDescription; return false }
    }
    func removeModel(_ model: CaptionModel) {
        guard model != .apple else { models.report("Apple manages its speech files in iOS Settings."); return }
        guard !modelInUse(model), models.downloading != model else { models.report("This model is in use. Wait for processing to finish before removing it."); return }
        if model.isSpeechModel {
            let alternatives = CaptionModel.speechModels.filter { $0 != model && $0 != .apple && $0.isSupported && ModelCatalog.installed($0) }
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
        NativeTransducer.prepareSelection(nil)
        await uploads.reset()
        await InferenceCalibration.shared.drain()
        do {
            await cloudSync.suspendForReset()
            await liveActivity.clearOrphans()
            libraryCommit.beginReset()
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
            PerformanceTrace.shared.clear()
            selectedModel = .fastConformer; listeningProfile = .automatic
            notesAISettings.enabled = false; notesAISettings.selectedModel = .notesAI; recordings = []; deletedRecordings = []; attemptedNotes = []
            text = ""; captionDisplay.reset(); captionsSkipped = false
            elapsed = 0; recordingMeter.update(level: 0, elapsed: 0, hint: RecordingMeter.Reading().hint)
            lastSavedID = nil; error = nil
            generatingNotesID = nil; refiningID = nil; refinementStatus = ""; notesAIMessage = ""; status = "Ready"
            libraryCommit.didReset()
            await InferenceCoordinator.shared.reset()
            models.didReset(); persist(); persistTrash()
            cloudSync.resumeAfterReset()
            uploads.resumeCloudAfterReset(completed: true)
            return true
        } catch { cloudSync.resumeAfterReset(); uploads.resumeCloudAfterReset(); self.error = "Reset couldn't finish: " + error.localizedDescription; return false }
    }
    #if DEBUG
    func persistedRecordingsForQA() throws -> [Transcript] {
        try IndexedArchive<Transcript>().open(historyURL) { throw CocoaError(.fileReadNoSuchFile) }[0]
    }
    #endif

    private var savedLibrary: [Transcript] {
        recordings.filter { item in
            guard item.id != activeRecordingID else { return false }
            return item.unfinished != true
        }
    }

    @discardableResult
    private func persist(sync: Bool = true) -> Bool {
        do {
            try libraryCommit.requireWritable()
            libraryCommit.invalidate()
            let library = savedLibrary
            try libraryCommit.write(historyURL, [library, deletedRecordings])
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
        let recognizer = CaptionEngine()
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
            report["real_download_and_selection"] = currentSpeechModel == .whisperTiny &&
                UserDefaults.standard.string(forKey: "uploadModel") == previousFile
            let file = try AVAudioFile(forReading: docs.appendingPathComponent("streaming-fixture.wav"))
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            let turn = samples + [Float](repeating: 0, count: 48000)
            var timeline = CaptionTimeline()
            func apply(_ result: CaptionResult) {
                _ = timeline.update(result.lines, sentenceCase: sessionCaptionModel.usesSentenceCase)
            }
            func consume(_ samples: [Float]) async throws { apply(try await recognizer.accept(samples)) }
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
