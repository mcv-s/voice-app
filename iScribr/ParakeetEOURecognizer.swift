import Foundation
import CoreML
#if os(iOS)
import UIKit
#endif

enum SpeechCompute {
    static let hasNeuralEngine: Bool = {
        guard #available(iOS 17, macOS 14, *) else { return false }
        return MLModel.availableComputeDevices.contains {
            if case .neuralEngine = $0 { return true }
            return false
        }
    }()

    static func prefersNeuralEngine() async -> Bool {
        guard hasNeuralEngine else { return false }
        #if os(iOS)
        return await MainActor.run { UIApplication.shared.applicationState == .active }
        #else
        return true
        #endif
    }
}


actor ParakeetEOURecognizer {
    private var encoder: MLModel?
    private var encoderURL: URL?
    private var usingNeuralEngine = false
    private var rejectedAcceleration = false
    private var decoder: RnntDecoder?
    private var tokenizer: Tokenizer?
    private let mel = AudioMelSpectrogram()
    private var caches: [String: MLMultiArray] = [:]
    private var audio: [Float] = []
    private var tokens: [Int] = []
    private var finished = false
    private var lines: [RecognitionLine] = []
    private var processedFrames = 0
    private var lineStartFrame = 0
    private var segment = 0

    func start(model: CaptionModel) async throws {
        guard #available(iOS 17, *), ModelCatalog.installed(model) else { throw CaptionError.message("Parakeet EOU needs iOS 17+ and a model download.") }
        let root = ModelCatalog.directory(model).appendingPathComponent("160ms")
        encoderURL = root.appendingPathComponent("streaming_encoder.mlmodelc")
        rejectedAcceleration = false
        try loadEncoder(prefersAcceleration: await SpeechCompute.prefersNeuralEngine())
        // The small, repeatedly called decoder and joiner stay on the CPU.
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let predictor = try MLModel(contentsOf: root.appendingPathComponent("decoder.mlmodelc"), configuration: config)
        let joint = try MLModel(contentsOf: root.appendingPathComponent("joint_decision.mlmodelc"), configuration: config)
        decoder = RnntDecoder(decoderModel: predictor, jointModel: joint)
        tokenizer = try Tokenizer(vocabPath: root.appendingPathComponent("vocab.json"))
        try resetCaches()
        audio = []; tokens = []; finished = false; lines = []; processedFrames = 0; lineStartFrame = 0; segment = 0
    }
    private func loadEncoder(prefersAcceleration: Bool) throws {
        guard let encoderURL else { throw CaptionError.message("No active Parakeet stream.") }
        let accelerate = prefersAcceleration && !rejectedAcceleration
        guard encoder == nil || accelerate != usingNeuralEngine else { return }
        let config = MLModelConfiguration()
        config.computeUnits = accelerate ? .cpuAndNeuralEngine : .cpuOnly
        do {
            encoder = try MLModel(contentsOf: encoderURL, configuration: config)
            usingNeuralEngine = accelerate
        } catch where accelerate {
            rejectedAcceleration = true
            config.computeUnits = .cpuOnly
            encoder = try MLModel(contentsOf: encoderURL, configuration: config)
            usingNeuralEngine = false
        }
    }

    private func predict(_ inputs: MLFeatureProvider) throws -> MLFeatureProvider {
        guard let encoder else { throw CaptionError.message("No active Parakeet stream.") }
        do {
            return try encoder.prediction(from: inputs)
        } catch where usingNeuralEngine {
            // iOS can revoke accelerator access after the active-state check.
            // Retry the same encoder inputs before committing any cache changes.
            rejectedAcceleration = true
            try loadEncoder(prefersAcceleration: false)
            guard let fallback = self.encoder else { throw error }
            return try fallback.prediction(from: inputs)
        }
    }

    func resetStream() throws {
        try resetCaches(); decoder?.resetState()
        audio = []; tokens = []; lines = []; processedFrames = 0; lineStartFrame = 0; segment = 0; finished = false
    }
    private func resetCaches() throws {
        for (name, shape, type) in [
            ("pre_cache", [1, 128, 16], MLMultiArrayDataType.float32),
            ("cache_last_channel", [17, 1, 70, 512], .float32),
            ("cache_last_time", [17, 1, 512, 8], .float32),
            ("cache_last_channel_len", [1], .int32)
        ] {
            let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: type)
            memset(array.dataPointer, 0, array.count * 4)
            caches[name] = array
        }
    }
    func accept(_ samples: [Float], final: Bool, incremental: Bool = false) async throws -> CaptionResult {
        guard encoder != nil, let decoder, let tokenizer, !finished else { throw CaptionError.message("No active Parakeet stream.") }
        let start = Date()
        var updates: [RecognitionLine] = []
        audio.append(contentsOf: samples)
        if final { audio.append(contentsOf: [Float](repeating: 0, count: 16000)); finished = true }
        if audio.count >= 2560 {
            try loadEncoder(prefersAcceleration: await SpeechCompute.prefersNeuralEngine())
        }
        while audio.count >= 2560 {
            try Task.checkCancellation()
            let chunk = Array(audio.prefix(2560))
            // This exported encoder expects 50% audio overlap (80-ms shift).
            audio.removeFirst(1280)
            processedFrames += 1280
            let (values, length, frames) = mel.computeFlat(audio: chunk)
            let features = try MLMultiArray(shape: [1, 128, NSNumber(value: frames)], dataType: .float32)
            values.withUnsafeBufferPointer { features.dataPointer.assumingMemoryBound(to: Float.self).update(from: $0.baseAddress!, count: $0.count) }
            let lengths = try MLMultiArray(shape: [1], dataType: .int32); lengths[0] = NSNumber(value: length)
            var inputs = caches.mapValues { MLFeatureValue(multiArray: $0) }
            inputs["audio_signal"] = MLFeatureValue(multiArray: features)
            inputs["audio_length"] = MLFeatureValue(multiArray: lengths)
            let output = try predict(MLDictionaryFeatureProvider(dictionary: inputs))
            for name in Array(caches.keys) {
                guard let next = output.featureValue(for: "new_" + name)?.multiArrayValue else { throw CaptionError.message("Parakeet encoder state missing: \(name)") }
                caches[name] = next
            }
            guard let encoded = output.featureValue(for: "encoded_output")?.multiArrayValue else { throw CaptionError.message("Parakeet encoder output missing.") }
            let result = try decoder.decodeWithEOU(encoderOutput: encoded, validOutLen: 2)
            tokens.append(contentsOf: result.tokenIds)
            if result.eouDetected {
                let line = RecognitionLine(id: "eou-\(segment)", text: tokenizer.decode(ids: tokens), start: Double(lineStartFrame) / 16000, end: Double(processedFrames) / 16000, complete: true)
                if !line.text.isEmpty { updates.append(line); segment += 1 }
                lineStartFrame = processedFrames
                tokens.removeAll(keepingCapacity: true)
                // Re-arm for the next speaker turn while retaining pending microphone audio.
                try resetCaches(); decoder.resetState()
            }
        }
        if !incremental { lines.append(contentsOf: updates); updates = lines }
        let partial = tokenizer.decode(ids: tokens)
        if !partial.isEmpty {
            updates.append(RecognitionLine(id: "eou-\(segment)", text: partial, start: Double(lineStartFrame) / 16000, end: Double(processedFrames) / 16000, complete: final))
        }
        return CaptionResult(text: incremental ? "" : updates.map(\.text).joined(separator: "\n"), decodeSeconds: Date().timeIntervalSince(start), lines: updates)
    }
}
