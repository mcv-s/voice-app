import AVFoundation
import Combine
#if os(macOS)
import AppKit
#endif
import Foundation

/// Synthesize a short, non-user sample locally. Never touch the microphone,
/// playback queue, a user file, a network service or the transcript library.
private final class CalibrationAudio: @unchecked Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var ended = false
    var complete: Bool { lock.withLock { ended } }

    func write(_ buffer: AVAudioBuffer) {
        lock.withLock {
            guard !ended else { return }
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                file = nil
                ended = true
                return
            }
            do {
                if file == nil { file = try AVAudioFile(forWriting: url, settings: pcm.format.settings) }
                try file?.write(from: pcm)
            } catch { file = nil; ended = true }
        }
    }
    func discard() {
        lock.withLock { ended = true; file = nil }
        try? FileManager.default.removeItem(at: url)
    }
}

@MainActor
final class InferenceCalibration: ObservableObject {
    static let shared = InferenceCalibration()
    private var task: Task<Void, Never>?
    private var generation = UUID()

    @Published private(set) var running = false
    private var lastInput = -Double.infinity
    func interacted() {
        lastInput = ProcessInfo.processInfo.systemUptime
        if running { cancel() }
    }

    private init() {
        #if os(macOS)
        // This singleton lives for the app's lifetime. Only observe event types.
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .leftMouseDragged]) { event in
            MainActor.assumeIsolated { InferenceCalibration.shared.interacted() }
            return event
        }
        #endif
    }
    func cancel() { task?.cancel() }

    func drain() async {
        let running = task
        running?.cancel()
        await running?.value
    }

    private static var foreground: Bool {
        #if os(macOS)
        return NSApplication.shared.isActive
        #else
        return true // iOS checks UIApplication and observes scene transitions.
        #endif
    }

    func schedule(_ model: CaptionModel) {
        guard RuntimeSelection.mode == .automatic,
              [.sherpa, .waveform, .trelis, .whisper, .crisp, .coreML].contains(RuntimeSelection.runtime(for: model)) else { return }
        let previous = task
        previous?.cancel()
        let token = UUID()
        generation = token
        task = Task(priority: .utility) {
            defer { if generation == token { task = nil } }
            await previous?.value
            do {
                // A completed file isn't proof the user is idle. Recheck after
                // every interaction, and cancel active work on the next input.
                let idleSeconds: Double = model == .graniteTurbo ? 10 : 30
                repeat {
                    try await Task.sleep(for: .seconds(idleSeconds))
                } while ProcessInfo.processInfo.systemUptime - lastInput < idleSeconds
                running = true
                defer { running = false }
                let h = await HardwareMonitor.snapshot()
                guard Self.foreground, !h.constrained, h.active, ModelCatalog.installed(model),
                      await InferenceCoordinator.shared.needsCalibration(model, on: h) else { return }
                try Task.checkCancellation()
                let audio = CalibrationAudio()
                let synth = AVSpeechSynthesizer()
                defer { synth.stopSpeaking(at: .immediate); audio.discard() }
                let sentence = "The meeting starts on Saturday morning. Please bring your notebook."
                let phrase = AVSpeechUtterance(string: model == .graniteTurbo
                    ? sentence + " The office is on the second floor. We will discuss the new schedule and make a plan for the next meeting."
                    : sentence)
                phrase.voice = AVSpeechSynthesisVoice(language: "en-US")
                synth.write(phrase) { audio.write($0) }
                for _ in 0..<100 where !audio.complete { try await Task.sleep(for: .milliseconds(50)) }
                guard audio.complete else { return }
                _ = try await Self.compare(model, fixture: audio.url)
            } catch {
                // Calibration is speculative. A cancelled or unsupported run
                // leaves the working plan and every user job untouched.
            }
        }
    }

    /// One warm-up, then three measured end-to-end file passes per candidate.
    /// Reject a faster plan if its words, timing coverage or boundaries diverge.
    nonisolated static func compare(_ model: CaptionModel, fixture: URL) async throws -> Calibration {
        let coordinator = InferenceCoordinator.shared
        let hardware = await HardwareMonitor.snapshot()
        var profile = Calibration()
        var reference: FileTranscription?
        let plans = await coordinator.options(model, on: hardware)
        let deadline = ProcessInfo.processInfo.systemUptime + (model == .graniteTurbo ? 180 : 90)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for plan in plans {
            let worker = FileTranscriber(reusesModels: true)
            var candidate = profile
            do {
                for trial in 0...3 {
                    try Task.checkCancellation()
                    let state = await HardwareMonitor.snapshot()
                    guard await foreground, state.active, !state.constrained, ProcessInfo.processInfo.systemUptime < deadline else {
                        throw CancellationError()
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    let result = try await RuntimeSelection.$calibration.withValue(plan) {
                        try await worker.transcribe(fixture, model: model) { _, _ in }
                    }
                    let seconds = ProcessInfo.processInfo.systemUptime - start
                    let after = await HardwareMonitor.snapshot()
                    guard await foreground, after.active, !after.constrained, ProcessInfo.processInfo.systemUptime < deadline else { throw CancellationError() }
                    guard !result.text.isEmpty else { throw RetryOnCPU() }
                    if let reference {
                        guard equivalent(reference, result) else { throw RetryOnCPU() }
                    } else { reference = result }
                    if trial == 0 { candidate.recordCold(seconds, for: plan) }
                    else { candidate.record(seconds, for: plan) }
                }
                profile = candidate
            } catch is CancellationError { throw CancellationError() }
            catch {
                if plan == plans.first { throw error }
            }
            await worker.releaseModel()
        }
        try Task.checkCancellation()
        // Compare preparation independently from device selection. Alternate
        // order, use identical checkpoints, and keep an already warm worker.
        if let reference, let plan = profile.winner(among: plans, sustained: true),
           ProcessInfo.processInfo.systemUptime + 10 < deadline {
            let worker = FileTranscriber(reusesModels: true)
            var serial = [Double](), overlapped = [Double]()
            var equal = true
            do {
                for trial in 0...6 {
                    try Task.checkCancellation()
                    let h = await HardwareMonitor.snapshot()
                    guard await foreground, h.active, !h.constrained else { throw CancellationError() }
                    if ProcessInfo.processInfo.systemUptime >= deadline { break }
                    let sync = [1, 4, 5].contains(trial)
                    let url = directory.appendingPathComponent("trial-\(trial).json")
                    let start = ProcessInfo.processInfo.systemUptime
                    let result = try await RuntimeSelection.$calibration.withValue(plan) {
                        try await RuntimeSelection.$serialAudio.withValue(sync) {
                            try await worker.transcribe(fixture, model: model, checkpointURL: url) { _, _ in }
                        }
                    }
                    equal = equal && equivalent(reference, result)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    if sync { serial.append(elapsed) } else if trial > 0 { overlapped.append(elapsed) }
                }
                profile.comparePreparation(for: plan, serial: serial, overlapped: overlapped, equivalent: equal)
            } catch is CancellationError { throw CancellationError() }
            catch { /* Device calibration remains valid if the preparation comparison is unavailable. */ }
            await worker.releaseModel()
        }
        try Task.checkCancellation()
        if model == .graniteTurbo {
            var counts: [String: String] = [:]
            for sustained in [false, true] {
                guard let winner = profile.winner(among: plans, sustained: sustained), winner.isCoreML,
                      counts[winner.device.rawValue] == nil else { continue }
                try Task.checkCancellation()
                counts[winner.device.rawValue] = await GraniteEncoder.placement(for: winner)
            }
            profile.plannedOperations = counts
        }
        try Task.checkCancellation()
        try await coordinator.store(profile, model: model, on: hardware)
        return profile
    }

    private nonisolated static func equivalent(_ a: FileTranscription, _ b: FileTranscription) -> Bool {
        guard a.text == b.text, a.cues.count == b.cues.count else { return false }
        for (x, y) in zip(a.cues, b.cues) {
            guard x.speaker == y.speaker, abs(x.start - y.start) <= 0.10, abs(x.end - y.end) <= 0.10,
                  x.words?.count == y.words?.count else { return false }
            for (u, v) in zip(x.words ?? [], y.words ?? []) {
                guard u.text == v.text, abs(u.start - v.start) <= 0.10,
                      abs(u.end - v.end) <= 0.10, (u.confidence == nil) == (v.confidence == nil) else { return false }
            }
        }
        return true
    }
}
