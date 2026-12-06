import Foundation

public enum TextDifference {
    public struct Line: Sendable, Equatable {
        public let number: Int
        public let text: String
        public let changed: [NSRange]
    }
    public struct Row: Sendable, Identifiable, Equatable {
        public let id: Int
        public let left: Line?
        public let right: Line?
        let compared: Bool
        public var different: Bool { compared && left?.text != right?.text }
    }
    public static func uncompared(_ left: String, _ right: String) -> [Row] {
        let a = left.components(separatedBy: .newlines), b = right.components(separatedBy: .newlines)
        return (0..<max(a.count, b.count)).map { index in
            Row(id: index,
                left: a.indices.contains(index) ? Line(number: index + 1, text: a[index], changed: []) : nil,
                right: b.indices.contains(index) ? Line(number: index + 1, text: b[index], changed: []) : nil,
                compared: false)
        }
    }
    public static func compare(_ left: String, _ right: String) -> [Row] {
        let a = left.components(separatedBy: .newlines), b = right.components(separatedBy: .newlines)
        return compare(a, b)
    }
    public static func compare(_ a: [String], _ b: [String]) -> [Row] {
        var removed = Set<Int>(), inserted = Set<Int>()
        // A shared heading or trailing newline can bracket entirely different reports.
        // Keep these anchors without asking the diff to search a disjoint interior.
        let prefix = zip(a, b).prefix(while: ==).count
        let suffix = zip(a.dropFirst(prefix).reversed(), b.dropFirst(prefix).reversed()).prefix(while: ==).count
        let middleA = prefix..<(a.count - suffix), middleB = prefix..<(b.count - suffix)
        if Set(a[middleA]).isDisjoint(with: b[middleB]) {
            removed = Set(middleA)
            inserted = Set(middleB)
        } else if Set(a.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).isDisjoint(with: b) {
            removed = Set(a.indices)
            inserted = Set(b.indices)
        } else {
            for change in b.difference(from: a) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
        }
        var result: [Row] = [], i = 0, j = 0
        func append(_ ai: Int?, _ bj: Int?) {
            let old = ai.map { a[$0] }, new = bj.map { b[$0] }
            let spans = characterChanges(old ?? "", new ?? "")
            result.append(Row(id: result.count,
                              left: ai.map { Line(number: $0 + 1, text: a[$0], changed: spans.0) },
                              right: bj.map { Line(number: $0 + 1, text: b[$0], changed: spans.1) }, compared: true))
        }
        while i < a.count || j < b.count {
            if removed.contains(i) || inserted.contains(j) {
                let startA = i, startB = j
                while removed.contains(i) { i += 1 }
                while inserted.contains(j) { j += 1 }
                for (ai, bj) in align(Array(a[startA..<i]), Array(b[startB..<j])) {
                    append(ai.map { startA + $0 }, bj.map { startB + $0 })
                }
            } else {
                append(i < a.count ? i : nil, j < b.count ? j : nil)
                if i < a.count { i += 1 }
                if j < b.count { j += 1 }
            }
        }
        return result
    }
    private static func align(_ a: [String], _ b: [String]) -> [(Int?, Int?)] {
        // Exact-line anchors already split ordinary edits into small runs.
        guard !a.isEmpty, !b.isEmpty, a.count <= 200, b.count <= 200 else {
            return (0..<max(a.count, b.count)).map { ($0 < a.count ? $0 : nil, $0 < b.count ? $0 : nil) }
        }
        // Each line participates in many pairs; tokenize it once for this run.
        let featuresA = a.map(LineFeatures.init), featuresB = b.map(LineFeatures.init)
        let width = b.count + 1
        var costs = [Double](repeating: 0, count: (a.count + 1) * width)
        for i in 0...a.count { costs[i * width] = Double(i) * 0.7 }
        for j in 0...b.count { costs[j] = Double(j) * 0.7 }
        var pairs = [Double](repeating: 0, count: a.count * b.count)
        for i in a.indices {
            for j in b.indices {
                let cost = 1 - 0.7 * similarity(featuresA[i], featuresB[j])
                pairs[i * b.count + j] = cost
                let index = (i + 1) * width + j + 1
                costs[index] = min(costs[index - width] + 0.7, costs[index - 1] + 0.7, costs[index - width - 1] + cost)
            }
        }
        var i = a.count, j = b.count, result: [(Int?, Int?)] = []
        while i > 0 || j > 0 {
            let value = costs[i * width + j]
            if i > 0, j > 0, abs(value - costs[(i - 1) * width + j - 1] - pairs[(i - 1) * b.count + j - 1]) < 0.00001 {
                i -= 1
                j -= 1
                result.append((i, j))
            } else if i > 0, abs(value - costs[(i - 1) * width + j] - 0.7) < 0.00001 {
                i -= 1
                result.append((i, nil))
            } else {
                j -= 1
                result.append((nil, j))
            }
        }
        return result.reversed()
    }
    private struct LineFeatures {
        let text: String
        let characters: [Character]
        let words: Set<String>
        init(_ text: String) {
            self.text = text
            characters = Array(text)
            words = Set(text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        }
    }
    private static func similarity(_ a: LineFeatures, _ b: LineFeatures) -> Double {
        if a.text == b.text { return 1 }
        let ac = a.characters, bc = b.characters, length = max(ac.count, bc.count)
        guard length > 0 else { return 1 }
        let prefix = zip(ac, bc).prefix(while: ==).count
        let suffix = zip(ac.dropFirst(prefix).reversed(), bc.dropFirst(prefix).reversed()).prefix(while: ==).count
        let wordsA = a.words, wordsB = b.words
        let union = wordsA.union(wordsB).count
        return max(Double(prefix + suffix) / Double(length), union == 0 ? 0 : Double(wordsA.intersection(wordsB).count) / Double(union))
    }
    static func characterChanges(_ a: String, _ b: String) -> ([NSRange], [NSRange]) {
        guard a != b else { return ([], []) }
        let ac = Array(a), bc = Array(b)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in bc.difference(from: ac) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        func ranges(_ characters: [Character], _ changes: Set<Int>) -> [NSRange] {
            var result: [NSRange] = [], offset = 0
            for (index, character) in characters.enumerated() {
                let count = String(character).utf16.count
                if changes.contains(index) {
                    if let last = result.last, NSMaxRange(last) == offset { result[result.count - 1].length += count }
                    else { result.append(NSRange(location: offset, length: count)) }
                }
                offset += count
            }
            return result
        }
        return (ranges(ac, removed), ranges(bc, inserted))
    }
}
