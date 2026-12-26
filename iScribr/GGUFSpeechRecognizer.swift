import Foundation
import crispasr

// Each file pass or live recording owns its session on the corresponding decoder actor.
final class GGUFSpeechRecognizer {
    private let session: OpaquePointer

    static func backend(for url: URL) throws -> String {
        var name = [CChar](repeating: 0, count: 64)
        let count = crispasr_detect_backend_from_gguf(url.path, &name, Int32(name.count))
        let backend = count > 0 ? String(cString: name) : ""
        guard ["cohere_v2", "cohere", "parakeet", "sensevoice"].contains(backend) else {
            throw CaptionError.message("Choose a standalone CrispASR GGUF for Cohere, Parakeet, or SenseVoice.")
        }
        return backend
    }

    init(modelURL: URL, work: InferenceWork = .file) throws {
        let backend = try Self.backend(for: modelURL)
        let threads = RuntimeSelection.local(.crisp, work: work).threads
        guard let session = crispasr_session_open_explicit(modelURL.path, backend, threads) else {
            throw CaptionError.message("The speech model could not be loaded on this device.")
        }
        self.session = session
    }

    deinit { crispasr_session_close(session) }

    func transcribe(_ samples: [Float], offset: Double) throws -> [TranscriptCue] {
        try Task.checkCancellation()
        guard samples.contains(where: { abs($0) > 0.0003 }) else { return [] }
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
