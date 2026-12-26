import AVFoundation
import CoreML
import Foundation
import SherpaOnnxC
#if os(iOS)
import os
#endif

// Batch models decode bounded audio windows for both files and live captions.
actor OfflineRecognizer {
    private var granite: GraniteEncoder?
    private var trelis: TrelisRecognizer?
    private var waveform: WaveformRecognizer?
    private var loadedModel: CaptionModel?
    private var native: (model: CaptionModel, engine: NativeTransducer)?

    private func nativeEngine(for model: CaptionModel) async throws -> NativeTransducer {
        if let native, native.model == model { return native.engine }
        native = nil
        let engine = try await NativeTransducer(model)
        native = (model, engine)
        return engine
    }
    private var session: OpaquePointer?
    private var neuralSenseVoice: SenseVoiceNeuralRecognizer?
    private var neuralSenseVoiceFailed = false
    private var bufferedWhisper: TranscriptRefiner?
    private var bufferedGGUF: GGUFSpeechRecognizer?
    deinit {
        if let session { SherpaOnnxDestroyOfflineRecognizer(session) }
    }

    func refine(audio url: URL, model: CaptionModel, allowEmpty: Bool = false) async throws -> String {
        if model.spec?.family == "whisper" {
            return try await TranscriptRefiner().refine(audio: url, model: ModelCatalog.file(model, role: "model"))
        }
        if model.spec?.family == "moonshine" {
            let decoder = MoonshineRecognizer()
            try await decoder.start(model: model)
            let audio = try AVAudioFile(forReading: url)
            while audio.framePosition < audio.length {
                try Task.checkCancellation()
                let count = AVAudioFrameCount(min(16000, audio.length - audio.framePosition))
                let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count)!
                try audio.read(into: buffer)
                let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
                _ = try await decoder.accept(samples, final: false)
            }
            let text = try await decoder.accept([], final: true).text
            guard !text.isEmpty else { throw CaptionError.message("No refined speech found. Original text kept.") }
            return text
        }
        await prepareNeuralRecognizer(for: model)
        let audio = try AVAudioFile(forReading: url)
        var parts: [String] = []
        // Overlap windows and align recognized words at joins, retaining boundary speech.
        let window: Int64 = model.usesCoreMLTransducer ? 16000 * 15 : 16000 * 25, overlap: Int64 = 16000 * 3
        var offset: Int64 = 0
        while offset < audio.length {
            try Task.checkCancellation()
            audio.framePosition = offset
            let count = AVAudioFrameCount(min(window, audio.length - offset))
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count)!
            try audio.read(into: buffer)
            guard let samples = buffer.floatChannelData?[0] else { throw CaptionError.message("Couldn't read recording.") }
            let text = try await decodeWindow(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))), model: model)
            parts.append(text)
            if offset + Int64(count) >= audio.length { break }
            offset += window - overlap
        }
        try Task.checkCancellation()
        let text = TranscriptJoiner.join(parts)
        guard allowEmpty || !text.isEmpty else { throw CaptionError.message("No refined speech found. Original text kept.") }
        return text
    }

    private func prepareTrelis() async throws -> TrelisRecognizer {
        if let trelis { return trelis }
        let hardware = await HardwareMonitor.snapshot()
        guard InferencePolicy.admits(bytes: CaptionModel.trelis.spec?.bytes ?? 0, available: hardware.availableBytes) else {
            throw CaptionError.message("Not enough memory to load Trelis. Close other apps or select a smaller model.")
        }
        try Task.checkCancellation()
        try RuntimeSelection.checkPermit()
        let engine = try TrelisRecognizer()
        trelis = engine
        return engine
    }

    private func prepareGranite() async throws -> GraniteEncoder {
        if let granite { return granite }
        do {
            let encoder = try await GraniteEncoder()
            granite = encoder
            return encoder
        } catch {
            try Task.checkCancellation()
            throw RetryOnCPU()
        }
    }

    func prepareBuffered(model: CaptionModel) async throws {
        if model.spec?.family == "crispasr" {
            let hardware = await HardwareMonitor.snapshot()
            guard InferencePolicy.admits(bytes: model.spec?.bytes ?? 0, available: hardware.availableBytes) else {
                throw CaptionError.message("Not enough memory to load \(model.title). Close other apps or select a smaller model.")
            }
            try Task.checkCancellation()
            let plan = InferencePolicy.candidates(.crisp, work: .live, on: hardware, mode: RuntimeSelection.mode)[0]
            #if os(iOS)
            if CaptureHealth.windowEvent != nil { PerformanceTrace.shared.route(plan) }
            #endif
            bufferedGGUF = try GGUFSpeechRecognizer(modelURL: ModelCatalog.file(model, role: "model"), livePlan: plan)
            return
        }
        if model == .graniteTurbo, RuntimeSelection.plan?.isCoreML == true {
            _ = try await prepareGranite()
            return
        }
        if model == .trelis {
            _ = try await prepareTrelis()
            return
        }
        if model.spec?.family == "waveformCTC" {
            if waveform == nil { waveform = try WaveformRecognizer(model) }
        } else if model.usesCoreMLTransducer {
            let engine = try await nativeEngine(for: model)
            if model.usesSeparateEncoder, CaptureHealth.windowEvent != nil {
                try await engine.prepareLiveEncoder()
            }
        } else if model.spec?.family == "whisper" {
            let whisper = TranscriptRefiner()
            try await whisper.prepareRefinement(model: ModelCatalog.file(model, role: "model"))
            bufferedWhisper = whisper
        } else {
            await prepareNeuralRecognizer(for: model)
            if neuralSenseVoice == nil { _ = try load(model) }
        }
    }

    func discardSpeechStream() { bufferedGGUF?.discardStream() }

    func streamGGUF(_ samples: [Float], final: Bool) throws -> String {
        guard let bufferedGGUF else { throw CaptionError.message("The live speech model is unavailable.") }
        return try bufferedGGUF.streamText(samples, final: final)
    }

    func decodeBuffered(_ samples: [Float], model: CaptionModel) async throws -> String {
        try Task.checkCancellation()
        // Match each backend's silence gate. A bypassed window isn't an
        // inference and must never inflate real-time throughput.
        let audible = bufferedGGUF != nil ? GGUFSpeechRecognizer.audible(samples) :
            samples.reduce(Float(0)) { $0 + $1 * $1 } > Float(samples.count) * 0.0000001
        guard audible else {
            await CaptureHealth.windowEvent?(.silence(frames: samples.count))
            return ""
        }
        await CaptureHealth.windowEvent?(.started)
        try Task.checkCancellation()
        let began = ProcessInfo.processInfo.systemUptime
        let text: String
        if let bufferedGGUF {
            text = try bufferedGGUF.transcribe(samples, offset: 0).map(\.text).joined(separator: " ")
        } else if let bufferedWhisper {
            text = try await bufferedWhisper.refine(samples: samples)
        } else {
            text = try await decodeWindow(samples, model: model)
        }
        try Task.checkCancellation()
        let seconds = ProcessInfo.processInfo.systemUptime - began
        await CaptureHealth.windowEvent?(.finished(frames: samples.count, seconds: seconds))
        return text
    }

    private func prepareNeuralRecognizer(for model: CaptionModel) async {
        let useNeuralSenseVoice = RuntimeSelection.calibration == nil && model == .senseVoice && !neuralSenseVoiceFailed && ModelCatalog.neuralEngineInstalled(model)
        if useNeuralSenseVoice, await RuntimeSelection.coreML(.file) == .cpuAndNeuralEngine {
            if neuralSenseVoice == nil, let ready = await SenseVoiceNeuralCache.shared.ready {
                if let session { SherpaOnnxDestroyOfflineRecognizer(session); self.session = nil }
                neuralSenseVoice = ready
            }
        } else {
            neuralSenseVoice = nil
        }
    }

    func decodeWindow(_ samples: [Float], model: CaptionModel) async throws -> String {
        try Task.checkCancellation()
        try RuntimeSelection.checkPermit()
        if model == .graniteTurbo, RuntimeSelection.plan?.isCoreML == true {
            do {
                let encoder = try await prepareGranite()
                return try await encoder.transcribe(samples)
            } catch {
                try Task.checkCancellation()
                throw RetryOnCPU()
            }
        }
        if model == .trelis {
            let engine = try await prepareTrelis()
            let text = try engine.transcribe(samples)
            try RuntimeSelection.checkPermit()
            return text
        }
        if model.spec?.family == "waveformCTC" {
            if waveform == nil { waveform = try WaveformRecognizer(model) }
            guard let waveform else { throw CaptionError.message("Missing waveform recognizer.") }
            return try waveform.transcribe(samples)
        }
        if model.usesCoreMLTransducer {
            let native = try await nativeEngine(for: model)
            native.reset()
            return try await native.decode(samples)
        }
        if neuralSenseVoice != nil, await RuntimeSelection.coreML(.file) == .cpuOnly { neuralSenseVoice = nil }
        if let neuralSenseVoice {
            do {
                #if os(iOS)
                PerformanceTrace.shared.encoder(.cpuAndNeuralEngine, fallback: false)
                #endif
                let text = try await neuralSenseVoice.decode(samples: samples)
                try Task.checkCancellation()
                return text
            } catch {
                try Task.checkCancellation()
                self.neuralSenseVoice = nil
                neuralSenseVoiceFailed = true
                #if os(iOS)
                PerformanceTrace.shared.route(RuntimeSelection.local(.sherpa, work: .live), fallback: true)
                #endif
            }
        }
        let recognizer = try load(model)
        let text = samples.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.flatMap { decode(recognizer, samples: $0, count: Int32(buffer.count)) }
        }
        try Task.checkCancellation()
        try RuntimeSelection.checkPermit()
        guard let text else {
            if RuntimeSelection.plan?.device == .coreMLProvider { throw RetryOnCPU() }
            throw CaptionError.message("Couldn't decode this part of the recording.")
        }
        return text
    }

    private func decode(_ recognizer: OpaquePointer, samples: UnsafePointer<Float>, count: Int32) -> String? {
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return nil }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        SherpaOnnxAcceptWaveformOffline(stream, 16000, samples, count)
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return nil }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        return result.pointee.text.map { String(cString: $0) } ?? ""
    }

    private func load(_ model: CaptionModel) throws -> OpaquePointer {
        if let session {
            if model == loadedModel { return session }
            SherpaOnnxDestroyOfflineRecognizer(session)
            self.session = nil
        }
        #if os(iOS) && !targetEnvironment(simulator)
        // Keep headroom for the large INT8 encoders on older phones.
        if model == .parakeetUnified || model == .parakeetUltra, os_proc_available_memory() < 1_300_000_000 {
            throw CaptionError.message("\(model.title) needs more available memory. Choose a smaller voice model on this device.")
        }
        #endif
        guard let spec = model.spec else { throw CaptionError.message("Choose a voice model.") }
        var strings: [UnsafeMutablePointer<CChar>] = []
        func string(_ value: String) -> UnsafePointer<CChar> { let p = strdup(value)!; strings.append(p); return UnsafePointer(p) }
        func path(_ role: String) throws -> UnsafePointer<CChar> { string(try ModelCatalog.file(model, role: role).path) }
        defer { strings.forEach { free($0) } }
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16000; config.feat_config.feature_dim = spec.featureDim
        let plan = RuntimeSelection.local(.sherpa, work: .live)
        config.model_config.num_threads = plan.threads
        config.model_config.provider = string(plan.provider)
        config.decoding_method = string("greedy_search")
        switch spec.family {
        case "offlineTransducer", "zipformerOffline":
            config.model_config.transducer.encoder = try path("encoder")
            config.model_config.transducer.decoder = try path("decoder")
            config.model_config.transducer.joiner = try path("joiner")
            config.model_config.tokens = try path("tokens")
            config.model_config.model_type = string(spec.family == "zipformerOffline" ? "transducer" : "nemo_transducer")
        case "offlineCTC":
            config.model_config.nemo_ctc.model = try path("model")
            config.model_config.tokens = try path("tokens")
        case "senseVoice":
            config.model_config.sense_voice.model = try path("model")
            config.model_config.sense_voice.language = string("en")
            config.model_config.sense_voice.use_itn = 1
            config.model_config.tokens = try path("tokens")
        case "qwen":
            config.model_config.qwen3_asr.conv_frontend = try path("frontend")
            config.model_config.qwen3_asr.encoder = try path("encoder")
            config.model_config.qwen3_asr.decoder = try path("decoder")
            config.model_config.qwen3_asr.tokenizer = string(ModelCatalog.directory(model).appendingPathComponent("tokenizer").path)
            config.model_config.qwen3_asr.max_total_len = 512
            config.model_config.qwen3_asr.max_new_tokens = 256
            config.model_config.qwen3_asr.temperature = 0.000001
            config.model_config.qwen3_asr.top_p = 0.8
            config.model_config.qwen3_asr.seed = 42
        default: throw CaptionError.message("This voice model doesn't support batch decoding.")
        }
        try Task.checkCancellation()
        guard let recognizer = SherpaOnnxCreateOfflineRecognizer(&config) else {
            if plan.device == .coreMLProvider { throw RetryOnCPU() }
            throw CaptionError.message("Couldn't load \(model.title). Original text kept.")
        }
        session = recognizer
        loadedModel = model
        return recognizer
    }
}

