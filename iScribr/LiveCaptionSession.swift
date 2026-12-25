import Foundation

/// The recognizer and the checkpoint writer have independent consumers.
/// A slow UI can skip a frame because every frame includes all current rows.
actor LiveCaptionSession {
    struct Frame: Sendable {
        let blocks: CaptionPages
        let scrollVersion: Int
        let skipped: Bool
        let issue: String?
    }

    typealias SecondPass = @Sendable ([Float], LiveCaptionBlock) async throws -> [TranscriptCue]
    private let secondPass: SecondPass?
    private let canRefine: @Sendable () -> Bool
    private var correction: Task<Void, Never>?
    private var recent = [(start: Int, samples: [Float])]()
    private var candidates = [LiveCaptionBlock]()
    private var correctionFailed = false
    private var gate = CorrectionGate()
    private var health = CaptureHealth()
    private let observe: @Sendable (CaptureHealth) -> Void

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
         writer: RecordingCheckpoint, sentenceCase: Bool,
         secondPass: SecondPass? = nil, canRefine: @escaping @Sendable () -> Bool = { true },
         observe: @escaping @Sendable (CaptureHealth) -> Void = { _ in }) {
        self.observe = observe
        self.secondPass = secondPass
        self.canRefine = canRefine
        self.id = id
        self.audio = audio
        self.recorder = recorder
        self.engine = engine
        self.writer = writer
        self.sentenceCase = sentenceCase
    }

    nonisolated var frames: AsyncStream<Frame> { stream.stream }
    func stop() {
        stopping = true
        discardPendingCorrections()
    }

    func discardPendingCorrections() {
        correction?.cancel()
        candidates.removeAll()
        recent.removeAll()
    }

    // The actor can service this while the primary recognizer is still busy.
    func checkPressure() {
        guard !stopping, secondPass != nil, !correctionFailed,
              audio.backlog >= LiveBuffer.rate / 2 || WorkloadBudget.constrained else { return }
        gate.update(backlog: audio.backlog, interrupted: true, constrained: false)
        discardPendingCorrections()
        health.suspended = true
        observe(health)
    }

    func run() async throws {
        let timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                if !stopping { flush() }
            }
        }
        defer {
            timer.cancel()
            stop()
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
        if secondPass != nil && !stopping && !correctionFailed {
            let gap = slice.skippedFrames > 0 || slice.restartStream
            gate.update(backlog: audio.backlog, interrupted: gap, constrained: WorkloadBudget.constrained)
            if gate.suspended { discardPendingCorrections() }
            else { recent.append((slice.startFrame, slice.samples)) }
            health.suspended = gate.suspended
            // Keep only recent slices. Never wait for secondary inference.
            if let oldest = recent.first, slice.startFrame - oldest.start > 18 * 16000 {
                recent.removeAll { $0.start < slice.startFrame - 16 * 16000 }
            }
        }
        if slice.skippedFrames > 0 || slice.restartStream {
            apply(try await engine.skip(to: Double(slice.startFrame) / 16000))
        }
        let started = ProcessInfo.processInfo.systemUptime
        let result = try await engine.accept(slice.samples)
        health.record(frames: slice.samples.count, seconds: ProcessInfo.processInfo.systemUptime - started,
                      skipped: slice.skippedFrames, restart: slice.restartStream, backlog: audio.backlog)
        checkPressure()
        apply(result)
        observe(health)
        if !ready { ready = true; publish() }
    }

    private func apply(_ result: CaptionResult) {
        guard !result.lines.isEmpty else { return }
        let change = timeline.update(result.lines, sentenceCase: sentenceCase)
        if secondPass != nil && !stopping && !correctionFailed && !gate.suspended {
            for line in result.lines where line.complete && !line.id.hasPrefix("catchup-") {
                guard let block = timeline.block(line.id), block.firstPass == nil,
                      block.end - block.start >= 0.35, block.end - block.start <= 15,
                      !candidates.contains(where: { $0.id == line.id }) else { continue }
                if candidates.count == 3 { candidates.removeFirst() }
                candidates.append(block)
            }
            refineNext()
        }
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

    private func refineNext() {
        guard let secondPass, correction == nil, !stopping, !closed, !correctionFailed,
              !gate.suspended, !WorkloadBudget.constrained, canRefine() else { return }
        while !candidates.isEmpty {
            let block = candidates.removeFirst()
            guard block.start.isFinite, block.start >= 0, block.end < 1e10,
                  timeline.block(block.id)?.firstPass == nil else { continue }
            let first = Int((block.start * 16000).rounded())
            let end = Int((block.end * 16000).rounded())
            var pcm = [Float]()
            for slice in recent where slice.start < end && slice.start + slice.samples.count > first {
                let a = max(0, first - slice.start)
                let b = min(slice.samples.count, end - slice.start)
                pcm.append(contentsOf: slice.samples[a..<b])
            }
            guard pcm.count == end - first, !SpeechActivity.range(pcm).isEmpty else { continue }
            correction = Task.detached(priority: .utility) { [weak self, pcm] in
                do {
                    let result = try await secondPass(pcm, block)
                    try Task.checkCancellation()
                    await self?.complete(block, result: result, failed: false)
                } catch {
                    await self?.complete(block, result: [], failed: !Task.isCancelled)
                }
            }
            return
        }
    }

    private func complete(_ block: LiveCaptionBlock, result: [TranscriptCue], failed: Bool) {
        correction = nil
        guard !stopping, !closed, !Task.isCancelled else { return }
        if failed {
            correctionFailed = true
            issue = "Live refinement stopped. The first captions and audio are still being recorded."
            publish()
        } else if !gate.suspended, !WorkloadBudget.constrained, canRefine(), timeline.refine(block, with: result) {
            scrollVersion &+= 1
            flush()
            publish()
        }
        refineNext()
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
        return (RecordingCheckpoint.snapshot(item, blocks: Array(timeline.blocks), elapsed: elapsed), issue)
    }
}
