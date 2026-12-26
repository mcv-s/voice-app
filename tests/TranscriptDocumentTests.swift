import Foundation

@main
struct TranscriptDocumentTests {
    static func testFilteredEdits() {
        let words = [TranscriptWord(start: 0, end: 1, text: "Bollocks"),
                     TranscriptWord(start: 1, end: 2, text: "again")]
        let cue = TranscriptCue(start: 0, end: 2, text: "Bollocks again", words: words)
        let raw = "😀 Bollocks again\nAss and bullshit."
        var doc = TranscriptDocument(text: raw, cues: [cue, TranscriptCue(start: 2, end: 4, text: "Ass and bullshit.")], filter: true)
        precondition(doc.displayedText == "😀 **** again\n**** and ****.")
        precondition(doc.text == raw && doc.cues.first == cue)
        precondition((doc.displayedText as NSString).substring(with: doc.activeRange(at: 0.5)!) == "****")
        precondition((doc.displayedText as NSString).substring(with: doc.activeRange(at: 1.5)!) == "again")
        doc.replace((doc.displayedText as NSString).range(of: "and"), with: "or maybe")
        precondition(doc.text == "😀 Bollocks again\nAss or maybe bullshit." && doc.cues.first == cue)
        doc.replace((doc.displayedText as NSString).range(of: "****"), with: "Sorry")
        precondition(doc.cues.first?.words == nil && doc.cues.first?.text == "Sorry again")
        doc.reconcile("😀 Sorry again\n**** or maybe ****!")
        precondition(doc.text == "😀 Sorry again\nAss or maybe bullshit!")
        doc.setFilter(false)
        precondition(doc.displayedText == doc.text)
        doc.setFilter(true)
        doc.replace((doc.displayedText as NSString).range(of: "**** or maybe ****"), with: "fine")
        precondition(doc.text == "😀 Sorry again\nfine!" && doc.displayedText == doc.text)
        var partial = TranscriptDocument(text: "ass and bollocks", cues: [], filter: true)
        partial.replace(NSRange(location: 2, length: 1), with: "x")
        precondition(partial.text == "**x* and bollocks" && partial.displayedText == "**x* and ****")
        print("PASS reversible masks, playback offsets, edits before, across and inside masks, and untouched timings")
    }

