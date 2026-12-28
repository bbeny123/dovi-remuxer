import Foundation
import Synchronization

extension RPUService {
    public func inject(_ rpu: URL, into video: URL, output: URL, source: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws {
        guard ![video, rpu].contains(where: { $0.resolvingSymlinksInPath() == output.resolvingSymlinksInPath() }) else {
            throw DoviRemuxerError(localized("RPU injection cannot overwrite an input file."))
        }
        var input = video
        var alias: URL?
        defer { if let alias { try? FileManager.default.removeItem(at: alias) } }
        // dovi_tool detects input type by case-sensitive extension. A link avoids copying raw video.
        if video.pathExtension != "hevc" {
            let folder = try TemporaryStorage.operationDirectory(source, kind: "inject", root: temp)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let link = folder.appendingPathComponent(UUID().uuidString + ".hevc")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: video)
            alias = link; input = link
        }
        // dovi_tool reports success after padding or truncating metadata to fit the video.
        let mismatchedFrames = Mutex(false)
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-r", rpu.path, "-o", output.path, input.path]),
                           job: source.lastPathComponent, stage: "HEVC inject", source: source) { event in
            if event.level == .tool, event.message.hasPrefix("Warning: mismatched lengths.") {
                mismatchedFrames.withLock { $0 = true }
            }
            log(event)
        }
        if mismatchedFrames.withLock({ $0 }) {
            throw DoviRemuxerError(localized("Video and RPU frame counts differ."))
        }
    }

    /// Same result as extracting the video and injecting the edited RPU, in one read. The video must carry its RPU and access unit delimiters.
    func convert(ffmpeg: [String], edits: Data, output: URL, source: URL, discardingEL: Bool, config: URL, runner: ToolRunner, log: @escaping LogSink) throws {
        try edits.write(to: config, options: .atomic)
        let commands = [ToolCommand(tools["ffmpeg"], ffmpeg),
                        ToolCommand(tools["dovi_tool"], ["--edit-config", config.path, "convert"] + (discardingEL ? ["--discard"] : []) + ["-o", output.path, "-"])]
        try RemuxMux.requiringCompleteInputs(log: log) {
            _ = try runner.pipeline(commands, job: source.lastPathComponent, stage: "HEVC inject", source: source, log: $0)
        }
        // convert reports success even when its last write did not fit on the disk.
        guard try DiskCapacity.read(output.deletingLastPathComponent()).available >= 8_000_000 else {
            throw DoviRemuxerError(localized("No space left on the disk: \(output.deletingLastPathComponent().path)"))
        }
    }

    /// inject-rpu adds missing access unit delimiters and convert does not.
    func startsWithDelimiter(_ video: Track, runner: ToolRunner, log: @escaping LogSink) throws -> Bool {
        let frame = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", video.source.path, "-map", "0:\(video.index)",
                                                               "-c:v", "copy", "-frames:v", "1", "-f", "hevc", "pipe:1"]),
                                   job: video.source.lastPathComponent, stage: "HEVC", source: video.source, capture: true, log: log)
        return frame.range(of: Data([0, 0, 1, 0x46])) != nil
    }
}
