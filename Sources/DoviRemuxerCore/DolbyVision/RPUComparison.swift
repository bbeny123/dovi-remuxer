import Foundation

public enum RPUInjectPreset: String, Codable, CaseIterable, Sendable {
    case cm40 = "CM 4.0", cm29 = "CM 2.9", custom = "Custom"

    public func levels(l4: Bool, custom: String) throws -> [Int] {
        if self != .custom { return (self == .cm40 ? [1, 2, 3, 8, 9, 10] : [1, 2]) + (l4 ? [4] : []) }
        let parts = custom.split(whereSeparator: { $0 == "," || $0.isWhitespace })
        let levels = parts.compactMap { Int($0) }
        guard levels.count == parts.count else { throw DoviRemuxerError(localized("Levels must be comma-separated numbers.")) }
        _ = try Self.transferred(levels)
        return levels
    }

    /// L5 and L6 are normalized, never transferred.
    static func transferred(_ levels: [Int]) throws -> [Int] {
        let transferred = Set(levels).subtracting([5, 6])
        guard !transferred.isEmpty, transferred.isSubset(of: HybridOptions.transferableLevels) else {
            throw DoviRemuxerError(localized("Choose valid injection levels. L5/L6 are normalized and excluded from transfer."))
        }
        return transferred.sorted()
    }

    public var title: String {
        switch self {
        case .cm40: localized("CM 4.0")
        case .cm29: localized("CM 2.9")
        case .custom: localized("Custom")
        }
    }
}

public struct RPUComparisonInput: Sendable {
    public let url: URL
    /// nil means automatic cut alignment; the first input is always the reference at shift zero.
    public let shift: Int?
    public let inject: Bool
    public init(_ url: URL, shift: Int? = nil, inject: Bool = false) { self.url = url; self.shift = shift; self.inject = inject }
}
public struct RPUComparisonItem: Sendable, Identifiable {
    public var id: URL { source }
    public let source: URL
    public let original: URL
    public let normalized: URL
    public let sourceStamp: FileStamp
    public let originalStamp: FileStamp
    public let normalizedStamp: FileStamp
    let baseDependencies: [FileStamp]
    public var isCurrent: Bool {
        (try? FileStamp(source)) == sourceStamp && (try? FileStamp(original)) == originalStamp
            && (try? FileStamp(normalized)) == normalizedStamp
            && baseDependencies.allSatisfy { (try? FileStamp(URL(fileURLWithPath: $0.path))) == $0 }
    }
    public let shift: Int
    public let frames: Int
    public let checksum: String
    public let injected: Bool
    public let shiftFallback: Bool
    package let shiftWarning: String?
}

