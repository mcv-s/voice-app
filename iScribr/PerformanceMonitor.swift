import CoreML
import Darwin
import SwiftUI
import UIKit

/// Value snapshots only. Never collect text, audio, file paths, user-assigned
/// accessory names, or a linked model's filename. No UI callbacks on inference.
final class PerformanceTrace: @unchecked Sendable {
    static let shared = PerformanceTrace()
    @TaskLocal static var secondary = false

    struct Snapshot {
        var activity = "Idle"
        var model = "—"
        var engine = "—"
        var route = "—"
        var operations: String?
        var fallback = false
        var active = false
        var live = CaptureHealth()
        var backlog = 0
        var peakQueue = 0
        var dropped = 0
        var microphone = "—"
        var peakInput: Float?
        var correction = "Off"
        var recovery = "—"
        var startup: Double?
        var liveModel = "—"
        var liveRoute = "—"
    }

    private var state = Snapshot()
    private let lock = NSLock()
    var snapshot: Snapshot { lock.withLock { state } }
    func clear() { lock.withLock { state = Snapshot() } }

    func begin(_ activity: String, _ model: CaptionModel, plan: ExecutionPlan? = nil, operations: String? = nil) {
        let runtime = RuntimeSelection.runtime(for: model)
        let title = model.isLinked ? "Linked model" : model.title
        let label: String
        switch runtime {
        case .sherpa: label = "Sherpa ONNX"
        case .trelis: label = "Trelis · llama.cpp"
        case .waveform: label = plan?.isCoreML == true ? "Granite · Core ML" : "ONNX Runtime"
        case .coreML: label = "Core ML"
        case .managed: label = model == .apple ? "Apple Speech" : "Moonshine"
        case .whisper: label = "Whisper"
        case .llama: label = "llama.cpp"
        case .crisp: label = "CrispASR"
        }
        let initial = plan ?? RuntimeSelection.local(runtime, work: .live)
        // Moonshine 0.1.6 embeds a CPU-only ORT on iOS, separate from Sherpa.
        let cpuOnlyMoonshine = model.spec?.family == "moonshine"
        lock.withLock {
            if activity == "Live" { state = Snapshot(); state.liveModel = title }
            state.activity = activity
            state.model = title
            state.engine = label
            state.operations = operations
            if cpuOnlyMoonshine { state.route = "CPU · Moonshine" }
            else if runtime == .coreML && plan == nil { state.route = "Loading encoder" }
            else { state.route = Self.describe(initial) }
            state.active = true
            state.fallback = false
            if activity == "Live" { state.liveRoute = state.route }
        }
    }

    func finish() { lock.withLock { state.active = false; state.backlog = 0 } }
    func started(after seconds: Double, correction: CaptionModel?) {
        let name = correction?.title ?? "Off"
        lock.withLock { state.startup = seconds; state.correction = name }
    }
    func observe(_ health: CaptureHealth) { lock.withLock { state.live = health } }
    func recovery(_ value: String) { lock.withLock { state.recovery = value } }
    func meter(_ input: MicrophoneSnapshot, backlog: Int, microphone: String) {
        lock.withLock {
            state.peakInput = input.peakDecibels
            state.backlog = backlog
            state.dropped = input.skippedFrames
            state.peakQueue = input.peakBacklog
            state.microphone = microphone
        }
    }
    private static func describe(_ plan: ExecutionPlan) -> String {
        switch plan.device {
        case .cpu: return plan.threads > 0 ? "CPU · \(plan.threads) threads" : "CPU"
        case .metal: return "Metal GPU + CPU"
        case .neuralAndCPU: return "CPU + Neural Engine"
        case .gpuAndCPU: return "CPU + GPU"
        case .all: return "CPU + GPU + Neural Engine"
        case .coreMLProvider: return "ONNX Core ML provider"
        case .managed: return "Runtime managed"
        }
    }
    func route(_ plan: ExecutionPlan, fallback: Bool = false) {
        guard !Self.secondary, RuntimeSelection.calibration == nil else { return }
        lock.withLock {
            if state.activity == "Live" && plan.device == .coreMLProvider {
                state.route = "ONNX · CPU + Neural Engine"
            } else { state.route = Self.describe(plan) }
            if fallback && state.engine == "Granite · Core ML" { state.engine = "ONNX Runtime"; state.operations = nil }
            state.fallback = state.fallback || fallback
            if state.activity == "Live" { state.liveRoute = state.route }
        }
    }
    func preparingCPUBackup() {
        lock.withLock {
            guard state.active && state.activity == "Live" else { return }
            state.route = "Neural Engine or CPU"
            state.liveRoute = state.route
        }
    }
    func encoder(_ units: MLComputeUnits, fallback: Bool) {
        let device: ExecutionDevice
        switch units {
        case .cpuOnly: device = .cpu
        case .cpuAndNeuralEngine: device = .neuralAndCPU
        case .cpuAndGPU: device = .gpuAndCPU
        case .all: device = .all
        @unknown default: device = .managed
        }
        route(ExecutionPlan(device: device, threads: 0), fallback: fallback)
    }
}

