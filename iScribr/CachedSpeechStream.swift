import CoreML
import Foundation

/// 560 ms multilingual NeMo export. State belongs to one stream and is cleared
/// at discontinuities, including an exact-boundary EOF and file window reuse.
actor CachedSpeechStream {
    private struct Metadata: Decodable {
        let default_prompt_id: Int
        let lang_tag_token_ids: [Int]
        let blank_idx: Int
        let chunk_mel_frames: Int
        let pre_encode_cache: Int
    }
    private let encoderURL: URL
    private var encoder: MLModel
    private var units: MLComputeUnits
    private let joint: MLModel
    private let vocabulary: SpeechVocabulary
    private let prompt: Int
    private let mel = AudioMelSpectrogram()
    private var channel: MLMultiArray?
    private var time: MLMultiArray?
    private var length: MLMultiArray?
    private var hidden: MLMultiArray?
    private var cell: MLMultiArray?
    private var melTail = [Float](repeating: 0, count: 128 * 9)
    private var token = 13087
    private var buffer = [Float]()
    private var processed = 0
    private var start = 0
    private var pieces = [Int]()
    private var committed = [RecognitionLine]()
    private let chunk = 56 * 160
    private let streaming: Bool

    init(model: CaptionModel, streaming: Bool) async throws {
        guard #available(iOS 17, macOS 14, *), ModelCatalog.installed(model) else {
            throw CaptionError.message("Install the multilingual streaming model first.")
        }
        self.streaming = streaming
        let root = ModelCatalog.directory(model)
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: root.appendingPathComponent("metadata.json")))
        guard metadata.blank_idx == 13087, metadata.chunk_mel_frames == 56, metadata.pre_encode_cache == 9 else {
            throw CaptionError.message("Unsupported streaming model dimensions.")
        }
        prompt = metadata.default_prompt_id
        vocabulary = try SpeechVocabulary(sentencePieces: Data(contentsOf: root.appendingPathComponent("tokenizer.json")),
                                          excluding: Set(metadata.lang_tag_token_ids))
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        joint = try MLModel(contentsOf: root.appendingPathComponent("decoder_joint.mlmodelc"), configuration: config)
        let url = root.appendingPathComponent("encoder_v2.mlmodelc")
        encoderURL = url
        config.computeUnits = await RuntimeSelection.coreML(streaming ? .live : .file)
        let requested = config.computeUnits
        do { encoder = try MLModel(contentsOf: url, configuration: config) }
        catch where config.computeUnits != .cpuOnly && RuntimeSelection.calibration == nil {
            config.computeUnits = .cpuOnly
            encoder = try MLModel(contentsOf: url, configuration: config)
        }
        units = config.computeUnits
        #if os(iOS)
        PerformanceTrace.shared.encoder(config.computeUnits, fallback: requested != config.computeUnits)
        #endif
    }

    func reset() {
        channel = nil
        time = nil
        length = nil
        hidden = nil
        cell = nil
        token = 13087
        melTail = .init(repeating: 0, count: 128 * 9)
        buffer.removeAll(keepingCapacity: true)
        pieces.removeAll(keepingCapacity: true)
        committed.removeAll(keepingCapacity: true)
        start = 0
        processed = 0
    }

    private func zeros(_ shape: [NSNumber]) throws -> MLMultiArray {
        let x = try MLMultiArray(shape: shape, dataType: .float32)
        x.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 0, count: x.count)
        return x
    }

    private func scalar(_ value: Int, matrix: Bool = false) throws -> MLMultiArray {
        let x = try MLMultiArray(shape: matrix ? [1, 1] : [1], dataType: .int32)
        x[0] = NSNumber(value: value)
        return x
    }

    private func cpuEncoder() throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        encoder = try MLModel(contentsOf: encoderURL, configuration: config)
        units = .cpuOnly
        #if os(iOS)
        PerformanceTrace.shared.encoder(.cpuOnly, fallback: true)
        #endif
    }

    private func step(_ audio: [Float]) throws {
        let features = mel.computeFlat(audio: audio)
        let frames = features.numFrames
        guard frames >= 56 else { throw CaptionError.message("Incomplete speech features.") }
        let input = try zeros([1, 128, 65])
        let values = input.dataPointer.assumingMemoryBound(to: Float.self)
        for bin in 0..<128 {
            for t in 0..<9 {
                values[bin * 65 + t] = melTail[bin * 9 + t]
                melTail[bin * 9 + t] = features.mel[(bin + 1) * frames - 9 + t]
            }
            for t in 0..<56 { values[bin * 65 + 9 + t] = features.mel[bin * frames + t] }
        }
        let request = try MLDictionaryFeatureProvider(dictionary: [
            "mel": input, "mel_length": scalar(65), "prompt_id": scalar(prompt),
            "cache_channel": channel ?? zeros([1, 24, 42, 1024]),
            "cache_time": time ?? zeros([1, 24, 1024, 8]), "cache_len": length ?? scalar(0)
        ])
        let result: MLFeatureProvider
        do { result = try encoder.prediction(from: request) }
        catch where units != .cpuOnly && RuntimeSelection.calibration == nil {
            try cpuEncoder()
            result = try encoder.prediction(from: request)
        }
        channel = result.featureValue(for: "cache_channel_out")?.multiArrayValue
        time = result.featureValue(for: "cache_time_out")?.multiArrayValue
        length = result.featureValue(for: "cache_len_out")?.multiArrayValue
        guard channel != nil, time != nil, length != nil,
              let encoded = result.featureValue(for: "encoded")?.multiArrayValue,
              encoded.dataType == .float32, encoded.shape.map(\.intValue) == [1, 1024, 7],
              let valid = result.featureValue(for: "encoded_length")?.multiArrayValue?[0].intValue,
              (0...7).contains(valid) else { throw CaptionError.message("Invalid streaming encoder output.") }
        let vector = try zeros([1, 1024, 1])
        let dst = vector.dataPointer.assumingMemoryBound(to: Float.self)
        let src = encoded.dataPointer.assumingMemoryBound(to: Float.self)
        let binStride = encoded.strides[1].intValue, stepStride = encoded.strides[2].intValue
        let one = try scalar(1)
        for t in 0..<valid {
            try Task.checkCancellation()
            for b in 0..<1024 { dst[b] = src[b * binStride + t * stepStride] }
            for _ in 0..<10 {
                let args = try MLDictionaryFeatureProvider(dictionary: [
                    "encoder": vector, "token": scalar(token, matrix: true), "token_length": one,
                    "h_in": hidden ?? zeros([2, 1, 640]), "c_in": cell ?? zeros([2, 1, 640])
                ])
                let prediction = try joint.prediction(from: args)
                guard let scores = prediction.featureValue(for: "logits")?.multiArrayValue,
                      scores.dataType == .float32, scores.count == 13088, scores.strides.last?.intValue == 1,
                      let h = prediction.featureValue(for: "h_out")?.multiArrayValue,
                      let c = prediction.featureValue(for: "c_out")?.multiArrayValue else {
                    throw CaptionError.message("Invalid streaming decoder output.")
                }
                let logits = scores.dataPointer.assumingMemoryBound(to: Float.self)
                var best = 0
                for i in 1..<scores.count where logits[i] > logits[best] { best = i }
                if best == 13087 { break }
                hidden = h
                cell = c
                token = best
                pieces.append(best)
            }
        }
    }

    func accept(_ samples: [Float], final: Bool, incremental: Bool) async throws -> CaptionResult {
        let began = ProcessInfo.processInfo.systemUptime
        buffer.append(contentsOf: samples)
        var updates = [RecognitionLine]()
        var cursor = 0
        while buffer.count - cursor >= chunk || (final && cursor < buffer.count) {
            try Task.checkCancellation()
            try RuntimeSelection.checkPermit()
            if units != .cpuOnly, await RuntimeSelection.coreML(streaming ? .live : .file) == .cpuOnly {
                try cpuEncoder()
            }
            let n = min(chunk, buffer.count - cursor)
            var segment = Array(buffer[cursor..<(cursor+n)])
            if n < chunk { segment += repeatElement(0, count: chunk - n) }
            let before = pieces.count
            try step(segment)
            cursor += n
            processed += n
            if pieces.count == before && pieces.isEmpty { start = max(start, processed - chunk * 2) }
            try emit(final: final && cursor == buffer.count, incremental: incremental, changes: &updates)
        }
        if cursor > 0 { buffer.removeFirst(cursor) }
        if final && cursor == 0 { try emit(final: true, incremental: incremental, changes: &updates) }
        let lines = incremental ? updates : committed + updates.filter { !$0.complete }
        return CaptionResult(text: lines.map(\.text).joined(separator: "\n"),
                             decodeSeconds: ProcessInfo.processInfo.systemUptime - began, lines: lines)
    }

    private func emit(final: Bool, incremental: Bool, changes: inout [RecognitionLine]) throws {
        let text = try vocabulary.decode(pieces, ctc: false).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return }
        let finished = final || processed - start >= 12 * 16000 || text.last.map { ".!?。！？".contains($0) } == true
        let line = RecognitionLine(id: "stream-\(start)", text: text, start: Double(start) / 16000,
                                   end: Double(processed) / 16000, complete: finished)
        if changes.last?.id == line.id { changes.removeLast() }
        changes.append(line)
        if finished {
            if !incremental { committed.append(line) }
            start = processed
            pieces.removeAll(keepingCapacity: true)
        }
    }
}
