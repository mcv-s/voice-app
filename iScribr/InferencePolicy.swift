import Foundation

enum InferenceWork: String, Codable, Sendable { case live, file, notes }
enum InferenceRuntime: String, Codable, Sendable { case sherpa, waveform, trelis, coreML, whisper, llama, crisp, managed }
enum ExecutionDevice: String, Codable, Sendable { case cpu, metal, neuralAndCPU, gpuAndCPU, all, coreMLProvider, managed }
enum InferenceMode: String, Sendable { case legacy, observe, automatic }

struct ResourceSnapshot: Sendable {
    var cores: Int
    var desktop: Bool
    var active: Bool
    var metal: Bool
    var neural: Bool
    var lowPower = false
    var hot = false
    var critical = false
    var memoryPressure = false
    var availableBytes: UInt64?
    var constrained: Bool { hot || critical || lowPower || memoryPressure }
}

struct ExecutionPlan: Equatable, Codable, Sendable {
    var device: ExecutionDevice
    var threads: Int32
    var isCoreML: Bool { device == .neuralAndCPU || device == .gpuAndCPU || device == .all }
    var useGPU: Bool { device == .metal }
    var provider: String { device == .coreMLProvider ? "coreml" : "cpu" }
    var cpuFallback: Self { Self(device: .cpu, threads: max(1, min(2, threads))) }
}

