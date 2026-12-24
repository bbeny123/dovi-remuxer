import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

// Gate the real tool until the test has changed the source session or form.
struct AuditToolGate {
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
    @MainActor static func auditContext(_ configured: RemuxModel) -> RemuxModel {
        let context = RemuxModel()
        context.configuration = configured.configuration; context.tools = configured.tools
        return context
    }
    @MainActor static func gatedAuditContext(_ configured: RemuxModel, tool: String, root: URL, pauseAt: Int = 1) throws -> (RemuxModel, AuditToolGate) {
        guard let executable = configured.tools?.paths[tool] else { throw DoviRemuxerError("Missing gated tool") }
        let context = auditContext(configured), gate = try AuditToolGate(tool: executable, root: root, pauseAt: pauseAt)
        context.configuration.tools[tool] = gate.wrapper.path
        context.tools = try Tools(configuration: context.configuration)
        return (context, gate)
    }
    @MainActor static func checkAuditSharedSources(context configured: RemuxModel, root: URL) async throws {
        let fixture = root.appendingPathComponent("A.2024.mkv"), fm = FileManager.default
        for exporting in [false, true] {
            for failing in [false, true] {
                let directory = root.appendingPathComponent("late-\(exporting)-\(failing)")
                let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
                defer { gate.release() }
                let source = directory.appendingPathComponent("Movie.mkv")
                try fm.copyItem(at: fixture, to: source)
                context.session.add([source]); context.synchronizeRemuxInputs()
                let exports = ExportModel(configuration: context.configuration)
                exports.synchronizeSources(context)
                if exporting { exports.analyze([source], context: context) }
                else { context.detectRemuxSource(source) }
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                if exporting {
                    if failing { exports.clear() }
                    else { exports.remove(source) }
                    try expect(exports.items.isEmpty && context.session.inputs.isEmpty,
                               "Export accepts Clear and Remove while metadata is loading")
                } else { context.session.remove([source]) }
                if failing { try Data("Invalid movie".utf8).write(to: source) }
                context.session.add([source])
                context.synchronizeRemuxInputs(); exports.synchronizeSources(context)
                context.remux.items[0].selected = false
                context.remux.items[0].title = "New title"
                gate.release()
                try await waitUntil { !context.busy && !exports.busy }
                try expect(context.remux.items[0].asset == nil && context.remux.items[0].status == .pending
                           && exports.items[0].asset == nil && exports.items[0].status == .pending,
                           "A late success or failure cannot change a removed and re-added source")
                try expect(!exports.items[0].selected && context.remux.items[0].title == "New title",
                           "Remove/re-add without an intermediate UI refresh preserves the new shared inclusion and edits")
            }
        }
        try await checkAuditAuxiliary(context: configured, root: root, fixture: fixture)
        try await checkAuditRPUAvailability(context: configured, root: root)
        try checkAuditHEVCLayerReservations(context: configured, root: root)
        for exporting in [false, true] {
            let context = auditContext(configured), exports = ExportModel(configuration: context.configuration)
            let folder = root.appendingPathComponent(exporting ? "export-exclusions" : "remux-exclusions")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let a = folder.appendingPathComponent("A.mkv"), b = folder.appendingPathComponent("B.mkv")
            for source in [a,b] { try fm.copyItem(at: fixture, to: source) }
            func refresh() async throws {
                let accepted = exporting ? exports.add([folder], context: context) : context.dropInputs([folder])
                try expect(accepted, "Folder refresh is accepted")
                try await waitUntil { !context.busy && !exports.busy }
            }
            try await refresh()
            if exporting { exports.remove(a) } else { context.remux.remove(a) }
            try await refresh()
            try expect(!context.session.inputs.contains(a), "Folder refresh preserves explicit exclusions")
            context.session.add([a])
            context.synchronizeRemuxInputs(); exports.synchronizeSources(context)
            try await refresh()
            try expect(context.session.inputs.contains(a) && context.session.inputs.contains(b),
                       "Explicit re-addition in another workspace clears an old folder exclusion")
        }
        print("✓ Shared-source refresh, late metadata/additions and folder exclusions passed.")
    }
    @MainActor private static func checkAuditRPUAvailability(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), queue = JobQueue(), manager = FileManager.default
        context.configuration.rpuLocation = .temp
        let source = root.appendingPathComponent("Rejected Original.hevc"), invalid = Data("invalid RPU".utf8)
        try manager.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
        let original = root.appendingPathComponent(try TemporaryStorage.originalName(source))
        try invalid.write(to: original)
        guard let tools = context.tools else { throw DoviRemuxerError("Missing tools") }
        let service = context.rpuServiceFor(tools, temp: root)
        try expect(try service.existingOriginal(source, runner: ToolRunner()) == nil,
                   "The real tool rejects the corrupt Original")
        let request = RPUExtractionRequest(source: source, sample: nil, temp: root, outputDirectory: root)
        try expect(request.availability(context: context, queue: queue) == .missing,
                   "A rejected Original leaves the extraction badge actionable")
        try request.enqueue(context: context, queue: queue)
        try expect(queue.jobs.count == 1, "Extraction can be queued after rejection")
        try await waitUntil { !queue.hasWork }
        try expect(request.availability(context: context, queue: queue) == .noDV
                   && (try Data(contentsOf: original)) == invalid,
                   "The queued check finishes without modifying the rejected borrowed file")
    }
    @MainActor private static func checkAuditHEVCLayerReservations(context configured: RemuxModel, root: URL) throws {
        let context = auditContext(configured), export = ExportModel(configuration: context.configuration)
        let source = root.appendingPathComponent("replacement2.hevc")
        guard let tools = context.tools else { throw DoviRemuxerError("Missing tools") }
        var item = ExportSource(url: source)
        item.asset = try Inspector(tools: tools, temp: root).inspect(source, runner: ToolRunner())
        item.stamp = try FileStamp(source); item.status = .ready
        export.items = [item]; export.options.kinds = [.hevc]; export.options.layers = [.enhancement]
        export.outputPath = root.appendingPathComponent("layer-reservations").path
        try expect(export.canRun(tools: tools), "Unknown-profile EL is resolved at Run instead of being silently omitted")
        let output = try export.previews[source]!.get().outputs[0]
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = Data("existing EL".utf8)
        try sentinel.write(to: output)
        guard case .failure(let failure) = export.previews[source], failure is RemuxConflict else {
            throw DoviRemuxerError("Unknown-profile EL escaped output collision checks")
        }
        try expect(!export.canRun(tools: tools) && (try Data(contentsOf: output)) == sentinel,
                   "Potential runtime EL outputs block Start when a destination already exists")
    }
    @MainActor private static func checkAuditAuxiliary(context configured: RemuxModel, root: URL, fixture: URL) async throws {
        let fm = FileManager.default
        for change in ["inclusion", "tools", "tools-failure"] {
            let directory = root.appendingPathComponent("late-auxiliary-\(change)")
            let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.mkv"), extra = directory.appendingPathComponent("Extra.hevc")
            try fm.copyItem(at: fixture, to: source)
            if change == "tools-failure" { try Data("Invalid video".utf8).write(to: extra) }
            else { try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: extra) }
            context.session.add([source]); context.synchronizeRemuxInputs()
            guard let tools = configured.tools else { throw DoviRemuxerError("Missing tools") }
            context.remux.items[0].asset = try Inspector(tools: tools, temp: root).inspect(source, runner: ToolRunner())
            try expect(context.dropInputs([extra], onto: source), "An auxiliary video is accepted")
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if change == "inclusion" {
                context.session.remove([source]); context.session.add([source]); context.synchronizeRemuxInputs()
            } else { context.tools = try Tools(configuration: context.configuration) }
            gate.release()
            try await waitUntil { !context.busy }
            let expectedError = change == "inclusion" ? nil : localized("Tool settings changed. Add the files again.")
            try expect(context.remux.items[0].tracks.isEmpty && context.error == expectedError,
                       "A late auxiliary-track result/failure cannot restore an obsolete draft and explains how to retry")
            if change == "inclusion" { try expect(context.remux.items[0].asset == nil, "A removed inclusion stays pending") }
            else {
                if change == "tools-failure" { try fm.removeItem(at: extra); try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: extra) }
                try expect(context.dropInputs([extra], onto: source), "An explicit auxiliary retry is accepted")
                try await waitUntil { !context.busy }
                try expect(context.remux.items[0].tracks.contains { $0.source == extra && $0.selected }, "Auxiliary retry uses the current tool session")
            }
        }
    }
}
