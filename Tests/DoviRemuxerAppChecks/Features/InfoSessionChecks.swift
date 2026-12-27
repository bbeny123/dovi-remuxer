import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfoRawSampleRate(context: RemuxModel, root: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Info Sample requires media tools") }
        let raw = root.appendingPathComponent("info-sample-source.hevc")
        let source = root.appendingPathComponent("info-sample-dv.hevc")
        let container = root.appendingPathComponent("info-sample-25fps.mkv")
        let service = context.rpuServiceFor(tools, temp: try context.directories.info.workingDirectory)
        try await Task.detached {
            let runner = ToolRunner(timeout: 30)
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x64:r=25",
                "-frames:v", "25", "-c:v", "libx265", "-x265-params", "bframes=0:pools=1:frame-threads=1:log-level=error",
                raw.path]), job: "Info Sample fixture", stage: "Fixture")
            let rpu = try service.sync(RPUFixtures.file("profile8.bin"),
                                       baseFrames: 25, shift: 0, runner: runner)
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-i", raw.path, "-r", rpu.path, "-o", source.path]),
                               job: "Info Sample fixture", stage: "Fixture")
            _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", container.path, "--default-duration", "0:25fps", "=" + source.path]),
                               job: "Info Sample fixture", stage: "Fixture")
        }.value
        let info = InfoModel(configuration: context.configuration), queue = JobQueue()
        info.setInputs([source], session: SourceSession())
        info.tab = .cuts; info.sampleSeconds = 0.5; info.fps = "48"
        info.extractRPU(context: context, queue: queue)
        try expect(!queue.jobs.isEmpty, "A raw HEVC sample queues extraction")
        try await waitUntil { !queue.hasWork }
        info.refresh(context: context, queue: queue)
        try await waitUntil { !info.busy }
        guard let sample = info.cutResults.first else { throw DoviRemuxerError("Missing sample cuts: \(info.error ?? info.status)") }
        try expect(sample.fps == 48 && SceneCuts(edl: sample.edl(), fps: "48").frames == [0, 24],
                   "Info EDL covers the whole extracted sample at the entered FPS")
        info.tab = .information
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.reports.first?.contains("Consecutive scene cuts at start: No\nConsecutive scene cuts at end: No") == true,
                   "A complete cut list with one scene has no consecutive cuts at either edge")
        await info.refreshRPUAvailability(info.rpuAvailabilityRequest(context), context: context)
        try expect(info.rpuAvailability(context: context, queue: queue)[source] == .available
                   && info.referenceFrameCount(context: context) == 24,
                   "Report reuses the 24-frame RPU extracted for a half second at 48 FPS")

        let compare = InfoModel(configuration: context.configuration, comparison: true)
        compare.originals = true; compare.tab = .cuts
        compare.setInputs([container], session: SourceSession())
        compare.extractRPU(context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        compare.refresh(context: context, queue: queue)
        try await waitUntil { !compare.busy }
        compare.refresh(context: context, queue: queue)
        try await waitUntil { !compare.busy }
        guard let original = compare.cutResults.first else { throw DoviRemuxerError("Missing comparison cuts: \(compare.error ?? compare.status)") }
        try expect(original.fps == 25 && SceneCuts(edl: original.edl(), fps: "25").frames == [0, 25],
                   "RPU Compare EDL covers the whole source at the detected container FPS")
        print("PASS: Info Sample shares the raw HEVC rate and complete EDL ranges use sample or source FPS")
    }

    @MainActor static func checkInfoStoragePolicy(context configured: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("info-storage-policy"), fm = FileManager.default
        let (context, gate) = try gatedModel(configured, tool: "dovi_tool", root: folder)
        defer { gate.release() }
        let source = folder.appendingPathComponent("Original.bin")
        try fm.copyItem(at: RPUFixtures.file("profile8.bin"), to: source)
        let info = InfoModel(), queue = JobQueue()
        info.setInputs([source], session: SourceSession()); info.tab = .plots
        info.plotTrim = 0
        info.perform(.plots, context: context, queue: queue)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        context.configuration.findRPUAtSource.toggle()
        gate.release()
        try await waitUntil { !info.busy }
        try expect(info.plots.isEmpty && info.error == nil, "Old-policy plots cannot publish under the current RPU policy")
        info.refresh(context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.plots.contains { $0 != nil } && info.error == nil,
                   "Info can refresh plots using current storage settings: \(info.error ?? info.status)")
    }

    @MainActor static func checkInfoToolSession(context configured: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("info-tool-session"), fm = FileManager.default
        let (context, gate) = try gatedModel(configured, tool: "mediainfo", root: folder)
        defer { gate.release() }
        let source = folder.appendingPathComponent("Movie.mkv")
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        let info = InfoModel(), queue = JobQueue()
        info.setInputs([source], session: SourceSession())
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        try "#!/bin/sh\nprintf '%s\\n' 'Current tool session'\n".write(to: gate.wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.wrapper.path)
        context.tools = try Tools(configuration: context.configuration)
        gate.release()
        try await waitUntil { !info.busy }
        try expect(info.reports.isEmpty && info.error == nil, "Info rejects a result from a replaced tool session")
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.reports.joined().contains("Current tool session") && info.error == nil,
                   "A fresh tool session cannot read an older in-flight report from the analysis cache: \(info.error ?? info.status)")
    }

    @MainActor static func checkCancelledReport(context configured: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("info-cancelled-report")
        let (context, gate) = try gatedModel(configured, tool: "mediainfo", root: folder)
        defer { gate.release() }
        let info = InfoModel(), queue = JobQueue()
        info.setInputs([root.appendingPathComponent("A.2024.mkv")], session: SourceSession())
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        info.cancel()
        try await waitUntil { !info.busy && context.lightRunners.isEmpty }
        gate.release()
        try expect(info.reports.isEmpty && info.error == nil, "A cancelled report shows neither a result nor an error")
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.reports.first?.isEmpty == false && info.error == nil, "A cancelled report can be read again")
    }

    @MainActor static func checkInfoSourceIdentity(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("info-replacement")
        let (context, gate) = try gatedModel(configured, tool: "mediainfo", root: directory)
        defer { gate.release() }
        let a = directory.appendingPathComponent("A.bin"), b = directory.appendingPathComponent("B.mkv")
        try fm.copyItem(at: RPUFixtures.file("profile8.bin"), to: a)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: b)
        let info = InfoModel(), session = SourceSession(), queue = JobQueue()
        info.setInputs([a, b], session: session); info.reports = ["Previous report"]
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
        try Data("Replaced RPU".utf8).write(to: a)
        gate.release()
        try await waitUntil { !info.busy }
        try expect(info.reports.isEmpty && info.error != nil,
                   "Whole-report publication rejects replacement of an earlier source and clears the old visible report")

        let l5Directory = root.appendingPathComponent("info-l5-replacement")
        let (l5Context, captureGate) = try gatedModel(configured, tool: "ffmpeg", root: l5Directory, pauseAt: 2)
        defer { captureGate.release() }
        let source = l5Directory.appendingPathComponent("Video.mkv"), fixture = root.appendingPathComponent("l5-bars.mkv")
        try fm.copyItem(at: fixture, to: source)
        let l5 = InfoModel(), l5Session = SourceSession()
        l5.setCaptureInput(source, session: l5Session)
        l5.perform(.detectL5, context: l5Context, queue: queue)
        try await waitUntil { fm.fileExists(atPath: captureGate.entered.path) }
        try fm.removeItem(at: source); try fm.copyItem(at: fixture, to: source)
        captureGate.release()
        try await waitUntil { !l5.busy }
        try expect(l5.l5Detection == nil && l5.captured == nil && l5.captureError != nil,
                   "A source replaced between L5 samples cannot publish mixed detection data")
        l5.perform(.detectL5, context: l5Context, queue: queue)
        try await waitUntil { !l5.busy }
        try expect(l5.l5Detection != nil && l5.captured != nil, "Fresh L5 detection succeeds after source replacement")
        try fm.removeItem(at: source); try fm.copyItem(at: fixture, to: source)
        l5.perform(.capture, context: l5Context, queue: queue)
        try await waitUntil { !l5.busy }
        try expect(l5.captured != nil && l5.l5Detection == nil && l5.captureStamp == (try FileStamp(source)),
                   "A replacement capture discards all old detection samples instead of relabelling them")
    }
}
