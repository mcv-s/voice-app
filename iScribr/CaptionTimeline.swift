import Foundation

struct LiveCaptionBlock: Identifiable, Equatable, Sendable {
    let id: String
    var text: String
    var start: Double
    var end: Double
    var complete: Bool
    var speaker: Int? = nil
}

struct CaptionTimeline {
    private(set) var blocks: [LiveCaptionBlock] = []
    private var indices: [String: Int] = [:]
    var text: String { blocks.map(\.text).joined(separator: "\n") }
    mutating func update(_ lines: [RecognitionLine], sentenceCase: Bool) -> (visible: Bool, text: Bool) {
        var visibleChanged = false
        var textChanged = false
        for line in lines where !line.text.isEmpty {
            if let index = indices[line.id] {
                if blocks[index].speaker != line.speaker {
                    blocks[index].speaker = line.speaker
                    visibleChanged = true
                }
                guard !blocks[index].complete else { continue }
                let text = sentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text
                if blocks[index].text != text {
                    blocks[index].text = text
                    textChanged = true
                }
                if line.complete { blocks[index].complete = true }
                if blocks[index].end != line.end { blocks[index].end = line.end }
            } else {
                indices[line.id] = blocks.count
                let text = sentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text
                blocks.append(LiveCaptionBlock(id: line.id, text: text, start: line.start, end: line.end, complete: line.complete, speaker: line.speaker))
                textChanged = true
            }
        }
        return (visibleChanged || textChanged, textChanged)
    }
}
