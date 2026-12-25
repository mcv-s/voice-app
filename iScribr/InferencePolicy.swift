import Foundation

enum InferenceWork: String, Codable, Sendable { case live, file, notes }
enum InferenceRuntime: String, Codable, Sendable { case sherpa, coreML, whisper, llama, crisp, managed }
enum ExecutionDevice: String, Codable, Sendable { case cpu, metal, neuralAndCPU, all, coreMLProvider, managed }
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
    var useGPU: Bool { device == .metal }
    var provider: String { device == .coreMLProvider ? "coreml" : "cpu" }
    var cpuFallback: Self { Self(device: .cpu, threads: max(1, min(2, threads))) }
}

/// Selection depends on capabilities and task semantics. No model names, chip
/// generations or changes to model weights, search width or subtitle alignment.
enum InferencePolicy {
    static func candidates(_ runtime: InferenceRuntime, work: InferenceWork, on h: ResourceSnapshot,
                           coreMLProvider: Bool = false, mode: InferenceMode = .automatic) -> [ExecutionPlan] {
        let cores = max(1, h.cores)
        let legacyThreads = runtime == .crisp ? min(6, cores) :
            (runtime == .whisper && h.desktop && work == .file ? min(8, max(2, cores / 2)) : 2)
        let base = Int32(min(cores, legacyThreads))
        let scalable = min(cores, min(h.desktop ? 8 : 4, max(2, cores / 2)))
        let count = h.critical ? 1 : (h.constrained || !h.active || work == .live ? min(2, cores) : scalable)
        let cpu = ExecutionPlan(device: .cpu, threads: mode == .automatic ? Int32(count) : base)
        if runtime == .managed { return [ExecutionPlan(device: .managed, threads: 0)] }
        if runtime == .coreML {
            let cpu = ExecutionPlan(device: .cpu, threads: 0)
            // Background GPU access is never implied by a foreground session.
            guard h.active, !h.memoryPressure, !h.critical else { return [cpu] }
            if h.neural && !h.hot { return [ExecutionPlan(device: .neuralAndCPU, threads: 0), cpu] }
            if mode == .automatic, h.metal, !h.constrained, work == .file {
                return [ExecutionPlan(device: .all, threads: 0), cpu]
            }
            return [cpu]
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
            if runtime == .llama && h.metal && work == .notes {
                result.insert(ExecutionPlan(device: .metal, threads: cpu.threads), at: 0)
            }
            if runtime == .sherpa && coreMLProvider && h.neural && work == .file {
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

    func winner(among plans: [ExecutionPlan]) -> ExecutionPlan? {
        guard let first = plans.first else { return nil }
        func median(_ plan: ExecutionPlan) -> Double? {
            let values = (timings[key(plan)] ?? []).sorted()
            return values.count >= 3 ? values[values.count / 2] : nil
        }
        guard let reference = median(first) else { return first }
        var winner = first, fastest = reference
        for plan in plans.dropFirst() {
            // A faster steady state must not hide a costly first load on short files.
            if let cold, let baseline = cold[key(first)] {
                guard let candidate = cold[key(plan)], candidate <= baseline * 1.10 else { continue }
            }
            if let measured = median(plan), measured <= reference * 0.90, measured < fastest {
                winner = plan
                fastest = measured
            }
        }
        return winner
    }
}