enum TranscriptJoiner {
    static func join(_ parts: [String]) -> String {
        var words: [String] = []
        func normalized(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
        for part in parts {
            let next = part.split(whereSeparator: \.isWhitespace).map(String.init)
            let limit = min(60, min(words.count, next.count))
            var match = 0
            if limit >= 2 {
                for length in stride(from: limit, through: 2, by: -1) {
                    if words.suffix(length).map(normalized) == next.prefix(length).map(normalized) { match = length; break }
                }
            }
            words.append(contentsOf: next.dropFirst(match))
        }
        return words.joined(separator: " ")
    }
}

/// Shared bounded Core ML transducer for waveform TDT and mel RNN-T bundles.
/// Decoder state is private to the owning recognizer. Only the large encoder
/// changes compute units on a background transition.
final class NativeTransducer {
    private let tokenizer: Tokenizer
    private let decoder: RnntDecoder
    private let preprocessor: MLModel?
    private var pendingAccelerator: EncoderLoad<MLModel>?
    private var liveCapture = false
    private let encoderURL: URL
    private var encoder: MLModel?
    private var units: MLComputeUnits?
    private let window: UnifiedWindow?
    private let parakeet: Bool
    private let waveform: Bool
    private var rejected = false
    private lazy var features = AudioMelSpectrogram()

