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
    private var next = 0
    func takeLatest(final: Bool = false) throws -> LiveAudioSlice? {
        guard next < 80 else { return nil }
        defer { next += 1 }
        return LiveAudioSlice(samples: [Float(next)], startFrame: next * 1600, skippedFrames: next == 10 ? 1600 : 0)
    }
}
struct RefinementAudio: Sendable { let savedFrames: Int64 }
actor CaptionEngine {
    func poll() throws -> CaptionResult? { nil }
    func skip(to: Double) throws -> CaptionResult {
        CaptionResult(lines: [RecognitionLine(id: "catchup-1", text: "…", start: to, end: to, complete: true)])
    }
    func accept(_ samples: [Float], final: Bool = false) throws -> CaptionResult {
        if final { return CaptionResult(lines: []) }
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
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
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
        let candidates = plans(.whisper)
        precondition(candidates.first == ExecutionPlan(device: .cpu, threads: 2))
        precondition(candidates.contains(ExecutionPlan(device: .metal, threads: 2)))
        precondition(plans(.sherpa).first?.threads == 2 && plans(.sherpa).last?.threads == 4)
        precondition(plans(.whisper, .live).first?.device == .cpu)
        precondition(plans(.sherpa).allSatisfy { $0.device == .cpu })
        precondition(InferencePolicy.candidates(.sherpa, work: .file, on: h, coreMLProvider: true).contains { $0.device == .coreMLProvider })
        precondition(plans(.coreML).first?.device == .neuralAndCPU)
        precondition(plans(.managed).first?.device == .managed)
        precondition(plans(.llama, .notes).first?.device == .metal)
        precondition(InferencePolicy.candidates(.whisper, work: .file, on: h, mode: .legacy).first?.threads == 2)
        h.active = false
        precondition(plans(.whisper).first?.device == .cpu && plans(.coreML).first?.device == .cpu)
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
        let decoded = try JSONDecoder().decode(Calibration.self, from: JSONEncoder().encode(profile))
        precondition(decoded.winner(among: candidates) == candidates[1])
        precondition(decoded.winner(among: [candidates[0]]) == candidates[0])
        profile.recordCold(2, for: candidates[0])
        profile.recordCold(5, for: candidates[1])
        precondition(profile.winner(among: candidates) == candidates[0])
        profile.recordCold(1.8, for: candidates[1])
        precondition(profile.winner(among: candidates) == candidates[1])
        print("PASS device selection, mode, pressure, memory floor, calibration and legal fallback")
    }
}
