import Foundation
import CryptoKit

public enum RPUPlot: String, CaseIterable, Sendable {
    case l1, l2, l8, saturation = "l8-saturation", hue = "l8-hue"
    public static let targetNits = [100, 300, 600, 1000, 2000, 4000]
    public var title: String {
        switch self { case .l1: localized("L1 Brightness"); case .l2: localized("L2 Trims"); case .l8: localized("L8 Trims"); case .saturation: localized("L8 Saturation"); case .hue: localized("L8 Hue") }
    }
}

extension RPUService {
    public func cuts(_ rpu: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> SceneCuts {
        try readExport(rpu, type: .cuts, runner: runner, log: log) { try SceneCuts.read($0) }
    }

    public func edit(_ rpu: URL, json: Data, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        let file = try editedFile(rpu, json: json, runner: runner, log: log)
        return URL(fileURLWithPath: file.path)
    }
    func editedFile(_ rpu: URL, json: Data, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> FileStamp {
        try Self.withOperationLock(Self.editLock, runner: runner) { try editLocked(rpu, json: json, runner: runner, log: log) }
    }

    private func editLocked(_ rpu: URL, json: Data, runner: ToolRunner, log: @escaping LogSink) throws -> FileStamp {
        try runner.checkCancellation()
        guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw DoviRemuxerError(localized("dovi_tool configuration must be a JSON object.")) }
        let canonical = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let inputs = try [rpu] + [EditorJSON.sourceRPU(in: object)].compactMap { $0 }
        let settings = String(decoding: canonical, as: UTF8.self) + (try inputs.map { try FileStamp($0).key }.joined(separator: "|"))
        let workspace = try analysisWorkspace(rpu, kind: "edit", runner: runner, log: log)
        let output = workspace.artifact("RPU", settings: settings, extension: "bin")
        var edited = false
        let produced = try workspace.stage("RPU edit", logStage: LogStage.rpuEditing, inputs: inputs, settings: settings, outputs: [output]) { files in
            let config = workspace.artifact("editor", settings: settings, extension: "json")
            try canonical.write(to: config, options: .atomic)
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["editor", "-i", rpu.path, "-j", config.path, "-o", files[0].path]), job: rpu.lastPathComponent, stage: LogStage.rpuEditing, source: rpu, log: log)
            _ = try self.summary(files[0], runner: runner, log: log)
            edited = true
        }[0]
        let result = URL(fileURLWithPath: produced.path)
        try workspace.withInputs([produced]) {
            if edited { _ = try summary(result, runner: runner, log: log) }
        }
        return produced
    }

    /// Base frame N corresponds to donor frame N + shift. Only missing edge metadata is padded.
    public func sync(_ donor: URL, baseFrames: Int, shift: Int, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        let count = try summary(donor, runner: runner, log: log).frames
        return try sync(donor, donorFrames: count, baseFrames: baseFrames, shift: shift, runner: runner, log: log)
    }

    func sync(_ donor: URL, donorFrames count: Int, baseFrames: Int, shift: Int, runner: ToolRunner, log: @escaping LogSink) throws -> URL {
        let common = try SceneCuts.commonRange(baseFrames: baseFrames, donorFrames: count, shift: shift, trim: 0)
        let first = common.lowerBound + shift, last = common.upperBound + shift
        var output = donor, remove: [String] = []
        if first > 0 { remove.append("0-\(first - 1)") }
        if last < count - 1 { remove.append("\(last + 1)-\(count - 1)") }
        func apply(_ value: [String: Any]) throws {
            output = try edit(output, json: JSONSerialization.data(withJSONObject: value), runner: runner, log: log)
        }
        // dovi_tool removes frames first, then duplicates against the remaining range.
        let length = common.count
        let suffix = baseFrames - common.upperBound - 1
        let donorCuts = try length < baseFrames ? cuts(donor, runner: runner, log: log).frames : []
        var duplicate: [[String: Int]] = []
        var cuts: [String: Bool] = [:]
        if common.lowerBound > 0 {
            duplicate.append(["source": 0, "offset": 0, "length": common.lowerBound])
            // Keep the original first-frame flag at zero, without repeating it after padding.
            if donorCuts.contains(first) { cuts["1-\(common.lowerBound)"] = false }
        }
        if suffix > 0 {
            duplicate.append(["source": length - 1, "offset": length, "length": suffix])
            if donorCuts.contains(last) { cuts["\(common.upperBound + 1)-\(baseFrames - 1)"] = false }
        }
        var resizing: [String: Any] = [:]
        if !remove.isEmpty { resizing["remove"] = remove }
        if !duplicate.isEmpty { resizing["duplicate"] = duplicate }
        if !resizing.isEmpty { try apply(resizing) }
        // dovi_tool edits flags before duplicating, so clear the added cuts in a separate pass.
        if !cuts.isEmpty { try apply(["scene_cuts": cuts]) }
        guard try summary(output, runner: runner, log: log).frames == baseFrames else { throw DoviRemuxerError(localized("Synchronization did not produce the required RPU frame count.")) }
        return output
    }

    public func normalized(_ rpu: URL, trimStart: Int, trimEnd: Int, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        guard trimStart >= 0, trimEnd >= 0 else { throw DoviRemuxerError(localized("Trim frame counts must not be negative.")) }
        let count = try summary(rpu, runner: runner, log: log).frames
        guard trimStart < count, trimEnd < count - trimStart else {
            throw DoviRemuxerError(localized("RPU has \(count) frames: trimming \(trimStart) from the start and \(trimEnd) from the end would remove the entire range. Reduce trimming or increase the sample."))
        }
        var object: [String: Any] = [
            "active_area": ["presets": [["id": 0, "top": 0, "bottom": 0, "left": 0, "right": 0]], "edits": ["all": 0]],
            "level6": ["min_display_mastering_luminance": 1, "max_display_mastering_luminance": 1000,
                       "max_content_light_level": 1000, "max_frame_average_light_level": 400]
        ]
        var remove: [String] = []
        if trimStart > 0 { remove.append("0-\(trimStart - 1)") }
        if trimEnd > 0 { remove.append("\(count - trimEnd)-\(count - 1)") }
        if !remove.isEmpty { object["remove"] = remove }
        return try edit(rpu, json: JSONSerialization.data(withJSONObject: object), runner: runner, log: log)
    }

    public func plot(_ rpu: URL, type: RPUPlot, target: Int = 100, range: ClosedRange<Int>, runner: ToolRunner,
                     log: @escaping LogSink = { _ in }) throws -> URL {
        let count = try summary(rpu, runner: runner, log: log).frames
        guard range.lowerBound >= 0, range.upperBound < count,
              RPUPlot.targetNits.contains(target) else { throw DoviRemuxerError(localized("Invalid plot range or target.")) }
        let settings = "\(type.rawValue)|\(type == .l1 ? 100 : target)|\(range.lowerBound)|\(range.upperBound)"
        let workspace = try analysisWorkspace(rpu, kind: "plot", runner: runner, log: log)
        let output = workspace.artifact(type.rawValue, settings: settings, extension: "png")
        try workspace.stage("Plot", inputs: [rpu], settings: settings, outputs: [output]) { files in
            var args = ["plot", "-i", rpu.path, "-o", files[0].path, "--plot-type", type.rawValue,
                        "--title", type.title, "--start", String(range.lowerBound), "--end", String(range.upperBound)]
            if type != .l1 { args += ["--target-nits", String(target)] }
            _ = try runner.run(ToolCommand(tools["dovi_tool"], args), job: rpu.lastPathComponent, stage: localized("Plot"), source: rpu, log: log)
        }
        return output
    }

    private func analysisWorkspace(_ rpu: URL, kind: String, runner: ToolRunner, log: @escaping LogSink) throws -> TaskWorkspace {
        try TaskWorkspace(input: rpu, kind: kind, root: temp, runner: runner, log: log)
    }
}

public enum FileChecksum {
    public static func sha256(_ file: URL, checkCancellation: () throws -> Void = {}) throws -> String {
        let stamp = try FileStamp(file)
        guard let stream = InputStream(url: file) else { throw DoviRemuxerError(localized("Cannot open file for checksum: \(file.path)")) }
        stream.open(); defer { stream.close() }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            try checkCancellation()
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw stream.streamError ?? DoviRemuxerError(localized("Checksum read failed.")) }
            if count == 0 { break }
            hash.update(data: Data(buffer.prefix(count)))
        }
        guard try FileStamp(file) == stamp else { throw DoviRemuxerError(localized("File changed while computing checksum.")) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
