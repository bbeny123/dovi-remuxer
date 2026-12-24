import Foundation

public enum CutAlignmentError: LocalizedError {
    case insufficientCuts, ambiguous
    public var errorDescription: String? {
        switch self {
        case .insufficientCuts: localized("Too few cuts for reliable synchronization. Enter the shift manually.")
        case .ambiguous: localized("Cuts do not indicate an unambiguous shift. Enter the shift manually.")
        }
    }
}

public struct SceneCuts: Sendable, Equatable {
    public let frames: [Int]
    public init(_ frames: [Int]) throws {
        guard frames.allSatisfy({ $0 >= 0 && $0 <= Int.max / 3600 }),
              zip(frames, frames.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw DoviRemuxerError(localized("Cuts must be strictly increasing, non-negative frame numbers without duplicates."))
        }
        self.frames = frames
    }
    public init(txt: String) throws {
        let lines = txt.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        try self.init(lines.map { line in
            guard line.allSatisfy(\.isNumber), let frame = Int(line) else { throw DoviRemuxerError(localized("Invalid frame number: \(line)")) }
            return frame
        })
    }
    public var txt: String { frames.map(String.init).joined(separator: "\n") + (frames.isEmpty ? "" : "\n") }

    package var consecutiveStartCuts: ClosedRange<Int>? {
        let count = frames.indices.prefix { frames[$0] == $0 }.count
        return count > 1 ? 0...(count - 1) : nil
    }

    package func consecutiveEndCuts(lastFrame: Int) -> ClosedRange<Int>? {
        let count = frames.indices.prefix { offset in frames[frames.count - 1 - offset] == lastFrame - offset }.count
        return count > 1 ? (lastFrame - count + 1)...lastFrame : nil
    }

