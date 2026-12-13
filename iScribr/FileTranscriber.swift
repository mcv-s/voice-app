import AVFoundation
import Foundation
import Speech

actor FileTranscriber {
    func transcribe(_ source: URL, model: CaptionModel, checkpointURL: URL? = nil, normalizedCache: URL? = nil,
                    update: @escaping @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        if model == .apple {
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard permission == .authorized else {
                throw CaptionError.message("Allow speech recognition for iScribr in system settings to use Apple Speech.")
            }
        }
        let normalized = normalizedCache ?? FileManager.default.temporaryDirectory.appendingPathComponent("upload-" + UUID().uuidString + ".caf")
        defer { if normalizedCache == nil { try? FileManager.default.removeItem(at: normalized) } }
        if !FileManager.default.fileExists(atPath: normalized.path) {
            let staging = normalized.deletingPathExtension().appendingPathExtension("preparing.caf")
            try? FileManager.default.removeItem(at: staging)
            try await normalize(source, to: staging)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: staging, to: normalized)
            var cache = normalized; var values = URLResourceValues(); values.isExcludedFromBackup = true; try? cache.setResourceValues(values)
        }
        try Task.checkCancellation()
        let audio = try AVAudioFile(forReading: normalized)
        let mediaDuration = try? await AVURLAsset(url: source).load(.duration).seconds
        let duration = max(Double(audio.length) / 16000, mediaDuration?.isFinite == true ? mediaDuration! : 0)
        guard duration > 0 else { throw CaptionError.message("This file has no playable audio.") }
        var state = try FileCheckpointStore.load(checkpointURL, model: model) ?? FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: audio.length, cues: [])
        guard state.totalSamples == audio.length else { throw CaptionError.message("The saved audio changed. Choose the model again to start a new pass.") }
        audio.framePosition = state.nextSample
        await update(min(0.98, state.fraction), state.text)
        if state.nextSample == audio.length { return FileTranscription(text: state.text, cues: state.cues, duration: duration) }
        if model.spec?.family == "whisper" {
            var result = try await TranscriptRefiner().transcribeFile(audio: normalized, model: ModelCatalog.file(model, role: "model"), resume: state,
                checkpoint: { try FileCheckpointStore.save($0, to: checkpointURL) }, update: update)
            result.duration = max(duration, result.duration)
            return result
        }
        if model.isLive {
            let engine = CaptionEngine()
            do {
                try await engine.start(model: model)
                while audio.framePosition < audio.length {
                    try Task.checkCancellation()
                    let end = min(audio.length, audio.framePosition + 16000 * 10)
                    try await engine.beginFileWindow(at: Double(audio.framePosition) / 16000)
                    var result = CaptionResult(text: "", decodeSeconds: 0, lines: [])
                    while audio.framePosition < end {
                        try Task.checkCancellation()
                        let count = AVAudioFrameCount(min(16000, end - audio.framePosition))
                        let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count)!
                        try audio.read(into: buffer)
                        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
                        result = try await engine.accept(samples)
                        await update(min(0.98, Double(audio.framePosition) / Double(audio.length)), state.text + (state.text.isEmpty ? "" : "\n") + result.text)
                    }
                    result = try await engine.accept([], final: true)
                    let cues = result.lines.filter { !$0.text.isEmpty }.map { line in
                        TranscriptCue(start: line.start, end: min(duration, max(line.start + 0.001, line.end)), text: model.usesSentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text, speaker: line.speaker)
                    }
                    state.cues.append(contentsOf: cues); state.nextSample = audio.framePosition
                    try FileCheckpointStore.save(state, to: checkpointURL)
                    await update(min(0.98, state.fraction), state.text)
                }
                await engine.cancel()
                return FileTranscription(text: state.text, cues: state.cues, duration: duration)
            } catch { await engine.cancel(); throw error }
        }
        let decoder = OfflineRecognizer()
        while audio.framePosition < audio.length {
            try Task.checkCancellation()
            let start = Double(audio.framePosition) / 16000
            let count = AVAudioFrameCount(min(16000 * 15, audio.length - audio.framePosition))
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count)!
            try audio.read(into: buffer)
            let chunk = normalized.deletingPathExtension().appendingPathExtension("chunk.caf")
            defer { try? FileManager.default.removeItem(at: chunk) }
            do { let output = try AVAudioFile(forWriting: chunk, settings: audio.processingFormat.settings); try output.write(from: buffer) }
            let text = try await decoder.refine(audio: chunk, model: model, allowEmpty: true)
            if !text.isEmpty {
                state.cues.append(TranscriptCue(start: start, end: Double(audio.framePosition) / 16000, text: text))
            }
            state.nextSample = audio.framePosition
            try FileCheckpointStore.save(state, to: checkpointURL)
            await update(min(0.98, state.fraction), state.text)
        }
        return FileTranscription(text: state.text, cues: state.cues, duration: duration)
    }
    private func normalize(_ source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) }
        catch { if Task.isCancelled { throw CancellationError() }; throw CaptionError.message("This file can't be opened as audio or video. Choose a supported media file or a direct download link.") }
        guard let track = tracks.first else { throw CaptionError.message("This file has no readable audio track. Choose an audio or video file supported by this device.") }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptionError.message("Couldn't read this media file.") }
        defer { reader.cancelReading() }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: destination, settings: format.settings)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let size = CMBlockBufferGetDataLength(block)
            let count = size / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
            let target = timestamp.isNumeric && timestamp.seconds.isFinite ? Int64((timestamp.seconds * 16000).rounded()) : file.length
            // Preserve edit-list offsets and real gaps: captions must use the media
            // timeline, not a compressed concatenation of its audio buffers.
            if target > file.length + 2 {
                var remaining = target - file.length
                while remaining > 0 {
                    try Task.checkCancellation()
                    let frames = AVAudioFrameCount(min(32000, remaining))
                    let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
                    silence.frameLength = frames; silence.floatChannelData![0].initialize(repeating: 0, count: Int(frames))
                    try file.write(from: silence); remaining -= Int64(frames)
                }
            }
            let skip = target < file.length - 2 ? min(count, Int(file.length - target)) : 0
            guard skip < count, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { continue }
            buffer.frameLength = AVAudioFrameCount(count)
            let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: buffer.floatChannelData![0])
            guard status == kCMBlockBufferNoErr else { throw CaptionError.message("Couldn't decode this audio track.") }
            if skip > 0 {
                memmove(buffer.floatChannelData![0], buffer.floatChannelData![0].advanced(by: skip), (count - skip) * MemoryLayout<Float>.size)
                buffer.frameLength = AVAudioFrameCount(count - skip)
            }
            try file.write(from: buffer)
        }
        if reader.status == .failed { throw reader.error ?? CaptionError.message("The media file couldn't be decoded.") }
    }
}