    private static func liveEncoderName(_ model: CaptionModel) -> String {
        model == .parakeetUnifiedNative ? "parakeet_unified_" + UnifiedWindow.parakeet.encoderName : "Encoder"
    }

    init(_ model: CaptionModel, window: UnifiedWindow? = nil) async throws {
        guard #available(iOS 17, macOS 14, *), ModelCatalog.installed(model) else {
            throw CaptionError.message("Download the compatible speech model first.")
        }
        let root = ModelCatalog.directory(model)
        let tdt = model.spec?.family == "tdtCoreML"
        waveform = tdt
        self.window = window
        parakeet = model == .parakeetUnifiedNative
        let prefix = parakeet ? "parakeet_unified_" : "nemotron_unified_"
        let name = prefix + (window?.encoderName ?? "encoder_int8")
        let separate = model.usesSeparateEncoder
        let encoderName = model.preparesLiveEncoder ? Self.liveEncoderName(model) : (tdt ? "MelEncoder" : name)
        encoderURL = root.appendingPathComponent(encoderName + ".mlmodelc")
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        func load(_ name: String) throws -> MLModel {
            try MLModel(contentsOf: root.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        preprocessor = separate ? try load("Preprocessor") : nil
        let vocab = model == .ribbon1 ? "parakeet_vocab.json" : (tdt ? "parakeet_v3_vocab.json" : "vocab.json")
        tokenizer = try Tokenizer(vocabPath: root.appendingPathComponent(vocab))
        let blank = parakeet ? 1024 : (model == .ribbon1 ? 8198 : (tdt ? 8192 : 4095))
        guard tokenizer.vocabulary.count == blank else {
            throw CaptionError.message("Incompatible speech vocabulary.")
        }
        decoder = try RnntDecoder(decoderModel: load(tdt ? "Decoder" : prefix + "decoder"),
            jointModel: load(tdt ? "JointDecisionv3" : prefix + "joint_decision_single_step"),
            blank: Int32(tokenizer.vocabulary.count), eou: -1, layers: 2, symbolLimit: 10)
    }

    func reset() { decoder.resetState() }

    private func scalar(_ value: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1], dataType: .int32)
        array[0] = NSNumber(value: value)
        return array
    }

