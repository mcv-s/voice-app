import Foundation
import CoreML
import Metal
import CryptoKit
#if os(iOS)
import UIKit
import os
#endif

/// The native decoder's abort callback can run on a non-Swift worker.
final class AcceleratorPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false
    private var observers: [NSObjectProtocol] = []
    var invalid: Bool { lock.withLock { revoked } }
    init() {
        #if os(iOS)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didReceiveMemoryWarningNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.revoke()
            })
        }
        #endif
    }
    private func revoke() { lock.withLock { revoked = true } }
    deinit { for token in observers { NotificationCenter.default.removeObserver(token) } }
}

enum HardwareMonitor {
    static let metal = MTLCreateSystemDefaultDevice() != nil
    static let neural: Bool = {
        guard #available(iOS 17, macOS 14, *) else { return false }
        return MLModel.availableComputeDevices.contains {
            if case .neuralEngine = $0 { return true }
            return false
        }
    }()

    static func snapshot() async -> ResourceSnapshot {
        let process = ProcessInfo.processInfo
        #if os(iOS)
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        let desktop = false
        #else
        let active = true
        let desktop = true
        #endif
        #if os(iOS) && !targetEnvironment(simulator)
        let available: UInt64? = UInt64(os_proc_available_memory())
        #else
        let available: UInt64? = nil
        #endif
        return ResourceSnapshot(cores: process.activeProcessorCount, desktop: desktop,
            active: active, metal: metal, neural: neural, lowPower: process.isLowPowerModeEnabled,
            hot: process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
            critical: process.thermalState == .critical, memoryPressure: WorkloadBudget.memoryPressure || (available ?? .max) < 192_000_000,
            availableBytes: available)
    }
}

struct RetryOnCPU: Error {}

enum RuntimeSelection {
    @TaskLocal static var serialAudio = false
    @TaskLocal static var plan: ExecutionPlan?
    @TaskLocal static var permit: AcceleratorPermit?
    @TaskLocal static var calibration: ExecutionPlan?

