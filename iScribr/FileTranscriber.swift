import AVFoundation
import Foundation
import Speech

actor FileTranscriber {
    private enum LoadedModel {
        case streaming(CaptionEngine)
        case offline(OfflineRecognizer)
        case whisper(TranscriptRefiner)
    }

    private let reusesModels: Bool
    private var cached: (model: CaptionModel, engine: LoadedModel)?
    private var working = false

    init(reusesModels: Bool = false) { self.reusesModels = reusesModels }

    func releaseModel(unless model: CaptionModel? = nil) {
        if cached?.model != model { cached = nil }
    }

    func transcribe(_ source: URL, model: CaptionModel, checkpointURL: URL? = nil, normalizedCache: URL? = nil,
                    recordedPCM: Bool = false,
                    update: @escaping @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        try Task.checkCancellation()
        guard !working else { throw CaptionError.message("Another file is already transcribing.") }
        working = true
        defer { working = false }
        releaseModel(unless: model)
        if model == .apple {
            let status: SFSpeechRecognizerAuthorizationStatus
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
            } else {
                status = SFSpeechRecognizer.authorizationStatus()
            }
            guard status == .authorized else {
                throw CaptionError.message("Allow speech recognition for iScribr in system settings to use Apple Speech.")
            }
        }

        let directAudio = recordedPCM ? Self.recordingPCM(source) : nil
        let normalized = directAudio == nil
            ? normalizedCache ?? FileManager.default.temporaryDirectory.appendingPathComponent("upload-" + UUID().uuidString + ".caf")
            : source
        defer {
            if directAudio == nil, normalizedCache == nil { try? FileManager.default.removeItem(at: normalized) }
        }
        if directAudio == nil, !FileManager.default.fileExists(atPath: normalized.path) {
            let staging = normalized.deletingPathExtension().appendingPathExtension("preparing.caf")
            try? FileManager.default.removeItem(at: staging)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await normalize(source, to: staging)
            try Task.checkCancellation()
            #if os(iOS)
            if normalizedCache != nil {
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                      ofItemAtPath: staging.path)
            }
            #endif
            try FileManager.default.moveItem(at: staging, to: normalized)
            var cache = normalized
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? cache.setResourceValues(values)
        }
        try Task.checkCancellation()
        let audio = try directAudio ?? AVAudioFile(forReading: normalized)
        let mediaDuration: Double?
        if directAudio == nil { mediaDuration = try? await AVURLAsset(url: source).load(.duration).seconds }
        else { mediaDuration = nil }
        let duration = max(Double(audio.length) / 16000, mediaDuration.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        guard audio.length > 0 else { throw CaptionError.message("This file has no playable audio.") }
        let resume = try FileCheckpointStore.load(checkpointURL, model: model)
            ?? FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: audio.length, cues: [])
        guard resume.totalSamples == audio.length else { throw CaptionError.message("The saved audio changed. Choose the model again to start a new pass.") }
        #if os(iOS)
        let segmented = true
        #else
        let segmented = false
        #endif
        let writer = try FileCheckpointStore.Writer(checkpointURL, resume: resume, segmented: segmented)
        let progress = FileTranscriptionProgress(resume)
        await update(min(0.98, resume.fraction), progress.text)
        try Task.checkCancellation()
        if resume.nextSample == audio.length { return progress.result(duration: duration) }

        if model.spec?.family == "crispasr" {
            return try await transcribeGGUF(audio, duration: duration, model: model, progress: progress, writer: writer, update: update)
        }
        if model.spec?.family == "whisper" {
            let refiner: TranscriptRefiner
            if case .whisper(let loaded)? = cached?.engine {
                refiner = loaded
            } else {
                refiner = TranscriptRefiner()
                if reusesModels { cached = (model, .whisper(refiner)) }
            }
            var result = try await refiner.transcribeFile(audio: normalized, model: ModelCatalog.file(model, role: "model"),
                                                         progress: progress, writer: writer, update: update)
            result.duration = max(duration, result.duration)
            return result
        }
        if model.isLive {
            return try await transcribeStreaming(audio, duration: duration, model: model, progress: progress, writer: writer, update: update)
        }
        return try await transcribeOffline(audio, duration: duration, model: model, progress: progress, writer: writer, update: update)
    }

    private func transcribeGGUF(_ audio: AVAudioFile, duration: Double, model: CaptionModel,
                                progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                update: @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        let recognizer = try GGUFSpeechRecognizer(modelURL: ModelCatalog.file(model, role: "model"))
        let context: Int64 = 8000
        let buffer = try Self.buffer(for: audio, capacity: 16000)
        var progress = progress
        var useOverlap = true
        while progress.state.nextSample < audio.length {
            try Task.checkCancellation()
            let start = progress.state.nextSample
            let end = min(audio.length, start + 16000 * 14)
            let readStart = useOverlap ? max(0, start - context) : start
            let readEnd = useOverlap ? min(audio.length, end + context) : end
            audio.framePosition = readStart
            let count = Int(readEnd - readStart)
            var samples: [Float] = []
            samples.reserveCapacity(count)
            while samples.count < count {
                try Task.checkCancellation()
                let frames = AVAudioFrameCount(min(Int(buffer.frameCapacity), count - samples.count))
                try audio.read(into: buffer, frameCount: frames)
                guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { break }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            let decodedEnd = readStart + Int64(samples.count)
            guard decodedEnd >= end || end == audio.length && decodedEnd > start else {
                throw CaptionError.message("Couldn't read the speech window.")
            }
            let windowStart = Double(start) / 16000
            let windowEnd = Double(min(end, decodedEnd)) / 16000
            let aligned = try recognizer.transcribe(samples, offset: Double(readStart) / 16000)
            let hasUnalignedCue = aligned.contains { $0.words == nil }
            let cues: [TranscriptCue]
            if hasUnalignedCue && (readStart != start || readEnd != end) {
                // Mixed output still gets overlap when possible. Once a window yields
                // only phrase timing, use one owned-window pass until words reappear.
                useOverlap = aligned.contains { $0.words != nil }
                let owned = Array(samples[Int(start - readStart)..<Int(min(end, decodedEnd) - readStart)])
                cues = try recognizer.transcribe(owned, offset: windowStart).flatMap { cue in
                    cue.words.map { SubtitleLayout.cues(words: $0) } ?? [cue]
                }
            } else {
                if !aligned.isEmpty { useOverlap = aligned.contains { $0.words != nil } }
                cues = aligned.flatMap { cue in
                    guard let words = cue.words else { return [cue] }
                    return SubtitleLayout.cues(words: words.filter { word in
                        let midpoint = (word.start + word.end) / 2
                        return midpoint >= windowStart && midpoint < windowEnd
                    })
                }
            }
            try Task.checkCancellation()
            try progress.commit(cues, through: end, writer: writer)
            await update(min(0.98, progress.state.fraction), progress.text)
        }
        return progress.result(duration: duration)
    }

    private func transcribeStreaming(_ audio: AVAudioFile, duration: Double, model: CaptionModel,
                                     progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                     update: @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        // These Sherpa engines already support a fresh stream on the same weights.
        // Leave Apple requests, Core ML streaming state and Moonshine speaker state job-local.
        let keepLoaded = reusesModels && model != .apple && model != .parakeetEOU && model.spec?.family != "moonshine"
        let loaded: CaptionEngine?
        if case .streaming(let engine)? = cached?.engine { loaded = engine }
        else { loaded = nil }
        let engine = loaded ?? CaptionEngine()
        if keepLoaded, loaded == nil { cached = (model, .streaming(engine)) }
        let start = Double(progress.state.nextSample) / 16000
        do {
            if loaded != nil { try await engine.beginFileWindow(at: start) }
            else { try await engine.start(model: model, at: start) }
            let buffer = try Self.buffer(for: audio, capacity: 16000)
            let clock = ContinuousClock()
            var lastReport = clock.now
            var progress = progress
            audio.framePosition = progress.state.nextSample
            while audio.framePosition < audio.length {
                try Task.checkCancellation()
                let end = min(audio.length, audio.framePosition + 16000 * 10)
                var previousPartial = ""
                while audio.framePosition < end {
                    try Task.checkCancellation()
                    let samples = try Self.read(audio, into: buffer, count: min(16000, end - audio.framePosition))
                    let result = try await engine.accept(samples)
                    // Bound the rate of full transcript snapshots and MainActor hops.
                    let now = clock.now
                    if (result.text != previousPartial && lastReport.duration(to: now) >= .milliseconds(150))
                        || lastReport.duration(to: now) >= .seconds(1) {
                        lastReport = now
                        previousPartial = result.text
                        let text: String
                        if progress.text.isEmpty { text = result.text }
                        else if result.text.isEmpty { text = progress.text }
                        else { text = progress.text + "\n" + result.text }
                        await update(min(0.98, Double(audio.framePosition) / Double(audio.length)), text)
                    }
                }
                try Task.checkCancellation()
                let result = try await engine.accept([], final: true)
                try Task.checkCancellation()
                let cues = result.lines.filter { !$0.text.isEmpty }.map { line in
                    TranscriptCue(start: line.start, end: min(duration, max(line.start + 0.001, line.end)),
                                  text: model.usesSentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text, speaker: line.speaker)
                }
                try progress.commit(cues, through: audio.framePosition, writer: writer)
                lastReport = clock.now
                await update(min(0.98, progress.state.fraction), progress.text)
                if audio.framePosition < audio.length {
                    try Task.checkCancellation()
                    try await engine.beginFileWindow(at: Double(audio.framePosition) / 16000)
                }
            }
            if !keepLoaded { await engine.cancel() }
            return progress.result(duration: duration)
        } catch {
            releaseModel()
            await engine.cancel()
            throw error
        }
    }

    private func transcribeOffline(_ audio: AVAudioFile, duration: Double, model: CaptionModel,
                                   progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                   update: @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        let decoder: OfflineRecognizer
        if case .offline(let loaded)? = cached?.engine {
            decoder = loaded
        } else {
            decoder = OfflineRecognizer()
            if reusesModels { cached = (model, .offline(decoder)) }
        }
        let buffer = try Self.buffer(for: audio, capacity: 16000 * 15)
        var prepared = false
        var progress = progress
        audio.framePosition = progress.state.nextSample
        while audio.framePosition < audio.length {
            try Task.checkCancellation()
            let start = Double(audio.framePosition) / 16000
            let count = min(16000 * 15, audio.length - audio.framePosition)
            let samples = try Self.read(audio, into: buffer, count: count)
            var cues: [TranscriptCue] = []
            if samples.contains(where: { $0 != 0 }) {
                if !prepared {
                    try await decoder.prepareBuffered(model: model)
                    prepared = true
                }
                let decoded = try await decoder.decodeWindow(samples, model: model)
                let text = TranscriptJoiner.join([decoded])
                if !text.isEmpty {
                    cues.append(TranscriptCue(start: start, end: Double(audio.framePosition) / 16000, text: text))
                }
            }
            try Task.checkCancellation()
            try progress.commit(cues, through: audio.framePosition, writer: writer)
            await update(min(0.98, progress.state.fraction), progress.text)
        }
        return progress.result(duration: duration)
    }

    private static func recordingPCM(_ source: URL) -> AVAudioFile? {
        guard source.pathExtension.lowercased() == "caf", let audio = try? AVAudioFile(forReading: source),
              audio.fileFormat.commonFormat == .pcmFormatFloat32,
              audio.fileFormat.channelCount == 1, audio.fileFormat.sampleRate == 16000,
              audio.processingFormat.commonFormat == .pcmFormatFloat32,
              audio.processingFormat.channelCount == 1, audio.processingFormat.sampleRate == 16000,
              !audio.processingFormat.isInterleaved else { return nil }
        return audio
    }

    private static func buffer(for audio: AVAudioFile, capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: capacity) else {
            throw CaptionError.message("Couldn't allocate a speech window.")
        }
        return buffer
    }

    static func read(_ audio: AVAudioFile, into buffer: AVAudioPCMBuffer, count: Int64) throws -> [Float] {
        var samples: [Float] = []
        samples.reserveCapacity(Int(count))
        while samples.count < count {
            try Task.checkCancellation()
            let frames = min(Int64(buffer.frameCapacity), count - Int64(samples.count))
            try audio.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
                throw CaptionError.message("Couldn't read the speech window.")
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return samples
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
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptionError.message("Couldn't read this media file.") }
        defer { reader.cancelReading() }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: destination, settings: format.settings)
        var audioBuffer: AVAudioPCMBuffer?
        var silenceBuffer: AVAudioPCMBuffer?
        while true {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { break }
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
                if silenceBuffer == nil {
                    guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000),
                          let channel = silence.floatChannelData?[0] else {
                        throw CaptionError.message("Couldn't allocate audio for a gap in the media.")
                    }
                    channel.update(repeating: 0, count: 32000)
                    silenceBuffer = silence
                }
                guard let silence = silenceBuffer else { throw CaptionError.message("Couldn't read the media timeline.") }
                while remaining > 0 {
                    try Task.checkCancellation()
                    let frames = AVAudioFrameCount(min(32000, remaining))
                    silence.frameLength = frames
                    try file.write(from: silence); remaining -= Int64(frames)
                }
            }
            let skip = target < file.length - 2 ? min(count, Int(file.length - target)) : 0
            guard skip < count else { continue }
            let copied = AVAudioFrameCount(count - skip)
            if (audioBuffer?.frameCapacity ?? 0) < copied {
                audioBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: copied)
            }
            guard let buffer = audioBuffer, let channel = buffer.floatChannelData?[0] else {
                throw CaptionError.message("Couldn't allocate the decoded audio buffer.")
            }
            buffer.frameLength = copied
            let status = CMBlockBufferCopyDataBytes(block, atOffset: skip * MemoryLayout<Float>.size,
                                                    dataLength: Int(copied) * MemoryLayout<Float>.size, destination: channel)
            guard status == kCMBlockBufferNoErr else { throw CaptionError.message("Couldn't decode this audio track.") }
            try file.write(from: buffer)
        }
        try Task.checkCancellation()
        if reader.status == .failed { throw reader.error ?? CaptionError.message("The media file couldn't be decoded.") }
    }
}
