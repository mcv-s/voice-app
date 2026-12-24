import Foundation

struct AlignmentToken {
    var bytes: Data
    var start: Double
    var end: Double
    var anchor: Double
    var probability: Double
}

enum SubtitleAlignment {
    /// Token times come from Whisper's audio alignment, never from distributing text over a duration.
    static func words(tokens: [AlignmentToken], samples: [Float], offset: Double, duration: Double) -> [TranscriptWord] {
        words(tokens: tokens, speechRegions: speechRegions(samples), offset: offset, duration: duration)
    }

    static func words(tokens: [AlignmentToken], speechRegions regions: [ClosedRange<Double>],
                      offset: Double, duration: Double) -> [TranscriptWord] {
        var groups: [[AlignmentToken]] = []
        for token in tokens {
            if token.bytes.first == 32 || groups.isEmpty { groups.append([token]) }
            else { groups[groups.count - 1].append(token) }
        }
        var words: [TranscriptWord] = [], anchors: [Double?] = []
        for group in groups {
            let text = String(decoding: group.reduce(into: Data()) { $0.append($1.bytes) }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
                if !words.isEmpty { words[words.count - 1].text += text }
                continue
            }
            let candidates = group.filter { String(decoding: $0.bytes, as: UTF8.self).contains { $0.isLetter || $0.isNumber } }
            let lexical = candidates.isEmpty ? group : candidates
            guard let first = lexical.first, let last = lexical.last else { continue }
            let start = max(0, first.start), end = min(duration, max(last.end, start + 0.01))
            words.append(TranscriptWord(start: start, end: end, text: text, confidence: lexical.map(\.probability).reduce(0, +) / Double(lexical.count)))
            anchors.append(last.anchor.isFinite && last.anchor > 0 && last.anchor <= duration ? last.anchor : nil)
        }
        // This whisper.cpp version exposes the DTW transition at each token's
        // end. Adjacent word boundaries come from those attention transitions;
        // its legacy t0/t1 estimates are only a fallback for a missing anchor.
        for index in words.indices {
            if let end = anchors[index], end > words[index].start {
                words[index].end = end
            }
            if index > 0, let start = anchors[index - 1], start < words[index].end {
                words[index].start = start
            }
        }
        let locations = words.indices.map { anchors[$0] ?? (words[$0].start + words[$0].end) / 2 }
        let assignments = locations.map { anchor in regions.indices.min { distance(anchor, regions[$0]) < distance(anchor, regions[$1]) } }
        for index in words.indices {
            if let regionID = assignments[index], distance(locations[index], regions[regionID]) < 0.25 {
                let region = regions[regionID]
                if index == 0 || assignments[index - 1] != regionID { words[index].start = region.lowerBound }
                else { words[index].start = max(words[index].start, region.lowerBound) }
                if index == words.count - 1 || assignments[index + 1] != regionID { words[index].end = region.upperBound }
                else { words[index].end = min(words[index].end, region.upperBound) }
            }
            words[index].start = max(0, min(duration, words[index].start))
            words[index].end = max(words[index].start + 0.01, min(duration, words[index].end))
        }
        // Resolve coarticulation overlap at its boundary instead of shifting subsequent subtitles late.
        if words.count > 1 {
            for index in 0..<(words.count - 1) where words[index].end > words[index + 1].start {
                let boundary = max(words[index].start + 0.01, min(words[index + 1].end - 0.01, (words[index].end + words[index + 1].start) / 2))
                words[index].end = boundary; words[index + 1].start = boundary
            }
        }
        return words.map { var word = $0; word.start += offset; word.end += offset; return word }
    }
    private static func distance(_ value: Double, _ range: ClosedRange<Double>) -> Double { value < range.lowerBound ? range.lowerBound - value : value > range.upperBound ? value - range.upperBound : 0 }
    static func speechRegions(_ samples: [Float]) -> [ClosedRange<Double>] {
        guard !samples.isEmpty else { return [] }
        let step = 160
        var energy: [Double] = []
        for start in stride(from: 0, to: samples.count, by: step) {
            let end = min(samples.count, start + step)
            let square = samples[start..<end].reduce(0.0) { $0 + Double($1 * $1) }
            energy.append(sqrt(square / Double(end - start)))
        }
        let sorted = energy.sorted(), peak = sorted.last ?? 0, noise = sorted[sorted.count / 10]
        guard peak > 0.0001 else { return [] }
        let threshold = min(peak * 0.15, max(0.0002, noise * 2.5, peak * 0.018))
        var raw: [ClosedRange<Double>] = [], first: Int?
        for index in 0...energy.count {
            let active = index < energy.count && energy[index] >= threshold
            if active, first == nil { first = index }
            if !active, let start = first {
                if index - start >= 2 { raw.append(max(0, Double(start) * 0.01 - 0.015)...min(Double(samples.count) / 16000, Double(index) * 0.01 + 0.02)) }
                first = nil
            }
        }
        var merged: [ClosedRange<Double>] = []
        for region in raw {
            if let last = merged.last, region.lowerBound - last.upperBound < 0.08 { merged[merged.count - 1] = last.lowerBound...region.upperBound }
            else { merged.append(region) }
        }
        return merged
    }
}

