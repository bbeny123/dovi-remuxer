import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridSources(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), fm = FileManager.default
        let source = root.appendingPathComponent("Hybrid L5 source.mkv"), donor = root.appendingPathComponent("Hybrid donor.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: donor)
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: source, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        for analysis in [false, true] {
            hybrid.detectL5(analysis: analysis, context: context)
            try await waitUntil { !hybrid.analyzing }
        }
        try expect(hybrid.options.fix.detectionArea != nil && hybrid.generationOptions.analysisL5.detectionArea != nil,
                   "Both output and analysis L5 have real detected values")
        try fm.removeItem(at: source)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        try expect(hybrid.needsDetection, "Same-path Base replacement requires fresh metadata")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.l5Detection == nil && hybrid.options.fix.detectionArea == nil
                   && hybrid.generationOptions.analysisL5.detectionArea == nil,
                   "Reanalyzing a replaced Base clears both stale L5 detections")
        try fm.removeItem(at: donor)
        try fm.copyItem(at: root.appendingPathComponent("B.2023.mp4"), to: donor)
        try expect(hybrid.needsDetection, "Same-path Donor replacement requires fresh metadata")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(!hybrid.needsDetection && hybrid.donorAsset?.tracks.first?.sourceStamp == (try? FileStamp(donor)),
                   "Donor refresh installs metadata for the replacement")

        try await checkLateL5(context: configured, root: root)
        try await checkAnalysisDrop(context: configured, root: root)
        try await checkDeferredExtraction(context: configured, root: root)
        try await checkHybridOutputs(context: configured, root: root)
        try await checkLostGenerateCandidate(context: configured, root: root)
        try await checkHybridPreviewInputs(context: configured, root: root)
        print("✓ Hybrid source freshness, late L5, analysis replacement and deferred extraction passed.")
    }
    @MainActor private static func checkLateL5(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        for analysis in [false, true] {
            // Both kinds share the freshness check and differ only in the settings they write.
            try await concurrently(analysis ? ["manual"] : ["source", "manual", "tools", "count"]) { change in
                let directory = root.appendingPathComponent("late-l5-\(analysis)-\(change)")
                let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: directory)
                defer { gate.release() }
                let source = directory.appendingPathComponent("Movie.mkv")
                try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
                let hybrid = HybridModel(configuration: context.configuration)
                hybrid.load(base: source, donor: nil, context: context)
                try await waitUntil { !hybrid.busy }
                hybrid.detectL5(analysis: analysis, context: context)
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                let manual = ActiveArea(top: 1, bottom: 1)
                switch change {
                case "source":
                    try fm.removeItem(at: source)
                    try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
                case "manual": hybrid.setL5(manual, analysis: analysis)
                case "tools": context.tools = try Tools(configuration: context.configuration)
                default: context.configuration.l5SampleCount = context.configuration.l5SampleCount == 2 ? 3 : 2
                }
                gate.release()
                try await waitUntil { !hybrid.analyzing }
                let fix = analysis ? hybrid.generationOptions.analysisL5 : hybrid.options.fix
                try expect(hybrid.l5Detection == nil && fix.detectionArea == nil,
                           "A late L5 result from an obsolete source or choice is not applied")
                if change == "manual" {
                    try expect(fix.l5Mode == .manual && fix.area == manual, "Late L5 detection preserves the newer manual area")
                }
            }
        }
    }
    @MainActor private static func checkAnalysisDrop(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        try await concurrently([false, true]) { empty in
            let directory = root.appendingPathComponent("analysis-drop-\(empty)")
            let (context, gate) = try gatedModel(configured, tool: "ffmpeg", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.mkv"), blank = directory.appendingPathComponent("empty")
            try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
            try fm.createDirectory(at: blank, withIntermediateDirectories: true)
            let hybrid = HybridModel(configuration: context.configuration)
            hybrid.load(base: source, donor: nil, context: context)
            try await waitUntil { !hybrid.busy }
            hybrid.detectL5(analysis: false, context: context)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            try expect(hybrid.drop([empty ? blank : directory], context: context, detect: false), "Folder drop can replace analysis")
            gate.release()
            try await waitUntil { !hybrid.busy && context.lightRunners.isEmpty }
            try expect(!hybrid.analyzing && hybrid.runner == nil && hybrid.base == source,
                       "Empty or same-source folder discovery clears the retired analysis state")
            hybrid.detectL5(analysis: false, context: context)
            try await waitUntil { !hybrid.analyzing }
            try expect(hybrid.l5Detection != nil, "L5 detection can run again after folder discovery")
        }
    }
    @MainActor private static func checkDeferredExtraction(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        try await concurrently([false, true]) { changingDonor in
            let directory = root.appendingPathComponent("deferred-extract-\(changingDonor)")
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.hevc")
            try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
            let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
            hybrid.load(base: source, donor: nil, context: context, detect: false)
            hybrid.extractRPU(context: context, queue: queue)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if changingDonor { context.session.setDonor(root.appendingPathComponent("A.2024.mkv")) }
            else { context.session.remove([source]) }
            hybrid.synchronizeSources(context)
            gate.release()
            try await waitUntil { !hybrid.busy && context.lightRunners.isEmpty }
            try expect(queue.jobs.isEmpty && hybrid.donor == context.session.donor && (changingDonor || hybrid.base == nil),
                       "A deferred extraction reconciles shared selections and does not enqueue its obsolete request")
        }
    }

    @MainActor static func checkHybridChangedTracks(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), queue = JobQueue(), directory = root.appendingPathComponent("hybrid-changed-tracks"), fm = FileManager.default
        guard let tools = context.tools else { throw DoviRemuxerError("Changed tracks require tools") }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("Base.mkv"), changed = directory.appendingPathComponent("Changed.mkv")
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: base)
        try await Task.detached {
            _ = try ToolRunner().run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", base.path, "-map", "0:v:0", "-c", "copy", changed.path]), job: "Changed tracks", stage: "Fixture")
        }.value
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: base, donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        func warned() -> Bool { context.logs.contains { $0.level == .warning && $0.source == base } }
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(!warned(), "Reading the same tracks again gives no warning")
        guard let video = hybrid.tracks.firstIndex(where: { $0.kind == .video }) else { throw DoviRemuxerError("Missing Base video") }
        hybrid.tracks[video].title = "Chosen title"
        try fm.removeItem(at: base); try fm.moveItem(at: changed, to: base)
        hybrid.detect(context)
        await hybrid.submitWhenReady(context: context, queue: queue)
        try await waitUntil { !hybrid.busy }
        try expect(warned() && queue.jobs.isEmpty, "Changed tracks warn about the reset choices and stop the waiting Run")
        try expect(hybrid.error?.contains("Source tracks changed") == true, "The stopped Run explains the reset: \(hybrid.error ?? hybrid.status)")

        hybrid.options.fps = "25"
        hybrid.load(base: root.appendingPathComponent("C.2022.ts"), donor: nil, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.options.fps.isEmpty, "Another Base does not inherit the FPS entered for the previous one")
    }

    /// The Base must exceed a pipe buffer, because dovi_tool stops reading it once it finds no RPU.
    @MainActor static func checkHDR10Replacement(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), queue = JobQueue(), directory = root.appendingPathComponent("hdr10-replacement")
        guard let tools = context.tools else { throw DoviRemuxerError("HDR10 replacement requires tools") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("HDR10.mkv"), donor = directory.appendingPathComponent("Donor.bin")
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=24", "-frames:v", "48", "-vf", "noise=alls=40:allf=t",
                "-c:v", "libx265", "-preset", "ultrafast", "-crf", "12", "-pix_fmt", "yuv420p10le",
                "-x265-params", "log-level=error:colorprim=9:transfer=16:colormatrix=9", base.path]), job: "HDR10 replacement", stage: "Fixture")
            try FileManager.default.copyItem(at: service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 48, shift: 0, runner: runner), to: donor)
        }.value
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.outputPath = directory.appendingPathComponent("output").path; hybrid.tempPath = directory.appendingPathComponent("temp").path
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.donor); hybrid.options.output = .mkv; hybrid.options.fix.l5Mode = .manual
        hybrid.setShift(0, session: context.session)
        await hybrid.refresh(context: context)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.canRun(context: context), "Replace RPU is ready for an HDR10 Base: \(hybrid.error ?? hybrid.status)")
        await hybrid.submitWhenReady(context: context, queue: queue)
        try await waitUntil { !queue.jobs.isEmpty && !queue.hasWork }
        guard let output = queue.jobs[0].results.first else { throw DoviRemuxerError("HDR10 replacement failed: \(queue.jobs[0].events.last?.message ?? "")") }
        try expect(try Inspector(tools: tools, temp: context.configuration.tempURL).inspect(output, runner: ToolRunner()).tracks.first?.dvProfile == 8,
                   "An HDR10 movie becomes Dolby Vision through Hybrid")
    }
}
