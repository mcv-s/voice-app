import Foundation

/// One plain-text document with timing ranges kept separately from its presentation.
struct TranscriptDocument {
    private struct Span {
        var cue: TranscriptCue
        var range: NSRange
        var wordRanges: [NSRange]
    }
    private(set) var text: String
    private var spans: [Span] = []
    private struct Mask {
        var original: NSRange
        var visible: NSRange
    }
    private var masks: [Mask] = []
    private var filtered: String?
    var displayedText: String { filtered ?? text }

    init(text: String, cues: [TranscriptCue], filter: Bool = false) {
        self.text = text
        updateCues(cues)
        if filter { setFilter(true) }
    }

    mutating func updateCues(_ cues: [TranscriptCue]) {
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

    // Keep native UTF-16 offsets separate from the untouched text and timing metadata.
    mutating func setFilter(_ enabled: Bool) {
        masks.removeAll(keepingCapacity: true)
        filtered = nil
        guard enabled else { return }
        let original = text as NSString
        var result = "", cursor = 0, shift = 0
        for match in ProfanityFilter.words.matches(in: text, range: NSRange(location: 0, length: original.length)) {
            let visible = NSRange(location: match.range.location + shift, length: ProfanityFilter.mask.utf16.count)
            masks.append(Mask(original: match.range, visible: visible))
            result += original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += ProfanityFilter.mask
            cursor = NSMaxRange(match.range)
            shift += visible.length - match.range.length
        }
        if !masks.isEmpty { filtered = result + original.substring(from: cursor) }
    }

    // Playback only looks up the two boundaries of the current highlight.
    private func visibleOffset(_ offset: Int, end: Bool) -> Int {
        var low = 0, high = masks.count
        while low < high {
            let middle = (low + high) / 2
            if masks[middle].original.location < offset { low = middle + 1 }
            else { high = middle }
        }
        guard low > 0 else { return offset }
        let mask = masks[low - 1]
        let distance = offset - NSMaxRange(mask.original)
        if distance < 0 { return end ? NSMaxRange(mask.visible) : mask.visible.location }
        return NSMaxRange(mask.visible) + distance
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
        guard let raw = originalRange(at: position) else { return nil }
        guard !masks.isEmpty else { return raw }
        let start = visibleOffset(raw.location, end: false)
        return NSRange(location: start, length: visibleOffset(NSMaxRange(raw), end: true) - start)
    }

    private func originalRange(at position: Double) -> NSRange? {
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
        guard let filtered else { replaceOriginal(range, with: replacement); return }
        let visible = filtered as NSString
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= visible.length else { return }

        // Only a direct edit of a mask replaces its underlying word. Unedited masks round-trip.
        var start = range.location, finish = NSMaxRange(range)
        var prefix = "", suffix = ""
        let delta = replacement.utf16.count - range.length
        var shift = 0
        masks = masks.compactMap { mask in
            let left = mask.visible.location, right = NSMaxRange(mask.visible)
            let difference = mask.original.length - mask.visible.length
            if right <= range.location {
                start += difference
                finish += difference
                return mask
            }
            if left >= NSMaxRange(range) {
                var moved = mask
                moved.visible.location += delta
                moved.original.location += delta - shift
                return moved
            }
            if range.location > left {
                prefix = String(repeating: "*", count: range.location - left)
                start = mask.original.location
            }
            if NSMaxRange(range) < right {
                suffix = String(repeating: "*", count: right - NSMaxRange(range))
                finish = NSMaxRange(mask.original)
            } else { finish += difference }
            shift += difference
            return nil
        }
        replaceOriginal(NSRange(location: start, length: finish - start), with: prefix + replacement + suffix)
        self.filtered = masks.isEmpty ? nil : visible.replacingCharacters(in: range, with: replacement)
    }

    private mutating func replaceOriginal(_ range: NSRange, with replacement: String) {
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
        let text = displayedText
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
