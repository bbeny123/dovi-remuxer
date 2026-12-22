import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkServiceCaches(context configured: RemuxModel, root: URL) async throws {
        guard let tools = configured.tools else { throw DoviRemuxerError("Service checks require tools") }
        let fm = FileManager.default, folder = root.appendingPathComponent("service-caches")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Input.mkv"), broken = folder.appendingPathComponent("failed-ffprobe")
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        let failure = "#!/bin/sh\nprintf '%s\\n' 'Probe failed by cache fixture' >&2\nexit 2\n"
        try failure.write(to: broken, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
        let context = auditContext(configured)
        var oldConfiguration = context.configuration
        oldConfiguration.tools["ffprobe"] = broken.path
        let oldTools = try Tools(configuration: oldConfiguration)

        // A folder scan may reach its factory after newer tools have been installed.
        _ = context.inspectorFor(oldTools, temp: folder)
        let current = context.inspectorFor(tools, temp: folder)
        let asset = try await Task.detached { try current.inspect(source, runner: ToolRunner(timeout: 30)) }.value
        try expect(!asset.tracks.isEmpty, "An older request cannot poison metadata reads using current tools")
        let older = context.inspectorFor(oldTools, temp: folder)
        let oldResult = await Task.detached { Result { try older.inspect(source, runner: ToolRunner(timeout: 30)) } }.value
        guard case .failure(let oldError as ToolFailure) = oldResult else { throw DoviRemuxerError("An older request must retain its captured tools") }
        try expect(oldError.command.executable == broken && oldError.exitCode == 2, "Older reads execute their own probe")

        let (reloaded, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: folder.appendingPathComponent("reload"))
        gate.release()
        let warm = reloaded.inspectorFor(reloaded.tools!, temp: folder)
        _ = try await Task.detached { try warm.inspect(source, runner: ToolRunner(timeout: 30)) }.value
        try failure.write(to: gate.wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
        reloaded.tools = try Tools(configuration: reloaded.configuration)
        let fresh = reloaded.inspectorFor(reloaded.tools!, temp: folder)
        let freshResult = await Task.detached { Result { try fresh.inspect(source, runner: ToolRunner(timeout: 30)) } }.value
        guard case .failure(let freshError as ToolFailure) = freshResult else { throw DoviRemuxerError("Reloading identical tool paths must retire old metadata caches") }
        try expect(freshError.command.executable == gate.wrapper && freshError.exitCode == 2, "Reloaded tools use a fresh metadata session")
        try await checkRPUServiceSettings(context: configured, folder: folder, root: root)
    }

    @MainActor private static func checkRPUServiceSettings(context configured: RemuxModel, folder: URL, root: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        guard let tools = context.tools else { throw DoviRemuxerError("RPU service checks require tools") }
        let temp = folder.appendingPathComponent("temp"), output = folder.appendingPathComponent("output")
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        context.configuration.rpuLocation = .temp
        context.configuration.findRPUAtSource = false
        context.configuration.findRPUInOutput = false
        let initial = context.rpuServiceFor(tools, temp: temp)
        let source = folder.appendingPathComponent("Search.hevc")
        try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
        let original = source.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(source))
        try fm.copyItem(at: RPUFixtures.file("profile8.bin"), to: original)
        let absent = try await Task.detached { try initial.existingOriginal(source, runner: ToolRunner(timeout: 30)) }.value
        try expect(absent == nil, "Disabled locations are not searched")
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        hybrid.load(base: source, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.base); hybrid.options.output = .rpu
        hybrid.options.fix.l5Mode = .keep; hybrid.options.fix.fixL6 = false
        hybrid.options.fix.firstCut = false; hybrid.options.fix.edgeCuts = false
        hybrid.tempPath = temp.path; hybrid.outputPath = output.path
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.prepared == nil, "A hidden Original RPU cannot prepare the Base without extraction")
        context.configuration.findRPUAtSource = true
        let besideSource = context.rpuServiceFor(tools, temp: temp)
        let found = try await Task.detached { try besideSource.existingOriginal(source, runner: ToolRunner(timeout: 30)) }.value
        try expect(found?.path == original.path, "Changing source search settings applies without Save")
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.prepared != nil && hybrid.error == nil && queue.jobs.isEmpty,
                   "Changed RPU search settings retire an old Hybrid preparation without extraction or a recipe edit: \(hybrid.error ?? hybrid.status)")

        let moved = output.appendingPathComponent(original.lastPathComponent)
        try fm.moveItem(at: original, to: moved)
        context.configuration.findRPUAtSource = false
        context.configuration.findRPUInOutput = true
        let inOutput = context.rpuServiceFor(tools, temp: temp)
        let outputFound = try await Task.detached { try inOutput.existingOriginal(source, outputDirectory: output, runner: ToolRunner(timeout: 30)) }.value
        try expect(outputFound?.path == moved.path, "Changing output search settings applies without Save")
        let oldSnapshot = try await Task.detached { try initial.existingOriginal(source, outputDirectory: output, runner: ToolRunner(timeout: 30)) }.value
        try expect(oldSnapshot == nil, "An existing service retains the settings captured when work began")

        context.configuration.rpuLocation = .source
        let writing = context.rpuServiceFor(tools, temp: temp)
        let video = folder.appendingPathComponent("Extract.hevc")
        let expected = folder.appendingPathComponent(try TemporaryStorage.originalName(video))
        let files = try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            let metadata = try writing.sync(moved, baseFrames: 25, shift: 0, runner: runner)
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-r", metadata.path, "-o", video.path,
                                                              root.appendingPathComponent("replacement2.hevc").path]), job: "Fixture", stage: "Fixture")
            let extracted = try writing.extract(video, outputDirectory: output, runner: runner)
            return (extracted, metadata)
        }.value
        try expect(files.0.path == expected.path && Data(contentsOf: files.0) == Data(contentsOf: files.1),
                   "Changing RPU location applies to new extraction and preserves RPU bytes")
        let fresh = RPUService(tools: tools, temp: temp, configuration: context.configuration)
        try expect(fresh.cachedExtraction(video, outputDirectory: output)?.path == expected.path,
                   "A fresh service discovers its verified extraction checkpoint even when source-folder search is disabled")
        let expectedStamp = try FileStamp(expected)
        let reused = try await Task.detached {
            try fresh.extract(video, outputDirectory: output, allowExtraction: false, runner: ToolRunner(timeout: 30))
        }.value
        try expect(FileStamp(reused) == expectedStamp, "A verified external producer checkpoint is reused without extracting again")
        try fm.removeItem(at: expected)
        try fm.copyItem(at: files.1, to: expected)
        let changed = RPUService(tools: tools, temp: temp, configuration: context.configuration)
        try expect(changed.cachedExtraction(video, outputDirectory: output) == nil,
                   "A replaced external RPU cannot acquire the removed producer's provenance when folder search is disabled")

        let exportSource = folder.appendingPathComponent("Export.hevc")
        try fm.copyItem(at: video, to: exportSource)
        var exportConfiguration = context.configuration
        exportConfiguration.rpuLocation = .temp
        exportConfiguration.findRPUAtSource = false; exportConfiguration.findRPUInOutput = false
        let exportSettings = exportConfiguration
        let internalRPU = try await Task.detached {
            let service = RPUService(tools: tools, temp: temp, configuration: exportSettings)
            var options = ExportOptions(configuration: exportSettings)
            options.kinds = [.cuts]; options.tempDirectory = temp; options.outputDirectory = output; options.createSubfolder = false
            let asset = try Inspector(tools: tools, temp: temp).inspect(exportSource, runner: ToolRunner(timeout: 30))
            let plan = try ExportPlan(input: exportSource, asset: asset, options: options)
            _ = try plan.task(tools: tools, service: service).run(ToolRunner(timeout: 30)) { _ in }
            return RPUService(tools: tools, temp: temp, configuration: exportSettings).cachedExtraction(exportSource)
        }.value
        let exported = RPUService(tools: tools, temp: temp, configuration: exportConfiguration)
        try expect(internalRPU != nil && exported.cachedExtraction(exportSource) == internalRPU,
                   "A full internal Export RPU is discoverable through its producer checkpoint")
        var replacement = try Data(contentsOf: exportSource); replacement.append(0)
        try replacement.write(to: exportSource, options: .atomic)
        try expect(exported.cachedExtraction(exportSource) == nil && fm.fileExists(atPath: internalRPU!.path),
                   "Replacing the video retires an Export checkpoint even while its old RPU still exists")
    }
}
