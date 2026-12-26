import Foundation
import SherpaOnnxC

struct RecognitionLine: Identifiable, Sendable {
    let id: String
    let text: String
    let start: Double
    let end: Double
    let complete: Bool
    var speaker: Int? = nil
}

struct CaptionResult: Sendable {
    let text: String
    let decodeSeconds: Double
    var lines: [RecognitionLine] = []
}

// Native recognizer and stream are accessed exclusively by this actor.
// Inference never runs on the UI thread or real-time audio callback.
actor StreamingRecognizer {
    private var recognizer: OpaquePointer?
    private var stream: OpaquePointer?
    private var committed: [RecognitionLine] = []
    private var segment = 0
    private var lastPartial = ""
    private var acceptedFrames = 0
    private var segmentStart = 0
    private var finished = false

    func start(model: CaptionModel = .zipformer, live: Bool = false) async throws {
        if recognizer == nil {
            if live && RuntimeSelection.plan == nil {
                try await loadLive(model)
            } else {
                let plan = RuntimeSelection.local(.sherpa, work: .live)
                try load(model: model, plan: plan, provider: plan.provider)
            }
        }
        if let stream { SherpaOnnxDestroyOnlineStream(stream) }
        stream = SherpaOnnxCreateOnlineStream(recognizer)
        guard let stream else { throw CaptionError.message("Couldn't create the caption stream.") }
        if model == .nemotron35Fast {
            SherpaOnnxOnlineStreamSetOption(stream, "language", "auto")
            // Endpoint resets should clear the text, but keep acoustic context for the next words.
            SherpaOnnxOnlineStreamSetOption(stream, "keep_encoder_states", "1")
        }
        committed = []; segment = 0; lastPartial = ""; finished = false; acceptedFrames = 0; segmentStart = 0
    }

    private func loadLive(_ model: CaptionModel) async throws {
        // A live stream can outlive the foreground. Restrict the ONNX provider
        // to CPU + ANE so screen lock never requires a GPU-backed session.
        let config = Bundle.main.url(forResource: "SherpaLive", withExtension: "txt")
        let hardware = await HardwareMonitor.snapshot()
        if model == .parakeetUnifiedLive || model == .nemotron35Fast,
           let available = hardware.availableBytes, available < 1_300_000_000 {
            throw CaptionError.message("Not enough available memory for \(model.title). Close other apps or choose a smaller model.")
        }
        let plan = InferencePolicy.liveSherpa(on: hardware,
            verified: RuntimeSelection.coreMLProvider && config != nil, mode: RuntimeSelection.mode)
        var selected = plan
        if plan.device == .coreMLProvider, let config {
            do {
                try load(model: model, plan: plan, provider: "coreml:" + config.path)
            } catch is RetryOnCPU {
                selected = plan.cpuFallback
            }
        }
        if selected.device == .cpu { try load(model: model, plan: selected, provider: selected.provider) }
        #if os(iOS)
        PerformanceTrace.shared.route(selected, fallback: selected != plan)
        #endif
    }

    private func load(model: CaptionModel, plan: ExecutionPlan, provider: String) throws {
        let ctc = model.spec?.family == "nemoCTC"
        let roles = ctc ? ["model", "tokens"] : ["encoder", "decoder", "joiner", "tokens"]
        let paths = try roles.map { try ModelCatalog.file(model, role: $0).path }
        let strings = (paths + [provider, "greedy_search"]).map { strdup($0)! }
        defer { strings.forEach { free($0) } }
        var config = SherpaOnnxOnlineRecognizerConfig()
        config.feat_config.sample_rate = 16000
        config.feat_config.feature_dim = model.spec?.featureDim ?? 80
        if ctc {
            config.model_config.nemo_ctc.model = UnsafePointer(strings[0])
            config.model_config.tokens = UnsafePointer(strings[1])
        } else {
            config.model_config.transducer.encoder = UnsafePointer(strings[0])
            config.model_config.transducer.decoder = UnsafePointer(strings[1])
            config.model_config.transducer.joiner = UnsafePointer(strings[2])
            config.model_config.tokens = UnsafePointer(strings[3])
        }
        config.model_config.provider = UnsafePointer(strings[paths.count])
        config.model_config.num_threads = plan.threads
        config.decoding_method = UnsafePointer(strings[paths.count + 1])
        config.max_active_paths = 4
        config.enable_endpoint = 1
        config.rule1_min_trailing_silence = 2.4
        // The multilingual decoder can still be emitting words during a short pause.
        config.rule2_min_trailing_silence = model == .nemotron35Fast ? 1.5 : 0.8
        config.rule3_min_utterance_length = 30
        recognizer = SherpaOnnxCreateOnlineRecognizer(&config)
        if recognizer == nil && plan.device == .coreMLProvider { throw RetryOnCPU() }
        guard recognizer != nil else { throw CaptionError.message("Couldn't load the streaming caption model.") }
    }

    func accept(_ samples: [Float], final: Bool = false, incremental: Bool = false) throws -> CaptionResult {
        guard let recognizer, let stream, !finished else { throw CaptionError.message("No active caption stream.") }
        try RuntimeSelection.checkPermit()
        let start = Date()
        acceptedFrames += samples.count
        if !samples.isEmpty {
            samples.withUnsafeBufferPointer { SherpaOnnxOnlineStreamAcceptWaveform(stream, 16000, $0.baseAddress, Int32($0.count)) }
        }
        if final {
            // Flush the encoder's look-ahead so words at Stop are not lost.
            let padding = [Float](repeating: 0, count: 16000)
            padding.withUnsafeBufferPointer { SherpaOnnxOnlineStreamAcceptWaveform(stream, 16000, $0.baseAddress, Int32($0.count)) }
            SherpaOnnxOnlineStreamInputFinished(stream)
            finished = true
        }
        while SherpaOnnxIsOnlineStreamReady(recognizer, stream) != 0 {
            try Task.checkCancellation()
            SherpaOnnxDecodeOnlineStream(recognizer, stream)
        }
        try Task.checkCancellation()
        guard let result = SherpaOnnxGetOnlineStreamResult(recognizer, stream) else { throw CaptionError.message("Couldn't read captions.") }
        let partial = result.pointee.text.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        SherpaOnnxDestroyOnlineRecognizerResult(result)
        let endpoint = !final && SherpaOnnxOnlineStreamIsEndpoint(recognizer, stream) != 0
        if !partial.isEmpty { lastPartial = partial }
        let visible = incremental && (endpoint || final) && partial.isEmpty ? lastPartial : partial
        let line = RecognitionLine(id: "stream-\(segment)", text: visible,
                                   start: Double(segmentStart) / 16000, end: Double(acceptedFrames) / 16000,
                                   complete: endpoint || final)
        let update = visible.isEmpty ? [] : [line]
        let lines = incremental ? update : committed + update
        if endpoint {
            if !visible.isEmpty {
                segment += 1
                if !incremental { committed.append(line) }
            }
            segmentStart = acceptedFrames
            lastPartial = ""
            SherpaOnnxOnlineStreamReset(recognizer, stream)
        }
        return CaptionResult(text: incremental ? "" : lines.map(\.text).joined(separator: "\n"), decodeSeconds: Date().timeIntervalSince(start), lines: lines)
    }

    deinit {
        if let stream { SherpaOnnxDestroyOnlineStream(stream) }
        if let recognizer { SherpaOnnxDestroyOnlineRecognizer(recognizer) }
    }
}
