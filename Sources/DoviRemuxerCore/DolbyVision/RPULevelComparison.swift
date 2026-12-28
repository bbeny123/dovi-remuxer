import Foundation
import Synchronization

package struct RPUComparisonLevel: Equatable, Sendable {
    package static let numbers = [1, 2, 3, 4, 8, 9, 10, 11]
    fileprivate static let variableLevels = [8, 9, 10]
    package let file: FileStamp
    let digest: String

    package enum Match { case same, different, absent }
    package func match(_ other: Self) -> Match {
        if file.size == 0 && other.file.size == 0 { return .absent }
        return digest == other.digest ? .same : .different
    }

    package var isCurrent: Bool { file.isCurrent }
    package func text() throws -> String {
        try Task.checkCancellation()
        let value = try String(contentsOfFile: file.path, encoding: .utf8)
        try Task.checkCancellation()
        guard isCurrent else { throw DoviRemuxerError(localized("RPU export changed while reading metadata.")) }
        return value
    }

    // Numeric CSV from dovi_tool. A frame can have several display targets.
    private static func key(_ row: Substring, level: Int) -> (Int, Int) {
        let target = level == 2 ? 1 : (level == 8 || level == 10 ? 2 : 0)
        let fields = row.utf8.split(separator: UInt8(ascii: ","), maxSplits: target + 1, omittingEmptySubsequences: false).map(Substring.init)
        guard let first = fields.first, let frame = Int(first) else { return (-1, 0) }
        return (frame, target > 0 && fields.count > target ? Int(fields[target]) ?? 0 : 0)
    }

    // dovi_tool emits flat numeric objects. Longer records append optional columns.
    // Keep file order and avoid building hundreds of thousands of JSON dictionaries.
    static func convertJSON(_ file: URL, runner: ToolRunner) throws {
        let invalid = DoviRemuxerError(localized("Invalid RPU level export."))
        let comma = UInt8(ascii: ","), quote = UInt8(ascii: "\"")
        let data = [UInt8](try Data(contentsOf: file, options: .mappedIfSafe))
        guard data.first == UInt8(ascii: "["), data.last == UInt8(ascii: "]") else { throw invalid }
        var input = data.dropFirst().dropLast()
        var columns: [ArraySlice<UInt8>] = []
        var rows: [(end: Int, width: Int)] = []
        var values: [UInt8] = []
        while !input.isEmpty {
            if rows.count.isMultiple(of: 4096) { try runner.checkCancellation() }
            guard input.first == UInt8(ascii: "{"), let end = input.firstIndex(of: UInt8(ascii: "}")) else { throw invalid }
            let fields = input[..<end].dropFirst().split(separator: comma, omittingEmptySubsequences: false)
            for (i, field) in fields.enumerated() {
                guard let colon = field.firstIndex(of: UInt8(ascii: ":")), field.first == quote, field[..<colon].last == quote else { throw invalid }
                let name = field[..<colon].dropFirst().dropLast()
                if i == columns.count { columns.append(name) }
                guard name.elementsEqual(columns[i]) else { throw invalid }
                let value = field[(colon + 1)...]
                let digits = value.dropFirst(value.first == UInt8(ascii: "-") ? 1 : 0)
                guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }) else { throw invalid }
                if i > 0 { values.append(comma) }
                values.append(contentsOf: value)
            }
            rows.append((values.count, fields.count))
            input = input[(end + 1)...]
            if !input.isEmpty {
                guard input.first == comma, input.count > 1 else { throw invalid }
                input = input.dropFirst()
            }
        }
        try runner.checkCancellation()
        var csv = Data()
        if !columns.isEmpty {
            csv.append(contentsOf: columns.joined(separator: [comma]))
            csv.append(UInt8(ascii: "\n"))
        }
        var start = 0
        for (i, row) in rows.enumerated() {
            if i.isMultiple(of: 4096) { try runner.checkCancellation() }
            csv.append(contentsOf: values[start..<row.end])
            csv.append(contentsOf: repeatElement(comma, count: columns.count - row.width))
            csv.append(UInt8(ascii: "\n"))
            start = row.end
        }
        try csv.write(to: file)
    }

    static func canonicalize(_ file: URL, level: Int, runner: ToolRunner) throws {
        guard [2, 8, 10].contains(level) else { return }
        let text = try String(contentsOf: file, encoding: .utf8)
        var rows = text.utf8.split(separator: UInt8(ascii: "\n")).map(Substring.init)
        var changed = false, start = 0, nextCheck = 0
        while start < rows.count {
            if start >= nextCheck { try runner.checkCancellation(); nextCheck = start + 4096 }
            let frame = rows[start].utf8.prefix { $0 != UInt8(ascii: ",") }
            var end = start + 1
            while end < rows.count && rows[end].utf8.prefix(while: { $0 != UInt8(ascii: ",") }).elementsEqual(frame) { end += 1 }
            if end > start + 1 && (start + 1..<end).contains(where: {
                key(rows[$0 - 1], level: level) > key(rows[$0], level: level)
            }) {
                rows[start..<end].sort { key($0, level: level) < key($1, level: level) }
                changed = true
            }
            start = end
        }
        if changed { try (rows.joined(separator: "\n") + "\n").write(to: file, atomically: false, encoding: .utf8) }
    }

    // Keep only line positions until a page is displayed. A missing target must not shift later frames.
    package struct Index: Sendable {
        private let left: [Substring], right: [Substring]
        private var pairs: [(Int, Int)] = []
        private var differences: [Int] = []
        private var blocks: [Int] = [], filteredBlocks: [Int] = []
        package private(set) var added = 0, removed = 0

        package init(_ a: String, _ b: String, level: Int) throws {
            // Optional columns in one export must not flag unchanged short records in the other.
            func lines(_ text: String) throws -> [Substring] {
                var rows = text.utf8.split(separator: UInt8(ascii: "\n")).map(Substring.init)
                if variableLevels.contains(level) {
                    for i in rows.indices {
                        if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                        while rows[i].last == "," { rows[i].removeLast() }
                    }
                }
                return rows
            }
            left = try lines(a)
            try Task.checkCancellation()
            right = try lines(b)
            pairs.reserveCapacity(max(left.count, right.count))
            var i = 0, j = 0
            while i < left.count || j < right.count {
                if pairs.count.isMultiple(of: 1024) { try Task.checkCancellation() }
                if i < left.count, j < right.count, left[i] == right[j] {
                    pairs.append((i, j))
                    i += 1; j += 1
                    continue
                }
                let x = i < left.count ? key(left[i], level: level) : (Int.max, 0)
                let y = j < right.count ? key(right[j], level: level) : (Int.max, 0)
                if differences.last != pairs.count - 1 {
                    blocks.append(pairs.count)
                    filteredBlocks.append(differences.count)
                }
                differences.append(pairs.count)
                pairs.append((x <= y ? i : -1, y <= x ? j : -1))
                if x <= y { i += 1; removed += 1 }
                if y <= x { j += 1; added += 1 }
            }
        }

        package func count(differencesOnly: Bool) -> Int { differencesOnly ? differences.count : pairs.count }

        package func targets(byLine: Bool, differencesOnly: Bool) -> [Int] {
            if byLine { return differencesOnly ? Array(differences.indices) : differences }
            return differencesOnly ? filteredBlocks : blocks
        }

        package func changedPage(from start: Int, size: Int, forward: Bool) -> Int? {
            // Search changed rows, since a single block can span several pages.
            let boundary = forward ? start + size : start
            var low = 0, high = differences.count
            while low < high {
                let mid = (low + high) / 2
                if differences[mid] < boundary { low = mid + 1 } else { high = mid }
            }
            let position = forward ? low : low - 1
            guard differences.indices.contains(position) else { return nil }
            return differences[position] / size * size
        }

        package func rows(_ range: Range<Int>, differencesOnly: Bool) -> [TextDifference.Row] {
            range.map { position in
                let id = differencesOnly ? differences[position] : position
                let (i, j) = pairs[id]
                let a = i >= 0 ? String(left[i]) : nil
                let b = j >= 0 ? String(right[j]) : nil
                let changes: ([NSRange], [NSRange])
                if let a, let b, a != b { changes = TextDifference.characterChanges(a, b) }
                else { changes = ([], []) }
                return .init(id: id,
                             left: a.map { .init(number: i + 1, text: $0, changed: changes.0) },
                             right: b.map { .init(number: j + 1, text: $0, changed: changes.1) }, compared: true)
            }
        }
    }
}

