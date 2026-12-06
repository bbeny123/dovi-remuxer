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
}
