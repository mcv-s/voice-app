import Foundation

struct RecognitionLine {
    let id: String
    let text: String
    let start: Double
    let end: Double
    let complete: Bool
    var speaker: Int?
}
struct LiveAudioSlice: Sendable {
    let samples: [Float]
    let startFrame: Int
    var skippedFrames = 0
    var restartStream = false
}
struct CaptionResult: Sendable { let lines: [RecognitionLine] }
final class AudioCapture: @unchecked Sendable {
    var backlog: Int { 0 }
    private var next = 0
    private let phrase: Bool
    init(phrase: Bool = false) { self.phrase = phrase }
    func takeLatest(final: Bool = false) throws -> LiveAudioSlice? {
        if phrase {
            guard next == 0 else { return nil }
            next += 1
            return LiveAudioSlice(samples: Array(repeating: 0.05, count: 16000), startFrame: 0)
        }
        guard next < 80 else { return nil }
        defer { next += 1 }
        return LiveAudioSlice(samples: [Float(next)], startFrame: next * 1600, skippedFrames: next == 10 ? 1600 : 0)
    }
}
struct RefinementAudio: Sendable { let savedFrames: Int64 }
// Intentionally ignores cancellation, like a synchronous native inference call.
actor StalledDecode {
    private var blocked: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { blocked = $0 } }
    func isBlocked() -> Bool { blocked != nil }
    func release() { blocked?.resume(); blocked = nil }
}

actor CaptionEngine {
    func poll() throws -> CaptionResult? { nil }
    func skip(to: Double) throws -> CaptionResult {
        CaptionResult(lines: [RecognitionLine(id: "catchup-1", text: "…", start: to, end: to, complete: true)])
    }
    private let stall: StalledDecode?
    init(stall: StalledDecode? = nil) { self.stall = stall }
    func accept(_ samples: [Float], final: Bool = false) async throws -> CaptionResult {
        if final, let stall {
            await CaptureHealth.windowEvent?(.started)
            await stall.wait()
            return CaptionResult(lines: [RecognitionLine(id: "late", text: "late", start: 1, end: 2, complete: true)])
        }
        if final { return CaptionResult(lines: []) }
        if let event = CaptureHealth.windowEvent {
            await event(.started)
            await event(.finished(frames: samples.count, seconds: 0.25))
        }
        if samples.count == 16000 {
            return CaptionResult(lines: [RecognitionLine(id: "phrase", text: "hear we go", start: 0, end: 1, complete: true)])
        }
        let n = Int(samples[0])
        return CaptionResult(lines: [RecognitionLine(id: String(n), text: "turn \(n)",
            start: Double(n)/10, end: Double(n+1)/10, complete: true)])
    }
}
enum CaptionModel: String, Codable, Sendable { case speech }
enum CaptionError: Error { case message(String) }
struct FileTranscription {
    let text: String
    let cues: [TranscriptCue]
    let duration: Double
}

@main
struct AdaptiveTests {
    @MainActor static func testEncoderLoad() async throws {
        enum LoadFailure: Error { case invalid }
        let stalled = StalledDecode()
        let slow = EncoderLoad { await stalled.wait(); return 42 }
        while !(await stalled.isBlocked()) { try await Task.sleep(nanoseconds: 1_000_000) }
        let cpu = try await slow.firstReady(after: 0) { EncoderLoad { 17 } }
        precondition(cpu.usedCPU && cpu.value == 17)
        await stalled.release()
        let ready = try await slow.firstReady { fatalError("Warm encoder must not load another copy") }
        precondition(!ready.usedCPU && ready.value == 42)

        let failed = EncoderLoad<Int> { throw LoadFailure.invalid }
        let recovered = try await failed.firstReady { EncoderLoad { 21 } }
        precondition(recovered.usedCPU && recovered.value == 21)
        do {
            _ = try await failed.firstReady { EncoderLoad { throw LoadFailure.invalid } }
            preconditionFailure("Expected load error")
        } catch LoadFailure.invalid {}

        let late = StalledDecode()
        let delayedFailure = EncoderLoad<Int> { await late.wait(); throw LoadFailure.invalid }
        while !(await late.isBlocked()) { try await Task.sleep(nanoseconds: 1_000_000) }
        let sequential = try await delayedFailure.firstReady(after: 0) {
            if delayedFailure.outcome == nil { await late.release(); return nil }
            return EncoderLoad { 31 }
        }
        precondition(sequential.usedCPU && sequential.value == 31)

        let held = StalledDecode()
        let requests = PendingEncoderLoads<Int>()
        let url = URL(fileURLWithPath: "/fixture/Encoder.mlmodelc")
        let limited = requests.start(url: url, configuration: 2) { await held.wait(); return 1 }
        let waiter = Task { try await limited.firstReady(after: 0) { nil } }
        while !(await held.isBlocked()) { try await Task.sleep(nanoseconds: 1_000_000) }
        waiter.cancel()
        do {
            _ = try await waiter.value
            preconditionFailure("Cancelled preparation must not wait for Core ML")
        } catch is CancellationError {}
        for _ in 0..<3 {
            let retry = requests.start(url: url, configuration: 2) { fatalError("Duplicate encoder load") }
            precondition(retry === limited)
        }
        let different = requests.start(url: url, configuration: 0) { 2 }
        precondition(different !== limited)
        await held.release()
        let completed = try await limited.firstReady { nil }
        precondition(completed.value == 1)
        let fresh = requests.start(url: url, configuration: 2) { 3 }
        precondition(fresh !== limited)
        var phone = ResourceSnapshot(cores: 6, desktop: false, active: true, metal: true, neural: true,
                                     availableBytes: 2_000_000_000)
        precondition(!InferencePolicy.allowsParallelEncoderLoad(on: phone, physicalMemory: 4_294_967_296))
        precondition(InferencePolicy.allowsParallelEncoderLoad(on: phone, physicalMemory: 6_000_000_000))
        phone.availableBytes = 950_000_000
        precondition(!InferencePolicy.allowsParallelEncoderLoad(on: phone, physicalMemory: 6_000_000_000))

        // The reported 35-second cold start must not discard any early frames.
        let rate = LiveBuffer.rate
        precondition(LiveBuffer.discard(35 * rate, limit: LiveBuffer.startupCapacity) == 0)
        precondition(LiveBuffer.discard(121 * rate, limit: LiveBuffer.startupCapacity) == 61 * rate)
        precondition(!LiveBuffer.caughtUp(consumed: 6 * rate, unread: 0))
        precondition(!LiveBuffer.caughtUp(consumed: 12 * rate, unread: 23 * rate))
        precondition(LiveBuffer.caughtUp(consumed: 35 * rate, unread: 0))
        print("PASS slow encoder fallback, warm reuse, load errors, cancellation and bounded startup queue")
    }