/// A Core ML load can outlive the caller, even after cancellation. Publish
/// one immutable result without making the audio task join a slow compiler.
final class EncoderLoad<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var work: Task<Void, Never>?

    init(load: @escaping @Sendable () async throws -> Value) {
        work = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<Value, Error>
            do { outcome = .success(try await load()) }
            catch { outcome = .failure(error) }
            guard let self else { return }
            self.lock.withLock { self.result = outcome }
        }
    }

    deinit { work?.cancel() }
    fileprivate func waitForCompletion() async { await work?.value }

    var outcome: Result<Value, Error>? { lock.withLock { result } }

    /// Only load a second copy when there is memory for both. If the CPU
    /// wins, the recording can adopt the accelerator at a window boundary.
    func firstReady(after delay: TimeInterval = 3,
                    fallback: () async -> EncoderLoad<Value>?) async throws -> (value: Value, usedCPU: Bool) {
        let start = ProcessInfo.processInfo.systemUptime
        var backup: EncoderLoad<Value>?
        var checkedHeadroom = false
        while true {
            try Task.checkCancellation()
            switch outcome {
            case .success(let value): return (value, false)
            case .failure(let error):
                // Once the failed load has released its resources, a sequential
                // retry may be possible even if two loads did not fit together.
                if backup == nil {
                    guard let retry = await fallback() else { throw error }
                    backup = retry
                }
                if case .failure(let failure) = backup?.outcome { throw failure }
            case nil:
                if !checkedHeadroom && ProcessInfo.processInfo.systemUptime - start >= delay {
                    checkedHeadroom = true
                    backup = await fallback()
                }
            }
            if case .success(let value) = backup?.outcome { return (value, true) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Keep unfinished Core ML work alive across Stop/Record. A new recording
/// joins the same load, but completed models stay owned by their recording.
@MainActor
final class PendingEncoderLoads<Value> {
    private struct Key: Hashable {
        let url: URL
        let configuration: Int
    }
    private var pending: [Key: EncoderLoad<Value>] = [:]

    func start(url: URL, configuration: Int,
               load: @escaping @Sendable () async throws -> Value) -> EncoderLoad<Value> {
        let key = Key(url: url, configuration: configuration)
        if let current = pending[key], current.outcome == nil { return current }
        let request = EncoderLoad(load: load)
        pending[key] = request
        Task {
            await request.waitForCompletion()
            if pending[key] === request { pending[key] = nil }
        }
        return request
    }
}

/// Selection depends on capabilities and task semantics. No model names, chip
/// generations or changes to model weights, search width or subtitle alignment.
enum InferencePolicy {
    static func candidates(_ runtime: InferenceRuntime, work: InferenceWork, on h: ResourceSnapshot,
                           coreMLProvider: Bool = false, waveformEncoder: Bool = false, mode: InferenceMode = .automatic) -> [ExecutionPlan] {
        let cores = max(1, h.cores)
        let legacyThreads = runtime == .crisp ? min(6, cores) :
            (runtime == .whisper && h.desktop && work == .file ? min(8, max(2, cores / 2)) : 2)
        let base = Int32(min(cores, legacyThreads))
        let scalable = min(cores, min(h.desktop ? 8 : 4, max(2, cores / 2)))
        let liveThreads = runtime == .crisp ? 4 : 2
        let count: Int
        if h.critical { count = 1 }
        else if h.constrained || !h.active { count = min(2, cores) }
        else if work == .live { count = min(liveThreads, cores) }
        else { count = scalable }
        let cpu = ExecutionPlan(device: .cpu, threads: mode == .automatic ? Int32(count) : base)
        if runtime == .managed { return [ExecutionPlan(device: .managed, threads: 0)] }
        if runtime == .coreML {
            let cpu = ExecutionPlan(device: .cpu, threads: 0)
            // Background GPU access is never implied by a foreground session.
            guard h.active, !h.memoryPressure, !h.critical else { return [cpu] }
            var options: [ExecutionPlan] = []
            if h.neural && !h.hot { options.append(ExecutionPlan(device: .neuralAndCPU, threads: 0)) }
            if mode == .automatic, h.metal, !h.constrained, work == .file {
                options.append(ExecutionPlan(device: .all, threads: 0))
                options.append(ExecutionPlan(device: .gpuAndCPU, threads: 0))
            }
            return options + [cpu]
        }
        if mode != .automatic {
            return runtime == .whisper && h.desktop && h.metal ?
                [ExecutionPlan(device: .metal, threads: base), cpu] : [cpu]
        }
        var result = [cpu]
        if !h.constrained && h.active {
            // A continuous microphone stream must survive a screen lock.
            if runtime == .whisper && h.metal && (h.desktop || work == .file) {
                result.insert(ExecutionPlan(device: .metal, threads: base), at: 0)
            }
            if runtime == .waveform && waveformEncoder && work == .file {
                if h.neural { result.append(ExecutionPlan(device: .neuralAndCPU, threads: 0)) }
                if h.metal {
                    result.append(ExecutionPlan(device: .gpuAndCPU, threads: 0))
                    result.append(ExecutionPlan(device: .all, threads: 0))
                }
            }
            if runtime == .trelis && h.metal && work == .file {
                result.append(ExecutionPlan(device: .metal, threads: base))
            }
            if runtime == .llama && h.metal && work == .notes {
                result.insert(ExecutionPlan(device: .metal, threads: cpu.threads), at: 0)
            }
            if runtime == .sherpa && coreMLProvider && (h.neural || h.metal) && work == .file {
                result.append(ExecutionPlan(device: .coreMLProvider, threads: base))
            }
            if work == .file {
                // Compare alternatives against the shipping configuration first.
                let baseline = ExecutionPlan(device: runtime == .whisper && h.desktop && h.metal ? .metal : .cpu, threads: base)
                result.removeAll { $0 == baseline }
                result.insert(baseline, at: 0)
            }
        }
        return result
    }

    // Calibration always measures the reference first. A foreground job need not
    // wait for an idle calibration session to use an eligible device.
    static func initialFilePlan(_ plans: [ExecutionPlan], on hardware: ResourceSnapshot) -> ExecutionPlan {
        guard hardware.active, !hardware.desktop, !hardware.constrained else { return plans[0] }
        return plans.first { $0.device == .metal || $0.device == .coreMLProvider } ?? plans[0]
    }

    static func liveSherpa(on h: ResourceSnapshot, verified: Bool, mode: InferenceMode) -> ExecutionPlan {
        let cpu = candidates(.sherpa, work: .live, on: h, mode: mode)[0]
        guard verified, mode == .automatic, h.active, h.neural, !h.desktop, !h.constrained else { return cpu }
        return ExecutionPlan(device: .coreMLProvider, threads: cpu.threads)
    }

    static func allowsParallelEncoderLoad(on hardware: ResourceSnapshot, physicalMemory: UInt64) -> Bool {
        // Leave room for Core ML compilation and the first prediction on older phones.
        !hardware.constrained && (hardware.desktop || physicalMemory > 4 * 1024 * 1024 * 1024) &&
            (hardware.availableBytes ?? .max) >= 1_600_000_000
    }

    static func admits(bytes: Int64, available: UInt64?) -> Bool {
        guard let available, bytes > 0 else { return true }
        // A lower bound for a fresh load, never an estimate of peak allocation.
        return available > UInt64(bytes) + 64_000_000
    }
}

/// Avoid oscillation after a foreground transition or pressure event.
/// Use monotonic time so a clock change cannot prematurely promote a plan.
struct RecoveryInterval: Sendable {
    private var eligibleAt: Double = 0
    mutating func restrict(at now: Double) { eligibleAt = now + 15 }
    mutating func snapshot(_ current: ResourceSnapshot, at now: Double) -> ResourceSnapshot {
        if current.constrained || !current.active { restrict(at: now) }
        var result = current
        if now < eligibleAt { result.memoryPressure = true }
        return result
    }
}

struct Calibration: Codable, Sendable {
    var plannedOperations: [String: String]?
    private var serialPlans: [String: Bool]?

    mutating func comparePreparation(for plan: ExecutionPlan, serial: [Double], overlapped: [Double],
                                     equivalent: Bool) {
        guard serial.count == 3, overlapped.count == 3,
              (serial + overlapped).allSatisfy({ $0.isFinite && $0 > 0 }) else { return }
        if serialPlans == nil { serialPlans = [:] }
        let id = key(plan)
        serialPlans?[id] = !equivalent || serial.sorted()[1] < overlapped.sorted()[1] * 0.90
    }

    func prefersSerial(_ plan: ExecutionPlan) -> Bool { serialPlans?[key(plan)] ?? false }

    private(set) var timings: [String: [Double]] = [:]
    private(set) var cold: [String: Double]? = nil
    mutating func recordCold(_ seconds: Double, for plan: ExecutionPlan) {
        guard seconds.isFinite, seconds > 0 else { return }
        if cold == nil { cold = [:] }
        let id = key(plan)
        cold?[id] = seconds
    }
    private func key(_ plan: ExecutionPlan) -> String { plan.device.rawValue + "-" + String(plan.threads) }

    mutating func record(_ seconds: Double, for plan: ExecutionPlan) {
        guard seconds.isFinite, seconds > 0 else { return }
        let k = key(plan)
        timings[k] = Array(((timings[k] ?? []) + [seconds]).suffix(5))
    }

    // Real jobs contribute only aggregate seconds per second of audio.
    // Never promote an unvalidated plan based on a fast or silent user file.
    private var sustainedCosts: [String: [Double]]? = nil
    mutating func observe(_ plan: ExecutionPlan, elapsed: Double, audio: Double) {
        guard audio >= 60, elapsed > 0, elapsed.isFinite, audio.isFinite else { return }
        let k = key(plan)
        if sustainedCosts == nil { sustainedCosts = [:] }
        let samples = sustainedCosts?[k] ?? []
        sustainedCosts?[k] = Array((samples + [elapsed / audio]).suffix(7))
    }

    mutating func useObservations(from earlier: Calibration) {
        sustainedCosts = earlier.sustainedCosts
    }

    func winner(among plans: [ExecutionPlan], sustained: Bool = false) -> ExecutionPlan? {
        guard let first = plans.first else { return nil }
        func median(_ plan: ExecutionPlan) -> Double? {
            let values = (timings[key(plan)] ?? []).sorted()
            return values.count >= 3 ? values[values.count / 2] : nil
        }
        guard let reference = median(first) else { return first }
        var winner = first, fastest = reference
        for plan in plans.dropFirst() {
            // A faster steady state must not hide a costly first load on short files.
            if !sustained, let cold, let baseline = cold[key(first)] {
                guard let candidate = cold[key(plan)], candidate <= baseline * 1.10 else { continue }
            }
            if let measured = median(plan), measured <= reference * 0.90, measured < fastest {
                winner = plan
                fastest = measured
            }
        }
        if sustained, winner != first, let costs = sustainedCosts {
            let base = (costs[key(first)] ?? []).sorted()
            let selected = (costs[key(winner)] ?? []).sorted()
            if base.count >= 3, selected.count >= 3,
               selected[selected.count / 2] >= base[base.count / 2] { return first }
        }
        return winner
    }
}

#if os(macOS)
/// One process-wide source. Native callbacks and task boundaries sample the
/// same flag, without estimating memory from a Mac's installed RAM.
private final class MacMemoryPressure: @unchecked Sendable {
    static let shared = MacMemoryPressure()
    private let lock = NSLock()
    private var pressured = false
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                queue: .global(qos: .utility))
    var active: Bool { lock.withLock { pressured } }

    private init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let level = self.source.data
            self.lock.withLock { self.pressured = !level.intersection([.warning, .critical]).isEmpty }
        }
        source.resume()
    }
}
#endif

/// Scale only independent file windows. Keep alignment overlap and model
/// context limits unchanged. Shorter windows limit work lost on interruption.
enum WorkloadBudget {
    static var memoryPressure: Bool {
        #if os(macOS)
        return MacMemoryPressure.shared.active
        #else
        return false
        #endif
    }

    static var constrained: Bool {
        #if os(iOS) || os(macOS)
        let p = ProcessInfo.processInfo
        return memoryPressure || p.isLowPowerModeEnabled || p.thermalState.rawValue >= 2
        #else
        return false
        #endif
    }

    static func window(_ maximumSeconds: Int64, underPressure: Bool = constrained) -> Int64 {
        min(maximumSeconds, underPressure ? 8 : maximumSeconds) * 16000
    }

    static var liveDelay: Double { constrained ? 0.15 : 0.075 }
    static var previewDelay: Duration { .milliseconds(constrained ? 250 : 100) }
}
