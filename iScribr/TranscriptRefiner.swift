import AVFoundation
import CryptoKit
import Foundation
import whisper

// Disk writes are independent of decoding. Stop explicitly if storage cannot
// keep up, and drain the already accepted writes before closing the CAF.
final class RefinementAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.iscribr.app.audio-files", qos: .userInitiated)
    private let stateLock = NSLock()
    private let maxPendingFrames = 16_000 * 20
    private var pendingFrames = 0
    private var accepting = false
    private var failure: String?
    private var file: AVAudioFile?
    private var url: URL?
    private var writeBuffer: AVAudioPCMBuffer?
    private var diskFailure: String?
    private var writtenFrames: Int64 = 0
    private var capacityAtStart: Int64?
    var lowSpace: Bool {
        stateLock.withLock { capacityAtStart.map { $0 - writtenFrames * 4 < 46_400_000 } ?? false }
    }
    var savedFrames: Int64 { stateLock.withLock { writtenFrames } }
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrRefinement", isDirectory: true)
    func start(at destination: URL? = nil) async throws {
        try await perform {
            self.file = nil; self.writeBuffer = nil; self.diskFailure = nil; self.stateLock.withLock { self.writtenFrames = 0 }
            let url = destination ?? Self.directory.appendingPathComponent(UUID().uuidString + ".caf")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let folder = url.deletingLastPathComponent()
            if let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
                // 64 kB/s mono Float32. Keep enough headroom for a minute of
                // capture plus the checkpoint, final transaction and WAL.
                if available < 4_000_000 + 8_000_000 { throw CocoaError(.fileWriteOutOfSpace) }
                self.stateLock.withLock { self.capacityAtStart = available }
            } else { self.stateLock.withLock { self.capacityAtStart = nil } }
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: url.path)
            #endif
            self.file = file; self.url = url
            self.stateLock.withLock { self.failure = nil; self.accepting = true }
        }
    }
    @discardableResult
    func enqueue(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return true }
        return stateLock.withLock {
            guard accepting else { return false }
            guard samples.count <= maxPendingFrames - pendingFrames else {
                failure = "Storage couldn’t keep up. Recording stopped and the audio written so far was kept."
                accepting = false
                return false
            }
            pendingFrames += samples.count
            queue.async {
                defer { self.stateLock.withLock { self.pendingFrames -= samples.count } }
                do { try self.write(samples) }
                catch {
                    let message = error.localizedDescription
                    self.diskFailure = message
                    self.stateLock.withLock { self.failure = message; self.accepting = false }
                }
            }
            return true
        }
    }
    func append(_ samples: [Float]) async throws { try await perform { try self.write(samples) } }
    private func write(_ samples: [Float]) throws {
        if let diskFailure { throw CaptionError.message(diskFailure) }
        guard let file, !samples.isEmpty else { return }
        if (writeBuffer?.frameCapacity ?? 0) < AVAudioFrameCount(samples.count) {
            writeBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))
        }
        guard let buffer = writeBuffer, let output = buffer.floatChannelData?[0] else {
            throw CaptionError.message("Couldn't allocate the recording's audio buffer.")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { output.update(from: $0.baseAddress!, count: $0.count) }
        try file.write(from: buffer)
        stateLock.withLock { writtenFrames += Int64(buffer.frameLength) }
    }
    func recordingError() -> String? { stateLock.withLock { failure } }
    func close() async -> URL? {
        stateLock.withLock { accepting = false }
        return await withCheckedContinuation { c in
            queue.async {
                self.file = nil; self.writeBuffer = nil
                let url = self.url; self.url = nil
                if let url {
                    let file = try? AVAudioFile(forReading: url)
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--fail-audio-close") {
                        self.stateLock.withLock { self.failure = "Simulated audio close failure. Recovery files were kept." }
                    }
                    #endif
                    if file?.length != self.savedFrames || self.savedFrames == 0 {
                        self.stateLock.withLock {
                            if self.failure == nil { self.failure = "Recording audio could not be verified. Recovery files were kept." }
                        }
                    }
                }
                c.resume(returning: url)
            }
        }
    }
    private func perform<T>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { do { c.resume(returning: try operation()) } catch { c.resume(throwing: error) } } }
    }
}

