import Foundation

@main
struct SubtitleAlignmentTests {
    static func main() throws {
        var samples = [Float](repeating: 0, count: 16000 * 4)
        for range in [8000..<16000, 32000..<40000] {
            for index in range { samples[index] = sin(Float(index) * 0.17) * 0.3 }
        }
        let tokens = [AlignmentToken(bytes: Data(" First".utf8), start: 0.4, end: 1, anchor: 0.9, probability: 0.9),
                      AlignmentToken(bytes: Data(" second".utf8), start: 1, end: 2.5, anchor: 2.4, probability: 0.9),
                      AlignmentToken(bytes: Data(".".utf8), start: 2.5, end: 3.5, anchor: 3.4, probability: 0.9)]
        let words = SubtitleAlignment.words(tokens: tokens, samples: samples, offset: 10, duration: 4)
        precondition(words.count == 2 && words[1].text == "second.")
        precondition(abs(words[0].start - 10.5) < 0.04 && abs(words[1].start - 12) < 0.04)
        precondition(abs(words[1].end - 12.5) < 0.04) // Punctuation must not extend speech through silence.
        let continuous = (0..<48000).map { sin(Float($0) * 0.17) * 0.3 }
        let dense = SubtitleAlignment.words(tokens: [
            AlignmentToken(bytes: Data(" One".utf8), start: 0, end: 1, anchor: 0.4, probability: 0.9),
            AlignmentToken(bytes: Data(" two".utf8), start: 1, end: 2, anchor: 1.6, probability: 0.9),
            AlignmentToken(bytes: Data(" three".utf8), start: 2, end: 3, anchor: 2.9, probability: 0.9)
        ], samples: continuous, offset: 0, duration: 3)
        precondition(abs(dense[0].end - 0.4) < 0.001 && abs(dense[1].start - 0.4) < 0.001)
        precondition(abs(dense[1].end - 1.6) < 0.001 && abs(dense[2].start - 1.6) < 0.001)
        let captions = SubtitleLayout.cues(words: words)
        precondition(captions.count == 2 && captions[1].start == words[1].start)
        let text = "The community garden meeting starts on Saturday. Please bring a notebook and your ideas for the flowers."
        let raw = text.split(separator: " ").enumerated().map { TranscriptWord(start: Double($0.offset) * 0.45, end: Double($0.offset) * 0.45 + 0.4, text: String($0.element)) }
        let cues = SubtitleLayout.cues(words: raw)
        precondition(cues.flatMap { $0.words ?? [] } == raw)
        precondition(cues.allSatisfy { $0.text.split(separator: "\n").count <= 2 && $0.text.split(separator: "\n").allSatisfy { $0.count <= 42 } && $0.end - $0.start <= 7 })
        let awkward = (0..<3).map { TranscriptWord(start: Double($0), end: Double($0) + 0.8, text: String(repeating: "a", count: 21)) }
        precondition(SubtitleLayout.cues(words: awkward).allSatisfy { $0.text.split(separator: "\n").allSatisfy { $0.count <= 42 } })
        var document = TranscriptDocument(text: "First second.", cues: [TranscriptCue(start: 10.5, end: 12.5, text: "First second.", words: words)])
        precondition(document.activeRange(at: 10.7) == NSRange(location: 0, length: 5))
        precondition(document.activeRange(at: 11.5) == nil)
        precondition(document.activeRange(at: 12.2) == NSRange(location: 6, length: 7))
        document.replace(NSRange(location: 0, length: 5), with: "Edited")
        precondition(document.cues.first?.words == nil && document.cues.first?.start == 10.5)
        let legacy = try JSONDecoder().decode(TranscriptCue.self, from: Data("{\"start\":0,\"end\":2,\"text\":\"Old caption\"}".utf8))
        precondition(legacy.words == nil)
        let fast = TranscriptCue(start: 0, end: 0.1, text: "Fast speech needs review.")
        precondition(SubtitleLayout.issues([fast]).contains { $0.contains("reading speed") })
        let transcript = Transcript(text: text, cues: cues, duration: raw.last!.end)
        let restored = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(transcript))
        precondition(restored.cues?.first?.words == cues.first?.words)
        print("PASS: audio-boundary refinement, punctuation timing, absolute offsets, readable two-line cues, word highlighting, edit honesty, legacy decoding, JSON word timing, and reading-speed checks")
    }
}
