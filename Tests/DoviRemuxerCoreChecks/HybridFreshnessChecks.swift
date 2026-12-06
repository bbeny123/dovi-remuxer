import Foundation
import DoviRemuxerCore
import Synchronization

func checkHybridDonorFreshness(_ root: URL, base: URL, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools, donor = root.appendingPathComponent("Video-only Donor.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["--quiet", "--default-duration", "0:24fps", "-o", donor.path, base.path]), job: "Donor freshness", stage: "Fixture")
    let inspector = Inspector(tools: tools, temp: root)
    let baseAsset = try inspector.inspect(base, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    try expect(donorAsset.tracks.count == 1 && donorAsset.tracks[0].kind == .video, "video-only Donor fixture")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: donor.path)
    var config = Configuration(); config.tempDirectory = root.path
    var options = HybridOptions(input: base, configuration: config)
    options.output = .mkv; options.useDonorRPU = false; options.sync = .manual; options.fps = "24"
    options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.remux.outputDirectory = root.appendingPathComponent("stale-donor-output")
    let plan = try HybridPlan(base: base, donor: donor, asset: baseAsset, options: options, donorAsset: donorAsset)
    let commands = Mutex(0)
    var failure = ""
    do { _ = try plan.task(tools: tools, service: service).run(runner) { event in
        if event.level == .command { commands.withLock { $0 += 1 } }
    } } catch { failure = error.localizedDescription }
    try expect(failure.contains("metadata was read") && commands.withLock { $0 == 0 }
               && !FileManager.default.fileExists(atPath: try plan.outputURL().path),
               "stale video-only Donor metadata stops container Hybrid before any media processing")
    options.output = .hevc
    let output = try HybridPlan(base: base, donor: donor, asset: baseAsset, options: options, donorAsset: donorAsset)
        .task(tools: tools, service: service).run(runner, { _ in })[0]
    try expect(try service.summary(service.extract(output, runner: runner), runner: runner).frames == 6,
               "HEVC output does not depend on unused Donor container metadata")
}
