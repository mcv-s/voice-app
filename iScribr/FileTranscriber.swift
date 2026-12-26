import AVFoundation
import Foundation
import Speech
import CryptoKit

actor FileTranscriber {
    #if DEBUG
    @TaskLocal static var simulateGPUFailure = false
    #endif
    private enum LoadedModel {
        case streaming(CaptionEngine)
        case offline(OfflineRecognizer)
        case whisper(TranscriptRefiner)
    }

    private let reusesModels: Bool
    private var cached: (model: CaptionModel, engine: LoadedModel)?
    private var working = false
    private var loadedPlan: ExecutionPlan?

    init(reusesModels: Bool = false) { self.reusesModels = reusesModels }

    func releaseModel(unless model: CaptionModel? = nil) {
        if cached?.model != model { cached = nil }
    }

    func transcribe(_ source: URL, model: CaptionModel, checkpointURL: URL? = nil, normalizedCache: URL? = nil,
                    recordedPCM: Bool = false,
                    update: @escaping @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        try Task.checkCancellation()
        let began = ProcessInfo.processInfo.systemUptime
        guard !working else { throw CaptionError.message("Another file is already transcribing.") }
        working = true
        defer { working = false }
        releaseModel(unless: model)
        // Original media are immutable copies in the app container. Bind new
        // checkpoints to that copy and to the installed artifact revision.
        let previous = try FileCheckpointStore.load(checkpointURL, model: model)
        let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let receipt = model.spec?.receipt ?? model.rawValue
        let modified = attributes.contentModificationDate?.timeIntervalSince1970.bitPattern ?? 0
        let input = "\(attributes.fileSize ?? -1)|\(modified)|" + receipt
        let revision = Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
        try previous?.validate(revision: revision)
        if let previous, previous.inputRevision != nil, previous.provisional != true, previous.nextSample == previous.totalSamples {
            // A retry of the final archive must not require the model, permission
            // prompts, or a fresh normalized cache. Preserve silent media tails.
            let media = try? await AVURLAsset(url: source).load(.duration).seconds
            let duration = max(Double(previous.totalSamples) / 16000, media.flatMap { $0.isFinite ? $0 : nil } ?? 0)
            try Task.checkCancellation()
            await update(0.98, .resume(previous.cues.map(\.text)))
            return FileTranscriptionProgress(previous).result(duration: duration)
        }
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
        if directAudio == nil, normalizedCache != nil, previous == nil,
           let changed = attributes.contentModificationDate,
           let cached = try? normalized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           cached < changed {
            try FileManager.default.removeItem(at: normalized)
        }
        let mediaDuration: Double? = directAudio == nil ? try? await AVURLAsset(url: source).load(.duration).seconds : nil
        let seconds = mediaDuration.flatMap { $0.isFinite && $0 > 0 && $0 < 1e10 ? $0 : nil } ?? 0
        let segmented = !ProcessInfo.processInfo.arguments.contains("--single-file-checkpoints")
        let missing = directAudio == nil && !FileManager.default.fileExists(atPath: normalized.path)
        var canStream = !RuntimeSelection.serialAudio && missing && segmented && checkpointURL != nil && previous == nil &&
            seconds > 0 && !ProcessInfo.processInfo.arguments.contains("--serial-audio")
        if canStream {
            let hardware = await HardwareMonitor.snapshot()
            let serial = await InferenceCoordinator.shared.prefersSerial(model, on: hardware, duration: seconds)
            if serial { canStream = false }
        }
        let pipe = canStream ? SpeechPipe() : nil
        let decode: @Sendable () async throws -> Void = {
            let staging = normalized.deletingPathExtension().appendingPathExtension("preparing.caf")
            try? FileManager.default.removeItem(at: staging)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await Self.normalize(source, to: staging, pipe: pipe)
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
        if let pipe {
            let audio = WindowAudio(pipe: pipe, estimate: max(1, Int64((seconds * 16000).rounded())))
            let producer = Task.detached(priority: .userInitiated) {
                do { try await decode(); await pipe.finish() }
                catch { await pipe.finish(error); throw error }
            }
            return try await withTaskCancellationHandler {
                do {
                    var result = try await process(audio, model: model, checkpointURL: checkpointURL,
                        previous: previous, revision: revision, segmented: segmented, duration: seconds, began: began, update: update)
                    try await producer.value
                    result.duration = max(seconds, Double(audio.length) / 16000)
                    return result
                } catch {
                    producer.cancel()
                    await pipe.finish(CancellationError())
                    _ = await producer.result
                    throw error
                }
            } onCancel: {
                producer.cancel()
                Task { await pipe.finish(CancellationError()) }
            }
        }
        if missing { try await decode() }
        try Task.checkCancellation()
        let audio = try WindowAudio(file: directAudio ?? AVAudioFile(forReading: normalized))
        return try await process(audio, model: model, checkpointURL: checkpointURL, previous: previous,
            revision: revision, segmented: segmented, duration: max(seconds, Double(audio.length) / 16000),
            began: began, update: update)
    }

    private func process(_ audio: WindowAudio, model: CaptionModel, checkpointURL: URL?,
                         previous: FileTranscriptionCheckpoint?, revision: String, segmented: Bool,
                         duration: Double, began: Double,
                         update: @escaping @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        guard audio.length > 0 else { throw CaptionError.message("This file has no playable audio.") }
        var resume = previous ?? FileTranscriptionCheckpoint(model: model, nextSample: 0, totalSamples: audio.length, cues: [], inputRevision: revision)
        if resume.provisional == true {
            guard resume.nextSample < audio.length else { throw CaptionError.message("The decoded media is incomplete.") }
            resume.totalSamples = audio.length
            resume.provisional = nil
        }
        guard resume.totalSamples == audio.length else { throw CaptionError.message("The saved audio changed. Choose the model again to start a new pass.") }
        let writer = try FileCheckpointStore.Writer(checkpointURL, resume: resume, segmented: segmented)
        let progress = FileTranscriptionProgress(resume)
        await update(min(0.98, resume.fraction), .resume(resume.cues.map(\.text)))
        try Task.checkCancellation()

        if !audio.provisional && resume.nextSample == audio.length { return progress.result(duration: duration) }
        try await RuntimeSelection.awaitBatchCapacity()
        let permit = AcceleratorPermit()
        let hardware = await HardwareMonitor.snapshot()
        let coordinator = InferenceCoordinator.shared
        let plan = await coordinator.select(model, on: hardware, duration: duration)
        if let forced = RuntimeSelection.calibration, forced != plan { throw CancellationError() }
        if loadedPlan != plan || hardware.memoryPressure { releaseModel() }
        if cached == nil, !InferencePolicy.admits(bytes: model.spec?.bytes ?? 0, available: hardware.availableBytes) {
            throw CaptionError.message("Not enough available memory to load this transcription model. Retry after freeing memory.")
        }
        loadedPlan = plan
        #if os(iOS)
        if RuntimeSelection.calibration == nil {
            let operations = model == .graniteTurbo && plan.isCoreML
                ? await coordinator.graniteOperations(for: plan, on: hardware) : nil
            PerformanceTrace.shared.begin("File", model, plan: plan, operations: operations)
        }
        defer { if RuntimeSelection.calibration == nil { PerformanceTrace.shared.finish() } }
        #endif
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            if WorkloadBudget.constrained || permit.invalid { releaseModel() }
        }
        let warm = cached != nil
        var retried = false
        defer {
            if ProcessInfo.processInfo.arguments.contains("--trace-transcription") {
                let seconds = ProcessInfo.processInfo.systemUptime - started
                print("File requested=\(plan.device.rawValue) threads=\(plan.threads) warm=\(warm) prepare=\(started-began) decode=\(seconds) audio=\(duration) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) cpuRetry=\(retried)")
            }
        }
        do {
            let result = try await RuntimeSelection.$plan.withValue(plan) {
                try await RuntimeSelection.$permit.withValue(permit) {
                    try await self.decode(audio, duration: duration, model: model,
                                          progress: progress, writer: writer, update: update)
                }
            }
            if RuntimeSelection.calibration == nil, resume.nextSample == 0 {
                let current = await HardwareMonitor.snapshot()
                if !current.constrained && !permit.invalid {
                    await coordinator.observe(model, plan: plan, hardware: hardware,
                        elapsed: ProcessInfo.processInfo.systemUptime - started, audio: duration)
                }
            }
            return result
        } catch is RetryOnCPU {
            try Task.checkCancellation()
            releaseModel()
            retried = true
            guard RuntimeSelection.calibration == nil else { throw RetryOnCPU() }
            try await RuntimeSelection.awaitBatchCapacity()
            let current = await HardwareMonitor.snapshot()
            if !permit.invalid, current.active, !current.constrained, plan.useGPU || plan.isCoreML || plan.device == .coreMLProvider {
                await coordinator.reject(model, on: hardware)
            } else { await coordinator.restrictTemporarily() }
            guard InferencePolicy.admits(bytes: model.spec?.bytes ?? 0, available: current.availableBytes) else {
                throw CaptionError.message("Not enough available memory to restart on CPU. Progress was kept.")
            }
            // Reopen the last committed boundary. The UI replaces, rather than
            // appends to, its previous preview when a session restarts.
            let saved = try FileCheckpointStore.load(checkpointURL, model: model) ?? resume
            await update(min(0.98, saved.fraction), .resume(saved.cues.map(\.text)))
            loadedPlan = plan.cpuFallback
            #if os(iOS)
            PerformanceTrace.shared.route(plan.cpuFallback, fallback: true)
            #endif
            return try await RuntimeSelection.$plan.withValue(plan.cpuFallback) {
                try await self.decode(audio, duration: duration, model: model,
                                      progress: FileTranscriptionProgress(saved), writer: writer, update: update)
            }
        }
    }

    private func decode(_ audio: WindowAudio, duration: Double, model: CaptionModel,
                        progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                        update: @escaping @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        try Task.checkCancellation()
        try await RuntimeSelection.atBoundary()
        #if DEBUG
        if RuntimeSelection.plan?.useGPU == true || RuntimeSelection.plan?.isCoreML == true, Self.simulateGPUFailure || ProcessInfo.processInfo.arguments.contains("--fail-accelerator") {
            throw RetryOnCPU()
        }
        #endif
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
            var result = try await refiner.transcribeFile(audio: audio, model: ModelCatalog.file(model, role: "model"),
                                                         progress: progress, writer: writer, update: update)
            result.duration = max(duration, result.duration)
            return result
        }
        if model.isLive && model.spec?.family != "unifiedCoreML" {
            return try await transcribeStreaming(audio, duration: duration, model: model, progress: progress, writer: writer, update: update)
        }
        return try await transcribeOffline(audio, duration: duration, model: model, progress: progress, writer: writer, update: update)
    }

    private func transcribeGGUF(_ audio: WindowAudio, duration: Double, model: CaptionModel,
                                progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                update: @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        let recognizer = try GGUFSpeechRecognizer(modelURL: ModelCatalog.file(model, role: "model"))
        let context: Int64 = 8000
        var progress = progress
        var useOverlap = true
        while progress.state.nextSample < audio.length {
            try await RuntimeSelection.atBoundary()
            let start = progress.state.nextSample
            let span = WorkloadBudget.window(14)
            let readStart = useOverlap ? max(0, start - context) : start
            let samples = try await audio.read(from: readStart, count: start - readStart + span + (useOverlap ? context : 0))
            progress.updateLength(audio.length, provisional: audio.provisional)
            let end = min(audio.length, start + span)
            let readEnd = readStart + Int64(samples.count)
            let decodedEnd = readEnd
            if SpeechActivity.range(samples).isEmpty {
                try progress.commit([], through: end, writer: writer)
                await update(min(0.98, progress.state.fraction), .commit([]))
                continue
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
            await update(min(0.98, progress.state.fraction), .commit(cues.map(\.text)))
        }
        return progress.result(duration: duration)
    }

    private func transcribeStreaming(_ audio: WindowAudio, duration: Double, model: CaptionModel,
                                     progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                     update: @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        // These Sherpa engines already support a fresh stream on the same weights.
        // Leave Apple requests, Core ML streaming state and Moonshine speaker state job-local.
        let keepLoaded = reusesModels && model != .apple && model != .parakeetEOU && model.spec?.family != "moonshine"
        let loaded: CaptionEngine?
        if case .streaming(let engine)? = cached?.engine { loaded = engine }
        else { loaded = nil }
        let engine = loaded ?? CaptionEngine()

        do {
            var started = loaded != nil
            let clock = ContinuousClock()
            var sentText = !progress.text.isEmpty
            var lastReport = clock.now
            var progress = progress
            while progress.state.nextSample < audio.length {
                try Task.checkCancellation()
                try await RuntimeSelection.atBoundary()
                let start = progress.state.nextSample
                let block = try await audio.read(from: start, count: WorkloadBudget.window(10))
                progress.updateLength(audio.length, provisional: audio.provisional)
                let end = start + Int64(block.count)
                // The transducer uses surrounding silence for endpointing.
                // Preserve the entire 10-second context around non-silent audio.
                let range = !RuntimeSelection.serialAudio && SpeechActivity.range(block).isEmpty ? 0..<0 : block.indices
                if range.isEmpty {
                    try progress.commit([], through: end, writer: writer)
                    await update(min(0.98, progress.state.fraction), .commit([]))
                    continue
                }
                let offset = Double(start + Int64(range.lowerBound)) / 16000
                if started { try await engine.beginFileWindow(at: offset) }
                else {
                    try await engine.start(model: model, at: offset)
                    started = true
                    if keepLoaded { cached = (model, .streaming(engine)) }
                }
                var previousPartial = ""
                for index in stride(from: range.lowerBound, to: range.upperBound, by: 16000) {
                    try Task.checkCancellation()
                    let last = min(index + 16000, range.upperBound)
                    let result = try await engine.accept(Array(block[index..<last]))
                    // Bound the rate of full transcript snapshots and MainActor hops.
                    let now = clock.now
                    if (!sentText && !result.text.isEmpty) || (result.text != previousPartial && lastReport.duration(to: now) >= WorkloadBudget.previewDelay)
                        || lastReport.duration(to: now) >= .seconds(1) {
                        lastReport = now
                        previousPartial = result.text
                        if !result.text.isEmpty { sentText = true }
                        await update(min(0.98, Double(start + Int64(last)) / Double(audio.length)), .draft(result.text))
                    }
                }
                try Task.checkCancellation()
                let result = try await engine.accept([], final: true)
                try Task.checkCancellation()
                let cues = result.lines.filter { !$0.text.isEmpty }.map { line in
                    TranscriptCue(start: line.start, end: min(max(duration, Double(end) / 16000), max(line.start + 0.001, line.end)),
                                  text: model.usesSentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text, speaker: line.speaker)
                }
                try progress.commit(cues, through: end, writer: writer)
                lastReport = clock.now
                await update(min(0.98, progress.state.fraction), .commit(cues.map(\.text)))
            }
            if !keepLoaded { await engine.cancel() }
            return progress.result(duration: duration)
        } catch {
            releaseModel()
            await engine.cancel()
            throw error
        }
    }

    private func transcribeOffline(_ audio: WindowAudio, duration: Double, model: CaptionModel,
                                   progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                                   update: @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        let decoder: OfflineRecognizer
        if case .offline(let loaded)? = cached?.engine {
            decoder = loaded
        } else {
            decoder = OfflineRecognizer()
            if reusesModels { cached = (model, .offline(decoder)) }
        }
        var prepared = false
        // For a fresh stream the independent producer is already decoding media.
        // Use its first window to warm the recognizer, never start a second model.
        if audio.provisional && !WorkloadBudget.constrained {
            try await decoder.prepareBuffered(model: model)
            prepared = true
        }
        var progress = progress
        while progress.state.nextSample < audio.length {
            try Task.checkCancellation()
            try await RuntimeSelection.atBoundary()
            let first = progress.state.nextSample
            let block = try await audio.read(from: first, count: WorkloadBudget.window(15))
            progress.updateLength(audio.length, provisional: audio.provisional)
            let range = SpeechActivity.range(block)
            let start = Double(first + Int64(range.lowerBound)) / 16000
            var cues: [TranscriptCue] = []
            if !range.isEmpty {
                let samples = range == block.indices ? block : Array(block[range])
                if !prepared {
                    try await decoder.prepareBuffered(model: model)
                    prepared = true
                }
                let decoded = try await decoder.decodeWindow(samples, model: model)
                let text = TranscriptJoiner.join([decoded])
                if !text.isEmpty {
                    cues.append(TranscriptCue(start: start, end: Double(first + Int64(range.upperBound)) / 16000, text: text))
                }
            }
            try Task.checkCancellation()
            try progress.commit(cues, through: first + Int64(block.count), writer: writer)
            await update(min(0.98, progress.state.fraction), .commit(cues.map(\.text)))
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

    private static func normalize(_ source: URL, to destination: URL, pipe: SpeechPipe?) async throws {
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) }
        catch { if Task.isCancelled { throw CancellationError() }; throw CaptionError.message("This file can't be opened as audio or video. Choose a supported media file or a direct download link.") }
        guard let track = tracks.first else { throw CaptionError.message("This file has no readable audio track. Choose an audio or video file supported by this device.") }
        // The original has already been copied. Allow room for the 16 kHz
        // float cache plus checkpoints and a replacement queue archive.
        let volume = destination.deletingLastPathComponent()
        if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0,
           let free = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           Double(free) < seconds * 64_000 + 16_000_000 {
            throw CaptionError.message("Not enough space to prepare this audio. Free space and retry. The original is safe.")
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptionError.message("Couldn't read this media file.") }
        defer { reader.cancelReading() }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: destination, settings: format.settings)
        // Coalesce small codec packets before crossing the actor boundary.
        var pending: [Float] = []
        func write(_ buffer: AVAudioPCMBuffer) async throws {
            try file.write(from: buffer)
            guard let pipe, let channel = buffer.floatChannelData?[0] else { return }
            var offset = 0
            while offset < Int(buffer.frameLength) {
                let amount = min(16000 - pending.count, Int(buffer.frameLength) - offset)
                pending.append(contentsOf: UnsafeBufferPointer(start: channel + offset, count: amount))
                offset += amount
                if pending.count == 16000 {
                    try await pipe.append(pending)
                    pending = []
                }
            }
        }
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
                    try await write(silence); remaining -= Int64(frames)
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
            try await write(buffer)
        }
        try Task.checkCancellation()
        if let pipe, !pending.isEmpty { try await pipe.append(pending) }
        if reader.status != .completed { throw reader.error ?? CaptionError.message("The media file couldn't be decoded.") }
    }
}

