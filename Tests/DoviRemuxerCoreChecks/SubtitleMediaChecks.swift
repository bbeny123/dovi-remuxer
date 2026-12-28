import Foundation
import Synchronization
import DoviRemuxerCore

func checkSubtitleMedia(_ root: URL) throws {
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner()
    func run(_ tool: String, _ arguments: [String]) throws {
        _ = try runner.run(ToolCommand(tools[tool], arguments), job: "Subtitle fixture", stage: "Timing")
    }
    let sup = root.appendingPathComponent("source.sup"), video = root.appendingPathComponent("video.mkv")
    try pgsFixture().write(to: sup)
    try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-t", "8", "-c:v", "libx264", video.path])
    for (name, subtitleOffset, containerOffset, sample) in [("normal", 0, 0, false), ("subtitle-offset", 2000, 0, false), ("container-offset", 0, 10, false), ("sample", 0, 10, true), ("transport", 0, 0, false), ("transport-sample", 0, 0, true)] {
        let transport = name.hasPrefix("transport")
        let mux = root.appendingPathComponent(name + "-mux.mkv"), input = root.appendingPathComponent(name + (transport ? ".m2ts" : ".mkv"))
        try run("mkvmerge", ["--quiet", "-o", mux.path, video.path, "--language", "0:eng", "--sync", "0:\(subtitleOffset)", sup.path])
        if transport {
            try run("ffmpeg", ["-v", "error", "-i", mux.path, "-map", "0", "-c", "copy", input.path])
        } else if containerOffset != 0 {
            try run("ffmpeg", ["-v", "error", "-i", mux.path, "-map", "0", "-c", "copy", "-output_ts_offset", String(containerOffset), input.path])
        } else { try FileManager.default.moveItem(at: mux, to: input) }
        let asset = try Inspector(tools: tools, temp: root).inspect(input, runner: runner)
        var options = ExportOptions(configuration: Configuration()); options.kinds = [.topsubs]; options.maximumY = 2000; options.topsubsOutput = .imagesAndSUP
        options.tempDirectory = root
        options.outputDirectory = root.appendingPathComponent(name + "-output")
        // FFmpeg writes no language for PGS in M2TS.
        options.topsubsLanguages = ExportLanguages(transport ? ["und"] : ["eng"])
        if sample { options.sampleSeconds = 2 }
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let files = try plan.task(tools: tools, service: RPUService(tools: tools, temp: root)).run(runner, { _ in })
        guard let exportedSUP = files.first(where: { $0.pathExtension == "sup" }) else { throw DoviRemuxerError("No exported SUP") }
        var times: [Double] = []
        _ = try PGS.images(exportedSUP, maximumY: 2000) { times.append($0.seconds) }
        let offset = Double(subtitleOffset) / 1000
        try expect(times == (sample ? [1] : [1 + offset, 3 + offset]), "Exported PGS is on the movie playback timeline despite container origin / subtitle offsets")
        guard let indexFile = files.first(where: { $0.lastPathComponent == TopsubsIndex.filename }) else { throw DoviRemuxerError("No TopSubs index") }
        let index = try TopsubsIndex.read(indexFile.deletingLastPathComponent())
        try expect(index.images.map(\.milliseconds) == times.map { Int64(($0 * 1000).rounded()) }, "TopSubs index records verified playback times")
        let parentIndex = try TopsubsIndex.read(indexFile.deletingLastPathComponent().deletingLastPathComponent())
        try expect(parentIndex.images.allSatisfy { $0.file.hasPrefix("Y-2000/") }, "The generated parent folder also resolves its indexed images")
    }
    var options = ExportOptions(configuration: Configuration()); options.kinds = [.topsubs]; options.maximumY = 2000; options.topsubsOutput = .imagesAndSUP
    options.outputDirectory = root.appendingPathComponent("direct-sup"); options.tempDirectory = root
    let plan = try ExportPlan(input: sup, asset: nil, options: options)
    let direct = try plan.task(tools: tools, service: RPUService(tools: tools, temp: root)).run(runner, { _ in })
    let indexFile = direct.first { $0.lastPathComponent == TopsubsIndex.filename }!
    try expect(try TopsubsIndex.read(indexFile.deletingLastPathComponent()).images.map(\.milliseconds) == [1000, 3000], "Direct SUP preserves its original PTS without a fabricated FPS correction")
    try expect(try Data(contentsOf: direct.first { $0.pathExtension == "sup" }!) == Data(contentsOf: sup), "Adding the index never alters standalone SUP data")

    let multiplexed = root.appendingPathComponent("sample-tracks.mkv")
    try run("mkvmerge", ["--quiet", "-o", multiplexed.path, video.path,
                         "--language", "0:eng", "--sync", "0:2000", sup.path, "--language", "0:pol", sup.path])
    let asset = try Inspector(tools: tools, temp: root).inspect(multiplexed, runner: runner)
    for (input, asset, seconds) in [(sup, nil, 0.5), (multiplexed, asset, 2.0)] {
        options.sampleSeconds = seconds; options.topsubsLanguages.all = true
        let plan = try ExportPlan(input: input, asset: asset, options: options)
        let empty = plan.items[0].output
        let warnings = Mutex<[String]>([])
        let task = try plan.task(tools: tools, service: RPUService(tools: tools, temp: root))
        let files = try task.run(runner) { event in
            if event.level == .warning { warnings.withLock { $0.append(event.message) } }
        }
        try expect(!files.contains(empty) && !FileManager.default.fileExists(atPath: empty.path)
                   && !FileManager.default.fileExists(atPath: empty.deletingPathExtension().path)
                   && warnings.withLock { $0.contains("No PGS subtitles in sample") },
                   "A sample before the first subtitle publishes neither an empty SUP nor an empty index")
        if asset != nil {
            let other = plan.items[1].output
            try expect(try files.contains(other) && TopsubsIndex.read(other.deletingPathExtension()).images.map(\.milliseconds) == [1000],
                       "Skipping the first PGS track keeps the populated track and its index")
            let stamps = try files.map(FileStamp.init)
            let resumed = try task.run(runner, { _ in })
            try expect(try resumed.map(FileStamp.init) == stamps, "Retrying an empty sample reuses the successful track and its index")
        } else { try expect(files.isEmpty, "An empty standalone SUP sample has no outputs") }
    }

    let badFolder = root.appendingPathComponent("bad-index")
    try FileManager.default.createDirectory(at: badFolder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: direct.first { $0.pathExtension == "png" }!, to: root.appendingPathComponent("outside.png"))
    try FileManager.default.copyItem(at: root.appendingPathComponent("outside.png"), to: badFolder.appendingPathComponent("valid.png"))
    for image in [TopsubsIndex.Image(id: 0, file: "../outside.png", milliseconds: 1000), .init(id: 0, file: "valid.png", milliseconds: Int64.max), .init(id: Int.max, file: "valid.png", milliseconds: 1000)] {
        try TopsubsIndex(source: "source.sup", images: [image]).data().write(to: badFolder.appendingPathComponent(TopsubsIndex.filename))
        do { _ = try TopsubsIndex.read(badFolder); throw DoviRemuxerError("Accepted invalid image index") }
        catch let failure as DoviRemuxerError { try expect(failure.message != "Accepted invalid image index", "Imported indexes reject paths outside the source folder and unsafe timestamps") }
    }
    print("Subtitle media timing checks passed")
}