    public static func nominalFPS(_ value: String) throws -> Int {
        let fps = try MediaTime.fps(value)
        if let nominal = [24, 30, 60].first(where: { abs(fps - Double($0) * 1000 / 1001) < 0.01 }) { return nominal }
        guard fps.rounded() == fps, (1...99).contains(fps) else {
            throw DoviRemuxerError(localized("Non-drop-frame EDL requires whole-number FPS (1–99), 23.976, 29.97 or 59.94."))
        }
        return Int(fps)
    }
    public func edl(fps value: String = "", frameCount: Int? = nil) throws -> String {
        let fps = try Self.nominalFPS(value)
        let boundaries: [Int]
        if let frameCount {
            // RPU flags mark scene starts; EDL also needs the exclusive end of the last scene.
            let start = frames.first == 0 ? [] : [0]
            boundaries = try Self(start + frames + [frameCount]).frames
        } else { boundaries = frames }
        guard boundaries.count >= 2 else { throw DoviRemuxerError(localized("EDL requires at least two scene boundaries.")) }
        func timecode(_ frame: Int) -> String {
            let seconds = frame / fps
            return [seconds / 3600, seconds / 60 % 60, seconds % 60, frame % fps].map {
                let part = String($0); return String(repeating: "0", count: max(0, 2 - part.count)) + part
            }.joined(separator: ":")
        }
        var result = "TITLE: Scene Cuts\nFCM: NON-DROP FRAME\n\n"
        for index in 1..<boundaries.count {
            let first = timecode(boundaries[index - 1]), last = timecode(boundaries[index])
            result += String(format: "%04d", index) + "  001      V     C        \(first) \(last) \(first) \(last)  \n"
        }
        return result
    }
    public init(edl: String, fps value: String = "") throws {
        let fps = try Self.nominalFPS(value)
        guard !edl.uppercased().contains("FCM: DROP FRAME") else { throw DoviRemuxerError(localized("Drop-frame EDL is not supported.")) }
        func frame(_ text: Substring) throws -> Int {
            let components = text.split(separator: ":", omittingEmptySubsequences: false)
            let parts = components.compactMap { Int($0) }
            guard components.count == 4, parts.count == 4, parts.allSatisfy({ $0 >= 0 }), parts[0] < Int.max / (3600 * fps) - 1,
                  parts[1] < 60, parts[2] < 60, parts[3] < fps else { throw DoviRemuxerError(localized("Invalid EDL timecode: \(text)")) }
            return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * fps + parts[3]
        }
        var starts: [Int] = [], last: Int?
        for line in edl.components(separatedBy: .newlines) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first, Int(first) != nil else { continue }
            guard fields.count >= 8, fields[2] == "V", fields[3] == "C" else { throw DoviRemuxerError(localized("Only straight video cuts without transitions are supported in EDL.")) }
            let start = try frame(fields[4]), end = try frame(fields[5])
            guard start < end, last == nil || start == last else { throw DoviRemuxerError(localized("EDL source ranges are discontinuous or reversed.")) }
            starts.append(start); last = end
        }
        guard let last else { throw DoviRemuxerError(localized("No cuts found in the EDL file.")) }
        try self.init(starts + [last])
    }
    public static func read(_ url: URL, fps: String = "") throws -> SceneCuts {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try url.pathExtension.lowercased() == "edl" ? SceneCuts(edl: text, fps: fps) : SceneCuts(txt: text)
    }

    public struct Alignment: Sendable {
        public let shift: Int
        public let matches: Int
        public let total: Int
        /// Cuts of the shorter list within the range both sources share at this shift.
        let shared: Int
        public let usedFallback: Bool
        public init(shift: Int, matches: Int = 0, total: Int = 0, shared: Int = 0, usedFallback: Bool = false) {
            self.shift = shift; self.matches = matches; self.total = total; self.shared = shared; self.usedFallback = usedFallback
        }
        /// Small differences in cut detection are expected.
        public var warning: String? {
            guard matches * 10 < shared * 9 else { return nil }
            return localized("Only \(matches) of \(shared) cuts match. Base and Donor may be different versions.")
        }
        public var description: String {
            let base = max(1000, -shift)
            return localized("Base \(base) = Donor \(base + shift) · shift \(shift >= 0 ? "+" : "")\(shift) · cuts \(matches)/\(total)")
        }
    }
    /// Candidate shifts come from cuts, never from the difference in file lengths.
    public func alignment(donor: SceneCuts, allowZeroFallback: Bool = false) throws -> Alignment {
        do { return try strictAlignment(donor: donor) }
        catch let error as CutAlignmentError {
            guard allowZeroFallback else { throw error }
            return Alignment(shift: 0, total: min(frames.count, donor.frames.count), usedFallback: true)
        }
    }
    private func strictAlignment(donor: SceneCuts) throws -> Alignment {
        let total = min(frames.count, donor.frames.count)
        guard total >= 3 else { throw CutAlignmentError.insufficientCuts }
        var votes: [Int: Int] = [:]
        for base in frames.prefix(100) {
            for other in donor.frames.prefix(100) { votes[other - base, default: 0] += 1 }
        }
        let candidates = votes.sorted { $0.value == $1.value ? abs($0.key) < abs($1.key) : $0.value > $1.value }.prefix(64)
        let donorSet = Set(donor.frames)
        var scored: [(shift: Int, matches: Int)] = []
        for candidate in candidates {
            var matches = 0
            for frame in frames where donorSet.contains(frame + candidate.key) { matches += 1 }
            scored.append((candidate.key, matches))
        }
        scored.sort { $0.matches == $1.matches ? abs($0.shift) < abs($1.shift) : $0.matches > $1.matches }
        guard let best = scored.first, best.matches >= max(3, (total + 1) / 2),
              scored.dropFirst().first?.matches != best.matches else {
            throw CutAlignmentError.ambiguous
        }
        // Skip an intro or ending present in only one source, including a short Donor sample.
        let first = max(frames[0], donor.frames[0] - best.shift), last = min(frames.last!, donor.frames.last! - best.shift)
        let shared = min(frames.count { (first...last).contains($0) }, donor.frames.count { (first...last).contains($0 - best.shift) })
        return Alignment(shift: best.shift, matches: best.matches, total: total, shared: shared)
    }
    public static func commonRange(baseFrames: Int, donorFrames: Int, shift: Int, trim: Int) throws -> ClosedRange<Int> {
        try commonRange(baseFrames: baseFrames, donorFrames: donorFrames, shift: shift, trimStart: trim, trimEnd: trim)
    }
    public static func commonRange(baseFrames: Int, donorFrames: Int, shift: Int, trimStart: Int, trimEnd: Int) throws -> ClosedRange<Int> {
        guard baseFrames > 0, baseFrames < Int.max / 4, donorFrames > 0, donorFrames < Int.max / 4,
              trimStart >= 0, trimStart < Int.max / 4, trimEnd >= 0, trimEnd < Int.max / 4,
              shift > -baseFrames, shift < donorFrames else { throw DoviRemuxerError(localized("Invalid shared frame range.")) }
        let start = max(0, -shift) + trimStart, end = min(baseFrames - 1, donorFrames - 1 - shift) - trimEnd
        guard start <= end else { throw DoviRemuxerError(localized("No overlapping frames after trimming \(trimStart) from the start and \(trimEnd) from the end. Reduce trimming.")) }
        return start...end
    }
}

extension RPUService {
    /// Finds the Donor shift and reports a partial match.
    package func alignment(_ base: SceneCuts, donor rpu: URL, of donor: URL, runner: ToolRunner, log: @escaping LogSink) throws -> SceneCuts.Alignment {
        let result = try base.alignment(donor: cuts(rpu, runner: runner, log: log))
        if let warning = result.warning {
            log(LogEvent(job: donor.lastPathComponent, stage: "Auto shift", source: donor, level: .warning, message: warning))
        }
        return result
    }
}
