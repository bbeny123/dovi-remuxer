import Foundation
import DoviRemuxerCore

func checkFrameCountReuse(_ root: URL, source: URL, donor: URL, tools: Tools) throws {
    let base = root.appendingPathComponent("HDR10 without RPU.mkv"), runner = ToolRunner(timeout: 45)
    try runner.media(tools["mkvmerge"], ["-o", base.path, "--default-duration", "0:24fps", "=" + source.path])
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("frame-count-cache").path
    let temp = URL(fileURLWithPath: config.tempDirectory), service = RPUService(tools: tools, temp: temp, configuration: config)
    let asset = try Inspector(tools: tools, temp: temp).inspect(base, runner: runner)
    var options = HybridOptions(input: base, configuration: config)
    options.output = .rpu; options.wholeRPU = true; options.sync = .manual; options.shift = 0
    options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("frame-count-results")
    let commands = Recorder<LogEvent>()
    let capture = commands.log
    let plan = try HybridPlan(base: base, donor: donor, asset: asset, options: options)
    let output = try plan.task(tools: tools, service: service).run(runner, capture)[0]
    try expect(try service.summary(output, runner: runner).frames == 12, "HDR10 Hybrid receives the exact frame count from its no-RPU extraction pass")
    try expect(commands.values.filter { $0.stage == LogStage.rpuExtraction && $0.message.contains("ffmpeg") }.count == 1,
               "HDR10 Hybrid counts frames in its only extraction pass")
    commands.removeAll()
    let fresh = RPUService(tools: tools, temp: temp, configuration: config)
    try expect(try fresh.videoFrameCount(base, runner: runner, log: capture) == 12 && commands.values.isEmpty,
               "negative RPU extraction persists its video frame count across service recreation")
    options.remux.sampleSeconds = 0.125
    let sample = try HybridPlan(base: base, donor: donor, asset: asset, options: options).task(tools: tools, service: fresh).run(runner, capture)[0]
    try expect(try fresh.summary(sample, runner: runner).frames == 3 && !commands.values.contains { $0.message.contains("ffmpeg") },
               "a short Hybrid sample reuses the known full frame count without rereading the film")
    var shortConfig = config; shortConfig.tempDirectory = root.appendingPathComponent("sample-count-only").path
    let short = RPUService(tools: tools, temp: URL(fileURLWithPath: shortConfig.tempDirectory), configuration: shortConfig)
    do { _ = try short.extract(base, sampleSeconds: 0.125, fps: 24, runner: runner); throw DoviRemuxerError("Unexpected RPU") }
    catch is NoRPUMetadata { }
    commands.removeAll()
    try expect(try short.videoFrameCount(base, runner: runner, log: capture) == 12 && commands.values.isEmpty,
               "a short sample without RPU keeps the known full frame count")
    let invalidDonor = root.appendingPathComponent("unreadable-donor.bin")
    try Data("not RPU".utf8).write(to: invalidDonor)
    options.sync = .auto; options.remux.sampleSeconds = nil
    do {
        _ = try HybridPlan(base: base, donor: invalidDonor, asset: asset, options: options).prepare(service: fresh, runner: runner, log: capture)
        throw DoviRemuxerError("Auto sync without base RPU accepted")
    } catch let error as DoviRemuxerError { try expect(error.message.contains("Auto sync requires base cuts"), "Auto sync fails before inspecting a donor when the base has no RPU") }
    print("✓ Frame counts from existing full/sample passes, persistent no-RPU cache and early Auto-sync rejection passed.")
}

/// BL without EL is a plain copy of the exported full HEVC. The volume has room for only one of them.
func checkCopyToFullVolume(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let source = root.appendingPathComponent("Noise.mkv"), image = root.appendingPathComponent("small.dmg"), volume = root.appendingPathComponent("small-volume")
    func run(_ tool: URL, _ args: [String]) throws { try runner.media(tool, args) }
    try run(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=gray:size=640x360:rate=24,noise=alls=100:allf=t", "-frames:v", "24", "-c:v", "libx265",
                              "-preset", "ultrafast", "-x265-params", "log-level=error:qp=1", source.path])
    let size = try FileStamp(source).size
    let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
    try run(hdiutil, ["create", "-quiet", "-size", "\(size * 3 / 2 / 1_048_576 + 2)m", "-fs", "ExFAT", "-volname", "CoreCheck", image.path])
    try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    try run(hdiutil, ["attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path])
    // The shared runner may have timed out.
    defer { _ = try? ToolRunner(timeout: 30).run(ToolCommand(hdiutil, ["detach", "-quiet", "-force", volume.path]), job: "Full volume", stage: "Cleanup") }
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("full-volume-temp").path; config.createSubfolder = false
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    func export(_ layer: HEVCLayer) throws -> [URL] {
        var options = ExportOptions(configuration: config)
        options.kinds = [.hevc]; options.layers = [layer]; options.outputDirectory = volume
        return try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: service).run(runner) { _ in }
    }
    let full = try export(.combined)
    do { _ = try export(.base); throw DoviRemuxerError("BL fitted on a full volume") }
    catch let error as NSError where error.domain == NSPOSIXErrorDomain {
        try expect(error.code == Int(ENOSPC), "Copying to a full volume reports the missing space: \(error)")
    }
    try expect(FileManager.default.contentsOfDirectory(atPath: volume.path).filter { $0.hasSuffix(".hevc") } == [full[0].lastPathComponent],
               "A failed copy leaves no partial file on the full volume")
    print("✓ Copying to a full volume fails with an error instead of repeating the write.")
}