    static let mode: InferenceMode = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--legacy-inference") { return .legacy }
        if arguments.contains("--observe-inference") { return .observe }
        return .automatic
    }()
    // Enable only on a slice linked with a verified Core ML EP registration.
    #if canImport(VerifiedSherpaCoreML)
    static let coreMLProvider = true
    #else
    static let coreMLProvider = false
    #endif

    static func runtime(for model: CaptionModel) -> InferenceRuntime {
        switch model.spec?.family {
        case "moonshine", nil: return .managed
        case "whisper": return .whisper
        case "trelis": return .trelis
        case "waveformCTC": return .waveform
        case "cachedRNNT", "parakeetEOU", "tdtCoreML", "unifiedCoreML", "streamingUnifiedCoreML": return .coreML
        case "crispasr": return .crisp
        case "llm": return .llama
        default: return .sherpa
        }
    }

    static func awaitBatchCapacity() async throws {
        try Task.checkCancellation()
        while ProcessInfo.processInfo.thermalState == .critical {
            if calibration != nil { throw CancellationError() }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    static func atBoundary() async throws {
        try await awaitBatchCapacity()
        try checkPermit()
        guard let plan, mode == .automatic else { return }
        let restricted = permit?.invalid == true || WorkloadBudget.constrained
        if calibration != nil && restricted {
            throw CancellationError()
        }
        if plan.threads > 2 && restricted {
            throw RetryOnCPU()
        }
    }

    static func checkPermit() throws {
        guard let device = plan?.device, device == .metal || device == .coreMLProvider || device == .all || device == .gpuAndCPU || device == .neuralAndCPU else { return }
        if permit?.invalid == true || WorkloadBudget.constrained {
            throw RetryOnCPU()
        }
    }

    static func local(_ runtime: InferenceRuntime, work: InferenceWork) -> ExecutionPlan {
        if let plan { return plan }
        // Synchronous and continuously recording adapters use a lock-safe CPU path on mobile.
        #if os(macOS)
        let mac = true
        #else
        let mac = false
        #endif
        let p = ProcessInfo.processInfo
        let snapshot = ResourceSnapshot(cores: p.activeProcessorCount, desktop: mac, active: mac,
            metal: HardwareMonitor.metal, neural: false, lowPower: p.isLowPowerModeEnabled,
            hot: p.thermalState.rawValue >= 2, critical: p.thermalState == .critical, memoryPressure: WorkloadBudget.memoryPressure)
        return InferencePolicy.candidates(runtime, work: work, on: snapshot, mode: mode)[0]
    }

    static func coreML(_ work: InferenceWork) async -> MLComputeUnits {
        let h = await HardwareMonitor.snapshot()
        let eligible = InferencePolicy.candidates(.coreML, work: work, on: h, mode: mode)
        var device = eligible[0].device
        if work == .file, let selected = plan, selected.threads == 0 {
            device = eligible.contains(selected) ? selected.device : .cpu
        }
        if permit?.invalid == true { device = .cpu }
        switch device {
        case .neuralAndCPU: return .cpuAndNeuralEngine
        case .gpuAndCPU: return .cpuAndGPU
        case .all: return .all
        default: return .cpuOnly
        }
    }
}

/// Stores only device-local aggregate timings. The app's existing queue retains
/// exclusive file ownership and microphone preemption. Handles never leave the adapters.
actor InferenceCoordinator {
    static let shared = InferenceCoordinator()
    private var rejected = Set<String>()
    private var recovery = RecoveryInterval()
    func restrictTemporarily() { recovery.restrict(at: ProcessInfo.processInfo.systemUptime) }

    private func prefix(_ model: CaptionModel) -> String {
        Data(SHA256.hash(data: Data(model.rawValue.utf8))).base64EncodedString() + "."
    }
    func invalidate(_ model: CaptionModel) {
        let tag = prefix(model)
        beforeCalibration = beforeCalibration.filter { !$0.key.hasPrefix(tag) }
        rejected = rejected.filter { !$0.hasPrefix(tag) }
        loadProfiles()
        profiles = profiles?.filter { !$0.key.hasPrefix(tag) }
        try? writeProfiles()
    }
    func reset() {
        profiles = [:]
        rejected.removeAll()
        beforeCalibration.removeAll()
        try? FileManager.default.removeItem(at: url)
    }
    private var beforeCalibration = [String: Calibration]()
    private var profiles: [String: Calibration]?
    private let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("inference-profiles-v1.json")

    private func key(_ model: CaptionModel, _ h: ResourceSnapshot) -> String {
        let p = ProcessInfo.processInfo
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let receipt = model.isLinked ? model.rawValue : (model.spec?.receipt ?? model.rawValue)
        let encoder = model == .graniteTurbo && ModelCatalog.neuralEngineInstalled(model)
            ? "granite-1024-v1:" + (model.spec?.neuralEngineFiles?.map(\.checksum).joined() ?? "") : ""
        let identity = [build, p.operatingSystemVersionString, String(p.processorCount),
                        String(p.physicalMemory), String(h.desktop), String(h.metal), String(h.neural), String(RuntimeSelection.coreMLProvider),
                        RuntimeSelection.runtime(for: model).rawValue, "file-v3", receipt + encoder].joined(separator: "|")
        return prefix(model) + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    func options(_ model: CaptionModel, on h: ResourceSnapshot) -> [ExecutionPlan] {
        let runtime = RuntimeSelection.runtime(for: model)
        return InferencePolicy.candidates(runtime, work: .file, on: h,
            coreMLProvider: RuntimeSelection.coreMLProvider,
            waveformEncoder: model == .graniteTurbo && ModelCatalog.supportsGraniteEncoder &&
                ModelCatalog.neuralEngineInstalled(model) && InferencePolicy.admits(bytes: 1_200_000_000, available: h.availableBytes),
            mode: RuntimeSelection.mode)
    }

    func select(_ model: CaptionModel, on h: ResourceSnapshot, duration: Double = 0) -> ExecutionPlan {
        let permitted = recovery.snapshot(h, at: ProcessInfo.processInfo.systemUptime)
        let plans = options(model, on: RuntimeSelection.mode == .automatic ? permitted : h)
        if let forced = RuntimeSelection.calibration, plans.contains(forced) { return forced }
        if RuntimeSelection.mode == .observe {
            let alternatives = InferencePolicy.candidates(RuntimeSelection.runtime(for: model), work: .file, on: h, coreMLProvider: RuntimeSelection.coreMLProvider)
            print("File inference baseline \(plans[0]), eligible \(alternatives), constrained \(h.constrained)")
        }
        let id = key(model, h)
        if rejected.contains(id), RuntimeSelection.mode == .automatic { return plans[0].cpuFallback }
        loadProfiles()
        guard RuntimeSelection.mode == .automatic, !permitted.constrained, permitted.active else { return plans[0] }
        if let chosen = profiles?[id]?.winner(among: plans, sustained: duration >= 60) { return chosen }
        return InferencePolicy.initialFilePlan(plans, on: permitted)
    }

    func graniteOperations(for plan: ExecutionPlan, on hardware: ResourceSnapshot) -> String? {
        profiles?[key(.graniteTurbo, hardware)]?.plannedOperations?[plan.device.rawValue]
    }

    func graniteSummary(on hardware: ResourceSnapshot) -> String {
        loadProfiles()
        guard let profile = profiles?[key(.graniteTurbo, hardware)] else {
            return "Keep iScribr open and idle for 10 seconds after download or transcription to start the comparison."
        }
        let plans = options(.graniteTurbo, on: hardware)
        guard plans.contains(where: \.isCoreML) else { return "CPU selected under current device conditions." }
        func label(_ sustained: Bool) -> String {
            switch profile.winner(among: plans, sustained: sustained)?.device {
            case .neuralAndCPU: return "Neural Engine + CPU"
            case .gpuAndCPU: return "GPU + CPU"
            case .all: return "Core ML automatic"
            default: return "CPU"
            }
        }
        return "Short files · \(label(false))\nFiles of a minute or longer · \(label(true))"
    }

    func prefersSerial(_ model: CaptionModel, on h: ResourceSnapshot, duration: Double) -> Bool {
        guard RuntimeSelection.calibration == nil else { return false }
        if h.constrained || !h.active || RuntimeSelection.mode == .legacy { return true }
        let plan = select(model, on: h, duration: duration)
        return profiles?[key(model, h)]?.prefersSerial(plan) ?? false
    }

    func observe(_ model: CaptionModel, plan: ExecutionPlan, hardware: ResourceSnapshot, elapsed: Double, audio: Double) {
        guard RuntimeSelection.mode == .automatic, audio >= 60, hardware.active, !hardware.constrained else { return }
        let id = key(model, hardware)
        guard !rejected.contains(id) else { return }
        guard var p = profiles?[id] else {
            // A long initial batch can finish before the first idle calibration.
            // Keep its baseline costs without marking these options as calibrated.
            if beforeCalibration.count >= 64 && beforeCalibration[id] == nil { beforeCalibration.removeAll() }
            beforeCalibration[id, default: Calibration()].observe(plan, elapsed: elapsed, audio: audio)
            return
        }
        p.observe(plan, elapsed: elapsed, audio: audio)
        profiles?[id] = p
        try? writeProfiles()
    }

    func needsCalibration(_ model: CaptionModel, on h: ResourceSnapshot) -> Bool {
        let id = key(model, h)
        _ = select(model, on: h)
        guard !recovery.snapshot(h, at: ProcessInfo.processInfo.systemUptime).constrained else { return false }
        if model == .graniteTurbo && !options(model, on: h).contains(where: \.isCoreML) { return false }
        return profiles?[id] == nil && !rejected.contains(id)
    }

    func reject(_ model: CaptionModel, on h: ResourceSnapshot) {
        guard RuntimeSelection.mode == .automatic else { return }
        let id = key(model, h)
        if rejected.count >= 64 { rejected.removeAll() }
        rejected.insert(id)
        // Invalidate a measured promotion on disk too. A changed build, OS,
        // provider or artifact gets a fresh eligibility check.
        try? store(Calibration(), model: model, on: h)
    }

    func store(_ profile: Calibration, model: CaptionModel, on h: ResourceSnapshot) throws {
        _ = select(model, on: h)
        if (profiles?.count ?? 0) >= 64 { profiles = [:] }
        let id = key(model, h)
        var measured = profile
        if let initial = beforeCalibration.removeValue(forKey: id), !rejected.contains(id) {
            measured.useObservations(from: initial)
        }
        profiles?[id] = measured
        try writeProfiles()
    }

    private func loadProfiles() {
        guard profiles == nil else { return }
        profiles = (try? JSONDecoder().decode([String: Calibration].self, from: Data(contentsOf: url))) ?? [:]
    }

    private func writeProfiles() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(profiles ?? [:]).write(to: url, options: .atomic)
    }
}
