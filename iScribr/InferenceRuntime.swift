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
            critical: process.thermalState == .critical, memoryPressure: (available ?? .max) < 192_000_000,
            availableBytes: available)
    }
}

struct RetryOnCPU: Error {}

enum RuntimeSelection {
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
    #if ISCRIBR_ORT_COREML
    static let coreMLProvider = true
    #else
    static let coreMLProvider = false
    #endif

    static func runtime(for model: CaptionModel) -> InferenceRuntime {
        switch model.spec?.family {
        case "moonshine", nil: return .managed
        case "whisper": return .whisper
        case "parakeetEOU": return .coreML
        case "crispasr": return .crisp
        case "llm": return .llama
        default: return .sherpa
        }
    }

    static func checkPermit() throws {
        guard let device = plan?.device, device == .metal || device == .coreMLProvider else { return }
        if permit?.invalid == true || ProcessInfo.processInfo.thermalState.rawValue >= 2 || ProcessInfo.processInfo.isLowPowerModeEnabled {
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
            hot: p.thermalState.rawValue >= 2, critical: p.thermalState == .critical)
        return InferencePolicy.candidates(runtime, work: work, on: snapshot, mode: mode)[0]
    }

    static func coreML(_ work: InferenceWork) async -> MLComputeUnits {
        let h = await HardwareMonitor.snapshot()
        switch InferencePolicy.candidates(.coreML, work: work, on: h, mode: mode)[0].device {
        case .neuralAndCPU: return .cpuAndNeuralEngine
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
    private var profiles: [String: Calibration]?
    private let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("inference-profiles-v1.json")

    private func key(_ model: CaptionModel, _ h: ResourceSnapshot) -> String {
        let p = ProcessInfo.processInfo
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let receipt = model.isLinked ? model.rawValue : (model.spec?.receipt ?? model.rawValue)
        let identity = [build, p.operatingSystemVersionString, String(p.processorCount),
                        String(p.physicalMemory), String(h.desktop), String(h.metal), String(h.neural), String(RuntimeSelection.coreMLProvider),
                        RuntimeSelection.runtime(for: model).rawValue, "file-v1", receipt].joined(separator: "|")
        return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    func options(_ model: CaptionModel, on h: ResourceSnapshot) -> [ExecutionPlan] {
        let runtime = RuntimeSelection.runtime(for: model)
        return InferencePolicy.candidates(runtime, work: .file, on: h,
            coreMLProvider: RuntimeSelection.coreMLProvider, mode: RuntimeSelection.mode)
    }

    func select(_ model: CaptionModel, on h: ResourceSnapshot) -> ExecutionPlan {
        let plans = options(model, on: h)
        if let forced = RuntimeSelection.calibration, plans.contains(forced) { return forced }
        if RuntimeSelection.mode == .observe {
            let alternatives = InferencePolicy.candidates(RuntimeSelection.runtime(for: model), work: .file, on: h, coreMLProvider: RuntimeSelection.coreMLProvider)
            print("File inference baseline \(plans[0]), eligible \(alternatives), constrained \(h.constrained)")
        }
        let id = key(model, h)
        if rejected.contains(id), RuntimeSelection.mode == .automatic { return plans[0].cpuFallback }
        if profiles == nil {
            profiles = (try? JSONDecoder().decode([String: Calibration].self, from: Data(contentsOf: url))) ?? [:]
        }
        if RuntimeSelection.mode == .automatic, !h.constrained, h.active,
           let chosen = profiles?[id]?.winner(among: plans) { return chosen }
        return plans[0]
    }

    func needsCalibration(_ model: CaptionModel, on h: ResourceSnapshot) -> Bool {
        let id = key(model, h)
        _ = select(model, on: h)
        return profiles?[id] == nil && !rejected.contains(id) && options(model, on: h).count > 1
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
        profiles?[key(model, h)] = profile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(profiles ?? [:]).write(to: url, options: .atomic)
    }
}
