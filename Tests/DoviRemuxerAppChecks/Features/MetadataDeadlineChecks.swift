import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkMetadataBatchDeadlines(context configured: RemuxModel, root: URL) async throws {
        try await concurrently(["Export", "Hybrid", "Info"]) { workspace in
            let folder = root.appendingPathComponent("metadata-deadline-" + workspace)
            let (context, gate) = try gatedModel(configured, tool: "mediainfo", root: folder)
            defer { gate.release() }
            let a = folder.appendingPathComponent("First.hevc"), b = folder.appendingPathComponent("Second.hevc")
            for url in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: url) }
            // The first source reaches its final metadata read near the old deadline.
            // The second source still needs a normal, independent budget.
            let filename = String(decoding: try JSONSerialization.data(withJSONObject: [b.path]), as: UTF8.self)
            var script = try String(contentsOf: gate.wrapper, encoding: .utf8)
            script = script.replacingOccurrences(of: "os.execv(tool, [tool, *sys.argv[1:]])",
                with: "if sys.argv[-1] == \(filename)[0]:\n    time.sleep(2.2)\nos.execv(tool, [tool, *sys.argv[1:]])")
            try script.write(to: gate.wrapper, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
            context.session.add([a, b])
            let exports = ExportModel(configuration: context.configuration)
            let hybrid = HybridModel(configuration: context.configuration)
            let info = InfoModel(configuration: context.configuration), queue = JobQueue()
            switch workspace {
            case "Export": exports.synchronizeSources(context); exports.analyzeSelected(context: context)
            case "Hybrid": hybrid.load(base: a, donor: b, context: context)
            default: info.inherit(context.session); info.perform(.report, context: context, queue: queue)
            }
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            guard let operation = context.lightRunners.first(where: {
                workspace == "Info" || context.lightInputs[$0.key] == [a]
            }) else { throw DoviRemuxerError("Missing active metadata runner") }
            let runner = operation.value
            try runner.renewTimeout(2)
            gate.release()
            try await waitUntil { !exports.busy && !hybrid.busy && !info.busy }
            switch workspace {
            case "Export": try expect(exports.items.allSatisfy { $0.asset != nil && $0.status == .ready }, "Export leaves the next source its own worker budget")
            case "Hybrid": try expect(hybrid.asset != nil && hybrid.donorAsset != nil && hybrid.sourceIssues.isEmpty, "Hybrid gives Donor its own metadata budget")
            default: try expect(info.error == nil && info.reports.count == 2, "Reading all Info reports gives each one its own budget")
            }
        }
    }
}
