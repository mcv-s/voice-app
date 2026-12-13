import AVFoundation
import CryptoKit
import Foundation
import whisper

// Disk writes are independent of decoding. Every converted microphone frame is
// queued here before the live-caption buffer is allowed to discard stale audio.
final class RefinementAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.iscribr.app.audio-files", qos: .userInitiated)
    private var file: AVAudioFile?
    private var url: URL?
    private var failure: String?
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrRefinement", isDirectory: true)
    func start(at destination: URL? = nil) async throws {
        try await perform {
            self.file = nil; self.failure = nil
            let url = destination ?? Self.directory.appendingPathComponent(UUID().uuidString + ".caf")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            self.file = try AVAudioFile(forWriting: url, settings: format.settings); self.url = url
        }
    }
    func enqueue(_ samples: [Float]) {
        queue.async { do { try self.write(samples) } catch { self.failure = error.localizedDescription } }
    }
    func append(_ samples: [Float]) async throws { try await perform { try self.write(samples) } }
    private func write(_ samples: [Float]) throws {
        if let failure { throw CaptionError.message(failure) }
        guard let file, !samples.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }
    func recordingError() async -> String? { await withCheckedContinuation { c in queue.async { c.resume(returning: self.failure) } } }
    func close() async -> URL? {
        await withCheckedContinuation { c in queue.async { self.file = nil; let url = self.url; self.url = nil; c.resume(returning: url) } }
    }
    private func perform<T>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { do { c.resume(returning: try operation()) } catch { c.resume(throwing: error) } } }
    }
}

actor TranscriptRefiner {
    // Context exists only while refining and is released when done or cancelled.
    func refine(audio url: URL, model: URL) throws -> String {
        try Task.checkCancellation()
        var contextParams = whisper_context_default_params()
        #if os(macOS)
        contextParams.use_gpu = true
        #else
        contextParams.use_gpu = false
        #endif
        guard let context = model.path.withCString({ whisper_init_from_file_with_params($0, contextParams) }) else {
            throw CaptionError.message("Couldn't load Whisper. Live captions are preserved.")
        }
        defer { whisper_free(context) }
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
            let n = Int(buffer.frameLength)
            let energy = (0..<n).reduce(Float(0)) { $0 + samples[$1] * samples[$1] } / Float(n)
            let lastWindow = offset + Int64(count) >= audio.length
            offset += 16000 * 27
            if energy <= 0.0000001 { if lastWindow { break }; continue }
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            params.n_threads = 2
            params.no_context = true
            params.no_timestamps = true
            params.print_realtime = false; params.print_progress = false
            params.print_timestamps = false; params.print_special = false
            let part: String = try "en".withCString { language in
                params.language = language
                guard whisper_full(context, params, samples, Int32(n)) == 0 else { throw CaptionError.message("Refinement failed. Live captions are preserved.") }
                return (0..<whisper_full_n_segments(context)).map { String(cString: whisper_full_get_segment_text(context, $0)) }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !part.isEmpty { parts.append(part) }
            if lastWindow { break }
        }
        try Task.checkCancellation()
        let text = TranscriptJoiner.join(parts)
        guard !text.isEmpty else { throw CaptionError.message("No refined speech found. Live captions are preserved.") }
        return text
    }
}