actor TranscriptRefiner {
    private var refinementModel: URL?
    private var refinementContext: OpaquePointer?
    private var alignedContext: OpaquePointer?
    private var alignedModel: URL?
    private var alignedCaptionModel: CaptionModel?

    deinit {
        if let refinementContext { whisper_free(refinementContext) }
        if let alignedContext { whisper_free(alignedContext) }
    }

    func prepareRefinement(model: URL) throws {
        try Task.checkCancellation()
        if refinementModel == model, refinementContext != nil { return }
        if let refinementContext { whisper_free(refinementContext); self.refinementContext = nil }
        var contextParams = whisper_context_default_params()
        contextParams.use_gpu = RuntimeSelection.local(.whisper, work: .live).useGPU
        guard let context = model.path.withCString({ whisper_init_from_file_with_params($0, contextParams) }) else {
            throw CaptionError.message("Couldn't load Whisper. Live captions are preserved.")
        }
        refinementModel = model
        refinementContext = context
    }

    func refine(samples: [Float]) throws -> String {
        guard refinementContext != nil else { throw CaptionError.message("Whisper is not loaded.") }
        let language = refinementContext.map { whisper_is_multilingual($0) != 0 } == true ? "auto" : "en"
        return try samples.withUnsafeBufferPointer { try decodeRefinement($0, language: language) }
    }

    func refine(audio url: URL, model: URL) throws -> String {
        try prepareRefinement(model: model)
        let audio = try AVAudioFile(forReading: url)
        var parts: [String] = []
        var offset: Int64 = 0
        // Longer windows provide more context than the live streaming recognizer.
        while offset < audio.length {
            audio.framePosition = offset
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(16000 * 30, audio.length - audio.framePosition))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count) else { break }
            try audio.read(into: buffer)
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { break }
            let lastWindow = offset + Int64(count) >= audio.length
            offset += 16000 * 27
            let part = try decodeRefinement(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            if !part.isEmpty { parts.append(part) }
            if lastWindow { break }
        }
        try Task.checkCancellation()
        let text = TranscriptJoiner.join(parts)
        guard !text.isEmpty else { throw CaptionError.message("No refined speech found. Live captions are preserved.") }
        return text
    }

    private func decodeRefinement(_ samples: UnsafeBufferPointer<Float>, language: String = "en") throws -> String {
        guard let context = refinementContext, let firstSample = samples.baseAddress, !samples.isEmpty else { return "" }
        let energy = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        guard energy > 0.0000001 else { return "" }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = RuntimeSelection.local(.whisper, work: .live).threads
        params.no_context = true
        params.no_timestamps = true
        params.print_realtime = false; params.print_progress = false
        params.print_timestamps = false; params.print_special = false
        return try language.withCString { language in
            params.language = language
            guard whisper_full(context, params, firstSample, Int32(samples.count)) == 0 else {
                throw CaptionError.message("Couldn't decode this part of the recording.")
            }
            return (0..<whisper_full_n_segments(context))
                .map { String(cString: whisper_full_get_segment_text(context, $0)) }
                .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}


extension TranscriptRefiner {
    /// File transcription retains Whisper's native segment timestamps for review and captions.
    func transcribeFile(audio: WindowAudio, model: URL, progress: FileTranscriptionProgress, writer: FileCheckpointStore.Writer,
                        update: @escaping @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        let cancellation = WhisperFileCancellation()
        return try await withTaskCancellationHandler {
            try await transcribeFile(audio: audio, model: model, progress: progress, writer: writer, cancellation: cancellation, update: update)
        } onCancel: { cancellation.cancel() }
    }

    private func alignedContext(for model: URL, captionModel: CaptionModel) throws -> OpaquePointer {
        try Task.checkCancellation()
        if let alignedContext {
            if alignedModel == model, alignedCaptionModel == captionModel { return alignedContext }
            whisper_free(alignedContext)
            self.alignedContext = nil
        }
        var contextParams = whisper_context_default_params()
        contextParams.use_gpu = RuntimeSelection.local(.whisper, work: .file).useGPU
        contextParams.flash_attn = false // Attention matrices are required for DTW alignment.
        contextParams.dtw_token_timestamps = true
        switch captionModel {
        case .whisperTiny: contextParams.dtw_aheads_preset = WHISPER_AHEADS_TINY_EN
        case .whisperBase, .whisperBaseFull: contextParams.dtw_aheads_preset = WHISPER_AHEADS_BASE_EN
        case .whisperSmall: contextParams.dtw_aheads_preset = WHISPER_AHEADS_SMALL_EN
        case .whisperMedium: contextParams.dtw_aheads_preset = WHISPER_AHEADS_MEDIUM_EN
        case .whisperLarge: contextParams.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3
        case .whisperTurbo: contextParams.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3_TURBO
        default: contextParams.dtw_aheads_preset = WHISPER_AHEADS_N_TOP_MOST; contextParams.dtw_n_top = 2
        }
        guard let context = model.path.withCString({ whisper_init_from_file_with_params_no_state($0, contextParams) }) else {
            if contextParams.use_gpu { throw RetryOnCPU() }
            throw CaptionError.message("Couldn't load Whisper for subtitle alignment.")
        }
        alignedContext = context
        alignedModel = model
        alignedCaptionModel = captionModel
        return context
    }

    private func transcribeFile(audio: WindowAudio, model: URL, progress: FileTranscriptionProgress,
                                writer: FileCheckpointStore.Writer, cancellation: WhisperFileCancellation,
                                update: @escaping @Sendable (Double, PreviewDelta) async -> Void) async throws -> FileTranscription {
        let context = try alignedContext(for: model, captionModel: progress.state.model)
        try Task.checkCancellation()
        guard let decodeState = whisper_init_state(context) else {
            if RuntimeSelection.plan?.useGPU == true { throw RetryOnCPU() }
            throw CaptionError.message("Couldn't prepare Whisper for subtitle alignment.")
        }
        defer { whisper_free_state(decodeState) }
        var progress = progress
        var language = progress.state.detectedLanguage ?? (whisper_is_multilingual(context) == 0 ? "en" : "auto")
        // Decode up to 30 seconds with context on both sides, committing only the
        // central window. A checkpoint never depends on temporary look-ahead text.
        while progress.state.nextSample < audio.length {
            try Task.checkCancellation()
            try await RuntimeSelection.atBoundary()
            let first = progress.state.nextSample
            let decodeStart = max(0, first - 16000 * 2)
            let samples = try await audio.read(from: decodeStart, count: first - decodeStart + 16000 * 28)
            progress.updateLength(audio.length, provisional: audio.provisional)
            let boundary = min(audio.length, first + 16000 * 26)
            var committedBoundary = boundary
            let speechRegions = SubtitleAlignment.speechRegions(samples)
            var cues: [TranscriptCue] = []
            if !speechRegions.isEmpty {
                var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
                let plan = RuntimeSelection.local(.whisper, work: .file)
                params.n_threads = ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState.rawValue >= 2
                    ? min(plan.threads, 2) : plan.threads
                params.beam_search.beam_size = 5; params.greedy.best_of = 5
                params.no_context = true; params.no_timestamps = false; params.token_timestamps = true
                params.suppress_blank = true; params.suppress_nst = true
                params.print_realtime = false; params.print_progress = false; params.print_timestamps = false; params.print_special = false
                params.abort_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
                params.abort_callback = { pointer in
                    guard let pointer else { return false }
                    return Unmanaged<WhisperFileCancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled
                }
                let status = language.withCString { language in
                    params.language = language; params.initial_prompt = nil
                    return samples.withUnsafeBufferPointer { whisper_full_with_state(context, decodeState, params, $0.baseAddress, Int32($0.count)) }
                }
                try Task.checkCancellation()
                try RuntimeSelection.checkPermit()
                if status != 0 && plan.useGPU { throw RetryOnCPU() }
                guard status == 0 else { throw CaptionError.message("Whisper couldn't transcribe and align this file.") }
                if language == "auto", let detected = whisper_lang_str(whisper_full_lang_id_from_state(decodeState)) { language = String(cString: detected) }
                var tokens: [AlignmentToken] = []
                for segment in 0..<whisper_full_n_segments_from_state(decodeState) {
                    for index in 0..<whisper_full_n_tokens_from_state(decodeState, segment) {
                        let token = whisper_full_get_token_data_from_state(decodeState, segment, index)
                        guard token.id < whisper_token_eot(context), let string = whisper_full_get_token_text_from_state(context, decodeState, segment, index) else { continue }
                        tokens.append(AlignmentToken(bytes: Data(bytes: string, count: strlen(string)), start: Double(token.t0) / 100, end: Double(token.t1) / 100, anchor: Double(token.t_dtw) / 100, probability: Double(token.p)))
                    }
                }
                let aligned = SubtitleAlignment.words(tokens: tokens, speechRegions: speechRegions, offset: Double(decodeStart) / 16000, duration: Double(samples.count) / 16000)
                let startSeconds = Double(first) / 16000, endSeconds = Double(boundary) / 16000
                var commitEnd = endSeconds
                if boundary < audio.length {
                    // Commit a complete sentence when one is available, rather than
                    // cutting a sentence in half and feeding that half back as a prompt.
                    let candidates = aligned.filter { $0.end <= endSeconds && $0.end >= startSeconds + 8 && $0.text.last.map { ".!?".contains($0) } == true }
                    if let sentenceEnd = candidates.last?.end { commitEnd = sentenceEnd }
                    else if let wordEnd = aligned.last(where: { $0.end <= endSeconds && $0.end > startSeconds + 1 })?.end { commitEnd = wordEnd }
                    committedBoundary = max(first + 1, min(boundary, Int64((commitEnd * 16000).rounded())))
                }
                var accepted: [TranscriptWord] = []
                let previous = progress.state.cues.last?.words?.last
                for var word in aligned where (word.start + word.end) / 2 >= startSeconds && (boundary == audio.length || word.end <= commitEnd + 0.0001) {
                    let prior = accepted.last ?? previous
                    if let prior, word.start < prior.end, word.text.lowercased().filter({ $0.isLetter || $0.isNumber }) == prior.text.lowercased().filter({ $0.isLetter || $0.isNumber }) { continue }
                    if let prior { word.start = max(word.start, prior.end) }
                    guard word.end > word.start else { continue }
                    accepted.append(word)
                }
                cues = SubtitleLayout.cues(words: accepted)
            }
            try Task.checkCancellation()
            try progress.commit(cues, through: committedBoundary, language: language, writer: writer)
            await update(min(0.98, progress.state.fraction), .commit(cues.map(\.text)))
        }
        try Task.checkCancellation()
        return progress.result(duration: Double(audio.length) / 16000)
    }

}

/// The native decoder can poll this from its CPU workers while the Swift task is cancelled.
private final class WhisperFileCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let permit = RuntimeSelection.plan?.useGPU == true ? RuntimeSelection.permit : nil
    var isCancelled: Bool { lock.withLock { cancelled } || permit?.invalid == true }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
