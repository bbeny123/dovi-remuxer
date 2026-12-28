import Foundation
import ImageIO
import Synchronization
import DoviRemuxerCore

func checkPrimaryVideo(_ root: URL) throws {
    let folder = root.appendingPathComponent("primary-video")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 30)
    let service = RPUService(tools: tools, temp: folder)
    func ffmpeg(_ arguments: [String]) throws {
        _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + arguments), job: "Primary video", stage: "fixture")
    }

    let raw = folder.appendingPathComponent("raw.hevc"), injected = folder.appendingPathComponent("injected.hevc")
    try ffmpeg(["-f", "lavfi", "-i", "color=blue:size=128x96:rate=24", "-frames:v", "4", "-c:v", "libx265",
                "-x265-params", "pools=1:frame-threads=1:log-level=error:bframes=0", raw.path])
    let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 4, shift: 0, runner: runner)
    try service.inject(rpu, into: raw, output: injected, source: raw, runner: runner)
    let cover = folder.appendingPathComponent("cover.jpg"), ordinary = folder.appendingPathComponent("ordinary.mp4")
    try ffmpeg(["-f", "lavfi", "-i", "color=red:size=32x32", "-frames:v", "1", "-update", "1", cover.path])
    try ffmpeg(["-r", "24", "-i", injected.path, "-i", cover.path, "-map", "1:v", "-map", "0:v", "-c", "copy",
                "-disposition:v:0", "attached_pic", ordinary.path])
    let source = folder.appendingPathComponent("cover-first.mp4")
    try moveMP4CoverBeforeTracks(ordinary, output: source)

    let probe = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_streams", "-of", "json", source.path]), job: "Cover ordering", stage: "fixture", capture: true)
    let object = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
    let streams = object?["streams"] as? [[String: Any]] ?? []
    try expect((streams.first?["disposition"] as? [String: Int])?["attached_pic"] == 1,
               "Fixture exposes the cover before the movie stream")

    let cold = try VideoDetails.read(source, tools: tools, runner: runner)
    try expect(cold.codec == "hevc" && cold.width == 128 && cold.height == 96 && abs(cold.fps - 24) < 0.001,
               "Cold video metadata reads the movie rather than its cover")
    let warmed = try Tools(configuration: Configuration())
    let asset = try Inspector(tools: warmed, temp: folder).inspect(source, runner: runner)
    let cached = try VideoDetails.read(source, tools: warmed, runner: runner)
    let hdr = try VideoDetails.read(source, frameMetadata: true, tools: warmed, runner: runner)
    try expect(asset.tracks.filter { $0.kind == .video }.count == 1 && cached.width == cold.width && cached.codec == cold.codec
               && hdr.width == cold.width && hdr.codec == cold.codec,
               "Full-probe cache reuse and bounded HDR metadata select the same movie")
    let frameCommands = Mutex<[LogEvent]>([])
    let warmedService = RPUService(tools: warmed, temp: folder)
    let frameCount = try warmedService.videoFrameCount(source, runner: runner) { event in
        if event.level == .command { frameCommands.withLock { $0.append(event) } }
    }
    try expect(frameCount == 4 && frameCommands.withLock { $0.isEmpty },
               "Frame count reuses the full probe and selects the movie rather than its one-frame cover")
    try expect(try warmedService.videoFrameCount(source, firstFrames: 3, runner: runner) == 3
               && warmedService.videoFrameCount(source, firstFrames: 9, runner: runner) == 4,
               "Sample frame count clips to the complete movie")
    let extraction = RPUService(tools: tools, temp: folder.appendingPathComponent("extraction"))
    try expect(try extraction.videoFrameCount(source, runner: runner) == 4, "Frame count excludes the attached cover")
    let extracted = try extraction.extract(source, persistIntermediate: false, runner: runner)
    try expect(try Data(contentsOf: extracted) == Data(contentsOf: rpu), "Independent RPU extraction selects the movie")

    let frame = try CapturedFrame.keyframe(source, seconds: 0, toneMap: .none, tools: warmed, temp: folder, runner: runner)
    let image = CGImageSourceCreateWithURL(frame.image as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    try expect(image?.width == 128 && image?.height == 96, "L5 capture decodes the movie rather than the cover")

    var rules = BatchRules(configuration: Configuration())
    rules.outputDirectory = folder.appendingPathComponent("remux"); rules.tempDirectory = folder
    let remuxed = try RemuxJob(tools: warmed, runner: runner, service: warmedService).run(rules.request(for: asset, subtitles: []))
    let movie = try Inspector(tools: warmed, temp: folder).inspect(remuxed.output, runner: runner)
    try expect(remuxed.format == .mkv && movie.tracks.count == 1 && movie.tracks[0].width == 128 && movie.attachments.count == 1,
               "Remuxing an MP4 with a cover keeps the movie and attaches the cover in MKV")

    var options = ExportOptions(configuration: Configuration())
    options.outputDirectory = folder.appendingPathComponent("outputs"); options.tempDirectory = folder
    options.kinds = [.hevc, .rpu, .png]; options.layers = [.combined]
    options.pictureTimes = [.seconds(0)]; options.toneMap = .none
    let plan = try ExportPlan(input: source, asset: asset, options: options)
    let outputs = try plan.task(tools: warmed, service: service).run(runner) { _ in }
    let hevc = plan.items.first { $0.kind == .hevc }!.output
    let metadata = plan.items.first { $0.kind == .rpu }!.output
    let png = plan.items.first { $0.kind == .png }!.output
    let reference = folder.appendingPathComponent("reference.hevc")
    // Explicit index 1 is the movie in this fixture, independently of the production selector.
    try ffmpeg(["-i", source.path, "-map", "0:1", "-c:v", "copy", "-bsf:v", "hevc_mp4toannexb", "-f", "hevc", reference.path])
    let exportedImage = CGImageSourceCreateWithURL(png as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    try expect(outputs.count == 3 && Data(contentsOf: hevc) == Data(contentsOf: reference), "HEVC export preserves the main movie bitstream")
    try expect(try Data(contentsOf: metadata) == Data(contentsOf: rpu), "RPU export reads the movie metadata, not the cover")
    try expect(exportedImage?.width == 128 && exportedImage?.height == 96, "PNG export decodes the movie rather than the cover")
    print("✓ Primary video: cover-first MP4, cold/cached metadata, HDR read, L5 capture and HEVC/RPU/PNG export.")
}

private func moveMP4CoverBeforeTracks(_ input: URL, output: URL) throws {
    let data = try Data(contentsOf: input)
    func atoms(in range: Range<Int>) throws -> [(type: String, bytes: Range<Int>)] {
        var result: [(String, Range<Int>)] = [], offset = range.lowerBound
        while offset < range.upperBound {
            guard range.upperBound - offset >= 8 else { throw DoviRemuxerError("Truncated fixture atom") }
            let size = data[offset..<offset + 4].reduce(0) { $0 * 256 + Int($1) }
            guard size >= 8, size <= range.upperBound - offset else { throw DoviRemuxerError("Invalid fixture atom size") }
            result.append((String(decoding: data[offset + 4..<offset + 8], as: UTF8.self), offset..<offset + size))
            offset += size
        }
        return result
    }
    guard let movie = try atoms(in: 0..<data.count).first(where: { $0.type == "moov" }) else {
        throw DoviRemuxerError("Fixture has no movie atom")
    }
    let children = try atoms(in: movie.bytes.lowerBound + 8..<movie.bytes.upperBound)
    guard let cover = children.first(where: { $0.type == "udta" }), children.contains(where: { $0.type == "trak" }) else {
        throw DoviRemuxerError("Fixture has no cover metadata or track")
    }
    // Atom sizes and media offsets stay unchanged; only movie child order changes.
    var result = Data(data[..<(movie.bytes.lowerBound + 8)]), inserted = false
    for child in children where child.bytes != cover.bytes {
        if child.type == "trak", !inserted { result.append(data[cover.bytes]); inserted = true }
        result.append(data[child.bytes])
    }
    result.append(data[movie.bytes.upperBound...])
    try result.write(to: output)
}