extension TranscriptRefiner {
    /// File transcription retains Whisper's native segment timestamps for review and captions.
    func transcribeFile(audio url: URL, model: URL, resume: FileTranscriptionCheckpoint, checkpoint: @escaping @Sendable (FileTranscriptionCheckpoint) throws -> Void, update: @escaping @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        let cancellation = WhisperFileCancellation()
        return try await withTaskCancellationHandler {
            try await transcribeFile(audio: url, model: model, resume: resume, cancellation: cancellation, checkpoint: checkpoint, update: update)
        } onCancel: { cancellation.cancel() }
    }
    private func transcribeFile(audio url: URL, model: URL, resume: FileTranscriptionCheckpoint, cancellation: WhisperFileCancellation, checkpoint: @escaping @Sendable (FileTranscriptionCheckpoint) throws -> Void, update: @escaping @Sendable (Double, String) async -> Void) async throws -> FileTranscription {
        try Task.checkCancellation()
        var contextParams = whisper_context_default_params()
        #if os(macOS)
        contextParams.use_gpu = true
        #else
        contextParams.use_gpu = false
        #endif
        contextParams.flash_attn = false // Attention matrices are required for DTW alignment.
        contextParams.dtw_token_timestamps = true
        switch resume.model {
        case .whisperTiny: contextParams.dtw_aheads_preset = WHISPER_AHEADS_TINY_EN
        case .whisperBase, .whisperBaseFull: contextParams.dtw_aheads_preset = WHISPER_AHEADS_BASE_EN
        case .whisperSmall: contextParams.dtw_aheads_preset = WHISPER_AHEADS_SMALL_EN
        case .whisperMedium: contextParams.dtw_aheads_preset = WHISPER_AHEADS_MEDIUM_EN
        case .whisperLarge: contextParams.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3
        case .whisperTurbo: contextParams.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3_TURBO
        default: contextParams.dtw_aheads_preset = WHISPER_AHEADS_N_TOP_MOST; contextParams.dtw_n_top = 2
        }
        guard let context = model.path.withCString({ whisper_init_from_file_with_params($0, contextParams) }) else { throw CaptionError.message("Couldn't load Whisper for subtitle alignment.") }
        defer { whisper_free(context) }
        let audio = try AVAudioFile(forReading: url)
        let duration = Double(audio.length) / 16000
        var state = resume
        var cues = state.cues
        var language = whisper_is_multilingual(context) == 0 ? "en" : "auto"
        // Decode up to 30 seconds with context on both sides, committing only the
        // central window. A checkpoint never depends on temporary look-ahead text.
        while state.nextSample < audio.length {
            try Task.checkCancellation()
            let first = state.nextSample, boundary = min(audio.length, first + 16000 * 26)
            let decodeStart = max(0, first - 16000 * 2), decodeEnd = min(audio.length, boundary + 16000 * 2)
            audio.framePosition = decodeStart
            let count = AVAudioFrameCount(decodeEnd - decodeStart)
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: count)!
            try audio.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { break }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            var committedBoundary = boundary
            if !SubtitleAlignment.speechRegions(samples).isEmpty {
                var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
                #if os(macOS)
                params.n_threads = Int32(min(8, max(2, ProcessInfo.processInfo.activeProcessorCount / 2)))
                #else
                params.n_threads = 2
                #endif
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
                    return samples.withUnsafeBufferPointer { whisper_full(context, params, $0.baseAddress, Int32($0.count)) }
                }
                try Task.checkCancellation()
                guard status == 0 else { throw CaptionError.message("Whisper couldn't transcribe and align this file.") }
                if language == "auto", let detected = whisper_lang_str(whisper_full_lang_id(context)) { language = String(cString: detected) }
                var tokens: [AlignmentToken] = []
                for segment in 0..<whisper_full_n_segments(context) {
                    for index in 0..<whisper_full_n_tokens(context, segment) {
                        let token = whisper_full_get_token_data(context, segment, index)
                        guard token.id < whisper_token_eot(context), let string = whisper_full_get_token_text(context, segment, index) else { continue }
                        tokens.append(AlignmentToken(bytes: Data(bytes: string, count: strlen(string)), start: Double(token.t0) / 100, end: Double(token.t1) / 100, anchor: Double(token.t_dtw) / 100, probability: Double(token.p)))
                    }
                }
                let aligned = SubtitleAlignment.words(tokens: tokens, samples: samples, offset: Double(decodeStart) / 16000, duration: Double(samples.count) / 16000)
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
                let previous = cues.last?.words?.last
                for var word in aligned where (word.start + word.end) / 2 >= startSeconds && (boundary == audio.length || word.end <= commitEnd + 0.0001) {
                    let prior = accepted.last ?? previous
                    if let prior, word.start < prior.end, word.text.lowercased().filter({ $0.isLetter || $0.isNumber }) == prior.text.lowercased().filter({ $0.isLetter || $0.isNumber }) { continue }
                    if let prior { word.start = max(word.start, prior.end) }
                    guard word.end > word.start else { continue }
                    accepted.append(word)
                }
                cues += SubtitleLayout.cues(words: accepted)
            }
            state.nextSample = committedBoundary; state.cues = cues
            try checkpoint(state)
            await update(min(0.98, state.fraction), state.text)
        }
        try Task.checkCancellation()
        return FileTranscription(text: cues.map(\.text).joined(separator: "\n"), cues: cues, duration: duration)
    }

}

/// The native decoder can poll this from its CPU workers while the Swift task is cancelled.
private final class WhisperFileCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