extension RPUService {
    public func originalComparison(_ inputs: [URL], sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS,
                                   outputDirectory: URL? = nil, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> [RPUComparisonItem] {
        let leases = try inputs.map { try TemporarySourceLease(input: $0, root: temp, createDirectory: false) }
        defer { withExtendedLifetime(leases) {} }
        let sources = try inputs.map(FileStamp.init)
        let result = try zip(inputs, sources).map { source, sourceStamp in
            let stamp = try extractedFile(source, sampleSeconds: sampleSeconds, fps: fps, outputDirectory: outputDirectory,
                                          allowExtraction: false, runner: runner, log: log)
            let file = URL(fileURLWithPath: stamp.path)
            let frames = try summary(file, runner: runner, log: log).frames
            let checksum = try checksum(file, runner: runner)
            guard try FileStamp(file) == stamp, try FileStamp(source) == sourceStamp else { throw DoviRemuxerError(localized("RPU changed during comparison.")) }
            return RPUComparisonItem(source: source, original: file, normalized: file, sourceStamp: sourceStamp, originalStamp: stamp, normalizedStamp: stamp, baseDependencies: [],
                                     shift: 0, frames: frames, checksum: checksum, injected: false, shiftFallback: false, shiftWarning: nil)
        }
        guard result.allSatisfy(\.isCurrent) else { throw DoviRemuxerError(localized("RPU changed during comparison.")) }
        return result
    }

    public func compare(_ inputs: [RPUComparisonInput], sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS,
                        trimStart: Int = 100, trimEnd: Int = 100, allowZeroShiftFallback: Bool = false, levels: [Int] = [1, 2, 3, 8, 9, 10],
                        allowExtraction: Bool = true, outputDirectory: URL? = nil, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> [RPUComparisonItem] {
        let leases = try inputs.map { try TemporarySourceLease(input: $0.url, root: temp, createDirectory: false) }
        defer { withExtendedLifetime(leases) {} }
        guard !inputs.isEmpty else { throw DoviRemuxerError(localized("Choose an RPU source.")) }
        guard trimStart >= 0, trimEnd >= 0 else { throw DoviRemuxerError(localized("Trim frame counts must not be negative.")) }
        let transferLevels = try inputs.dropFirst().contains(where: \.inject) ? RPUInjectPreset.transferred(levels) : []
        var result: [RPUComparisonItem] = [], baseCuts: SceneCuts?
        let sources = try inputs.map { try FileStamp($0.url) }
        let files = try inputs.map { input in
            let stamp = try extractedFile(input.url, sampleSeconds: sampleSeconds, fps: fps, outputDirectory: outputDirectory,
                                          allowExtraction: allowExtraction, runner: runner, log: log)
            return (URL(fileURLWithPath: stamp.path), stamp)
        }
        for (index, input) in inputs.enumerated() {
            try runner.checkCancellation()
            let sourceStamp = sources[index], (rpu, originalStamp) = files[index]
            let info = try summary(rpu, runner: runner, log: log)
            let shift: Int
            var shiftFallback = false, shiftWarning: String?
            let frames: Int
            var normalizedRPU: URL
            if let base = result.first {
                frames = try summary(base.original, runner: runner, log: log).frames
                if let manual = input.shift { shift = manual }
                else if rpu == base.original { shift = 0 }
                else {
                    if baseCuts == nil { baseCuts = try cuts(base.original, runner: runner, log: log) }
                    let result = try baseCuts!.alignment(donor: cuts(rpu, runner: runner, log: log), allowZeroFallback: allowZeroShiftFallback)
                    shift = result.shift; shiftFallback = result.usedFallback; shiftWarning = result.warning
                    if shiftFallback {
                        log(LogEvent(job: input.url.lastPathComponent, stage: "Auto shift", source: input.url, level: .warning,
                                     message: localized("Could not determine shift — using 0 (fallback).")))
                    }
                }
                let overlap = try SceneCuts.commonRange(baseFrames: frames, donorFrames: info.frames, shift: shift, trim: 0)
                let lastRetained = frames - trimEnd - 1
                // Leading padding also clears the first real donor cut. Skip sync only if that frame is trimmed away.
                if lastRetained <= overlap.upperBound, overlap.lowerBound == 0 || trimStart > overlap.lowerBound {
                    normalizedRPU = try normalized(rpu, trimStart: trimStart + shift, trimEnd: info.frames - 1 - (lastRetained + shift),
                                                   runner: runner, log: log)
                } else {
                    let aligned = try sync(rpu, baseFrames: frames, shift: shift, runner: runner, log: log)
                    normalizedRPU = try normalized(aligned, trimStart: trimStart, trimEnd: trimEnd, runner: runner, log: log)
                }
            } else {
                shift = 0; frames = info.frames
                normalizedRPU = try normalized(rpu, trimStart: trimStart, trimEnd: trimEnd, runner: runner, log: log)
            }
            let injected = input.inject && !result.isEmpty
            if injected, let base = result.first {
                let config: [String: Any] = ["source_rpu": normalizedRPU.path, "rpu_levels": transferLevels,
                    "allow_cmv4_transfer": !Set(transferLevels).isDisjoint(with: [3, 8, 9, 10, 11, 254])]
                normalizedRPU = try edit(base.normalized, json: JSONSerialization.data(withJSONObject: config), runner: runner, log: log)
                log(LogEvent(job: input.url.lastPathComponent, stage: "Inject levels", source: input.url, level: .stage,
                             message: "\(transferLevels.map(String.init).joined(separator: ",")) → \(base.source.lastPathComponent)"))
            }
            let stamp = try FileStamp(normalizedRPU)
            let checksum = try checksum(normalizedRPU, runner: runner)
            guard try FileStamp(normalizedRPU) == stamp, try FileStamp(input.url) == sourceStamp, try FileStamp(rpu) == originalStamp else { throw DoviRemuxerError(localized("RPU changed during comparison.")) }
            let dependencies = result.first.map { [$0.sourceStamp, $0.originalStamp] + (injected ? [$0.normalizedStamp] : []) } ?? []
            result.append(RPUComparisonItem(source: input.url, original: rpu, normalized: normalizedRPU, sourceStamp: sourceStamp, originalStamp: originalStamp, normalizedStamp: stamp, baseDependencies: dependencies,
                shift: shift, frames: frames - trimStart - trimEnd, checksum: checksum, injected: injected, shiftFallback: shiftFallback, shiftWarning: shiftWarning))
            log(LogEvent(job: input.url.lastPathComponent, stage: "Checksum", source: input.url, level: .success,
                         message: "shift \(shift >= 0 ? "+" : "")\(shift) · SHA256 \(checksum)"))
        }
        guard result.allSatisfy(\.isCurrent) else { throw DoviRemuxerError(localized("RPU changed during comparison.")) }
        return result
    }
}