    static func testBufferedStop(writer: RecordingCheckpoint) async throws {
        var health = CaptureHealth()
        health.buffered = true
        for _ in 0..<60 {
            health.record(frames: 1600, seconds: 0.00001, skipped: 0, restart: false, backlog: 0)
        }
        health.window(.started, now: 9)
        precondition(health.throughput == nil && health.decodingSince == 9 && health.bufferedFrames == 96000)
        health.window(.waiting, now: 9.5)
        precondition(health.decodingSince == nil && health.throughput == nil && health.bufferedFrames == 96000)
        health.window(.started, now: 10)
        health.window(.finished(frames: 96000, seconds: 12), now: 21)
        precondition(health.throughput == 0.5 && health.windows == 1 && health.decodingSince == nil)
        health.record(frames: 1600, seconds: 0, skipped: 0, restart: false, backlog: 0)
        health.window(.silence(frames: 1600), now: 22)
        precondition(health.throughput == 0.5 && health.bufferedFrames == 0)

        health.window(.finished(frames: 0, seconds: 3), now: 25)
        precondition(health.windows == 1 && health.throughput == 0.4 && health.lastWindowSeconds == 15)

        for duringLoad in [false, true] {
            let block = StalledDecode()
            let item = Transcript(text: "", unfinished: true, duration: 0)
            _ = try await writer.save(item, blocks: [], elapsed: 0)
            let session = LiveCaptionSession(id: item.id, audio: AudioCapture(phrase: true),
                recorder: RefinementAudio(savedFrames: 32000), engine: CaptionEngine(stall: duringLoad ? nil : block),
                writer: writer, sentenceCase: false, buffered: true,
                prepare: { if duringLoad { await block.wait() } }, stopGrace: 30_000_000)
            // A stalled load or final decode must not prevent the recording from saving.
            await session.stop(atFrame: 32000)
            let watchdog = Task { try await Task.sleep(nanoseconds: 2_000_000_000); await block.release() }
            try await session.run()
            watchdog.cancel()
            let blocked = await block.isBlocked()
            precondition(blocked)
            let (snapshot, failure) = await session.finish(item, elapsed: 2)
            precondition(failure == nil && snapshot.duration == 2 && snapshot.cues?.last?.gapLine != nil)
            precondition(snapshot.cues?.last?.start == (duringLoad ? 0 : 1) && snapshot.cues?.last?.end == 2)
            await block.release()
            await session.finishingWorker?.value
            let after = await session.finish(item, elapsed: 2).0
            precondition(snapshot.text == after.text && !after.text.contains("late"))
        }
        print("PASS buffered decode timing, stalled load and Stop deadline, preserved audio gaps and late callback rejection")
    }

