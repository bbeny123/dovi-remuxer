import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkLostGenerateCandidate(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        let directory = root.appendingPathComponent("lost-generated-rpu"), fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Movie.mov"), cuts = directory.appendingPathComponent("cuts.txt")
        try fm.copyItem(at: root.appendingPathComponent("generate.mov"), to: source)
        try "0\n2\n4\n".write(to: cuts, atomically: true, encoding: .utf8)
        hybrid.load(base: source, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        let availableTools = context.tools
        var withoutAnalyzer = context.configuration
        withoutAnalyzer.tools["cm_analyze"] = "/missing/cm_analyze"
        context.tools = try Tools(configuration: withoutAnalyzer)
        hybrid.setOperation(.generateInject); hybrid.options.output = .rpu
        hybrid.options.fix.l5Mode = .manual; hybrid.generationOptions.cuts = .file(cuts)
        hybrid.generationOptions.mastering = .p3_1000
        hybrid.tempPath = directory.appendingPathComponent("temp").path; hybrid.outputPath = directory.appendingPathComponent("output").path
        let plan = try hybrid.generatePlan.get()
        try TemporaryStorage.prepare(plan.options.remux.tempDirectory)
        let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(), temp: plan.options.remux.tempDirectory, options: plan.options.remux.workingFiles)
        let candidate = try store.path(.generatedRPU, recipe: plan.workingRecipe())
        try fm.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let tools = context.tools else { throw DoviRemuxerError("Generate recovery checks require tools") }
        try await Task.detached {
            let service = RPUService(tools: tools, temp: plan.options.remux.tempDirectory)
            let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: ToolRunner(timeout: 30))
            try fm.copyItem(at: rpu, to: candidate)
        }.value
        await hybrid.refreshWorkingFiles(context: context)
        try await waitUntil { hybrid.canResume }
        try expect(hybrid.generationIssue(context: context) == nil && hybrid.operationAvailable(.generateInject, context: context),
                   "Restoring cuts and recipe options finds a ready RPU even without cm_analyze")
        await hybrid.refresh(context: context, queue: queue)
        try expect(hybrid.generationPrepared == nil, "An existing downstream RPU avoids unnecessary Generate preparation")
        try fm.removeItem(at: candidate)

        let config = directory.appendingPathComponent("config.json")
        try context.configuration.save(to: config)
        let previous = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
        setenv("DOVI_REMUXER_CONFIG", config.path, 1)
        defer { if let previous { setenv("DOVI_REMUXER_CONFIG", previous, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
        context.tools = availableTools
        await context.reloadSettings()
        try expect(context.settingsError == nil && context.tools === availableTools, "Reload keeps the unchanged tools")
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { hybrid.workingCandidates[.generatedRPU] == nil && !hybrid.analyzing }
        try expect(hybrid.generationPrepared != nil && hybrid.error == nil,
                   "Reload refreshes the vanished RPU and starts ordinary preparation: \(hybrid.error ?? hybrid.status)")
    }

    @MainActor static func checkHybridPreviewInputs(context configured: RemuxModel, root: URL) async throws {
        for generating in [false, true] {
            for change in [PreviewChange.l5, .policy] {
                for cancelled in [false, true] {
                    try await checkPreviewInput(change, generating: generating, cancelled: cancelled, context: configured, root: root)
                }
            }
        }
        for change in [PreviewChange.cuts, .movie] {
            try await checkPreviewInput(change, generating: true, cancelled: false, context: configured, root: root)
        }
    }

    /// What changes while the preview is being prepared.
    private enum PreviewChange: String { case l5, cuts, movie, policy }

    @MainActor private static func checkPreviewInput(_ change: PreviewChange, generating: Bool, cancelled: Bool,
                                                     context configured: RemuxModel, root: URL) async throws {
        guard let tools = configured.tools else { throw DoviRemuxerError("Preview checks require tools") }
        let scenario = "preview-\(generating ? "generate" : "hybrid")-\(change.rawValue)" + (cancelled ? "-cancel" : "")
        let changesMovie = change == .movie, changesPolicy = change == .policy
        let directory = root.appendingPathComponent(scenario), fm = FileManager.default
        let (context, gate) = try gatedModel(configured, tool: generating ? "mediainfo" : "dovi_tool", root: directory)
        defer { gate.release() }
        let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
        let source = directory.appendingPathComponent(changesMovie ? "Movie.hevc" : generating ? "Movie.mov" : "Original.bin")
        let fixture = generating ? root.appendingPathComponent("generate.mov") : try RPUFixtures.file("profile8.bin")
        let movie = directory.appendingPathComponent(source.lastPathComponent + ".ProRes.mov")
        if changesMovie {
            try await Task.detached {
                _ = try ToolRunner(timeout: 30).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", fixture.path,
                    "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc", source.path]), job: "fixture", stage: "fixture")
            }.value
            try fm.copyItem(at: fixture, to: movie)
            // Load metadata with the real tool; gate only the later Generate preparation.
            context.tools = tools
        } else { try fm.copyItem(at: fixture, to: source) }
        let json = directory.appendingPathComponent("l5.json"), cuts = directory.appendingPathComponent("cuts.txt")
        try L5Configuration(area: ActiveArea(top: 2)).data().write(to: json, options: .atomic)
        try "0\n2\n4\n".write(to: cuts, atomically: true, encoding: .utf8)
        hybrid.load(base: source, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(generating ? .generateInject : .base)
        hybrid.createSubfolder = true
        hybrid.options.output = .rpu; hybrid.options.fps = "24"
        hybrid.options.fix.l5Mode = .file; hybrid.options.fix.l5File = json
        hybrid.options.fix.fixL6 = false; hybrid.options.fix.firstCut = false; hybrid.options.fix.edgeCuts = false
        hybrid.tempPath = directory.appendingPathComponent("temp").path; hybrid.outputPath = directory.appendingPathComponent("output").path
        if generating {
            hybrid.generationOptions.cuts = .file(cuts); hybrid.generationOptions.mastering = nil
            if changesMovie {
                hybrid.setRPUSource(.generate)
                hybrid.generationOptions.encoder = .software
                context.tools = try Tools(configuration: context.configuration)
                hybrid.extractRPU(context: context, queue: queue)
                try await waitUntil { !queue.jobs.isEmpty && !queue.hasWork }
                try expect(queue.jobs.last?.status == .done, "Generate uses the Base extraction result before preparing the reused ProRes")
            }
        }
        await hybrid.refresh(context: context, queue: queue)
        do { try await waitUntil { fm.fileExists(atPath: gate.entered.path) } }
        catch { throw DoviRemuxerError("\(scenario) did not reach the preparation gate: \(hybrid.error ?? hybrid.status)") }
        if changesMovie { try checkEmptyBaseProbe(hybrid, context: context, queue: queue) }
        switch change {
        case .policy: context.configuration.findRPUAtSource.toggle()
        case .movie: try Data(contentsOf: movie).write(to: movie, options: .atomic)
        case .cuts: try "0\n1\n5\n".write(to: cuts, atomically: true, encoding: .utf8)
        case .l5: try L5Configuration(area: ActiveArea(top: 4)).data().write(to: json, options: .atomic)
        }
        if cancelled { hybrid.cancel(context: context) }
        gate.release()
        try await waitUntil { !hybrid.analyzing }
        if cancelled {
            await hybrid.refresh(context: context, queue: queue)
            try expect(!hybrid.analyzing && hybrid.prepared == nil && hybrid.generationPrepared == nil && hybrid.error == nil,
                       "Cancelled preparation does not restart after its JSON changed: \(hybrid.error ?? hybrid.status)")
            try expect(hybrid.previewCancelled, "A cancelled preparation offers Retry")
            await hybrid.retryPreview(context: context, queue: queue)
            try await waitUntil { !hybrid.analyzing }
            try expect(!hybrid.previewCancelled && (generating ? hybrid.generationPrepared != nil : hybrid.prepared != nil),
                       "Retry completes the cancelled preparation: \(hybrid.error ?? hybrid.status)")
            if generating, change == .l5 {
                hybrid.generationOptions.mastering = .p3_1000
                try await checkCorrectedJSON(hybrid, json: json, context: context, queue: queue)
                try await checkEditedSubmission(hybrid, context: context, queue: queue)
            }
            return
        }
        try expect(hybrid.prepared == nil && hybrid.generationPrepared == nil && (changesPolicy ? hybrid.error == nil : hybrid.error?.contains("changed") == true),
                   "\(scenario) refuses obsolete same-path preview dependencies: \(hybrid.error ?? hybrid.status)")
        // Mirrors HybridView's refresh when preparation becomes idle.
        await hybrid.refresh(context: context, queue: queue)
        try await checkPreviewSurvivesRenaming(hybrid, context: context, queue: queue, root: root)
        if changesMovie {
            try expect(hybrid.generationPrepared?.prores?.stamp == (try? FileStamp(movie)) && hybrid.error == nil,
                       "Retry previews the replacement automatically discovered ProRes: \(hybrid.error ?? hybrid.status)")
            try await checkAlternateProRes(hybrid, movie: movie, fixture: fixture, output: directory.appendingPathComponent("output"), context: context, queue: queue)
        } else if change == .cuts {
            try expect(hybrid.generationPrepared?.cuts.frames == [0, 1, 5, 6],
                       "Retry previews the replacement cuts and terminal boundary: \(hybrid.error ?? hybrid.status)")
        } else {
            let l5 = generating ? hybrid.generationPrepared?.outputL5 : hybrid.prepared?.l5.configuration
            let frames = generating ? hybrid.generationPrepared?.frames : hybrid.prepared?.frames
            try expect(try l5?.segments(frames: frames ?? 0).first?.area.top == (changesPolicy ? 2 : 4) && hybrid.error == nil,
                       "Retry previews the replacement L5: \(hybrid.error ?? hybrid.status)")
        }
    }

    @MainActor private static func checkCorrectedJSON(_ hybrid: HybridModel, json: URL, context: RemuxModel, queue: JobQueue) async throws {
        try Data("{".utf8).write(to: json, options: .atomic)
        hybrid.loadJSON(json, l5: true)
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.generationPrepared == nil && !hybrid.canRun(context: context), "An invalid L5 file blocks Generate")
        try L5Configuration(area: ActiveArea(top: 6)).data().write(to: json, options: .atomic)
        let identity = hybrid.refreshIdentity(context)
        hybrid.loadJSON(json, l5: true)
        try expect(hybrid.refreshIdentity(context) != identity, "Choosing the corrected file at the same path asks the view to refresh")
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(try hybrid.generationPrepared?.outputL5.segments(frames: 6).first?.area.top == 6 && hybrid.error == nil,
                   "The corrected L5 file replaces the failed preparation: \(hybrid.error ?? hybrid.status)")
    }

    /// Mirrors ⌘Return in a field whose value is committed by the submission itself.
    @MainActor private static func checkEditedSubmission(_ hybrid: HybridModel, context: RemuxModel, queue: JobQueue) async throws {
        try expect(hybrid.canRun(context: context), "Generate is ready before the edit")
        let count = queue.jobs.count
        hybrid.options.fix.addCuts = "3"
        hybrid.submit(context: context, queue: queue)
        try expect(queue.jobs.count == count && hybrid.status.contains("Run again"), "Run explains that the edit restarted analysis: \(hybrid.status)")
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.canRun(context: context) && !hybrid.status.contains("Run again"), "The message disappears once analysis finishes: \(hybrid.status)")
    }

    @MainActor private static func checkEmptyBaseProbe(_ hybrid: HybridModel, context: RemuxModel, queue: JobQueue) throws {
        guard let base = try hybrid.rpuExtractions().first else { throw DoviRemuxerError("Generate Base extraction request is missing") }
        try expect(hybrid.operation == .generateInject && hybrid.rpuAvailability(base, context: context, queue: queue) == .noDV,
                   "Generate's empty HDR10 probe leaves Replace as the available method and clears the extraction action")
        try expect(base.availability(context: context, queue: queue) == .missing,
                   "The Generate probe does not establish full RPU absence for other workspaces")
        let count = queue.jobs.count
        hybrid.extractRPU(context: context, queue: queue)
        try expect(queue.jobs.count == count, "Generate does not queue another extraction after an empty probe")
    }

    @MainActor private static func checkPreviewSurvivesRenaming(_ hybrid: HybridModel, context: RemuxModel, queue: JobQueue, root: URL) async throws {
        hybrid.options.remux.filename = "During preview"
        hybrid.options.remux.title = "During: preview"
        let subtitle = root.appendingPathComponent("Preview track.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nTest\n".write(to: subtitle, atomically: true, encoding: .utf8)
        try expect(hybrid.addSubtitles([subtitle], session: context.session) && hybrid.tracks.last?.source == subtitle, "Hybrid accepts the external subtitle")
        try await waitUntil { !hybrid.analyzing }
        let key = hybrid.refreshKey(context)
        hybrid.options.remux.filename = ""
        hybrid.options.remux.filename = "After preview"
        hybrid.options.remux.title = "New: metadata title"
        try expect(try hybrid.outputFiles.get().first?.deletingLastPathComponent().lastPathComponent == "New metadata title",
                   "The cleaned subfolder follows the new title")
        hybrid.tracks[hybrid.tracks.count - 1].title = "Renamed subtitle"
        await hybrid.refresh(context: context, queue: queue)
        try expect(!hybrid.analyzing && hybrid.refreshKey(context) == key,
                   "Renaming the output keeps the completed preview and does not restart analysis")
    }

    @MainActor private static func checkAlternateProRes(_ hybrid: HybridModel, movie: URL, fixture: URL, output: URL,
                                                        context: RemuxModel, queue: JobQueue) async throws {
        let alternate = output.appendingPathComponent("Alternate"), candidate = alternate.appendingPathComponent(movie.lastPathComponent)
        try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: candidate)
        hybrid.options.remux.title = "Alternate"
        await hybrid.refresh(context: context, queue: queue)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.proresMovies.contains { $0.url == candidate }, "Changing the folder discovers its own ProRes")
    }
}