    private func input(_ samples: [Float]) throws -> MLFeatureProvider {
        if waveform {
            let signal = try MLMultiArray(shape: [1, 240000], dataType: .float32)
            let out = signal.dataPointer.assumingMemoryBound(to: Float.self)
            samples.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: $0.count) }
            (out + samples.count).update(repeating: 0, count: 240000 - samples.count)
            let raw = try MLDictionaryFeatureProvider(dictionary: ["audio_signal": signal, "audio_length": scalar(samples.count)])
            if let preprocessor { return try preprocessor.prediction(from: raw) }
            return raw
        }
        let frames = window?.melFrames ?? 1501
        let values = features.computeFlat(audio: samples)
        let n = min(frames, min(values.numFrames, samples.count / 160 + 1))
        let mel = try MLMultiArray(shape: [1, 128, NSNumber(value: frames)], dataType: .float32)
        let out = mel.dataPointer.assumingMemoryBound(to: Float.self)
        out.update(repeating: 0, count: mel.count)
        for bin in 0..<128 {
            let base = bin * values.numFrames
            let row = values.mel[base..<(base + n)]
            let mean = row.reduce(0, +) / Float(n)
            let variance = row.reduce(Float.zero) { $0 + ($1 - mean) * ($1 - mean) } / Float(max(1, n - 1))
            let scale = 1 / (sqrt(variance) + 1e-5)
            for frame in 0..<n { out[bin * frames + frame] = (row[base + frame] - mean) * scale }
        }
        var input = ["mel": mel, "mel_length": try scalar(n)]
        if !parakeet { input["prompt_id"] = try scalar(127) }
        return try MLDictionaryFeatureProvider(dictionary: input)
    }

    // Preload the selected encoder only. A recording takes ownership and
    // the prefetch expires when the user stays in Settings.
    @MainActor private static var selection: (url: URL, load: EncoderLoad<MLModel>)?

    @MainActor static func prepareSelection(_ model: CaptionModel?) {
        guard let model, model.preparesLiveEncoder, HardwareMonitor.neural,
              !WorkloadBudget.constrained, ModelCatalog.installed(model) else {
            selection = nil
            return
        }
        let url = ModelCatalog.directory(model).appendingPathComponent(liveEncoderName(model) + ".mlmodelc")
        guard selection?.url != url else { return }
        let load = startLoad(url: url, units: .cpuAndNeuralEngine)
        selection = (url, load)
        Task { @MainActor [weak load] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if let load, selection?.load === load { selection = nil }
        }
    }

    @MainActor private static func takeSelection(_ url: URL) -> EncoderLoad<MLModel>? {
        guard selection?.url == url else { return nil }
        defer { selection = nil }
        return selection?.load
    }

    // Phonon-2 uses the single-function dense LUT6 encoder. Its default
    // input matches the preprocessor's padded 1 x 128 x 1501 tensor.
    private static func configuration(units: MLComputeUnits) -> MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = units
        return config
    }

    @MainActor private static let pendingLoads = PendingEncoderLoads<MLModel>()

    @MainActor private static func startLoad(url: URL, units: MLComputeUnits) -> EncoderLoad<MLModel> {
        pendingLoads.start(url: url, configuration: Int(units.rawValue)) {
            let config = configuration(units: units)
            return try await MLModel.load(contentsOf: url, configuration: config)
        }
    }

    func prepareLiveEncoder() async throws {
        liveCapture = true
        let requested = await RuntimeSelection.coreML(.live)
        let prefetched = await Self.takeSelection(encoderURL)
        try Task.checkCancellation()
        let accelerated = requested == .cpuAndNeuralEngine
        let load: EncoderLoad<MLModel>
        if accelerated, let prefetched { load = prefetched }
        else { load = await Self.startLoad(url: encoderURL, units: requested) }
        #if os(iOS)
        if CaptureHealth.windowEvent != nil { PerformanceTrace.shared.encoder(requested, fallback: false) }
        #endif
        let loaded = try await load.firstReady {
            guard accelerated else { return nil }
            let hardware = await HardwareMonitor.snapshot()
            // Avoid concurrent model allocation on memory-constrained phones.
            if load.outcome == nil && !InferencePolicy.allowsParallelEncoderLoad(
                on: hardware, physicalMemory: ProcessInfo.processInfo.physicalMemory) {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            if case .success = load.outcome { return nil }
            #if os(iOS)
            if CaptureHealth.windowEvent != nil { PerformanceTrace.shared.preparingCPUBackup() }
            #endif
            return await Self.startLoad(url: self.encoderURL, units: .cpuOnly)
        }
        try Task.checkCancellation()
        encoder = loaded.value
        units = loaded.usedCPU ? .cpuOnly : requested
        if loaded.usedCPU { pendingAccelerator = load }
        #if os(iOS)
        if CaptureHealth.windowEvent != nil, let units {
            PerformanceTrace.shared.encoder(units, fallback: loaded.usedCPU)
        }
        #endif
    }

    private func predict(_ input: MLFeatureProvider, units requested: MLComputeUnits) throws -> MLFeatureProvider {
        if encoder == nil || units != requested {
            let config = Self.configuration(units: requested)
            encoder = nil
            encoder = try MLModel(contentsOf: encoderURL, configuration: config)
            units = requested
        }
        #if os(iOS)
        PerformanceTrace.shared.encoder(requested, fallback: rejected || pendingAccelerator != nil)
        #endif
        guard let encoder else { throw CaptionError.message("The speech encoder is unavailable.") }
        return try encoder.prediction(from: input)
    }

    func decode(_ samples: [Float]) async throws -> String {
        guard !samples.isEmpty else { return "" }
        guard samples.count <= (window?.samples ?? 240000) else {
            throw CaptionError.message("Speech window exceeds encoder capacity.")
        }
        try Task.checkCancellation()
        var requested = rejected ? MLComputeUnits.cpuOnly : await RuntimeSelection.coreML(liveCapture || (window != nil && !parakeet) ? .live : .file)
        if let load = pendingAccelerator, requested == .cpuAndNeuralEngine {
            switch load.outcome {
            case .success(let ready):
                encoder = ready
                units = requested
                pendingAccelerator = nil
            case .failure:
                pendingAccelerator = nil
                rejected = true
                requested = .cpuOnly
            case nil:
                requested = .cpuOnly
            }
        }
        try Task.checkCancellation()
        let inputs = try input(samples)
        let output: MLFeatureProvider
        do { output = try predict(inputs, units: requested) }
        catch where requested != .cpuOnly {
            try Task.checkCancellation()
            if RuntimeSelection.calibration != nil { throw error }
            rejected = true
            output = try predict(inputs, units: .cpuOnly)
        }
        try RuntimeSelection.checkPermit()
        guard let encoded = output.featureValue(for: "encoder")?.multiArrayValue,
              let count = output.featureValue(for: "encoder_length")?.multiArrayValue?[0].intValue,
              encoded.shape.count == 3, encoded.shape[1].intValue == 1024,
              count >= 0, count <= encoded.shape[2].intValue else {
            throw CaptionError.message("Unexpected speech encoder output.")
        }
        let end = window.map { min($0.left + $0.chunk, count) } ?? count
        let ids = try decoder.decodeWithEOU(encoderOutput: encoded, skipFrames: window?.left ?? 0,
                                            validOutLen: end).tokenIds
        let speech = ids.filter { id in
            guard let token = tokenizer.rawToken(for: id) else { return false }
            return !(token.hasPrefix("<") && token.hasSuffix(">"))
        }
        if window != nil { return speech.compactMap { tokenizer.rawToken(for: $0) }.joined().replacingOccurrences(of: "▁", with: " ") }
        return tokenizer.decode(ids: speech)
    }
}

