import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkProResSelection(_ hybrid: HybridModel, context: RemuxModel, queue: JobQueue,
                                               root: URL, source: URL, movie: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("ProRes selection needs tools") }
        let input = root.appendingPathComponent("Unprovenanced source.hevc")
        let borrowed = root.appendingPathComponent(input.lastPathComponent + ".ProRes.mov")
        try FileManager.default.copyItem(at: source, to: input)
        try await Task.detached {
            _ = try ToolRunner(timeout: 30).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path,
                "-map", "0:v:0", "-c:v", "copy", "-map_metadata", "-1", borrowed.path]), job: "fixture", stage: "fixture")
        }.value
        hybrid.setBase(input, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.generationOptions.encoder = .software; hybrid.generationOptions.profile = 0
        hybrid.generationOptions.reconstructFEL = true
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.selectedProRes?.needsReview == true && hybrid.generationOptions.profile == 0
                   && hybrid.generationOptions.prores == nil,
                   "a provisional unprovenanced MOV preserves the configured profile without becoming a pin")
        try expect(hybrid.workingStatuses[.prores]?.state == .review && hybrid.workingWarning?.contains("ProRes") == true,
                   "A borrowed ProRes MOV is marked for review in both the working row and reuse warning")

        let plan = try hybrid.generatePlan.get()
        let service = context.rpuServiceFor(tools, temp: plan.options.remux.tempDirectory)
        try await Task.detached {
            do { _ = try plan.extractRPU(service: service, runner: ToolRunner(timeout: 30)) }
            catch is NoRPUMetadata { }
        }.value
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.generationPrepared?.prores?.url == borrowed
                   && !hybrid.diskAllocations.contains { $0.name == "ProRes" || $0.name == "BL + EL" },
                   "confirmed automatic reuse removes render allocations from the UI disk estimate")

        let incompatible = root.appendingPathComponent(input.lastPathComponent + ".ProRes-incompatible.mov")
        let provenance: [String: Any] = ["version": 1, "source": try FileStamp(input).key, "encoder": "prores_ks",
                                         "profile": 0, "fps": hybrid.generationPrepared!.fps, "fel": true]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: provenance), as: UTF8.self)
        try await Task.detached {
            _ = try ToolRunner(timeout: 30).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", borrowed.path,
                "-map", "0:v:0", "-c:v", "copy", "-metadata", "dovi_remuxer.provenance=" + json,
                "-movflags", "use_metadata_tags", incompatible.path]), job: "fixture", stage: "fixture")
        }.value
        try FileManager.default.removeItem(at: borrowed)
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(!hybrid.proresMovies.isEmpty && hybrid.generationPrepared != nil
                   && hybrid.generationPrepared?.prores == nil && hybrid.selectedProRes == nil
                   && hybrid.diskAllocations.contains { $0.name == "ProRes" },
                   "successful preparation does not display an incompatible provisional MOV as in use or hide a real render allocation")
        let custom = root.appendingPathComponent("My own ProRes.mov")
        try await Task.detached {
            _ = try ToolRunner(timeout: 30).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.path,
                "-map", "0:v:0", "-c:v", "copy", "-map_metadata", "-1", custom.path]), job: "fixture", stage: "fixture")
        }.value
        let customStamp = try FileStamp(custom)
        hybrid.generationOptions.profile = 3
        hybrid.loadProRes(custom)
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.selectedProRes?.stamp == customStamp && hybrid.selectedProRes?.needsReview == true
                   && hybrid.generationPrepared?.prores?.stamp == customStamp,
                   "An explicitly loaded ProRes with a custom filename and different profile is inspected and marked for review")
        hybrid.selectProRes(nil)
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.generationOptions.newProResID != nil && hybrid.selectedProRes == nil
                   && hybrid.generationPrepared?.prores == nil && (try FileStamp(custom)) == customStamp,
                   "Render new deselects a custom ProRes without changing or deleting it")
    }
    @MainActor static func checkPreparedFELFiles(context: RemuxModel, queue: JobQueue, root: URL) async throws {
        guard let tools = context.tools,
              let path = CommandLine.arguments.dropFirst(2).first(where: { !$0.hasPrefix("--") }) else {
            print("SKIP: borrowed FEL layer checks require --sample with a DV7 FEL movie"); return
        }
        let source = root.appendingPathComponent("Prepared FEL.hevc")
        let config = context.configuration
        let service = context.rpuServiceFor(tools, temp: config.tempURL)
        let (rpuData, summary) = try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", path, "-map", "0:v:0", "-frames:v", "4", "-c:v", "copy", "-f", "hevc", source.path]), job: "fixture", stage: "fixture")
            let rpu = try service.extract(source, runner: runner)
            return (try Data(contentsOf: rpu), try service.summary(rpu, runner: runner))
        }.value
        guard summary.enhancementLayer == "FEL" else {
            print("SKIP: borrowed FEL layer checks require a FEL sample"); return
        }
        let hybrid = HybridModel(configuration: config)
        hybrid.setOperation(.generateInject)
        hybrid.load(base: source, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.options.output = .rpu; hybrid.options.fix.l5Mode = .manual
        hybrid.options.remux.workingFiles.felLayers.location = .source
        hybrid.generationOptions.mastering = .p3_1000
        let plan = try hybrid.generatePlan.get()
        let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(), temp: plan.options.remux.tempDirectory, options: plan.options.remux.workingFiles)
        let recipe = try plan.felLayerRecipe()
        let bl = try store.path(.felLayers, recipe: recipe, component: "BL"), el = try store.path(.felLayers, recipe: recipe, component: "EL")
        try await Task.detached {
            _ = try ToolRunner(timeout: 30).run(ToolCommand(tools["dovi_tool"], ["demux", "-i", source.path, "--bl-out", bl.path, "--el-out", el.path]), job: "fixture", stage: "fixture")
        }.value
        // Recent MediaInfo reports the profile of raw FEL; cover inputs where only RPU preparation confirms it.
        if let video = hybrid.asset?.tracks.firstIndex(where: { $0.kind == .video }) { hybrid.asset?.tracks[video].dvProfile = nil }
        await hybrid.refreshWorkingFiles(context: context)
        try expect(hybrid.workingCandidates[.felLayers] == nil, "Borrowed layers stay hidden until FEL is confirmed")
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing && hybrid.workingCandidates[.felLayers] != nil }
        try expect(hybrid.generationPrepared?.fel == true && hybrid.workingWarning?.contains("BL + EL") == true,
                   "confirmed FEL preparation rescans borrowed layers and shows their provenance warning")
        hybrid.generationOptions.reconstructFEL = false
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing && hybrid.generationPrepared != nil }
        try expect(!hybrid.workingKinds.contains(.felLayers) && hybrid.workingWarning == nil,
                   "BL-only rendering hides unused FEL layers and their warning")
        hybrid.options.output = .hevc
        hybrid.prepare(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing && hybrid.workingCandidates[.felLayers] != nil }
        try expect(hybrid.workingWarning?.contains("BL + EL") == true,
                   "BL-only video output still reviews borrowed layers whose BL can be injected")
        let generated = try store.path(.generatedRPU, recipe: hybrid.generatePlan.get().workingRecipe())
        try FileManager.default.createDirectory(at: generated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rpuData.write(to: generated, options: .atomic)
        // The destination changed externally without a source or settings change.
        hybrid.lastWorkingKey = nil
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates[.generatedRPU] != nil }
        try expect(hybrid.workingWarning?.contains("BL + EL") == true,
                   "Generated RPU recovery still reviews a borrowed BL used for video output")
        try store.remember(.felLayers, recipe: recipe, files: [bl, el], owned: false)
        hybrid.lastWorkingKey = nil; await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates[.felLayers]?.verified == true }
        try Data(contentsOf: source).write(to: source, options: .atomic)
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.workingCandidates[.felLayers] == nil }
        try expect(!hybrid.canResume,
                   "Replacing a source invalidates prior working-file provenance and readiness on the next scan")
        print("PASS: confirmed raw FEL refreshes borrowed-layer discovery")
    }

}
