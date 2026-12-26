import Foundation
import CoreML

/// The graph lives in the app. The optional, verified weights stay alongside the CPU model.
private actor GraniteCompiler {
    static let shared = GraniteCompiler()

    func compiled(in folder: URL) throws -> URL {
        let directory = folder.appendingPathComponent("GraniteSpeech.mlpackage", isDirectory: true)
        let graph = directory.appendingPathComponent("Data/com.apple.CoreML/model.mlmodel")
        let compiled = folder.appendingPathComponent("Granite-1024-v1.mlmodelc")
        guard let resource = Bundle.main.url(forResource: "GraniteEncoder", withExtension: "graph") else { throw RetryOnCPU() }
        let bytes = try Data(contentsOf: resource)
        let files = FileManager.default
        if files.fileExists(atPath: compiled.path), (try? Data(contentsOf: graph)) == bytes { return compiled }
        if files.fileExists(atPath: compiled.path) { try files.removeItem(at: compiled) }
        try bytes.write(to: graph, options: .atomic)
        try Task.checkCancellation()
        let temporary = try MLModel.compileModel(at: directory)
        defer { try? files.removeItem(at: temporary) }
        try Task.checkCancellation()
        try files.moveItem(at: temporary, to: compiled)
        return compiled
    }
}

actor GraniteEncoder {
    private let model: MLModel
    private let vocabulary: SpeechVocabulary

    init() async throws {
        let units = await RuntimeSelection.coreML(.file)
        guard units != .cpuOnly else { throw RetryOnCPU() }
        let directory = ModelCatalog.neuralEngineDirectory(.graniteTurbo)
        let url = try await GraniteCompiler.shared.compiled(in: directory)
        try RuntimeSelection.checkPermit()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let tokenizer = try ModelCatalog.file(.graniteTurbo, role: "tokenizer")
        vocabulary = try SpeechVocabulary(ctc: Data(contentsOf: tokenizer))
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Inspect the winning configuration after timing it. Device preferences are not utilization.
    static func placement(for plan: ExecutionPlan) async -> String? {
        guard #available(iOS 18, macOS 15, *), plan.isCoreML else { return nil }
        let configuration = MLModelConfiguration()
        switch plan.device {
        case .neuralAndCPU: configuration.computeUnits = .cpuAndNeuralEngine
        case .gpuAndCPU: configuration.computeUnits = .cpuAndGPU
        case .all: configuration.computeUnits = .all
        default: return nil
        }
        let folder = ModelCatalog.neuralEngineDirectory(.graniteTurbo)
        guard let url = try? await GraniteCompiler.shared.compiled(in: folder),
              let compute = try? await MLComputePlan.load(contentsOf: url, configuration: configuration),
              case let .program(program) = compute.modelStructure, let main = program.functions["main"] else { return nil }
        var cpu = 0, gpu = 0, neural = 0
        for op in main.block.operations {
            guard let usage = compute.deviceUsage(for: op) else { continue }
            switch usage.preferred {
            case .cpu: cpu += 1
            case .gpu: gpu += 1
            case .neuralEngine: neural += 1
            @unknown default: break
            }
        }
        guard cpu + gpu + neural > 0 else { return nil }
        return "Neural Engine \(neural) · GPU \(gpu) · CPU \(cpu)"
    }

    func transcribe(_ samples: [Float]) throws -> String {
        #if arch(arm64)
        let features = try GraniteFeatures.extract(samples)
        let frames = features.count / GraniteFeatures.width
        guard frames >= 4 else { return "" }
        let input = try MLMultiArray(shape: [1, 1024, 320], dataType: .float16)
        input.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, _ in
            for i in features.indices { buffer[i] = Float16(features[i]) }
            for i in features.count..<buffer.count { buffer[i] = 0 }
        }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: frames)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["features": input, "valid_frames": length])
        try Task.checkCancellation()
        try RuntimeSelection.checkPermit()
        let output = try model.prediction(from: provider)
        try Task.checkCancellation()
        try RuntimeSelection.checkPermit()
        guard let tokens = output.featureValue(for: "frame_ids")?.multiArrayValue,
              let valid = output.featureValue(for: "valid_output_frames")?.multiArrayValue,
              tokens.dataType == .int32, tokens.count == 256, valid.dataType == .int32,
              valid.count == 1, valid[0].intValue == frames / 4 else { throw RetryOnCPU() }
        let ids = (0..<(frames / 4)).map { tokens[$0].intValue }
        return try vocabulary.decode(ids, ctc: true).trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        throw RetryOnCPU()
        #endif
    }
}
