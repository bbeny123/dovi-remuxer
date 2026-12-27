import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkMetadataToolChanges(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default, fixture = root.appendingPathComponent("A.2024.mkv")
        try await concurrently(["remux", "remux-drop", "export", "hybrid"]) { workspace in
            for failing in [false, true] {
                let directory = root.appendingPathComponent("metadata-session-\(workspace)-\(failing)")
                let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
                defer { gate.release() }
                let source = directory.appendingPathComponent("Movie.mkv")
                if failing { try Data("Invalid movie".utf8).write(to: source) }
                else { try fm.copyItem(at: fixture, to: source) }
                context.session.add([source]); context.synchronizeRemuxInputs()
                let exports = ExportModel(configuration: context.configuration)
                exports.synchronizeSources(context)
                let hybrid = HybridModel(configuration: context.configuration)
                if workspace == "remux-drop" {
                    let extra = directory.appendingPathComponent("Extra.hevc")
                    try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: extra)
                    try expect(context.dropInputs([source, extra]), "A combined source/auxiliary drop is accepted")
                } else if workspace == "hybrid" { hybrid.load(base: source, donor: nil, context: context) }
                else if workspace == "export" { exports.analyze([source], context: context) }
                else { context.detectRemuxSource(source) }
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                context.tools = try Tools(configuration: context.configuration)
                gate.release()
                try await waitUntil { !context.busy && !exports.busy && !hybrid.busy }
                let expectedError = workspace == "remux-drop" ? localized("Tool settings changed. Add the files again.") : nil
                try expect(context.remux.items[0].asset == nil && context.remux.items[0].status == .pending
                           && exports.items[0].asset == nil && exports.items[0].status == .pending
                           && hybrid.asset == nil && hybrid.sourceIssues.isEmpty
                           && context.error == expectedError && exports.error == nil && hybrid.error == nil,
                           "\(workspace) discards both success and failure from a superseded same-path tool session")
                if failing { try fm.removeItem(at: source); try fm.copyItem(at: fixture, to: source) }
                if workspace == "hybrid" { hybrid.detect(context) }
                else if workspace == "export" { exports.analyze([source], context: context) }
                else { context.detectRemuxSource(source) }
                try await waitUntil { !context.busy && !exports.busy && !hybrid.busy }
                let loaded = workspace == "hybrid" ? hybrid.asset : workspace == "export" ? exports.items[0].asset : context.remux.items[0].asset
                try expect(loaded != nil, "Explicit retry uses the current tool session")
            }
        }
        print("✓ Metadata publication rejects superseded tool sessions and permits explicit retries.")
    }

    @MainActor static func checkRemuxL5SessionChanges(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        guard let tools = configured.tools else { throw DoviRemuxerError("L5 session checks require tools") }
        let runner = ToolRunner(timeout: 30)
        let raw = root.appendingPathComponent("l5-session.hevc")
        let dv = root.appendingPathComponent("l5-session-dv.hevc")
        let movie = root.appendingPathComponent("l5-session.mkv")
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", root.appendingPathComponent("l5-bars.mkv").path,
            "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "lossless=1:keyint=5:min-keyint=5:scenecut=0:pools=1:frame-threads=1:log-level=error", raw.path]), job: "L5 fixture", stage: "Fixture")
        _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-r", RPUFixtures.file("profile8.bin").path,
            "-o", dv.path, raw.path]), job: "L5 fixture", stage: "Fixture")
        _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", movie.path, dv.path], allowedExitCodes: [0, 1]), job: "L5 fixture", stage: "Fixture")
        try await concurrently([false, true]) { running in
            for change in ["tools", "count"] {
                let directory = root.appendingPathComponent("remux-l5-session-\(running)-\(change)")
                let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: directory)
                defer { gate.release() }
                let source = directory.appendingPathComponent("Movie.mkv")
                try fm.copyItem(at: movie, to: source)
                context.remux.tempPath = directory.appendingPathComponent("work").path
                context.remux.outputPath = directory.appendingPathComponent("output").path
                context.session.add([source]); context.synchronizeRemuxInputs()
                context.detectRemuxSource(source)
                try await waitUntil { !context.busy }
                context.remux.rpu.enabled = true; context.remux.useDetectedL5 = true
                let attempt: Task<Void, Error>?
                if running { attempt = Task { _ = try await context.prepareSubmissions() } }
                else { context.detectRemuxL5(source: source); attempt = nil }
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                if change == "tools" { context.tools = try Tools(configuration: context.configuration) }
                else { context.configuration.l5SampleCount = context.configuration.l5SampleCount == 2 ? 3 : 2 }
                gate.release()
                let result = await attempt?.result
                try await waitUntil { !context.busy }
                try expect(!context.remux.items[0].hasL5DetectionAttempt,
                           "Obsolete \(change) cannot publish L5 during \(running ? "Run" : "Detect")")
                if !running { try expect(context.status != localized("L5 analysis complete"), "Superseded Detect cannot report completion") }
                if running {
                    guard case .failure(let error)? = result else { throw DoviRemuxerError("Accepted obsolete L5 preflight") }
                    try expect(error.localizedDescription == "Inputs or settings changed. Run again.", "Run requires a fresh preflight")
                }
                context.detectRemuxL5(source: source)
                try await waitUntil { !context.busy }
                try expect(context.remux.items[0].detectedL5Area?.top == 8
                           && context.remux.items[0].l5SampleCount == context.configuration.l5SampleCount,
                           "Explicit Detect uses the current tool session and sample count")
            }
        }
    }
}