private struct ProcessSample {
    let time = ProcessInfo.processInfo.systemUptime
    let cpu: Double?
    let memory: UInt64?

    init() {
        var usage = rusage()
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1e6 }
        cpu = getrusage(RUSAGE_SELF, &usage) == 0 ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        memory = result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

@MainActor
private final class PerformanceSampler: NSObject, ObservableObject {
    struct Row: Identifiable {
        let id: String
        let value: String
        init(_ name: String, _ value: String) { id = name; self.value = value }
    }
    @Published private(set) var rows = [Row]()
    private var display: CADisplayLink?
    private var previous: ProcessSample?
    private var frames = 0

    func start() {
        guard display == nil else { return }
        frames = 0
        previous = nil
        sample()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        display = link
    }
    func stop() { display?.invalidate(); display = nil }
    @objc private func tick() {
        frames += 1
        if let previous, ProcessInfo.processInfo.systemUptime - previous.time >= 1 { sample() }
    }

    private func sample() {
        let p = ProcessInfo.processInfo
        let s = PerformanceTrace.shared.snapshot
        let now = ProcessSample()
        let dt = now.time - (previous?.time ?? now.time)
        var cpu = "—", fps = "—"
        if let before = previous?.cpu, let after = now.cpu, dt > 0 {
            cpu = String(format: "%.0f%%", 100 * max(0, after - before) / dt)
        }
        if dt > 0 { fps = String(format: "%.0f", Double(frames) / dt) }
        frames = 0
        previous = now
        let thermal: String
        switch p.thermalState {
        case .nominal: thermal = "Normal"
        case .fair: thermal = "Fair"
        case .serious: thermal = "Serious"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "Unknown"
        }
        func duration(_ count: Int) -> String { String(format: "%.2f s", Double(count) / 16000) }
        let memory = now.memory.map { "\($0 / 1_048_576) MiB" } ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let live = s.live
        func seconds(_ value: Double) -> String { String(format: "%.2f s", max(0, value)) }
        let decoder: String
        if let start = live.loadingSince {
            let phase = s.engine == "Core ML" ? "Preparing encoder" : "Loading"
            decoder = phase + " · " + seconds(p.systemUptime - start)
        } else if let start = live.decodingSince { decoder = "Decoding · " + seconds(p.systemUptime - start) }
        else if live.incomplete > 0 { decoder = "Stopped · " + duration(live.incomplete) + " unfinished" }
        else if !s.active || s.activity != "Live" { decoder = "Idle" }
        else if live.buffered { decoder = "Buffering · " + duration(live.bufferedFrames) }
        else { decoder = "Streaming" }
        let state = s.active ? s.activity : s.activity == "Idle" ? "Idle" : "Last · " + s.activity
        rows = [
            Row("Activity", state), Row("Model", s.model), Row("Engine", s.engine),
            Row("Planned operations", s.operations ?? "—"),
            Row("Configured", s.route), Row("CPU fallback", s.fallback ? "Yes" : "No"),
            Row("App CPU", cpu), Row("Memory footprint", memory), Row("Display FPS", fps),
            Row("Thermal state", thermal), Row("Low Power Mode", p.isLowPowerModeEnabled ? "On" : "Off"),
            Row("Metal available", HardwareMonitor.metal ? "Yes" : "No"),
            Row("Neural Engine", HardwareMonitor.neural ? "Available" : "Not reported"),
            Row("Calibration", InferenceCalibration.shared.running ? "Running" : "Idle"),
            Row("Recording model", s.liveModel), Row("Recording configuration", s.liveRoute),
            Row("Start to capture", s.startup.map { String(format: "%.2f s", $0) } ?? "—"),
            Row("Microphone", s.microphone), Row("Peak input", s.peakInput.map { String(format: "%.0f dBFS", $0) } ?? "—"),
            Row("Live decoder", decoder),
            Row("Decoder speed", live.throughput.map { String(format: "%.2f×", $0) } ?? "—"),
            Row("Audio decoded", duration(live.frames)),
            Row("Audio backlog", duration(s.backlog)), Row("Peak backlog", duration(max(s.peakQueue, live.peak))),
            Row("Skipped audio", duration(max(s.dropped, live.skipped))), Row("Gap / resume restarts", String(live.restarts)),
            Row("Refinement", live.suspended ? "Suspended · " + s.correction : s.correction),
            Row("Gap recovery", s.recovery), Row("Build", build), Row("iOS", UIDevice.current.systemVersion)
        ]
        if live.buffered, let index = rows.firstIndex(where: { $0.id == "Audio backlog" }) {
            rows.insert(contentsOf: [
                Row("Completed windows", String(live.windows)),
                Row("Last window time", live.lastWindowSeconds.map(seconds) ?? "—")
            ], at: index)
            if let load = live.loadSeconds { rows.insert(Row("Model load", seconds(load)), at: index) }
        }
    }
    var report: String { rows.map { $0.id + "  " + $0.value }.joined(separator: "\n") }
    func value(_ name: String) -> String { rows.first(where: { $0.id == name })?.value ?? "—" }
}

/// Only the visible monitor subscribes. One update per second never invalidates
/// the tab hierarchy, live list, model browser or audio meter.
struct PerformanceMonitorView: View {
    var compact = false
    @Environment(\.scenePhase) private var phase
    @AppStorage("performanceStrip") private var showStrip = false
    @StateObject private var sampler = PerformanceSampler()
    @State private var copied = false
    @State private var details = false