/// A single consumer reads either a completed cache or a bounded in-flight
/// decode. The producer only touches SpeechPipe, never this cursor.
final class WindowAudio {
    private let file: AVAudioFile?
    private var memory: [Float]?
    private let pipe: SpeechPipe?
    private var buffer: AVAudioPCMBuffer?
    private(set) var length: Int64
    private(set) var provisional: Bool

    init(samples: [Float]) {
        file = nil
        pipe = nil
        memory = samples
        length = Int64(samples.count)
        provisional = false
    }

    init(file: AVAudioFile) {
        self.file = file
        pipe = nil
        length = file.length
        provisional = false
    }

    init(pipe: SpeechPipe, estimate: Int64) {
        self.pipe = pipe
        file = nil
        length = estimate
        provisional = true
    }

    func read(from first: Int64, count: Int64) async throws -> [Float] {
        if let memory {
            guard first >= 0, first < length, count > 0 else { throw CaptionError.message("Invalid phrase boundary.") }
            return Array(memory[Int(first)..<Int(min(length, first + count))])
        }
        if let pipe {
            let block = try await pipe.read(from: first, count: count)
            if let total = block.total {
                length = total
                provisional = false
            } else {
                length = max(length, first + count + 1)
            }
            return block.samples
        }
        guard let file else { throw CaptionError.message("Audio is unavailable.") }
        if buffer == nil {
            buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32000)
        }
        guard let buffer else { throw CaptionError.message("Couldn't allocate an audio buffer.") }
        if file.framePosition != first { file.framePosition = first }
        return try FileTranscriber.read(file, into: buffer, count: min(count, length - first))
    }
}

#if canImport(Darwin)
import Darwin

enum MediaImport {
    /// An APFS clone has an independent inode, so deleting or editing either
    /// copy cannot invalidate a queued recording. Never hard-link user files.
    static func copy(_ source: URL, to destination: URL, candidates: [URL]) throws {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        if let original = try? source.resourceValues(forKeys: keys),
           original.isRegularFile == true, original.isSymbolicLink != true, let size = original.fileSize {
            for other in candidates.prefix(8) {
                try Task.checkCancellation()
                guard let info = try? other.resourceValues(forKeys: keys), info.isRegularFile == true,
                      info.isSymbolicLink != true, info.fileSize == size,
                      files.contentsEqual(atPath: source.path, andPath: other.path) else { continue }
                if clonefile(other.path, destination.path, 0) == 0 { return }
                break
            }
        }
        try files.copyItem(at: source, to: destination)
    }
}
#endif
