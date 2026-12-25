import Accelerate
import CoreML
import Foundation

/// Runs the native SenseVoice Core ML export. The ONNX model is the independent CPU fallback.
actor SenseVoiceNeuralRecognizer {
    private let frontend: MLModel
    private let encoder: MLModel
    private let vocabulary: [String]
    private static let featureCount = 560

    init(directory: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        frontend = try MLModel(contentsOf: directory.appendingPathComponent("SenseVoicePreprocessor.mlmodelc"),
                               configuration: configuration)
        configuration.computeUnits = .cpuAndNeuralEngine
        encoder = try MLModel(contentsOf: directory.appendingPathComponent("SenseVoiceSmall_int8.mlmodelc"),
                              configuration: configuration)
        vocabulary = try JSONDecoder().decode([String].self,
                                              from: Data(contentsOf: directory.appendingPathComponent("vocab.json")))
    }

    func decode(samples: [Float]) throws -> String {
        let count = samples.count
        // The export expects mono 16 kHz PCM in the int16 amplitude range.
        guard count >= 400 else { return "" }
        let waveform = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
        samples.withUnsafeBufferPointer { source in
            waveform.withUnsafeMutableBufferPointer(ofType: Float.self) { destination, _ in
                var scale: Float = 32768
                vDSP_vsmul(source.baseAddress!, 1, &scale, destination.baseAddress!, 1, vDSP_Length(count))
            }
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["waveform": waveform])
        let result = try frontend.prediction(from: input)
        guard let features = result.featureValue(for: "features")?.multiArrayValue,
              features.shape.count == 3, features.shape[2].intValue == Self.featureCount,
              features.dataType == .float32 else { throw invalidOutput }

        let frames = features.shape[1].intValue
        guard frames > 0,
              let padded = [128, 256, 512, 1024, 1800].first(where: { $0 >= frames }) else { throw invalidOutput }
        let speech = try MLMultiArray(shape: [1, NSNumber(value: padded), NSNumber(value: Self.featureCount)],
                                     dataType: .float32)
        speech.withUnsafeMutableBufferPointer(ofType: Float.self) { destination, strides in
            destination.baseAddress?.update(repeating: 0, count: destination.count)
            features.withUnsafeBufferPointer(ofType: Float.self) { source in
                let sourceStrides = features.strides.map(\.intValue)
                for frame in 0..<frames {
                    for feature in 0..<Self.featureCount {
                        destination[frame * strides[1] + feature * strides[2]] =
                            source[frame * sourceStrides[1] + feature * sourceStrides[2]]
                    }
                }
            }
        }

        let encoderInput = try MLDictionaryFeatureProvider(dictionary: [
            "speech": speech, "speech_lengths": try scalar(frames),
            "language": try scalar(4), "textnorm": try scalar(14)
        ])
        let encoded = try encoder.prediction(from: encoderInput)
        guard let logits = encoded.featureValue(for: "ctc_logits")?.multiArrayValue,
              logits.shape.count == 3, logits.shape[1].intValue >= frames + 4,
              logits.shape[2].intValue == vocabulary.count else { throw invalidOutput }
        return switch logits.dataType {
        case .float32: try logits.withUnsafeBufferPointer(ofType: Float.self) { try text($0, logits: logits, frames: frames) }
        case .float16: try logits.withUnsafeBufferPointer(ofType: Float16.self) { try text($0, logits: logits, frames: frames) }
        default: throw invalidOutput
        }
    }

    private func text<T: BinaryFloatingPoint>(_ scores: UnsafeBufferPointer<T>, logits: MLMultiArray,
                                              frames: Int) throws -> String {
        let strides = logits.strides.map(\.intValue)
        var previous = 0
        var result = ""
        // The first four outputs are language, emotion, event and normalization tags.
        for frame in 4..<(frames + 4) {
            var best = 0
            var maximum = -T.infinity
            for token in vocabulary.indices {
                let score = scores[frame * strides[1] + token * strides[2]]
                if score > maximum {
                    maximum = score
                    best = token
                }
            }
            guard maximum.isFinite else { throw invalidOutput }
            if best != 0 && best != previous {
                let piece = vocabulary[best]
                if !piece.hasPrefix("<|") { result.append(piece.replacingOccurrences(of: "▁", with: " ")) }
            }
            previous = best
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scalar(_ value: Int) throws -> MLMultiArray {
        let input = try MLMultiArray(shape: [1], dataType: .int32)
        input[0] = NSNumber(value: value)
        return input
    }

    private var invalidOutput: CaptionError { .message("SenseVoice Core ML returned unexpected output.") }
}


/// Core ML compilation is allowed to finish independently of the transcription queue.
actor SenseVoiceNeuralCache {
    static let shared = SenseVoiceNeuralCache()
    private(set) var ready: SenseVoiceNeuralRecognizer?
    private var preparing = false
    private var previousAttemptFailed = false
    private var generation = UUID()

    func evict() {
        generation = UUID()
        preparing = false
        ready = nil
        previousAttemptFailed = false
    }

    func prepare(directory: URL) {
        guard ready == nil, !preparing, !previousAttemptFailed else { return }
        preparing = true
        let token = generation
        Task.detached(priority: .utility) {
            let encoder = try? SenseVoiceNeuralRecognizer(directory: directory)
            await self.completed(encoder, token: token)
        }
    }

    private func completed(_ encoder: SenseVoiceNeuralRecognizer?, token: UUID) {
        guard token == generation else { return }
        preparing = false
        ready = encoder
        previousAttemptFailed = encoder == nil
    }
}
