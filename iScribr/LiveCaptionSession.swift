import Foundation

/// The recognizer and the checkpoint writer have independent consumers.
/// A slow UI can skip a frame because every frame includes all current rows.
actor LiveCaptionSession {
    struct Frame: Sendable {
        let blocks: [LiveCaptionBlock]
        let scrollVersion: Int
        let skipped: Bool
        let issue: String?
    }

    private let id: UUID
    private let audio: AudioCapture
    private let recorder: RefinementAudio
    private let engine: CaptionEngine
    private let writer: RecordingCheckpoint
    private let sentenceCase: Bool
    private var timeline = CaptionTimeline()
    private var stopping = false
    private var closed = false
    private var pending: Task<Void, Never>?
    private var flushAgain = false
    private var lastSaved = ProcessInfo.processInfo.systemUptime
    private var lastFrames: Int64 = 0
    private var issue: String?
    private var skipped = false
    private var scrollVersion = 0
    private var ready = false
    private var lastPublication = -Double.infinity
    private var delayed: Task<Void, Never>?
    private let stream = AsyncStream<Frame>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(id: UUID, audio: AudioCapture, recorder: RefinementAudio, engine: CaptionEngine,
         writer: RecordingCheckpoint, sentenceCase: Bool) {
        self.id = id
        self.audio = audio
        self.recorder = recorder
        self.engine = engine
        self.writer = writer
        self.sentenceCase = sentenceCase
    }

    nonisolated var frames: AsyncStream<Frame> { stream.stream }
    func stop() { stopping = true }

    func run() async throws {
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                if !stopping { flush() }
            }
        }
        defer {
            timer.cancel()
            stopping = true
            publish()
            stream.continuation.finish()
        }
        while !stopping {
            try Task.checkCancellation()
            if let slice = try audio.takeLatest() { try await consume(slice) }
            else {
                if let result = try await engine.poll() { apply(result) }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        while let slice = try audio.takeLatest(final: true) { try await consume(slice) }
        apply(try await engine.accept([], final: true))
    }

    private func consume(_ slice: LiveAudioSlice) async throws {
        if slice.skippedFrames > 0 || slice.restartStream {
            apply(try await engine.skip(to: Double(slice.startFrame) / 16000))
        }
        apply(try await engine.accept(slice.samples))
        if !ready { ready = true; publish() }
    }

    private func apply(_ result: CaptionResult) {
        guard !result.lines.isEmpty else { return }
        let change = timeline.update(result.lines, sentenceCase: sentenceCase)
        guard change.visible else { return }
        if change.text { scrollVersion &+= 1 }
        skipped = skipped || result.lines.contains { $0.id.hasPrefix("catchup-") }
        let wait = WorkloadBudget.liveDelay - (ProcessInfo.processInfo.systemUptime - lastPublication)
        if wait <= 0 || result.lines.contains(where: { $0.complete }) { publish() }
        else if delayed == nil {
            delayed = Task {
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) } catch { return }
                if !Task.isCancelled { publish() }
            }
        }
    }

    private func publish() {
        delayed?.cancel()
        delayed = nil
        lastPublication = ProcessInfo.processInfo.systemUptime
        stream.continuation.yield(Frame(blocks: timeline.blocks, scrollVersion: scrollVersion,
                                        skipped: skipped, issue: issue))
    }

    func flush() {
        guard !closed else { return }
        if pending != nil {
            flushAgain = true
            if ProcessInfo.processInfo.systemUptime - lastSaved > 6, issue == nil {
                issue = "Recording recovery is more than six seconds behind."
                publish()
            }
            return
        }
        let frames = recorder.savedFrames
        let changes = timeline.takeChanges()
        guard frames != lastFrames || !changes.isEmpty else { return }
        pending = Task {
            defer {
                pending = nil
                if flushAgain { flushAgain = false; flush() }
            }
            do {
                try await writer.record(id, changes: changes, elapsed: Double(frames) / 16000, writtenFrames: frames)
                lastSaved = ProcessInfo.processInfo.systemUptime
                lastFrames = frames
                issue = nil
            } catch {
                timeline.retryChanges(changes.keys)
                issue = "Couldn't save recording progress. " + error.localizedDescription
                publish()
            }
        }
    }

    func finish(_ item: Transcript, elapsed: Double) async -> (Transcript, String?) {
        flush()
        while let pending { await pending.value }
        closed = true
        return (RecordingCheckpoint.snapshot(item, blocks: timeline.blocks, elapsed: elapsed), issue)
    }
}
