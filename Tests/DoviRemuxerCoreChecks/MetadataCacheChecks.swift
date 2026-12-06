import Foundation
import Synchronization
import DoviRemuxerCore

func checkMetadataCache(_ root: URL, source: URL, expectedPeakNits: Double) throws {
    try checkConcurrentMetadata(root, source: source)
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 20)
    let commands = Mutex<[LogEvent]>([])
    let log: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event) } } }
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner, log: log)
    let another = Inspector(tools: tools, temp: root.appendingPathComponent("another-working-directory"))
    try expect(another.cached(source)?.tracks == asset.tracks,
               "Passive metadata remains available to other workspaces after changing the Working directory")
    try expect(commands.withLock { !$0.contains { $0.tool == "mkvmerge" } } && asset.tracks.allSatisfy { $0.mkvID == nil },
               "ordinary inspection does not run mkvmerge or invent its track IDs")
    let video = try VideoDetails.read(source, tools: tools, runner: runner, log: log)
    let service = RPUService(tools: tools, temp: root)
    let report = try service.mediaReport(source, runner: runner, log: log)
    try expect(!asset.tracks.isEmpty && video.codec == "hevc" && (report.width ?? 0) > 0, "shared cached JSON retains the inspector and video report fields")
    do {
        _ = try service.videoFrameCount(source, runner: runner, log: log)
        throw DoviRemuxerError("A movie without nb_frames unexpectedly reported an exact frame count")
    } catch is VideoScanRequired { }
    try expect(commands.withLock { $0.filter { $0.tool == "ffprobe" }.count == 1 && $0.filter { $0.tool == "mediainfo" }.count == 1 },
               "Inspection, video header, missing frame count and structured MediaInfo share one probe and one MediaInfo JSON read")
    try expect(commands.withLock { LogLayout.rows($0).filter(\.startsSource).count == 1 && $0.allSatisfy { $0.stage == LogStage.metadata && $0.source == source } },
               "real ffprobe and MediaInfo commands belong to one metadata operation for the exact source")
    var options = RemuxOptions(input: source, configuration: Configuration())
    options.outputDirectory = root.appendingPathComponent("metadata-preview"); options.tempDirectory = root; options.format = .mp4
    var tracks = TrackSelection.apply(to: asset.tracks, audioLanguages: [], srtLanguages: [])
    tracks[0].title = "Manual video name"
    var request = RemuxRequest(asset: asset, tracks: tracks, options: options)
    _ = try request.identifyForMKV(tools: tools, runner: runner, log: log)
    try expect(commands.withLock { !$0.contains { $0.tool == "mkvmerge" } }, "MP4 never requests mkvmerge IDs")
    request.options.format = .mkv
    let identified = try request.identifyForMKV(tools: tools, runner: runner, log: log)
    try expect(identified.chosen.allSatisfy { $0.mkvID != nil } && identified.tracks.map(\.title) == tracks.map(\.title)
               && identified.tracks.map(\.selected) == tracks.map(\.selected), "lazy identification preserves manual track names and selection")
    try expect(try RemuxExecution(plan: identified.plan(), tools: tools).mux.arguments.contains("--track-order"), "lazy IDs produce a complete MKV command")
    _ = try request.identifyForMKV(tools: tools, runner: runner, log: log)
    try expect(commands.withLock { $0.filter { $0.tool == "mkvmerge" }.count == 1 }, "MKV identification is shared in RAM across repeated command preparation")
    commands.withLock { $0.removeAll() }
    let full = try MediaReport.fullText(source, tools: tools, runner: runner, log: log)
    let repeated = try Inspector(tools: tools, temp: root).fullText(source, runner: runner, log: log)
    try expect(full == repeated && commands.withLock { $0.count == 1 && $0[0].tool == "mediainfo" && !$0[0].message.contains("--Output") },
               "plain MediaInfo has its own cache, preserving the unflagged tool's text")
    commands.withLock { $0.removeAll() }
    let hdr = try VideoDetails.read(source, frameMetadata: true, tools: tools, runner: runner, log: log)
    _ = try VideoDetails.read(source, frameMetadata: true, tools: tools, runner: runner, log: log)
    try expect(hdr.isHDR && hdr.peakNits == expectedPeakNits && commands.withLock { $0.isEmpty },
               "Shared probe and MediaInfo JSON provide the same HDR peak without probing frames again")
    let coldHDR = try VideoDetails.read(source, frameMetadata: true, tools: Tools(configuration: Configuration()), runner: runner, log: log)
    try expect(coldHDR.peakNits == hdr.peakNits && commands.withLock { $0.count == 1 && $0[0].message.contains("%+#5") },
               "Without shared metadata the bounded frame query still obtains the correct HDR peak")
    let cancelled = ToolRunner(); cancelled.cancel()
    do { _ = try another.inspect(source, runner: cancelled); throw DoviRemuxerError("Cancelled Inspector cache hit accepted") }
    catch is CancellationError { }
    do { _ = try VideoDetails.read(source, tools: tools, runner: cancelled); throw DoviRemuxerError("Cancelled cache hit accepted") }
    catch is CancellationError { }
    let stamp = try FileStamp(source)
    try FileManager.default.setAttributes([.modificationDate: stamp.modified.addingTimeInterval(10)], ofItemAtPath: source.path)
    try expect(another.cached(source) == nil, "A changed source cannot inherit a parsed asset cached in another workspace")
    commands.withLock { $0.removeAll() }
    _ = try VideoDetails.read(source, tools: tools, runner: runner, log: log)
    _ = try MediaReport.read(source, tools: tools, runner: runner, log: log)
    try expect(commands.withLock { $0.filter { $0.tool == "ffprobe" }.count == 1 && $0.filter { $0.tool == "mediainfo" }.count == 1 },
               "a changed file stamp invalidates both metadata tools' caches")
    do { _ = try request.identifyForMKV(tools: tools, runner: runner); throw DoviRemuxerError("Stale MKV metadata accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("changed"), "lazy identification rejects source changes before matching IDs") }
    try checkDualTrackHDRMetadata(root, tools: tools, runner: runner)
    print("✓ Shared metadata cache: probe/MediaInfo reuse, independent plain text/HDR queries, cancellation and source invalidation.")
}

private func checkDualTrackHDRMetadata(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    let source = root.appendingPathComponent("HDR enhancement first.m2ts")
    let hdr = "pools=none:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc"
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error",
        "-f", "lavfi", "-i", "color=size=64x48:rate=24:duration=1",
        "-f", "lavfi", "-i", "color=size=128x72:rate=24:duration=1",
        "-map", "0:v", "-map", "1:v", "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
        "-x265-params:v:0", hdr + ":max-cll=2000,400", "-x265-params:v:1", hdr + ":max-cll=4000,400",
        "-streamid", "0:4117", "-streamid", "1:4113", "-mpegts_m2ts_mode", "1", source.path]),
        job: "Metadata cache", stage: "HDR layers fixture")
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    try expect(asset.tracks.filter { $0.kind == .video }.map(\.index) == [1], "The fixture signals BL as the second video")
    let commands = Mutex<[LogEvent]>([])
    let video = try VideoDetails.read(source, frameMetadata: true, tools: tools, runner: runner) { event in
        if event.level == .command { commands.withLock { $0.append(event) } }
    }
    try expect(video.width == 128 && video.peakNits == 4000 && commands.withLock { $0.isEmpty },
               "Cached HDR peak comes from the same BL track as the preview, without another probe")
}

