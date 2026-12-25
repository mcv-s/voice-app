import AVFoundation

/// Read the promoted, immutable recording. No microphone, temporary audio files
/// or speech requests for material outside the missing intervals.
enum GapDecoder {
    static func recover(_ source: Transcript, at url: URL, using model: CaptionModel,
                        progress: @Sendable (Double) async -> Void) async throws -> FileTranscription? {
        let gaps = (source.cues ?? []).enumerated().filter { $0.element.gapLine != nil && $0.element.text == "…" }
        guard !gaps.isEmpty else { return nil }
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let engine = CaptionEngine()
        var loaded = false
        var replacements = [Int: String]()
        do {
            for (position, pair) in gaps.enumerated() {
                let cue = pair.element
                guard cue.start >= 0, cue.end > cue.start, cue.end <= source.duration,
                      cue.end <= Double(file.length) / 16000 + 0.001 else { continue }
                let finish = min(file.length, Int64((cue.end * 16000).rounded()))
                file.framePosition = Int64((cue.start * 16000).rounded())
                var text = [String]()
                while file.framePosition < finish {
                    try Task.checkCancellation()
                    try await RuntimeSelection.awaitBatchCapacity()
                    let pcm = try FileTranscriber.read(file, into: buffer, count: min(12 * 16000, finish - file.framePosition))
                    guard !SpeechActivity.range(pcm).isEmpty else { continue }
                    if loaded { try await engine.beginFileWindow(at: 0) }
                    else {
                        try await engine.start(model: model)
                        loaded = true
                    }
                    for start in stride(from: 0, to: pcm.count, by: 16000) {
                        try Task.checkCancellation()
                        _ = try await engine.accept(Array(pcm[start..<min(start + 16000, pcm.count)]))
                    }
                    let final = try await engine.accept([], final: true)
                    text.append(final.text)
                }
                let decoded = text.joined(separator: " ")
                replacements[pair.offset] = model.usesSentenceCase ? CaptionFormatter.sentenceCase(decoded) : decoded
                await progress(Double(position + 1) / Double(gaps.count))
            }
            await engine.cancel()
            try Task.checkCancellation()
            return GapRepair.apply(to: source, replacements: replacements)
        } catch {
            await engine.cancel()
            throw error
        }
    }
}
