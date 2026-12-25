import Foundation

struct LiveCaptionBlock: Identifiable, Equatable, Sendable, Codable {
    let id: String
    var text: String
    var start: Double
    var end: Double
    var complete: Bool
    var speaker: Int? = nil
}

struct CaptionTimeline {
    private(set) var blocks: [LiveCaptionBlock] = []
    private var dirty = Set<Int>()
    private var unformatted: [String: String] = [:]
    mutating func takeChanges() -> [Int: LiveCaptionBlock] {
        defer { dirty.removeAll(keepingCapacity: true) }
        return Dictionary(uniqueKeysWithValues: dirty.map { ($0, blocks[$0]) })
    }
    mutating func retryChanges(_ indices: Dictionary<Int, LiveCaptionBlock>.Keys) {
        dirty.formUnion(indices)
    }
    private var indices: [String: Int] = [:]
    var text: String { blocks.map(\.text).joined(separator: "\n") }
    mutating func update(_ lines: [RecognitionLine], sentenceCase: Bool) -> (visible: Bool, text: Bool) {
        var visibleChanged = false
        var textChanged = false
        for line in lines where !line.text.isEmpty {
            if let index = indices[line.id] {
                if blocks[index].speaker != line.speaker {
                    blocks[index].speaker = line.speaker
                    dirty.insert(index)
                    visibleChanged = true
                }
                guard !blocks[index].complete else { continue }
                if line.complete || line.end != blocks[index].end { dirty.insert(index) }
                let text = unformatted[line.id] == line.text ? blocks[index].text :
                    (sentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text)
                unformatted[line.id] = line.complete ? nil : line.text
                if blocks[index].text != text {
                    dirty.insert(index)
                    blocks[index].text = text
                    textChanged = true
                }
                if line.complete { blocks[index].complete = true }
                if blocks[index].end != line.end { blocks[index].end = line.end }
            } else {
                dirty.insert(blocks.count)
                if !line.complete { unformatted[line.id] = line.text }
                indices[line.id] = blocks.count
                let text = sentenceCase ? CaptionFormatter.sentenceCase(line.text) : line.text
                blocks.append(LiveCaptionBlock(id: line.id, text: text, start: line.start, end: line.end, complete: line.complete, speaker: line.speaker))
                textChanged = true
            }
        }
        return (visibleChanged || textChanged, textChanged)
    }
}
