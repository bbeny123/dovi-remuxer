import Foundation
import DoviRemuxerCore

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
