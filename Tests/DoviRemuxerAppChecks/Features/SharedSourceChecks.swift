import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSharedSources(context configured: RemuxModel, root: URL) async throws {
        let fixture = root.appendingPathComponent("A.2024.mkv"), fm = FileManager.default
        try await concurrently([false, true]) { exporting in
            for failing in [false, true] {
                let directory = root.appendingPathComponent("late-\(exporting)-\(failing)")
                let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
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
        try await checkLateAuxiliary(context: configured, root: root, fixture: fixture)
        try await checkSharedRPUAvailability(context: configured, root: root)
        try checkHEVCLayerReservations(context: configured, root: root)
        print("✓ Shared-source refresh and late metadata/additions passed.")
    }
    @MainActor private static func checkSharedRPUAvailability(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), queue = JobQueue(), manager = FileManager.default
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
    @MainActor private static func checkHEVCLayerReservations(context configured: RemuxModel, root: URL) throws {
        let context = modelCopy(configured), export = ExportModel(configuration: context.configuration)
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
    @MainActor private static func checkLateAuxiliary(context configured: RemuxModel, root: URL, fixture: URL) async throws {
        let fm = FileManager.default
        try await concurrently(["inclusion", "tools", "tools-failure"]) { change in
            let directory = root.appendingPathComponent("late-auxiliary-\(change)")
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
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
