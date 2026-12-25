import Foundation

struct LiveCaptionBlock: Identifiable, Equatable, Sendable, Codable {
    let id: String
    var text: String
    var start: Double
    var end: Double
    var complete: Bool
    var speaker: Int? = nil
    var firstPass: String? = nil
    var aligned: [TranscriptCue]? = nil
}

/// Frames share finished pages with the display. A partial word update copies
/// the page index and at most 64 rows, even when the UI retains an old frame.
struct CaptionPages: RandomAccessCollection, Sendable {
    private var pages: [[LiveCaptionBlock]] = []
    private static let width = 64
    var startIndex: Int { 0 }
    private(set) var endIndex = 0
    subscript(index: Int) -> LiveCaptionBlock {
        get { pages[index / Self.width][index % Self.width] }
        set { pages[index / Self.width][index % Self.width] = newValue }
    }
    mutating func append(_ block: LiveCaptionBlock) {
        if endIndex % Self.width == 0 { pages.append([]) }
        pages[endIndex / Self.width].append(block)
        endIndex += 1
    }
}

struct CaptionTimeline {
    private(set) var blocks = CaptionPages()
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
    func block(_ id: String) -> LiveCaptionBlock? { indices[id].map { blocks[$0] } }

    /// A secondary result can change only the exact final line it was given.
    /// A late speaker attribution stays authoritative.
    mutating func refine(_ original: LiveCaptionBlock, with cues: [TranscriptCue]) -> Bool {
        guard let i = indices[original.id], original.complete, blocks[i].complete,
              blocks[i].text == original.text, blocks[i].firstPass == nil,
              blocks[i].start == original.start, blocks[i].end == original.end,
              cues.allSatisfy({ $0.start >= original.start && $0.end <= original.end + 0.001 && $0.start < $0.end }) else { return false }
        let text = cues.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let aligned = !cues.isEmpty && cues.allSatisfy { $0.words?.isEmpty == false }
        guard !text.isEmpty, text != original.text || aligned,
              text.count * 2 >= original.text.count, text.count <= max(24, original.text.count * 2) else { return false }
        // Avoid replacing a phrase with unrelated speech, including a second
        // model that does not support the spoken language. Bound work linearly.
        func pairs(_ value: String) -> Set<String> {
            let letters = value.lowercased().filter { $0.isLetter || $0.isNumber }
            return Set(zip(letters, letters.dropFirst()).map { String([$0.0, $0.1]) })
        }
        let before = pairs(original.text), after = pairs(text)
        if before.count >= 4 && before.intersection(after).count * 3 < before.count { return false }
        blocks[i].firstPass = original.text
        blocks[i].text = text
        if aligned { blocks[i].aligned = cues }
        dirty.insert(i)
        return true
    }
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