import WaveformRuntime

/// Owned exclusively by OfflineRecognizer. No pointers outlive an inference.
private final class WaveformRecognizer {
    private let vocabulary: SpeechVocabulary
    private let handle: UnsafeMutablePointer<WaveformSession>

    init(_ model: CaptionModel) throws {
        let tokenizer = try ModelCatalog.file(model, role: "tokenizer")
        vocabulary = try SpeechVocabulary(ctc: Data(contentsOf: tokenizer))
        let url = try ModelCatalog.file(model, role: "model")
        let plan = RuntimeSelection.local(.waveform, work: .live)
        guard let engine = WaveformOpen(url.path, plan.threads) else {
            throw CaptionError.message("Could not load the waveform speech model.")
        }
        handle = engine
    }
    deinit { WaveformClose(handle) }

    func transcribe(_ samples: [Float]) throws -> String {
        guard !samples.isEmpty else { return "" }
        var audio = samples
        if audio.count < 640 { audio += repeatElement(0, count: 640 - audio.count) }
        if audio.count % 320 == 160 { audio.append(0) }
        var ids = [Int64](repeating: 0, count: audio.count / 160 + 32)
        let count = audio.withUnsafeBufferPointer { input in
            ids.withUnsafeMutableBufferPointer { output in
                WaveformDecode(handle, input.baseAddress, input.count, output.baseAddress, output.count)
            }
        }
        guard count >= 0 else { throw CaptionError.message("Waveform transcription failed. Saved progress was kept.") }
        try Task.checkCancellation()
        return try vocabulary.decode(ids.prefix(Int(count)).map { Int($0) }, ctc: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
