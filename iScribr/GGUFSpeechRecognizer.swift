import Foundation
import crispasr

// Each file pass or live recording owns its session on the corresponding decoder actor.
final class GGUFSpeechRecognizer {
    private let session: OpaquePointer

    static func backend(for url: URL) throws -> String {
        var name = [CChar](repeating: 0, count: 64)
        let count = crispasr_detect_backend_from_gguf(url.path, &name, Int32(name.count))
        let backend = count > 0 ? String(cString: name) : ""
        guard ["cohere_v2", "cohere", "parakeet", "sensevoice", "voxtral4b", "qwen3"].contains(backend) else {
            throw CaptionError.message("Choose a standalone CrispASR GGUF for Cohere, Parakeet, SenseVoice, Qwen3-ASR or Voxtral Realtime.")
        }
        return backend
    }

    init(modelURL: URL, livePlan: ExecutionPlan? = nil) throws {
        let backend = try Self.backend(for: modelURL)
        let threads = livePlan?.threads ?? RuntimeSelection.local(.crisp, work: .file).threads
        guard let session = crispasr_session_open_explicit(modelURL.path, backend, threads) else {
            throw CaptionError.message("The speech model could not be loaded on this device.")
        }
        // Live windows consume text only. File transcription still needs word alignment.
        if livePlan != nil && backend == "cohere_v2" {
            _ = crispasr_session_set_word_timestamps(session, 0)
        }
        self.threadCount = threads
        self.session = session
    }

    // A stream borrows its parent's model. Flush on an utterance boundary,
    // then release the cache before creating another stream or closing the model.
    private var stream: OpaquePointer?
    private let threadCount: Int32

    deinit {
        discardStream()
        crispasr_session_close(session)
    }

    func discardStream() {
        if let stream { crispasr_stream_close(stream) }
        stream = nil
    }

    func streamText(_ samples: [Float], final: Bool) throws -> String {
        try Task.checkCancellation()
        if stream == nil {
            guard !samples.isEmpty else { return "" }
            let kind = crispasr_session_stream_kind(session)
            guard kind == 2 || kind == 3 else { throw CaptionError.message("This model needs native streaming support.") }
            stream = crispasr_session_stream_open(session, threadCount, 480, 24000, 0, "auto", 0)
            // Voxtral defaults to push-to-talk and otherwise emits nothing until flush.
            if kind == 2, let stream { crispasr_stream_set_live_decode(stream, 1) }
        }
        guard let stream else { throw CaptionError.message("The speech stream could not start.") }
        defer { if final { discardStream() } }
        if !samples.isEmpty {
            let status = samples.withUnsafeBufferPointer {
                crispasr_stream_feed(stream, $0.baseAddress, Int32($0.count))
            }
            guard status >= 0 else { throw CaptionError.message("Live speech decoding failed.") }
        }
        try Task.checkCancellation()
        if final && crispasr_stream_flush(stream) < 0 {
            throw CaptionError.message("The speech stream could not finish.")
        }
        // The C API returns the full current utterance, including revisions.
        var text = [CChar](repeating: 0, count: 16384)
        let capacity = Int32(text.count)
        let n = crispasr_stream_get_text(stream, &text, capacity, nil, nil, nil)
        guard n >= 0 && n < capacity else { throw CaptionError.message("Invalid streaming transcript.") }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func audible(_ samples: [Float]) -> Bool {
        samples.contains { abs($0) > 0.0003 }
    }

    func transcribe(_ samples: [Float], offset: Double) throws -> [TranscriptCue] {
        try Task.checkCancellation()
        guard Self.audible(samples) else { return [] }
        let result = samples.withUnsafeBufferPointer {
            crispasr_session_transcribe_lang(session, $0.baseAddress, Int32($0.count), "auto")
        }
        guard let result else { throw CaptionError.message("The speech model could not process this audio window.") }
        defer { crispasr_session_result_free(result) }
        try Task.checkCancellation()
        let duration = Double(samples.count) / 16000
        return (0..<crispasr_session_result_n_segments(result)).compactMap { segment -> TranscriptCue? in
            guard let textPointer = crispasr_session_result_segment_text(result, segment) else { return nil }
            let text = String(cString: textPointer).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let words: [TranscriptWord] = (0..<crispasr_session_result_n_words(result, segment)).compactMap { word in
                guard let pointer = crispasr_session_result_word_text(result, segment, word) else { return nil }
                let start = Double(crispasr_session_result_word_t0(result, segment, word)) / 100
                let end = min(duration, Double(crispasr_session_result_word_t1(result, segment, word)) / 100)
                guard start >= 0, end > start else { return nil }
                let confidence = Double(crispasr_session_result_word_p(result, segment, word))
                return TranscriptWord(start: offset + start, end: offset + end,
                                      text: String(cString: pointer).trimmingCharacters(in: .whitespacesAndNewlines),
                                      confidence: (0...1).contains(confidence) ? confidence : nil)
            }
            let start = max(0, Double(crispasr_session_result_segment_t0(result, segment)) / 100)
            let end = min(duration, Double(crispasr_session_result_segment_t1(result, segment)) / 100)
            let cue = TranscriptCue(start: offset + (end > start ? start : 0),
                                    end: offset + (end > start ? end : duration), text: text, words: words)
            return cue.validatingWordTiming
        }
    }
}
