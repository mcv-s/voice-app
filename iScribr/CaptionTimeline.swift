import Foundation

struct LiveCaptionBlock: Identifiable, Equatable {
    let id: String
    var text: String
    var start: Double
    var end: Double
    var complete: Bool
    var speaker: Int? = nil
}

struct CaptionTimeline {
    private(set) var blocks: [LiveCaptionBlock] = []
    var text: String { blocks.map(\.text).joined(separator: "\n") }
    mutating func update(_ lines: [RecognitionLine], sentenceCase: Bool) {
        for line in lines {
            let raw = sentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text
            if let index = blocks.firstIndex(where: { $0.id == line.id }) {
                // Completed paragraphs never revert when another partial hypothesis arrives.
                if !blocks[index].complete {
                    blocks[index].text = raw
                    blocks[index].complete = line.complete; blocks[index].end = line.end
                    blocks[index].speaker = line.speaker
                }
            } else { blocks.append(LiveCaptionBlock(id: line.id, text: raw, start: line.start, end: line.end, complete: line.complete, speaker: line.speaker)) }
            if let index = blocks.firstIndex(where: { $0.id == line.id }) { blocks[index].speaker = line.speaker }
        }
    }
}
