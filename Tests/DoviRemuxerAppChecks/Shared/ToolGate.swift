import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

// Gate the real tool until the test has changed the source session or form.
struct ToolGate {
    let wrapper: URL
    let entered: URL
    private let gate: URL
    init(tool: URL, root: URL, pauseAt: Int = 1, includeVersion: Bool = false) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        wrapper = root.appendingPathComponent("tool.py")
        entered = root.appendingPathComponent("entered")
        gate = root.appendingPathComponent("blocked")
        try Data().write(to: gate)
        let paths = String(decoding: try JSONSerialization.data(withJSONObject: [tool.path, gate.path, entered.path], options: .withoutEscapingSlashes), as: UTF8.self)
        try """
        #!/usr/bin/env python3
        import os, sys, time
        from pathlib import Path
        tool, gate, entered = \(paths)
        if (\(includeVersion ? "True" : "False") or sys.argv[1:] != ["-version"]) and Path(gate).exists():
            counter = Path(gate + '.calls')
            count = int(counter.read_text()) + 1 if counter.exists() else 1
            counter.write_text(str(count))
            if count >= \(pauseAt):
                Path(entered).touch()
                while Path(gate).exists():
                    time.sleep(0.02)
        os.execv(tool, [tool, *sys.argv[1:]])
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    }
    func release() { try? FileManager.default.removeItem(at: gate) }
}

extension DoviRemuxerAppChecks {
    @MainActor static func commandCount(_ context: RemuxModel, tool: String? = nil) -> Int {
        context.logs.filter { $0.level == .command && (tool == nil || $0.tool == tool) }.count
    }
    @MainActor static func modelCopy(_ configured: RemuxModel) -> RemuxModel {
        let context = RemuxModel()
        context.configuration = configured.configuration; context.tools = configured.tools
        return context
    }
    @MainActor static func gatedModel(_ configured: RemuxModel, tool: String, root: URL, pauseAt: Int = 1) throws -> (RemuxModel, ToolGate) {
        guard let executable = configured.tools?.paths[tool] else { throw DoviRemuxerError("Missing gated tool") }
        let context = modelCopy(configured), gate = try ToolGate(tool: executable, root: root, pauseAt: pauseAt)
        context.configuration.tools[tool] = gate.wrapper.path
        context.tools = try Tools(configuration: context.configuration)
        return (context, gate)
    }
}