enum SubtitleLayout {
    static let charactersPerLine = 42
    static let maximumLines = 2
    static let maximumDuration = 7.0
    static let targetReadingSpeed = 20.0

    static func cues(words: [TranscriptWord]) -> [TranscriptCue] {
        var result: [TranscriptCue] = [], pending: [TranscriptWord] = []
        func append() {
            guard let first = pending.first, let last = pending.last else { return }
            result.append(TranscriptCue(start: first.start, end: last.end, text: wrap(pending.map(\.text)), words: pending)); pending = []
        }
        for word in words where word.end > word.start && !word.text.isEmpty {
            if let first = pending.first, let last = pending.last {
                let proposed = (pending + [word]).map(\.text).joined(separator: " ")
                let lines = wrap((pending + [word]).map(\.text)).split(separator: "\n")
                let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "e.g.", "i.e.", "vs."]
                let sentence = last.text.last.map { ".!?".contains($0) } == true && !abbreviations.contains(last.text.lowercased())
                if word.start - last.end >= 0.45 || word.end - first.start > maximumDuration || proposed.count > charactersPerLine * maximumLines - 1 || lines.count > maximumLines || lines.contains(where: { $0.count > charactersPerLine }) || sentence { append() }
            }
            pending.append(word)
        }
        append(); return result
    }
    static func wrap(_ words: [String]) -> String {
        let text = words.joined(separator: " ")
        guard text.count > charactersPerLine, words.count > 1 else { return text }
        var best: (Int, Int)?
        let avoidEnding: Set<String> = ["a", "an", "the", "and", "or", "to", "of", "in", "for", "with"]
        for index in 1..<words.count {
            let first = words[..<index].joined(separator: " "), second = words[index...].joined(separator: " ")
            guard first.count <= charactersPerLine, second.count <= charactersPerLine else { continue }
            let penalty = abs(first.count - second.count) + (avoidEnding.contains(words[index - 1].lowercased()) ? 20 : 0) + (index == 1 || index == words.count - 1 ? 15 : 0)
            if best == nil || penalty < best!.1 { best = (index, penalty) }
        }
        if let best { return words[..<best.0].joined(separator: " ") + "\n" + words[best.0...].joined(separator: " ") }
        return text
    }
    static func issues(_ cues: [TranscriptCue]) -> [String] {
        var issues: [String] = []
        for (index, cue) in cues.enumerated() {
            let prefix = "Caption \(index + 1): "
            let lines = cue.text.split(separator: "\n", omittingEmptySubsequences: false)
            if cue.end <= cue.start || cue.start < 0 || !cue.start.isFinite || !cue.end.isFinite { issues.append(prefix + "invalid timing") }
            if index > 0 && cue.start < cues[index - 1].end { issues.append(prefix + "overlapping timing") }
            if lines.count > maximumLines || lines.contains(where: { $0.count > charactersPerLine }) { issues.append(prefix + "line length exceeds 42 characters or two lines") }
            if cue.end - cue.start > maximumDuration { issues.append(prefix + "longer than seven seconds") }
            if Double(cue.text.filter { !$0.isNewline }.count) / max(0.01, cue.end - cue.start) > targetReadingSpeed { issues.append(prefix + "fast reading speed") }
            if cue.words?.contains(where: { ($0.confidence ?? 1) < 0.45 }) == true { issues.append(prefix + "uncertain recognized words") }
        }
        return issues
    }
}
