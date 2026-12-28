import Foundation
import DoviRemuxerCore
import Synchronization

/// Commands that the checks start in a separate process to interrupt it or to test a restart.
func runHelperCommand(_ arguments: [String]) throws -> Bool {
    switch arguments.dropFirst().first {
    case "--interrupt-stage":
        try interruptStage(input: URL(fileURLWithPath: arguments[2]), root: URL(fileURLWithPath: arguments[3]),
                           output: URL(fileURLWithPath: arguments[4]), grouped: arguments[5] == "true")
    case "--interrupt-dual-track-export":
        try interruptDualTrackExport(root: URL(fileURLWithPath: arguments[2]), input: URL(fileURLWithPath: arguments[3]))
    case "--storage-probe":
        let input = URL(fileURLWithPath: arguments[2]), root = URL(fileURLWithPath: arguments[3])
        let workspace = try TaskWorkspace(input: input, kind: "restart-check", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.stage("once", inputs: [input], outputs: [workspace.folder.appendingPathComponent("once.bin")]) { files in
            try FileManager.default.copyItem(at: input, to: files[0])
        }
        print(workspace.folder.path)
    case "--rpu-summary-probe":
        let input = URL(fileURLWithPath: arguments[2]), root = URL(fileURLWithPath: arguments[3])
        let tools = try Tools(configuration: Configuration())
        let value = try RPUService(tools: tools, temp: root).summary(input, runner: ToolRunner()) { event in
            if event.level == .command { print(event.message) }
        }
        print("Frames: \(value.frames)")
    default:
        return false
    }
    return true
}

/// Collects what a job reports, from any thread.
final class Recorder<Value: Sendable>: Sendable {
    private let recorded = Mutex<[Value]>([])
    var values: [Value] { recorded.withLock { $0 } }
    func append(_ value: Value) { recorded.withLock { $0.append(value) } }
    func removeAll() { recorded.withLock { $0.removeAll() } }
}
extension Recorder<LogEvent> {
    var fullLog: LogSink { { self.append($0) } }
    /// Only commands.
    var log: LogSink { { if $0.level == .command { self.append($0) } } }
}
extension Recorder<String> {
    /// Only the text of commands.
    var log: LogSink { { if $0.level == .command { self.append($0.message) } } }
}

extension ToolRunner {
    /// Builds or reads test media. mkvmerge and mkvpropedit return 1 for warnings.
    @discardableResult func media(_ tool: URL, _ arguments: [String]) throws -> Data {
        try run(ToolCommand(tool, arguments, allowedExitCodes: tool.lastPathComponent.hasPrefix("mkv") ? [0, 1] : [0]),
                job: "Test media", stage: "Fixture", capture: true)
    }
}
func presentationTimes(_ file: URL, stream: String = "V:0", _ tools: Tools, _ runner: ToolRunner) throws -> [Double] {
    let data = try runner.media(tools["ffprobe"], ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path])
    return String(decoding: data, as: UTF8.self).split { $0.isNewline || $0 == "," }.compactMap { Double($0) }.sorted()
}