    var body: some View {
        Group {
            if compact {
                Button { details = true } label: {
                    VStack(spacing: 2) {
                        Text("CPU \(sampler.value("App CPU"))   \(sampler.value("Display FPS")) fps   Queue \(sampler.value("Audio backlog"))   Skipped \(sampler.value("Skipped audio"))")
                        Text((sampler.value("Activity") == "Live" ? sampler.value("Live decoder") : sampler.value("Activity")) + " · " + sampler.value("Configured"))
                    }.font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity).padding(.vertical, 5).background(.thinMaterial)
                }.foregroundStyle(.primary).accessibilityHint("Opens the performance report")
                .sheet(isPresented: $details) {
                    NavigationStack {
                        PerformanceMonitorView().toolbar { Button("Done") { details = false } }
                    }
                }
            } else {
                Form {
                    Section {
                        Toggle("Show performance bar on Record", isOn: $showStrip)
                        Button(copied ? "Report copied" : "Copy performance report") {
                            UIPasteboard.general.string = sampler.report
                            copied = true
                        }
                    } footer: {
                        Text("No audio, transcript, file paths or accessory names are copied. The live bar and display sampling use extra power.")
                    }
                    Section("Runtime") {
                        ForEach(sampler.rows.prefix(14)) { row in LabeledContent(row.id, value: row.value) }
                    }
                    Section("Current or last recording") {
                        ForEach(sampler.rows.dropFirst(14)) { row in LabeledContent(row.id, value: row.value) }
                    }
                    Section("Reading the numbers") {
                        Text("CPU uses 100% per busy core. Display FPS counts display-link callbacks, which can vary with refresh rate. Decoder speed compares processed audio with time spent recognizing it. Buffered models count completed decode windows only. Skipped audio counts live queue overflow, even during a long decode.")
                        Text("Configured lists the requested processors. For Granite, Planned operations shows how many operations Core ML assigned to each processor in the calibration plan. These counts do not measure load. Core ML can split operations across devices. Exact GPU and Neural Engine load is unavailable here.")
                    }
                }.navigationTitle("Performance Monitor").navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear { if phase == .active { sampler.start() } }
        .onDisappear { sampler.stop() }
        .onChange(of: phase) { if $0 == .active { sampler.start() } else { sampler.stop() } }
    }
}