private func checkConcurrentMetadata(_ root: URL, source: URL) throws {
    enum Scenario: CaseIterable { case probe, structured, hdr, cancelledProducer, timedOutProducer, cancelledWaiter }
    for scenario in Scenario.allCases {
        let tools = try Tools(configuration: Configuration())
        let producer = ToolRunner(timeout: scenario == .timedOutProducer ? 0.6 : 10), waiter = ToolRunner(timeout: 10)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let producerDone = DispatchSemaphore(value: 0), waiterStarted = DispatchSemaphore(value: 0), waiterDone = DispatchSemaphore(value: 0)
        let firstResult = Mutex<Result<Void, Error>?>(nil), secondResult = Mutex<Result<Void, Error>?>(nil)
        let commands = Mutex<[String: Int]>([:]), blocked = Mutex(false)
        let log: LogSink = { event in if event.level == .command, let tool = event.tool { commands.withLock { $0[tool, default: 0] += 1 } } }
        DispatchQueue.global().async {
            let result = Result {
                let gated: LogSink = { event in
                    log(event)
                    if event.level == .command, scenario != .structured || event.message.contains("--Output=JSON"),
                       blocked.withLock({ held in if held { return false }; held = true; return true }) {
                        entered.signal(); _ = release.wait(timeout: .now() + 5)
                    }
                }
                switch scenario {
                case .probe, .structured: _ = try Inspector(tools: tools, temp: root).inspect(source, runner: producer, log: gated)
                case .hdr: _ = try VideoDetails.read(source, frameMetadata: true, tools: tools, runner: producer, log: gated)
                default: _ = try MediaReport.fullText(source, tools: tools, runner: producer, log: gated)
                }
            }
            firstResult.withLock { $0 = result }; producerDone.signal()
        }
        defer { release.signal() }
        try expect(entered.wait(timeout: .now() + 5) == .success, "The metadata producer starts before its dependent reader")
        DispatchQueue.global().async {
            waiterStarted.signal()
            let result = Result {
                switch scenario {
                case .structured: _ = try Inspector(tools: tools, temp: root).inspect(source, runner: waiter, log: log)
                case .probe, .hdr:
                    let video = try VideoDetails.read(source, tools: tools, runner: waiter, log: log)
                    try expect(video.codec == "hevc" && video.width > 0 && video.fps > 0,
                               "A shared pending probe supplies a complete video header")
                default: _ = try MediaReport.fullText(source, tools: tools, runner: waiter, log: log)
                }
            }
            secondResult.withLock { $0 = result }; waiterDone.signal()
        }
        try expect(waiterStarted.wait(timeout: .now() + 5) == .success, "The dependent metadata reader has started")
        if scenario == .cancelledWaiter {
            waiter.cancel()
            try expect(waiterDone.wait(timeout: .now() + 1) == .success, "A waiting reader can stop before its producer finishes")
        } else {
            try expect(waiterDone.wait(timeout: .now() + 0.15) == .timedOut,
                       "A video header or repeated MediaInfo waits for the running compatible query")
        }
        if scenario == .cancelledProducer { producer.cancel() }
        if scenario == .timedOutProducer {
            Thread.sleep(forTimeInterval: 0.6)
            do { try producer.checkCancellation(); throw DoviRemuxerError("Producer did not time out") }
            catch let error as DoviRemuxerError { try expect(error.message == "Analysis timed out.", "The producer deadline expires while held") }
        }
        release.signal()
        try expect(producerDone.wait(timeout: .now() + 10) == .success, "The metadata producer settles")
        if scenario != .cancelledWaiter { try expect(waiterDone.wait(timeout: .now() + 10) == .success, "The dependent metadata reader settles") }
        if scenario == .cancelledProducer || scenario == .timedOutProducer {
            try expect((try? firstResult.withLock { try $0!.get() }) == nil, "The stopped producer retains its own error")
            try secondResult.withLock { try $0!.get() }
            try expect(commands.withLock { $0["mediainfo"] == 2 }, "An active reader retries after another reader's Stop or timeout")
        } else {
            try firstResult.withLock { try $0!.get() }
            if scenario == .cancelledWaiter {
                do { try secondResult.withLock { try $0!.get() }; throw DoviRemuxerError("Cancelled waiter succeeded") }
                catch is CancellationError { }
            } else { try secondResult.withLock { try $0!.get() } }
            let tool = scenario == .cancelledWaiter || scenario == .structured ? "mediainfo" : "ffprobe"
            try expect(commands.withLock { $0[tool] == 1 }, "Compatible concurrent metadata readers launch only one query per tool")
            if scenario == .structured {
                try expect(commands.withLock { $0["ffprobe"] == 1 }, "A delayed MediaInfo JSON does not repeat the preceding probe")
            }
        }
    }
    print("✓ Concurrent metadata: full/header reuse, waiting-reader Stop and independent producer cancellation/deadlines.")
}
