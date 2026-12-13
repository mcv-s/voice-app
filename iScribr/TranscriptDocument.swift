import Foundation

/// One plain-text document with timing ranges kept separately from its presentation.
struct TranscriptDocument {
    private struct Span {
        var cue: TranscriptCue
        var range: NSRange
        var wordRanges: [NSRange]
    }
    private(set) var text: String
    private var spans: [Span]

    init(text: String, cues: [TranscriptCue]) {
        self.text = text
        let source = text as NSString
        var offset = 0
        spans = cues.compactMap { cue in
            guard !cue.text.isEmpty, offset < source.length else { return nil }
            let range = source.range(of: cue.text, options: .literal, range: NSRange(location: offset, length: source.length - offset))
            guard range.location != NSNotFound else { return nil }
            offset = NSMaxRange(range)
            let phrase = cue.text as NSString
            var wordOffset = 0
            let wordRanges = (cue.words ?? []).map { word -> NSRange in
                let found = phrase.range(of: word.text, options: .literal, range: NSRange(location: wordOffset, length: phrase.length - wordOffset))
                if found.location != NSNotFound { wordOffset = NSMaxRange(found) }
                return found
            }
            return Span(cue: cue, range: range, wordRanges: wordRanges)
        }
    }

    var cues: [TranscriptCue] {
        let source = text as NSString
        return spans.compactMap { span in
            var cue = span.cue
            cue.text = source.substring(with: span.range).trimmingCharacters(in: .whitespacesAndNewlines)
            return cue.text.isEmpty ? nil : cue
        }
    }

    func activeRange(at position: Double) -> NSRange? {
        // Cues are chronological. Playback ticks do not scan or rebuild the full document.
        var lower = 0, upper = spans.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if spans[middle].cue.start <= position { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower > 0 else { return nil }
        let span = spans[lower - 1]
        guard position < span.cue.end else { return nil }
        if let words = span.cue.words, !words.isEmpty {
            var first = 0, last = words.count
            while first < last {
                let mid = (first + last) / 2
                if words[mid].start <= position { first = mid + 1 } else { last = mid }
            }
            guard first > 0, position < words[first - 1].end, span.wordRanges.indices.contains(first - 1) else { return nil }
            let relative = span.wordRanges[first - 1]
            return relative.location == NSNotFound ? span.range : NSRange(location: span.range.location + relative.location, length: relative.length)
        }
        return span.range
    }

    mutating func replace(_ range: NSRange, with replacement: String) {
        let source = text as NSString
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= source.length else { return }
        let inserted = (replacement as NSString).length
        let end = NSMaxRange(range), delta = inserted - range.length
        let affected = spans.indices.filter {
            range.length == 0 ? range.location >= spans[$0].range.location && range.location <= NSMaxRange(spans[$0].range)
                : NSIntersectionRange(range, spans[$0].range).length > 0
        }
        let affectedSet = Set(affected)
        // Insertions in whitespace belong to the preceding phrase (or the first phrase).
        let owner = affected.first ?? spans.lastIndex { $0.range.location <= range.location } ?? spans.indices.first
        var mergedEnd: Double?
        for index in spans.indices {
            let old = spans[index].range
            let oldEnd = NSMaxRange(old)
            if affectedSet.contains(index) || (inserted > 0 && index == owner) {
                // Edited wording keeps its phrase boundary, without claiming newly typed words were audio-aligned.
                spans[index].cue.words = nil; spans[index].wordRanges = []
            }
            var start: Int, finish: Int
            if range.length == 0 {
                start = old.location >= end ? old.location + delta : old.location
                finish = oldEnd > end ? oldEnd + delta : oldEnd
            } else {
                start = old.location < range.location ? old.location : old.location >= end ? old.location + delta : range.location + inserted
                finish = oldEnd <= range.location ? oldEnd : oldEnd >= end ? oldEnd + delta : range.location
            }
            if index == owner, inserted > 0 {
                start = min(start, range.location)
                finish = max(finish, range.location + inserted)
            }
            spans[index].range = NSRange(location: start, length: max(0, finish - start))
            if spans[index].range.length == 0, affectedSet.contains(index) {
                mergedEnd = max(mergedEnd ?? 0, spans[index].cue.end)
            }
        }
        if inserted > 0, let owner, let mergedEnd { spans[owner].cue.end = max(spans[owner].cue.end, mergedEnd) }
        text = source.replacingCharacters(in: range, with: replacement)
        spans.removeAll { $0.range.length == 0 }
    }

    /// Reconciles native undo, dictation and marked-text changes if UIKit bypasses shouldChangeText.
    mutating func reconcile(_ value: String) {
        guard value != text else { return }
        let prefix = text.commonPrefix(with: value)
        var oldEnd = text.endIndex, newEnd = value.endIndex
        let oldStart = text.index(text.startIndex, offsetBy: prefix.count)
        let newStart = value.index(value.startIndex, offsetBy: prefix.count)
        while oldEnd > oldStart, newEnd > newStart {
            let oldPrevious = text.index(before: oldEnd), newPrevious = value.index(before: newEnd)
            guard text[oldPrevious] == value[newPrevious] else { break }
            oldEnd = oldPrevious; newEnd = newPrevious
        }
        replace(NSRange(oldStart..<oldEnd, in: text), with: String(value[newStart..<newEnd]))
    }
}


/// Keeps playback following only while the reader has the highlighted line in view.
struct TranscriptScrollFollow {
    private var following = false
    var destination: CGFloat?

    mutating func reset() {
        following = false
        hold()
    }

    mutating func hold() { destination = nil }

    mutating func movement(lineTop: CGFloat, lineBottom: CGFloat, top: CGFloat, bottom: CGFloat, playing: Bool) -> CGFloat? {
        guard lineTop.isFinite, lineBottom.isFinite, lineBottom > lineTop, bottom > top else { return nil }
        if lineBottom <= top {
            reset()
            return nil
        }
        let visible = lineTop < bottom
        if visible { following = true }
        guard following, playing else { return nil }
        let margin = min(72, (bottom - top) * 0.18)
        if lineBottom > bottom - margin { return lineBottom - (bottom - margin * 1.6) }
        return nil
    }

    mutating func nextOffset(from offset: CGFloat) -> CGFloat? {
        guard let destination, abs(destination - offset) > 0.8 else {
            destination = nil
            return nil
        }
        return offset + (destination - offset) / 5
    }
}
