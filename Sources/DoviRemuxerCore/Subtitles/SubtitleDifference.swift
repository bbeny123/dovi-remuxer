import Foundation

public struct SubtitleDifference: Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let left: SRTCue?
        public let right: SRTCue?
        public let different: Bool
        public let leftChanges: [NSRange]
        public let rightChanges: [NSRange]
    }
    public let rows: [Row]
    public let removed: Int
    public let added: Int
    public let comparesOriginal: Bool
    private struct ComparisonUnit: Equatable {
        let value: UInt16
        let markup: Bool
    }
    private static let markup = try? NSRegularExpression(pattern: #"(?i:</?i>)|\{[\\/]an[1-9]\}"#)
    private static func markupOffsets(_ text: String) -> Set<Int> {
        let matches = markup?.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)) ?? []
        return Set(matches.lazy.flatMap { $0.range.location..<NSMaxRange($0.range) })
    }

    public init(left: [SRTCue], right: [SRTCue]?, options: SubtitleCompareOptions) throws {
        comparesOriginal = false
        guard let right else {
            rows = left.map { Row(id: "\($0.id):", left: $0, right: nil, different: false, leftChanges: [], rightChanges: []) }
            removed = 0; added = 0
            return
        }
        let a = left.map { options.text($0.text) }, b = right.map { options.text($0.text) }
        let aligned = TextDifference.compare(a, b)
        rows = try aligned.map { row in
            try Task.checkCancellation()
            let l = row.left.map { left[$0.number - 1] }, r = row.right.map { right[$0.number - 1] }
            return Row(id: "\(l.map { String($0.id) } ?? ""):\(r.map { String($0.id) } ?? "")", left: l, right: r,
                different: row.different,
                leftChanges: l.flatMap { cue in row.left.map { Self.originalRanges($0.changed, normalized: $0.text, original: cue.text, options: options) } } ?? [],
                rightChanges: r.flatMap { cue in row.right.map { Self.originalRanges($0.changed, normalized: $0.text, original: cue.text, options: options) } } ?? [])
        }
        var removed = 0, added = 0
        for row in aligned where row.different {
            let lines = TextDifference.compare(row.left?.text.components(separatedBy: "\n") ?? [], row.right?.text.components(separatedBy: "\n") ?? [])
            removed += lines.filter { $0.different && $0.left != nil }.count
            added += lines.filter { $0.different && $0.right != nil }.count
        }
        self.removed = removed; self.added = added
    }

    public init(edited: [SRTCue], originalText: [Int: String], normalization: SubtitleNormalization) throws {
        comparesOriginal = true
        var options = SubtitleCompareOptions()
        options.ignoreDashes = true
        options.ignoreEllipsis = true
        func equivalentText(_ text: String) -> String {
            options.text(SubtitleNormalization.normalizeItalics(text, style: .line))
        }
        var added = 0, removed = 0
        rows = try edited.map { cue in
            try Task.checkCancellation()
            var original = cue
            if let text = originalText[cue.id] { original.text = normalization.apply(text) }
            // Share the single-column row identity so revealing Original keeps the editor in place.
            let id = "\(cue.id):"
            if cue.text == original.text {
                return Row(id: id, left: cue, right: original, different: false, leftChanges: [], rightChanges: [])
            }
            let previous = equivalentText(original.text), current = equivalentText(cue.text)
            let (before, after) = TextDifference.characterChanges(previous, current)
            if previous != current {
                let oldLines = previous.isEmpty ? [] : previous.components(separatedBy: "\n")
                let newLines = current.isEmpty ? [] : current.components(separatedBy: "\n")
                for line in TextDifference.compare(oldLines, newLines) where line.different {
                    if line.left != nil { removed += 1 }
                    if line.right != nil { added += 1 }
                }
            }
            return Row(id: id, left: cue, right: original, different: previous != current,
                       leftChanges: Self.originalRanges(after, normalized: current, original: cue.text, options: options),
                       rightChanges: Self.originalRanges(before, normalized: previous, original: original.text, options: options))
        }
        self.added = added; self.removed = removed
    }
    // Ignoring markup changes comparison offsets; map highlights back to editable source text.
    private static func originalRanges(_ ranges: [NSRange], normalized: String, original: String, options: SubtitleCompareOptions) -> [NSRange] {
        guard !ranges.isEmpty, normalized != original else { return ranges }
        let replacements = Dictionary(uniqueKeysWithValues: options.punctuationReplacements.map { ($0.source.utf16.first!, Array($0.target.utf16)) })
        let sourceMarkup = markupOffsets(original), normalizedMarkup = markupOffsets(normalized)
        var a: [ComparisonUnit] = [], sourceOffsets: [Int] = []
        for (index, unit) in original.utf16.enumerated() {
            if let replacement = replacements[unit] {
                a.append(contentsOf: replacement.map { ComparisonUnit(value: $0, markup: sourceMarkup.contains(index)) })
                sourceOffsets.append(contentsOf: repeatElement(index, count: replacement.count))
            } else {
                a.append(ComparisonUnit(value: unit, markup: sourceMarkup.contains(index)))
                sourceOffsets.append(index)
            }
        }
        // A tag's "i" must not match an ordinary "i" when ignored tags disappear.
        let b = normalized.utf16.enumerated().map { ComparisonUnit(value: $0.element, markup: normalizedMarkup.contains($0.offset)) }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var offsets = [Int?](repeating: nil, count: b.count), i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) {
                i += 1
            } else if j < b.count, inserted.contains(j) {
                j += 1
            } else if i < a.count, j < b.count {
                offsets[j] = sourceOffsets[i]
                i += 1
                j += 1
            } else {
                break
            }
        }
        var result: [NSRange] = []
        for range in ranges {
            for index in range.location..<min(NSMaxRange(range), offsets.count) {
                guard let offset = offsets[index] else { continue }
                let original = NSRange(location: offset, length: 1)
                if let last = result.last, original.location <= NSMaxRange(last) {
                    result[result.count - 1] = NSUnionRange(last, original)
                } else { result.append(original) }
            }
        }
        return result
    }
}