extension RPUService {
    package func comparisonLevels(_ input: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> [Int: RPUComparisonLevel] {
        let levels = RPUComparisonLevel.numbers
        let files = try Self.withOperationLock(Self.exportLock, runner: runner) {
            let workspace = try TaskWorkspace(input: input, kind: "levels", root: temp, runner: runner, log: log)
            let outputs = levels.map { workspace.folder.appendingPathComponent("L\($0).csv") }
            return try workspace.stageFiles("RPU levels", logStage: LogStage.metadata, inputs: [input], outputs: outputs) { indices, staging in
                let files = zip(indices, staging).map { (level: levels[$0], file: $1) }
                func export(_ files: [(level: Int, file: URL)], as format: String, sink: @escaping LogSink) throws {
                    guard !files.isEmpty else { return }
                    var args = ["export", "-i", input.path, "-f", format]
                    for (level, file) in files { args += ["-l", "level\(level)=\(file.lastPathComponent)"] }
                    let command = ToolCommand(tools["dovi_tool"], args, workingDirectory: workspace.folder)
                    _ = try runner.run(command, job: input.lastPathComponent, stage: LogStage.metadata, source: input, log: sink)
                }
                let variableWidth = Mutex(false)
                do {
                    try export(files, as: "csv") { event in
                        if event.level == .tool, event.message.contains("CSV error: found record with") {
                            variableWidth.withLock { $0 = true }
                            return
                        }
                        log(event)
                    }
                } catch is ToolFailure where variableWidth.withLock({ $0 }) {
                    log(LogEvent(job: input.lastPathComponent, stage: LogStage.metadata, source: input, level: .stage,
                                 message: localized("Variable column count in RPU levels. Retrying with JSON for variable-width levels.")))
                    // A failed batch may have left any of the staging files incomplete.
                    let variable = files.filter { RPUComparisonLevel.variableLevels.contains($0.level) }
                    try export(files.filter { !RPUComparisonLevel.variableLevels.contains($0.level) }, as: "csv", sink: log)
                    try export(variable, as: "json", sink: log)
                    for item in variable { try RPUComparisonLevel.convertJSON(item.file, runner: runner) }
                }
                for (level, file) in files { try RPUComparisonLevel.canonicalize(file, level: level, runner: runner) }
            }
        }
        var result: [Int: RPUComparisonLevel] = [:]
        for (number, file) in zip(levels, files) {
            try runner.checkCancellation()
            let digest = try checksum(file.url, runner: runner)
            result[number] = RPUComparisonLevel(file: file, digest: digest)
        }
        return result
    }
}
