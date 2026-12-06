import Foundation
import Synchronization
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkConcurrentProfiles(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("concurrent-profiles")
        let (context, gate) = try gatedAuditContext(configured, tool: "dovi_tool", root: directory)
        defer { gate.release() }
        guard let tools = context.tools else { throw DoviRemuxerError("Missing profile tools") }
        let source = directory.appendingPathComponent(String(repeating: "long", count: 53) + ".hevc")
        guard let originalTools = configured.tools else { throw DoviRemuxerError("Missing fixture tools") }
        try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            let service = RPUService(tools: originalTools, temp: root)
            let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 25, shift: 0, runner: runner)
            _ = try runner.run(ToolCommand(originalTools["dovi_tool"], ["inject-rpu", "-i", root.appendingPathComponent("replacement2.hevc").path,
                "--rpu-in", rpu.path, "-o", source.path]), job: "fixture", stage: "fixture")
        }.value
        let inspector = Inspector(tools: tools, temp: context.configuration.tempURL)
        let commands = Mutex<[String]>([])
        let capture: LogSink = { event in
            if event.level == .command, event.message.contains("extract-rpu") { commands.withLock { $0.append(event.message) } }
        }
        let work: @Sendable () throws -> Track = {
            try inspector.confirmProfile(Track(source: source, index: 0, kind: .video, codec: "hevc"), runner: ToolRunner(timeout: 30), log: capture)
        }
        let first = Task.detached(operation: work), second = Task.detached(operation: work)
        try await waitUntil { commands.withLock { $0.count == 2 } }
        gate.release()
        let results = try await [first.value, second.value]
        try expect(results.allSatisfy { $0.dvProfile != nil && !$0.dvUncertain }
                   && commands.withLock { Set($0).count == 2 },
                   "Concurrent profile reads use independent bounded staging paths, including long source names")
    }

    @MainActor static func checkWatcherRefresh(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("watcher-refresh")
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: directory.appendingPathComponent("Movie.mkv"))
        let watcher = WatcherModel(configuration: context.configuration)
        watcher.folderPath = directory.path; watcher.options.interval = 0.05; watcher.options.timeout = 30
        defer { watcher.stop() }
        watcher.start(context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        watcher.refresh(); gate.release()
        try await waitUntil {
            watcher.files.first?.result != nil && context.logs.filter { $0.level == .command && $0.stage == "Watcher metadata" }.count >= 2
        }
        try expect(watcher.files.first?.error == nil && watcher.files.first?.needsProbe == false,
                   "Refresh during a real probe discards the old publication and retries the unchanged source")
    }
}
