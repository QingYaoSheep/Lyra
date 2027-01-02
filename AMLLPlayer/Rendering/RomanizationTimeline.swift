import Foundation

extension RomanizationToken {
    /// The overlay and the independent row must use the same UTF-16 boundaries.
    var pronunciationRanges: [NSRange] {
        romanized.split(whereSeparator: \.isWhitespace).map { NSRange($0.startIndex..<$0.endIndex, in: romanized) }
    }
}

extension RomanizationTTMLTrack.Cue {
    /// Build a display copy once per document. Never write estimated times into
    /// the source document, the generated TTML, or the persistent lyric cache.
    func forPlayback(source: LyricLine) -> Self {
        guard !tokens.isEmpty, line.end.isFinite, line.start.isFinite, line.end > line.start else { return self }
        var result = self
        var parts: [String] = []
        var fallback: [LyricWord?] = []
        let sourceText = source.words.map(\.text).joined()
        let canAlign = source.precision == .word &&
            sourceText.filter { !$0.isWhitespace } == source.text.filter { !$0.isWhitespace }
        var owners: [Int] = []
        if canAlign {
            for (index, word) in source.words.enumerated() {
                for character in word.text where !character.isWhitespace { owners.append(index) }
            }
        }
        var offset = 0
        let coversSource = tokens.map(\.sourceText).joined().filter { !$0.isWhitespace }
            == source.text.filter { !$0.isWhitespace }
        for token in tokens {
            let syllables = token.romanized.split(whereSeparator: \.isWhitespace).map(String.init)
            let characters = token.sourceText.filter { !$0.isWhitespace }
            let end = offset + characters.count
            let indexes = coversSource && end <= owners.count
                ? Array(owners[offset..<end]) : token.sourceNodeIndexes
            offset = end
            let nodes = indexes.compactMap { source.words.indices.contains($0) ? source.words[$0] : nil }
            parts.append(contentsOf: syllables)
            if nodes.count == syllables.count {
                fallback.append(contentsOf: nodes.map { Optional($0) })
            } else {
                let interval: LyricWord?
                if let first = nodes.first, let last = nodes.last {
                    interval = LyricWord(text: token.romanized, start: first.start, end: last.end)
                } else { interval = nil }
                fallback.append(contentsOf: repeatElement(interval, count: syllables.count))
            }
        }
        guard !parts.isEmpty, parts == line.text.split(whereSeparator: \.isWhitespace).map(String.init) else { return self }
        func valid(_ word: LyricWord) -> Bool {
            word.start.isFinite && word.end.isFinite && word.end > word.start
        }
        // A grouped TTML span can contain multiple Hangul syllables. Retain
        // finer source boundaries only when they describe the very same span.
        var times: [LyricWord?] = fallback.map { candidate in
            guard let candidate, valid(candidate) else { return nil }
            return candidate
        }
        var next = 0
        for word in line.words {
            let text = word.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !text.isEmpty, next < parts.count,
                  let first = parts[next...].indices.first(where: { parts[$0...].starts(with: text) }) else { continue }
            next = first + text.count
            guard valid(word) else { continue }
            if text.count > 1, let a = times[first], let b = times[next - 1],
               abs(a.start - word.start) < 0.000001, abs(b.end - word.end) < 0.000001,
               times[first..<next].allSatisfy({ $0 != nil }) { continue }
            for i in first..<next { times[i] = word }
        }

        // Only distribute an unanchored gap or a single shared provider span.
        // Equal times are common when a provider times an entire phrase.
        var words: [LyricWord] = []
        var i = 0
        while i < parts.count {
            var j = i + 1
            while j < parts.count, times[j]?.start == times[i]?.start, times[j]?.end == times[i]?.end { j += 1 }
            let start = times[i]?.start ?? words.last?.end ?? line.start
            let end = times[i]?.end ?? (j < times.count ? times[j]?.start : nil) ?? line.end
            // A missing punctuation node between contiguous anchors has no
            // free time. Attach it to its neighbor without shifting that anchor.
            let shared: LyricWord? = end <= start ? (words.last ?? (j < times.count ? times[j] : nil)) : nil
            let lower = shared?.start ?? start
            let upper = shared?.end ?? end
            guard upper > lower else { return self }
            let step = (upper - lower) / Double(j - i)
            for k in i..<j {
                words.append(.init(text: parts[k] + (k + 1 < parts.count ? " " : ""),
                                   start: lower + step * Double(k - i),
                                   end: k + 1 == j ? upper : lower + step * Double(k + 1 - i)))
            }
            i = j
        }
        result.line.words = words
        result.line.precision = .word
        result.line.isBackground = source.isBackground
        result.line.ttmlParagraph = source.ttmlParagraph
        result.line.ttmlVoice = source.ttmlVoice
        return result
    }
}