    static func main() throws {
        testFilteredEdits()
        let cues = [TranscriptCue(start: 0, end: 3, text: "First phrase.", speaker: 1),
                    TranscriptCue(start: 4, end: 7, text: "Second phrase."),
                    TranscriptCue(start: 8, end: 11, text: "Last phrase.")]
        let text = cues.map(\.text).joined(separator: "\n")
        var document = TranscriptDocument(text: text, cues: cues)
        document.replace((text as NSString).range(of: "First"), with: "Corrected first")
        precondition(document.cues[0].text == "Corrected first phrase.")
        precondition(document.cues[0].start == 0 && document.cues[0].end == 3 && document.cues[0].speaker == 1)
        let second = document.activeRange(at: 5)!
        precondition((document.text as NSString).substring(with: second) == "Second phrase.")
        precondition(document.activeRange(at: 3.5) == nil)
        document.replace(NSRange(location: second.location + 6, length: 0), with: "\na new line in the")
        precondition(document.cues[1].text == "Second\na new line in the phrase.")
        let ending = document.activeRange(at: 9)!
        document.replace(ending, with: "")
        precondition(document.cues.count == 2 && document.activeRange(at: 9) == nil)

        var merged = TranscriptDocument(text: text, cues: cues)
        merged.replace(NSRange(location: 0, length: (text as NSString).length), with: "One replacement paragraph.\nAnd another.")
        precondition(merged.cues.count == 1 && merged.cues[0].end == 11)
        precondition(merged.cues[0].text == merged.text)
        merged.reconcile(text) // Native undo restores all text without losing it.
        precondition(merged.text == text)

        var partial = TranscriptDocument(text: text, cues: cues)
        partial.replace(NSRange(location: 6, length: 14), with: "joined ")
        precondition(partial.cues[0].end == 3 && partial.cues[1].start == 4)
        let ranges = [partial.activeRange(at: 1)!, partial.activeRange(at: 5)!, partial.activeRange(at: 9)!]
        precondition(zip(ranges, ranges.dropFirst()).allSatisfy { NSMaxRange($0.0) <= $0.1.location })

        let unicode = "Café 👩🏽‍💻 is here.\nNext line."
        var international = TranscriptDocument(text: unicode, cues: [TranscriptCue(start: 0, end: 3, text: "Café 👩🏽‍💻 is here."), TranscriptCue(start: 4, end: 7, text: "Next line.")])
        international.replace((unicode as NSString).range(of: "👩🏽‍💻"), with: "👨‍👩‍👧‍👦")
        international.replace((international.text as NSString).range(of: "is"), with: "was")
        international.reconcile("Café 👨‍👩‍👧‍👦 was here.\n次の行。")
        precondition(international.text == "Café 👨‍👩‍👧‍👦 was here.\n次の行。")
        precondition(international.cues.last?.text == "次の行。")
        let exported = Transcript(text: international.text, cues: international.cues, duration: 7)
        precondition(TranscriptExports.srt(exported).contains("次の行。"))
        precondition(TranscriptExports.vtt(exported).contains("00:00:04.000 --> 00:00:07.000"))

        var follow = TranscriptScrollFollow()
        precondition(follow.movement(lineTop: 490, lineBottom: 520, top: 0, bottom: 480, playing: true) == nil)
        precondition(follow.movement(lineTop: 250, lineBottom: 280, top: 0, bottom: 480, playing: true) == nil)
        let movement = follow.movement(lineTop: 490, lineBottom: 520, top: 0, bottom: 480, playing: true)!
        follow.destination = movement
        let firstStep = follow.nextOffset(from: 0)!
        precondition(firstStep > 0 && firstStep < movement)
        let secondStep = follow.nextOffset(from: firstStep)!
        precondition(secondStep > firstStep && secondStep - firstStep < firstStep)
        follow.hold() // No word is highlighted between cues.
        precondition(follow.nextOffset(from: secondStep) == nil)
        precondition(follow.movement(lineTop: 530, lineBottom: 560, top: 0, bottom: 480, playing: true) != nil)
        follow.destination = 670
        // An invalid/earlier layout position after a gap must not send the page upward.
        precondition(follow.movement(lineTop: 0, lineBottom: 30, top: 600, bottom: 1080, playing: true) == nil)
        precondition(follow.nextOffset(from: 600) == nil)
        follow.reset() // The reader scrolled away.
        precondition(follow.nextOffset(from: secondStep) == nil)
        precondition(follow.movement(lineTop: 490, lineBottom: 520, top: 600, bottom: 1080, playing: true) == nil)
        precondition(follow.movement(lineTop: 490, lineBottom: 520, top: 100, bottom: 580, playing: false) == nil)
        precondition(follow.movement(lineTop: 530, lineBottom: 560, top: 100, bottom: 580, playing: true) != nil)

        let longCues = (0..<10000).map { TranscriptCue(start: Double($0 * 3), end: Double($0 * 3 + 2), text: "Paragraph \($0): a long transcription document.") }
        let start = Date()
        var long = TranscriptDocument(text: longCues.map(\.text).joined(separator: "\n"), cues: longCues)
        let loaded = Date().timeIntervalSince(start)
        let lookups = Date()
        for tick in 0..<100000 { precondition(long.activeRange(at: Double(tick % 10000 * 3 + 1)) != nil) }
        let lookupTime = Date().timeIntervalSince(lookups)
        long.replace(NSRange(location: 0, length: 0), with: "New opening. ")
        precondition(long.cues.count == 10000 && long.cues[9999].text == longCues[9999].text)
        print("PASS: continuous text edits, newlines, phrase deletion/merging, timing/speaker retention, native-undo reconciliation, Unicode, edited caption exports, and eased playback following")
        print(String(format: "10,000 paragraphs: index %.3fs; 100,000 playback range lookups %.3fs", loaded, lookupTime))
    }
}