    @MainActor static func main() async throws {
        let parakeet = UnifiedWindow.parakeet
        precondition(parakeet.samples == 107520 && parakeet.melFrames == 673 && parakeet.step == 8960)
        precondition(parakeet.encoderName == "encoder_streaming_70_7_7_int8")
        let nemotron = UnifiedWindow.nemotron
        precondition(nemotron.samples == 98560 && nemotron.melFrames == 617 && nemotron.step == 2560)
        for window in [parakeet, nemotron] {
            for count in [1, window.step - 1, window.step, window.step + 1, 176000] {
                var unread = window.history + count + window.padding
                var consumed = 0
                while unread >= window.samples && consumed < count {
                    unread -= window.step
                    consumed += window.step
                }
                precondition(consumed >= count && consumed - count < window.step)
            }
        }
        print("PASS Unified streaming windows, lookahead and final partial chunks")
        try await testEncoderLoad()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefName = UUID().uuidString
        let preferences = UserDefaults(suiteName: prefName)!
        defer { preferences.removePersistentDomain(forName: prefName) }
        precondition(ListeningProfile.saved(preferences) == .automatic)
        preferences.set(true, forKey: "ambientListening")
        precondition(ListeningProfile.saved(preferences) == .meeting)
        preferences.set(false, forKey: "ambientListening")
        precondition(ListeningProfile.saved(preferences) == .conversation)
        preferences.set("lecture", forKey: "listeningProfile")
        precondition(ListeningProfile.saved(preferences) == .lecture)
        let tone = (0..<16000).map { Float(0.0015) * sin(Float($0) * 0.14) }
        for mode in ListeningProfile.allCases {
            var dsp = SpeechLeveler()
            let enhanced = dsp.process(tone, mode: mode)
            precondition(enhanced.count == tone.count)
            if mode == .original || mode == .speakerphone { precondition(enhanced == tone) }
            else { precondition(enhanced.max()! > tone.max()!) }
            let loud = dsp.process(tone.map { $0 * 650 }, mode: mode)
            precondition(loud.allSatisfy { $0.isFinite && abs($0) <= 1 })
        }
        let tokens = Data(#"{"model":{"vocab":{"▁hello":2,"<0xC3>":3,"<0xA9>":4}},"added_tokens":[{"id":1,"content":"special","special":true}]}"#.utf8)
        let vocab = try SpeechVocabulary(ctc: tokens)
        let decodedWords = try vocab.decode([1,2,2,0,2,3,4], ctc: true)
        precondition(decodedWords == " hello helloé")
        let multilingual = try SpeechVocabulary(sentencePieces: Data(#"{"0":"<unk>","1":"<fr>","2":"▁oui"}"#.utf8), excluding: [1])
        let french = try multilingual.decode([1,2,2], ctc: false)
        precondition(french == " oui oui")
        print("PASS six listening modes, legacy preferences, quiet gain, loud limiting, CTC blanks, UTF-8 and language tags")

        let pipe = SpeechPipe()
        let producer = Task {
            for i in 0..<85 { try await pipe.append(Array(repeating: Float(i), count: 16000)) }
            await pipe.finish()
        }
        let first = try await pipe.read(from: 0, count: 30 * 16000)
        precondition(first.total == nil && first.samples.last == 29)
        let replay = try await pipe.read(from: 0, count: 30 * 16000)
        precondition(replay.samples == first.samples)
        let second = try await pipe.read(from: 28 * 16000, count: 30 * 16000)
        precondition(second.samples.first == 28 && second.samples.last == 57)
        let tail = try await pipe.read(from: 56 * 16000, count: 30 * 16000)
        precondition(tail.total == 85 * 16000 && tail.samples.last == 84)
        try await producer.value
        let stalled = SpeechPipe()
        let waiting = Task { try await stalled.read(from: 0, count: 1000) }
        await stalled.finish(CancellationError())
        do { _ = try await waiting.value; preconditionFailure() } catch is CancellationError {}
        var quiet = [Float](repeating: 0, count: 48000)
        precondition(SpeechActivity.range(quiet).isEmpty)
        quiet[24000] = 0.00003
        precondition(SpeechActivity.range(quiet) == 20000..<28001)
        var seed: UInt32 = 2017
        let hiss: [Float] = (0..<48000).map { _ in
            seed = seed &* 1664525 &+ 1013904223
            return seed >> 31 == 0 ? 0.0002 : -0.0002
        }
        precondition(SpeechActivity.range(hiss).isEmpty)
        let surrounded = hiss + tone + hiss
        let retained = SpeechActivity.range(surrounded)
        precondition(retained.lowerBound == 40000 && retained.upperBound == 72000)
        precondition(SpeechActivity.range(tone + tone + tone) == 0..<48000)
        print("PASS bounded PCM overlap, retry, final tail, cancellation and quiet speech")

        let url = dir.appendingPathComponent("provisional")
        let initial = FileTranscriptionCheckpoint(model: .speech, nextSample: 0, totalSamples: 101, cues: [], inputRevision: "clip")
        var fileProgress = FileTranscriptionProgress(initial)
        let earlyWriter = try FileCheckpointStore.Writer(url, resume: initial, segmented: true)
        fileProgress.updateLength(101, provisional: true)
        try fileProgress.commit([], through: 100, writer: earlyWriter)
        let partial = try FileCheckpointStore.load(url, model: .speech)!
        precondition(partial.provisional == true && partial.nextSample < partial.totalSamples)
        fileProgress.updateLength(152, provisional: false)
        try fileProgress.commit([], through: 152, writer: earlyWriter)
        let complete = try FileCheckpointStore.load(url, model: .speech)!
        precondition(complete.provisional == nil && complete.nextSample == 152 && complete.totalSamples == 152)
        print("PASS provisional checkpoints never report EOF and accept measured length")
        let commit = ArchiveCommit()
        let archive = dir.appendingPathComponent("archive.json")
        try await commit.save(archive, snapshot: { [1] }, current: { true })
        var snapshot = 0
        try await commit.save(archive, snapshot: {
            snapshot += 1
            if snapshot == 1 { commit.invalidate() }
            return [snapshot]
        }, current: { true })
        precondition(snapshot == 2)
        var current = true
        do {
            try await commit.save(archive, snapshot: { current = false; return [3] }, current: { current })
            preconditionFailure("Late commit published")
        } catch is CancellationError {}
        let safe = try JSONDecoder().decode([Int].self, from: Data(contentsOf: archive))
        precondition(safe == [2])
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--fail-final-save-once") {
            do {
                try await commit.save(archive, snapshot: { [3] }, finalizing: true, current: { true })
                preconditionFailure("Missing failure injection")
            } catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
            let original = try JSONDecoder().decode([Int].self, from: Data(contentsOf: archive))
            precondition(original == [2])
            try await commit.save(archive, snapshot: { [3] }, finalizing: true, current: { true })
            let retried = try JSONDecoder().decode([Int].self, from: Data(contentsOf: archive))
            precondition(retried == [3])
            print("PASS injected out-of-space, prior archive preservation and successful retry")
        }
        #endif
        var version = 1
        var acknowledged: [Int] = []
        let older = commit.edit(archive, snapshot: { [1] }, current: { version == 1 },
                                committed: { acknowledged.append(1) }, failure: { _ in preconditionFailure() })
        version = 2
        let latestEdit = commit.edit(archive, snapshot: { [2] }, current: { version == 2 },
                                     committed: { acknowledged.append(2) }, failure: { _ in preconditionFailure() })
        let stale = await older.value
        let savedEdit = await latestEdit.value
        precondition(!stale && savedEdit && acknowledged == [2])
        print("PASS only the newest edit receives a save acknowledgement")

        commit.protectUnreadableArchive()
        let beforeQuit = try Data(contentsOf: archive)
        do {
            try await commit.save(archive, snapshot: { [Int]() }, current: { true })
            preconditionFailure("A failed read must prevent overwriting the archive")
        } catch is CocoaError {}
        let afterQuit = try Data(contentsOf: archive)
        precondition(beforeQuit == afterQuit)
        commit.didReset()
        print("PASS unreadable archive preserved across attempted writes")

        let derived = dir.appendingPathComponent("index.json")
        commit.schedule(derived, snapshot: { [1] }) { _ in preconditionFailure("Stale index published") }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            commit.schedule(derived, snapshot: { [2] }) { error in
                precondition(error == nil)
                done.resume()
            }
        }
        let latest = try JSONDecoder().decode([Int].self, from: Data(contentsOf: derived))
        precondition(latest == [2])
        commit.schedule(derived, snapshot: { [3] }) { _ in preconditionFailure("Reset index recreated") }
        commit.cancelPending()
        await Task.yield()
        let afterReset = try JSONDecoder().decode([Int].self, from: Data(contentsOf: derived))
        precondition(afterReset == [2])
        print("PASS derived cloud index coalescing and reset cancellation")

        let blocked = dir.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        let checkpoint = blocked.appendingPathComponent("retained.json")
        try Data("saved".utf8).write(to: checkpoint)
        do {
            try await commit.save(blocked, snapshot: { [4] }, current: { true })
            preconditionFailure("Final rename unexpectedly succeeded")
        } catch {
            let data = try Data(contentsOf: checkpoint)
            precondition(data == Data("saved".utf8))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        precondition(files.allSatisfy { !$0.hasSuffix(".pending") })
        print("PASS archive invalidation, deletion while saving, failed final rename and checkpoint retention")

        precondition(Transcript(text: "…  … one two three\nfour five six seven eight", duration: 1).title == "one two three four five six seven")
        precondition(Transcript(text: "…   ", duration: 1).title == "Audio recording")
        precondition(LiveBuffer.slice == 1600 && LiveBuffer.capacity == 192000)
        precondition(LiveBuffer.discard(192000) == 0 && LiveBuffer.discard(193600) == 97600)
        var gate = CorrectionGate()
        gate.update(backlog: 8000, interrupted: false, constrained: false)
        for _ in 0..<9 { gate.update(backlog: 0, interrupted: false, constrained: false) }
        precondition(gate.suspended)
        gate.update(backlog: 4000, interrupted: false, constrained: false)
        gate.update(backlog: 0, interrupted: false, constrained: false)
        precondition(gate.suspended)
        for _ in 0..<9 { gate.update(backlog: 1600, interrupted: false, constrained: false) }
        precondition(!gate.suspended)
        gate.update(backlog: 0, interrupted: true, constrained: false)
        precondition(gate.suspended)
        var health = CaptureHealth()
        for i in 0..<10 {
            health.record(frames: 1600, seconds: 0.05, skipped: i == 0 ? 3200 : 0, restart: i == 0, backlog: i * 100)
        }
        precondition(health.peak == 900 && health.skipped == 3200 && health.restarts == 1 && abs(health.throughput! - 2) < 0.001)
        print("PASS 12-second live buffer, 100 ms cadence, secondary suspension, stable resume and health counters")

        let writer = RecordingCheckpoint(directory: dir)
        let recording = Transcript(text: "", unfinished: true, duration: 0)
        let path = RecordingCheckpoint.metadata(in: dir, id: recording.id)
        _ = try await writer.save(recording, blocks: [], elapsed: 0)
        let live = Transcript(text: "", unfinished: true, duration: 0)
        let livePath = RecordingCheckpoint.metadata(in: dir, id: live.id)
        _ = try await writer.save(live, blocks: [], elapsed: 0)
        let session = LiveCaptionSession(id: live.id, audio: AudioCapture(), recorder: RefinementAudio(savedFrames: 128000),
                                         engine: CaptionEngine(), writer: writer, sentenceCase: false)
        // Stop before the UI receives anything. Drain every buffered frame anyway.
        await session.stop()
        try await session.run()
        var deliveries = 0
        for await frame in session.frames {
            deliveries += 1
            precondition(frame.blocks.count == 81 && frame.skipped && frame.blocks.last?.text == "turn 79")
        }
        precondition(deliveries == 1)
        await session.flush()
        let (finished, issue) = await session.finish(live, elapsed: 8)
        let restoredLive = try RecordingCheckpoint.recover(livePath)
        precondition(issue == nil && finished.text == restoredLive.text && restoredLive.duration == 8)
        print("PASS stalled live display, capture drain, skipped frames, last saved audio position")

        try await testBufferedStop(writer: writer)

        let interrupted = Transcript(text: "", duration: 6)
        let interruptedBlocks = [
            LiveCaptionBlock(id: "a", text: "First\nsentence", start: 0, end: 1, complete: true, speaker: 1),
            LiveCaptionBlock(id: "catchup-1", text: "…", start: 1, end: 3, complete: true),
            LiveCaptionBlock(id: "b", text: "…", start: 3, end: 4, complete: true),
            LiveCaptionBlock(id: "catchup-2", text: "…", start: 4, end: 5, complete: true),
            LiveCaptionBlock(id: "c", text: "Last", start: 5, end: 6, complete: true, speaker: 2)
        ]
        let withGaps = try await writer.save(interrupted, blocks: interruptedBlocks, elapsed: 6)
        let stored = try RecordingCheckpoint.recover(RecordingCheckpoint.metadata(in: dir, id: interrupted.id))
        precondition(stored == withGaps && stored.cues?[1].gapLine == 2)
        let repaired = GapRepair.apply(to: stored, replacements: [1: "Recovered\nwords", 2: "wrong", 3: " ... "])!
        precondition(repaired.text == "First\nsentence\nRecovered words\n…\n…\nLast")
        precondition(repaired.cues[0] == stored.cues?[0] && repaired.cues[4] == stored.cues?[4])
        precondition(repaired.cues[1] == TranscriptCue(start: 1, end: 3, text: "Recovered words"))
        precondition(repaired.cues[3].gapLine != nil && stored.text.contains("…"))
        var edited = stored
        edited.text = edited.text.replacingOccurrences(of: "…", with: "user edit")
        precondition(GapRepair.apply(to: edited, replacements: [1: "stale"]) == nil)
        print("PASS durable gap identity, multiline text, untouched speaker timing, partial recovery and edit protection")

        if !WorkloadBudget.constrained {
            let take = Transcript(text: "", unfinished: true, duration: 0)
            _ = try await writer.save(take, blocks: [], elapsed: 0)
            let pipeline = LiveCaptionSession(id: take.id, audio: AudioCapture(phrase: true),
                recorder: RefinementAudio(savedFrames: 16000), engine: CaptionEngine(), writer: writer,
                sentenceCase: false, secondPass: { pcm, block in
                    precondition(pcm.count == 16000 && block.text == "hear we go")
                    return [TranscriptCue(start: 0, end: 1, text: "Here we go.")]
                })
            let runner = Task { try await pipeline.run() }
            let limit = Task {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                await pipeline.stop()
            }
            for await frame in pipeline.frames where frame.blocks.first?.firstPass != nil { break }
            limit.cancel()
            await pipeline.stop()
            try await runner.value
            let (saved, failure) = await pipeline.finish(take, elapsed: 1)
            let recovered = try RecordingCheckpoint.recover(RecordingCheckpoint.metadata(in: dir, id: take.id))
            precondition(failure == nil && recovered.text == "Here we go." && recovered.originalText == "hear we go")
            precondition(saved.text == recovered.text && saved.originalText == recovered.originalText)
            print("PASS progressive session, bounded audio window, correction and first-pass recovery")
        }

        var longSession = CaptionTimeline()
        for i in 0..<10000 {
            _ = longSession.update([RecognitionLine(id: String(i), text: "phrase \(i)", start: Double(i),
                end: Double(i+1), complete: i < 9999)], sentenceCase: false)
        }
        let displayed = longSession.blocks
        _ = longSession.takeChanges()
        _ = longSession.update([RecognitionLine(id: "64", text: "phrase 64", start: 64, end: 65, complete: true, speaker: 3),
            RecognitionLine(id: "9999", text: "final", start: 9999, end: 10000, complete: true)], sentenceCase: false)
        precondition(displayed[64].speaker == nil && displayed.last?.text == "phrase 9999")
        precondition(longSession.blocks[64].speaker == 3 && longSession.blocks.last?.text == "final")
        precondition(Set(longSession.takeChanges().keys) == [64, 9999])
        print("PASS 10,000 caption rows, immutable display snapshots and out-of-order speaker edits")

        var corrected = CaptionTimeline()
        _ = corrected.update([RecognitionLine(id: "stable", text: "my first words", start: 1, end: 3, complete: true)], sentenceCase: false)
        let phrase = corrected.blocks[0]
        let fixed = TranscriptCue(start: 1, end: 3, text: "My first words.", words: [
            TranscriptWord(start: 1, end: 1.4, text: "My"), TranscriptWord(start: 1.4, end: 2, text: "first"),
            TranscriptWord(start: 2, end: 3, text: "words.")])
        precondition(!corrected.refine(phrase, with: []))
        precondition(!corrected.refine(phrase, with: [TranscriptCue(start: 1, end: 3, text: "An alien planet")]))
        precondition(!corrected.refine(phrase, with: [TranscriptCue(start: 0, end: 3, text: fixed.text)]))
        _ = corrected.update([RecognitionLine(id: "stable", text: phrase.text, start: 1, end: 3, complete: true, speaker: 3)], sentenceCase: false)
        precondition(corrected.refine(phrase, with: [fixed]))
        precondition(!corrected.refine(phrase, with: [fixed]))
        let refined = Transcript(text: "", unfinished: true, duration: 0)
        _ = try await writer.save(refined, blocks: [], elapsed: 0)
        try await writer.record(refined.id, changes: corrected.takeChanges(), elapsed: 3, writtenFrames: 48000)
        let reread = try RecordingCheckpoint.recover(RecordingCheckpoint.metadata(in: dir, id: refined.id))
        precondition(reread.text == fixed.text && reread.originalText == phrase.text)
        precondition(reread.cues?[0].words == fixed.words && reread.cues?[0].speaker == 3)
        print("PASS recovered first and refined text, actual word boundaries, late speaker updates and stale result rejection")
        _ = try await writer.save(recording, blocks: [], elapsed: 0)
        var timeline = CaptionTimeline()
        for index in 0..<72 {
            let line = RecognitionLine(id: String(index), text: "line " + String(index), start: Double(index), end: Double(index+1), complete: true)
            _ = timeline.update([line], sentenceCase: false)
            let delta = timeline.takeChanges()
            precondition(delta.count == 1)
            try await writer.record(recording.id, changes: delta, elapsed: Double(index+1))
        }
        let revised = RecognitionLine(id: "0", text: "stale", start: 0, end: 1, complete: true, speaker: 2)
        let change = timeline.update([revised], sentenceCase: false)
        precondition(change.visible && !change.text)
        let failed = timeline.takeChanges()
        timeline.retryChanges(failed.keys)
        try await writer.record(recording.id, changes: timeline.takeChanges(), elapsed: 72)
        let recovered = try RecordingCheckpoint.recover(path)
        precondition(recovered.cues?.count == 72 && recovered.cues?.first?.speaker == 2)
        precondition(recovered.text == timeline.text && recovered.duration == 72)
        let pages = try FileManager.default.contentsOfDirectory(atPath: RecordingCheckpoint.pages(for: path).path)
        precondition(pages.count == 3)
        RecordingCheckpoint.discard(path)
        precondition(!FileManager.default.fileExists(atPath: RecordingCheckpoint.pages(for: path).path))
        print("PASS live checkpoint rollover, late speaker changes, retry and recovery")

        var doc = PreviewDocument()
        doc.apply(.resume(["a"]))
        doc.apply(.draft("b"))
        doc.apply(.draft("c"))
        let rev = doc.revision
        doc.apply(.draft("c"))
        precondition(doc.revision == rev)
        doc.apply(.commit(["corrected"]))
        precondition(doc.draft.isEmpty && doc.pages == ["a\ncorrected"])
        let lines = (0..<10_000).map { "test phrase " + String($0) }
        doc.apply(.resume(lines))
        precondition(doc.pages.joined(separator: "\n") == lines.joined(separator: "\n"))
        precondition(doc.pages.count > 1 && doc.pages.allSatisfy { $0.utf8.count < 2100 })
        print("PASS 10,000-line preview, resume, unchanged drafts and final replacement")

        var delivered = PreviewDocument()
        var calls = 0
        let relay = PreviewRelay { fraction, delta in
            precondition(fraction == 0.8)
            calls += 1
            delivered.apply(delta)
        }
        relay.send(0, .resume(["start"]))
        for i in 1...5000 {
            relay.send(0.5, .draft("discard"))
            relay.send(0.6, .commit(["row-\(i)"]))
        }
        relay.send(0.8, .draft("latest"))
        relay.flush()
        precondition(calls == 2 && delivered.draft == "latest")
        precondition(delivered.pages.joined(separator: "\n").split(separator: "\n").count == 5001)
        relay.send(0.8, .resume(["restart"]))
        relay.flush()
        precondition(delivered.pages == ["restart"] && delivered.draft.isEmpty)
        relay.close()
        relay.send(1, .draft("stale"))
        relay.flush()
        precondition(calls == 3)
        print("PASS slow file subscriber, lossless commits, draft coalescing and stale callbacks")

        var h = ResourceSnapshot(cores: 12, desktop: false, active: true, metal: true, neural: true)
        func plans(_ runtime: InferenceRuntime, _ work: InferenceWork = .file) -> [ExecutionPlan] {
            InferencePolicy.candidates(runtime, work: work, on: h)
        }
        var recoveryPeriod = RecoveryInterval()
        precondition(!recoveryPeriod.snapshot(h, at: 0).constrained)
        recoveryPeriod.restrict(at: 4)
        precondition(recoveryPeriod.snapshot(h, at: 17).constrained)
        precondition(!recoveryPeriod.snapshot(h, at: 19).constrained)
        let features = try GraniteFeatures.extract([Float](repeating: 0, count: 1120))
        precondition(features.count == 1280)
        for i in features.indices { precondition(features[i] == (i % 160 < 80 ? -1.5 : 0)) }
        let short = try GraniteFeatures.extract([Float](repeating: 0, count: 1119))
        precondition(short.isEmpty)
        var impulse = [Float](repeating: 0, count: 16_000)
        impulse[8000] = 1
        let burst = try GraniteFeatures.extract(impulse)
        precondition(burst.count == 50 * 320)
        precondition(burst[50 * 160 + 20] > burst[49 * 160 + 20])
        precondition(abs(burst[50 * 160 + 100]) < 0.0001 && burst[49 * 160 + 100] > 0)
        do {
            _ = try GraniteFeatures.extract([Float](repeating: 0, count: 1025 * 320))
            preconditionFailure("Oversized Granite window accepted")
        } catch is CaptionError {}
        func granite(_ snapshot: ResourceSnapshot, work: InferenceWork = .file) -> [ExecutionPlan] {
            InferencePolicy.candidates(.waveform, work: work, on: snapshot, waveformEncoder: true)
        }
        var phone = ResourceSnapshot(cores: 6, desktop: false, active: true, metal: true, neural: true)
        func liveThreads(_ runtime: InferenceRuntime) -> Int32 {
            InferencePolicy.candidates(runtime, work: .live, on: phone)[0].threads
        }
        precondition(liveThreads(.crisp) == 4 && liveThreads(.sherpa) == 2)
        phone.cores = 3
        precondition(liveThreads(.crisp) == 3)
        phone.lowPower = true
        precondition(liveThreads(.crisp) == 2)
        phone.lowPower = false; phone.active = false
        precondition(liveThreads(.crisp) == 2)
        phone.active = true; phone.hot = true
        precondition(liveThreads(.crisp) == 2)
        phone.critical = true
        precondition(liveThreads(.crisp) == 1)
        print("PASS live CrispASR four-thread selection, core count and pressure limits")
        let devices = granite(h)
        precondition(devices[0].device == .cpu && devices.filter(\.isCoreML).map(\.device) == [.neuralAndCPU, .gpuAndCPU, .all])
        precondition(plans(.waveform).allSatisfy { !$0.isCoreML })
        precondition(granite(h, work: .live).allSatisfy { !$0.isCoreML })
        precondition(plans(.trelis).contains(where: \.useGPU) && plans(.trelis, .live).allSatisfy { !$0.useGPU })
        var background = h
        background.active = false
        precondition(granite(background).allSatisfy { $0.device == .cpu })
        var verified = Calibration()
        for _ in 0..<3 {
            for plan in devices {
                verified.record(plan.device == .neuralAndCPU ? 0.4 : 1, for: plan)
            }
        }
        precondition(verified.winner(among: devices)?.device == .neuralAndCPU)
        precondition(verified.winner(among: granite(background))?.device == .cpu)
        print("PASS Granite masked features, hardware selection, CPU fallback and Trelis file-only Metal policy")
        let candidates = plans(.whisper)
        precondition(candidates.first == ExecutionPlan(device: .cpu, threads: 2))
        precondition(candidates.contains(ExecutionPlan(device: .metal, threads: 2)))
        precondition(plans(.sherpa).first?.threads == 2 && plans(.sherpa).last?.threads == 4)
        precondition(plans(.whisper, .live).first?.device == .cpu)
        precondition(plans(.sherpa).allSatisfy { $0.device == .cpu })
        precondition(InferencePolicy.candidates(.sherpa, work: .file, on: h, coreMLProvider: true).contains { $0.device == .coreMLProvider })
        func initialDevice(_ plans: [ExecutionPlan]) -> ExecutionDevice {
            InferencePolicy.initialFilePlan(plans, on: h).device
        }
        func liveSherpa(_ verified: Bool = true, mode: InferenceMode = .automatic) -> ExecutionDevice {
            InferencePolicy.liveSherpa(on: h, verified: verified, mode: mode).device
        }
        precondition(initialDevice(candidates) == .metal && initialDevice(plans(.sherpa)) == .cpu)
        precondition(initialDevice(InferencePolicy.candidates(.sherpa, work: .file, on: h, coreMLProvider: true)) == .coreMLProvider)
        precondition(liveSherpa() == .coreMLProvider && liveSherpa(false) == .cpu)
        precondition(liveSherpa(mode: .observe) == .cpu && liveSherpa(mode: .legacy) == .cpu)
        h.neural = false
        precondition(liveSherpa() == .cpu)
        h.neural = true
        h.hot = true
        precondition(liveSherpa() == .cpu && initialDevice(plans(.whisper)) == .cpu)
        h.hot = false
        h.memoryPressure = true
        precondition(liveSherpa() == .cpu && initialDevice(plans(.whisper)) == .cpu)
        h.memoryPressure = false
        h.lowPower = true
        precondition(liveSherpa() == .cpu && initialDevice(plans(.whisper)) == .cpu)
        h.lowPower = false
        precondition(plans(.coreML).first?.device == .neuralAndCPU)
        precondition(plans(.managed).first?.device == .managed)
        precondition(plans(.llama, .notes).first?.device == .metal)
        precondition(InferencePolicy.candidates(.whisper, work: .file, on: h, mode: .legacy).first?.threads == 2)
        h.active = false
        precondition(plans(.whisper).first?.device == .cpu && plans(.coreML).first?.device == .cpu)
        precondition(liveSherpa() == .cpu && initialDevice(plans(.whisper)) == .cpu)
        h.active = true; h.desktop = true
        precondition(plans(.whisper).first?.threads == 6)
        h.lowPower = true
        precondition(plans(.whisper).first?.threads == 2 && plans(.llama, .notes).first?.device == .cpu)
        h.critical = true
        precondition(plans(.sherpa).first?.threads == 1)
        precondition(!InferencePolicy.admits(bytes: 1_000_000_000, available: 500_000_000))
        precondition(InferencePolicy.admits(bytes: 1_000_000_000, available: nil))
        var profile = Calibration()
        for time in [1.0, 1.0, 1.1] { profile.record(time, for: candidates[0]) }
        for time in [0.7, 0.72] { profile.record(time, for: candidates[1]) }
        precondition(profile.winner(among: candidates) == candidates[0])
        profile.record(1.8, for: candidates[1])
        profile.comparePreparation(for: candidates[0], serial: [2, 1, 1], overlapped: [1.3, 1.4, 1.3], equivalent: true)
        precondition(profile.prefersSerial(candidates[0]) && !profile.prefersSerial(candidates[1]))
        profile.comparePreparation(for: candidates[1], serial: [2, 2, 2], overlapped: [1, 1, 1], equivalent: false)
        precondition(profile.prefersSerial(candidates[1]))
        let decoded = try JSONDecoder().decode(Calibration.self, from: JSONEncoder().encode(profile))
        precondition(decoded.winner(among: candidates) == candidates[1])
        precondition(decoded.winner(among: [candidates[0]]) == candidates[0])
        profile.recordCold(2, for: candidates[0])
        profile.recordCold(5, for: candidates[1])
        precondition(profile.winner(among: candidates) == candidates[0])
        precondition(profile.winner(among: candidates, sustained: true) == candidates[1])
        var preflight = Calibration()
        for _ in 1...3 { preflight.observe(candidates[0], elapsed: 8, audio: 60) }
        profile.useObservations(from: preflight)
        for _ in 1...3 {
            profile.observe(candidates[1], elapsed: 10, audio: 60)
        }
        precondition(profile.winner(among: candidates, sustained: true) == candidates[0])
        precondition(WorkloadBudget.window(15, underPressure: true) == 128000)
        precondition(WorkloadBudget.window(15, underPressure: false) == 240000)
        profile.recordCold(1.8, for: candidates[1])
        precondition(profile.winner(among: candidates) == candidates[1])
        print("PASS device selection, mode, pressure, memory floor, calibration and legal fallback")
    }
}
