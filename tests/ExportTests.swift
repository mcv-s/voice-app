import Foundation

@main
struct ExportTests {
    static func testProfanityFilter() throws {
        let input = "😬 Bloody HELL! Shit, FUCKING bollocks.\nClass, assistant, Scunthorpe, shell, café. ****"
        let masked = "😬 **** ****! ****, **** ****.\nClass, assistant, Scunthorpe, shell, café. ****"
        precondition(ProfanityFilter.apply(input, enabled: true) == masked)
        precondition(ProfanityFilter.apply(masked, enabled: true) == masked)
        precondition(ProfanityFilter.apply(input, enabled: false) == input)
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ProfanityFilter.key)
        defer { defaults.set(previous, forKey: ProfanityFilter.key) }
        defaults.removeObject(forKey: ProfanityFilter.key)
        precondition(ProfanityFilter.apply(input) == masked)
        let cue = TranscriptCue(start: 1.25, end: 3.4, text: "Bollocks!", speaker: 1,
                                words: [TranscriptWord(start: 1.25, end: 3.4, text: "Bollocks!", confidence: 0.86)])
        let source = Transcript(text: cue.text, originalText: "Damn", generatedTitle: "Shit", summary: "Bloody hell", cues: [cue], duration: 4)
        for format in ExportFormat.allCases where !format.isMedia {
            let data = try TranscriptExports.data(source, format: format)
            let text = String(decoding: data, as: UTF8.self)
            precondition(text.contains("****!") && !text.contains("Bollocks"))
            if format == .json {
                let result = try JSONDecoder.withISO8601.decode(Transcript.self, from: data)
                precondition(result.text == "****!" && result.originalText == "****")
                precondition(result.generatedTitle == "****" && result.summary == "**** ****")
                precondition(result.cues?.first?.words?.first == TranscriptWord(start: 1.25, end: 3.4, text: "****!", confidence: 0.86))
                precondition(result.cues?.first?.speaker == 1)
            }
        }
        precondition(!TranscriptExports.filename(source).contains("Shit"))
        defaults.set(false, forKey: ProfanityFilter.key)
        let plain = try TranscriptExports.data(source, format: .txt)
        precondition(plain == Data("Bollocks!".utf8) && source.cues == [cue])
        print("PASS whole words, case, punctuation, UK variants, JSON word timings, all text exports and filter off")
    }

    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let transcript = Transcript(text: "Hello & welcome.\nKeep this edit.", generatedTitle: "Meeting / notes", cues: [TranscriptCue(start: 1.25, end: 3.4, text: "Hello & welcome.", speaker: 1), TranscriptCue(start: 4, end: 6.75, text: "Keep this edit.")], duration: 7)
        let vtt = TranscriptExports.vtt(transcript)
        precondition(vtt.contains("00:00:01.250 --> 00:00:03.400") && vtt.contains("<v Speaker 2>Hello &amp; welcome.</v>"))
        let srt = TranscriptExports.srt(transcript)
        precondition(srt.contains("00:00:01,250 --> 00:00:03,400") && srt.contains("Speaker 2: Hello & welcome."))
        let untimed = Transcript(text: "Old recording", duration: 10)
        precondition(TranscriptExports.srt(untimed).contains("00:00:00,000 --> 00:00:10,000"))
        let decoded = try JSONDecoder.withISO8601.decode(Transcript.self, from: TranscriptExports.data(transcript, format: .json))
        precondition(decoded.text == transcript.text && decoded.cues?.last?.end == 6.75)
        precondition(!TranscriptExports.filename(transcript).contains("/"))
        try testProfanityFilter()
        let first = root.appendingPathComponent("1-Café")
        let second = root.appendingPathComponent("2-Café")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let a = first.appendingPathComponent("notes.txt"), b = second.appendingPathComponent("notes.txt")
        try Data("Café transcript ✅".utf8).write(to: a)
        try Data(repeating: 0x75, count: 2_300_000).write(to: b)
        try ZIPArchive.write([a, b], relativeTo: root, to: root.appendingPathComponent("exports.zip"))
        print("PASS: VTT and SRT timestamps/speakers, untimed fallback, JSON round trip, safe names, streaming ZIP fixture")
    }
}
private extension JSONDecoder {
    static var withISO8601: JSONDecoder { let value = JSONDecoder(); value.dateDecodingStrategy = .iso8601; return value }
}
