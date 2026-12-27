import Foundation
import DoviRemuxerCore
import Synchronization

func generateSource(_ root: URL, tools: Tools, runner: ToolRunner) throws -> URL {
    let source = root.appendingPathComponent("Zero minimum.hevc")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x128:rate=24", "-frames:v", "12", "-vf", "format=yuv420p10le", "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,0):max-cll=1000,400", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", source.path]), job: "fixture", stage: "fixture")
    return source
}

func generateCuts(_ root: URL) throws -> URL {
    let cuts = root.appendingPathComponent("generate-cuts.txt")
    try "0\n2\n4\n6\n8\n10\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    return cuts
}

/// 12 frames with a cut every other frame and a letterbox in frames 4-7.
func generateRPU(service: RPUService, runner: ToolRunner) throws -> URL {
    let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 12, shift: 0, runner: runner)
    let cuts = Dictionary(uniqueKeysWithValues: (0..<12).map { ("\($0)-\($0)", $0.isMultiple(of: 2)) })
    let presets = [0, 8].enumerated().map { ["id": $0.offset, "top": $0.element, "bottom": $0.element, "left": 0, "right": 0] }
    return try service.edit(rpu, json: JSONSerialization.data(withJSONObject: [
        "scene_cuts": cuts, "active_area": ["presets": presets, "edits": ["all": 0, "4-7": 1]]
    ]), runner: runner)
}

/// Runs Generate until its ProRes is published, just before the analysis.
func renderProRes(_ plan: GeneratePlan, service: RPUService, configuration: Configuration, log: @escaping LogSink = { _ in }) throws {
    let runner = ToolRunner(timeout: 45)
    do {
        _ = try plan.task(tools: service.tools, service: service, configuration: configuration).run(runner) { event in
            log(event)
            if event.stage.hasPrefix("cm_analyze"), event.level == .stage { runner.cancel() }
        }
        throw DoviRemuxerError("Generate should stop before analysis")
    } catch is CancellationError {}
}

private func checkUnsupportedGenerateInputs(_ root: URL, source: URL, movie mov: URL, configuration: Configuration, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools, movStamp = try FileStamp(mov)
    let hlg = root.appendingPathComponent("Unsupported HLG.mkv")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", hlg.path, "--default-duration", "0:24fps", "--color-transfer-characteristics", "0:18", "=" + source.path]), job: "HLG fixture", stage: "fixture")
    let sdr = root.appendingPathComponent("Unsupported SDR.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=128x128:rate=24", "-frames:v", "4",
        "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt709:transfer=bt709:colormatrix=bt709",
        sdr.path]), job: "SDR fixture", stage: "fixture")
    for (input, reason) in [(hlg, "HLG"), (sdr, "different transfer function")] {
        let events = Mutex<[LogEvent]>([])
        let extraction = try GeneratePlan(source: input, options: GenerateOptions(input: input, configuration: configuration))
        let result = Result { try extraction.extractRPU(service: service, runner: runner) { event in events.withLock { $0.append(event) } } }
        guard case .failure(let error) = result else { throw DoviRemuxerError("Generate accepted \(input.lastPathComponent)") }
        try expect(error.localizedDescription.contains(reason), "Generate explains why it rejects \(input.lastPathComponent)")
        try expect(!events.withLock { $0.contains { $0.level == .command && ($0.tool == "ffmpeg" || $0.tool == "dovi_tool") } },
                   "\(input.lastPathComponent) is rejected from the header before sampling or reading the complete video")
    }
    var videoOptions = GenerateOptions(input: mov, configuration: configuration)
    for input in [source, mov] {
        var pending = GenerateOptions(input: input, configuration: configuration)
        pending.cuts = .file(nil)
        do {
            _ = try GeneratePlan(source: input, options: pending)
            throw DoviRemuxerError("Generate accepted TXT/EDL without a selected file")
        } catch let error as DoviRemuxerError {
            try expect(error.message == "Choose a cuts file (TXT or EDL).", "Missing TXT/EDL blocks Generate without falling back to Base cuts")
        }
    }
    videoOptions.output = .hevc
    var rejectedVideo = false
    do { _ = try GeneratePlan(source: mov, options: videoOptions) } catch { rejectedVideo = true }
    try expect(rejectedVideo && (try FileStamp(mov)) == movStamp, "ProRes cannot produce video without its original HEVC source")
}

private func checkMasteringMinimum(_ root: URL, movie mov: URL, minimum: Int) throws {
    let originalBytes = try Data(contentsOf: mov)
    try expect(try MOVMasteringMinimum.zeroOffsets(mov) == [UInt64(minimum)]
               && originalBytes[minimum..<minimum + 4] == Data([0, 0, 0, 0]), "fixture has the specified big-endian minimum field in its MDCV payload")
    let malformed = root.appendingPathComponent("Malformed MDCV.mov")
    let malformedBytes = originalBytes + Data([0, 0, 0, 16]) + Data("free".utf8)
    try malformedBytes.write(to: malformed)
    var rejectedMalformed = false
    do { _ = try MOVMasteringMinimum.repairInPlace(malformed) } catch { rejectedMalformed = true }
    try expect(try rejectedMalformed && Data(contentsOf: malformed) == malformedBytes, "a malformed MOV is rejected before any metadata is changed")
    try FileManager.default.removeItem(at: malformed)
    // QuickTime allows a 32-bit zero after the last extension of a sample description.
    var terminatedBytes = originalBytes
    func grow(_ atom: Int) -> Int {
        let size = terminatedBytes[atom..<atom + 4].reduce(0) { $0 << 8 | Int($1) }
        terminatedBytes.replaceSubrange(atom..<atom + 4, with: withUnsafeBytes(of: UInt32(size + 4).bigEndian, Array.init))
        return atom + size
    }
    var atom = 0, descriptionEnd = 0
    for name in ["moov", "trak", "mdia", "minf", "stbl", "stsd", "apch"] {
        atom = terminatedBytes.range(of: Data(name.utf8), in: atom..<terminatedBytes.count)!.lowerBound - 4
        descriptionEnd = grow(atom)
        atom += 8
    }
    terminatedBytes.insert(contentsOf: [0, 0, 0, 0], at: descriptionEnd)
    let terminated = root.appendingPathComponent("Terminated description.mov")
    try terminatedBytes.write(to: terminated)
    try expect(try MOVMasteringMinimum.repairInPlace(terminated) == 1 && MOVMasteringMinimum.zeroOffsets(terminated).isEmpty,
               "A MOV sample description can end with a QuickTime terminator")
    try FileManager.default.removeItem(at: terminated)
    let unrelated = root.appendingPathComponent("Unrelated MDCV.mov")
    let unrelatedBytes = Data([0, 0, 0, 32]) + Data("mdcv".utf8) + originalBytes[minimum - 20..<minimum + 4]
        + Data([0, 0, 0, 40]) + Data("mdat".utf8) + Data(repeating: 0, count: 32)
    try unrelatedBytes.write(to: unrelated)
    try expect(try MOVMasteringMinimum.repairInPlace(unrelated) == 0 && Data(contentsOf: unrelated) == unrelatedBytes,
               "MDCV outside a ProRes sample description and zeros in mdat are never patched")
    try FileManager.default.removeItem(at: unrelated)
}

private func checkEditedOriginalCuts(_ root: URL, source: URL, rpu encodedRPU: URL, options: GenerateOptions, configuration: Configuration, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    let editedSource = root.appendingPathComponent("Changed Original.hevc")
    try FileManager.default.copyItem(at: source, to: editedSource)
    let original = root.appendingPathComponent(try TemporaryStorage.originalName(editedSource))
    let firstCuts = try service.edit(encodedRPU, json: Data(#"{"scene_cuts":{"0-0":true,"1-11":false}}"#.utf8), runner: runner)
    try FileManager.default.copyItem(at: firstCuts, to: original)
    var updatedCuts = options
    updatedCuts.output = .hevc; updatedCuts.cuts = .base
    updatedCuts.remux.outputDirectory = root.appendingPathComponent("First Original")
    let firstPlan = try GeneratePlan(source: editedSource, options: updatedCuts)
    let firstVideo = try firstPlan.task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    guard let retainedMovie = try firstPlan.availableProRes(service: service, runner: runner).first?.url else {
        throw DoviRemuxerError("Generate did not retain the Original-based ProRes")
    }
    let retainedStamp = try FileStamp(retainedMovie)
    let nextCuts = try service.edit(firstCuts, json: Data(#"{"scene_cuts":{"6-6":true}}"#.utf8), runner: runner)
    try Data(contentsOf: nextCuts).write(to: original, options: .atomic)
    updatedCuts.remux.outputDirectory = root.appendingPathComponent("Updated Original")
    let nextPlan = try GeneratePlan(source: editedSource, options: updatedCuts)
    let nextVideo = try nextPlan.task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    try expect(try service.cuts(service.extract(firstVideo, runner: runner), runner: runner).frames == [0]
               && service.cuts(service.extract(nextVideo, runner: runner), runner: runner).frames == [0, 6]
               && nextPlan.availableProRes(service: service, runner: runner).first?.stamp == retainedStamp,
               "Changing only the Original's cuts rebuilds Generate output and reuses the same ProRes")
}

private func checkGeneratedContainers(_ root: URL, asset: MediaAsset, options: GenerateOptions, configuration: Configuration, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools, source = asset.url
    var encoded = options
    for format in [HybridOutput.mkv, .mp4] {
        encoded.output = format; encoded.remux.filename = "Generate \(format.rawValue)"
        let outputDirectory = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: encoded).outputURL().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let placedSRT = outputDirectory.appendingPathComponent("Generate \(format.rawValue).pl.srt")
        let extraSRT = root.appendingPathComponent("Extra \(format.rawValue).pl.srt")
        try "1\n00:00:00,000 --> 00:00:00,200\nAlready placed\n".write(to: placedSRT, atomically: true, encoding: .utf8)
        try "1\n00:00:00,000 --> 00:00:00,200\nAnother Polish track\n".write(to: extraSRT, atomically: true, encoding: .utf8)
        let placedStamp = try FileStamp(placedSRT)
        let produced = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks + [Subtitles.track(at: placedSRT), Subtitles.track(at: extraSRT)], options: encoded).task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)
        let output = produced[0]
        try expect(try produced.count == 2 && FileStamp(placedSRT) == placedStamp && String(contentsOf: produced[1], encoding: .utf8).contains("Another Polish track"), "Generate preserves already placed SRT and copies another same-language subtitle without swapping them")
        try expect(try service.summary(service.extract(output, runner: runner), runner: runner).frames == 12, "one Generate job publishes a complete \(format.rawValue) container")
        let details = try VideoDetails.read(output, tools: tools, runner: runner)
        // MKV's millisecond timestamps give MP4 avg_frame_rate=12000/499 on this 12-frame fixture.
        try expect(abs(details.fps - 24) < 0.1 && abs((details.duration ?? 0) - 0.5) <= 0.002, "\(format.rawValue) preserves 24fps timing within the MKV timestamp precision")
    }
}

func checkGenerate(_ root: URL) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    let tools = try Tools(configuration: configuration), runner = ToolRunner(timeout: 45)
    let service = RPUService(tools: tools, temp: root)
    try checkGenerateDependencyDiscovery(root)
    func artifacts(_ suffix: String) throws -> [FileStamp] {
        let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
        return try iterator.compactMap { $0 as? URL }.filter { $0.pathExtension == suffix }.map(FileStamp.init).sorted { $0.path < $1.path }
    }
    let source = try generateSource(root, tools: tools, runner: runner), mov = root.appendingPathComponent("Ready zero.mov")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-r", "24", "-i", source.path, "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", mov.path]), job: "fixture", stage: "fixture", log: verboseLog)
    let stamp = try FileStamp(source), movStamp = try FileStamp(mov)
    try checkUnsupportedGenerateInputs(root, source: source, movie: mov, configuration: configuration, service: service, runner: runner)
    let originalBytes = try Data(contentsOf: mov), minimum = originalBytes.range(of: Data("mdcv".utf8))!.upperBound + 20
    try checkMasteringMinimum(root, movie: mov, minimum: minimum)
    let cuts = try generateCuts(root), l5 = root.appendingPathComponent("generate-L5.json")
    try checkGenerateHLGProRes(root, source: source, movie: mov, cuts: cuts, configuration: configuration, service: service, runner: runner)
    try Data(#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":8,"bottom":8,"left":0,"right":0}],"edits":{"all":0,"4-7":1}}"#.utf8).write(to: l5)
    var options = GenerateOptions(input: mov, configuration: configuration)
    options.mastering = .p3_1000; options.cuts = .file(cuts); options.remux.outputDirectory = root.appendingPathComponent("generated")
    options.fix.l5Mode = .file; options.fix.l5File = l5
    options.separateAnalysisL5 = true; options.analysisL5 = options.fix
    let inspector = Inspector(tools: tools, temp: root)
    let movAsset = try inspector.inspect(mov, runner: runner)
    let plan = try GeneratePlan(source: mov, asset: movAsset, tracks: movAsset.tracks, options: options)
    let task = try plan.task(tools: tools, service: service, configuration: configuration)
    var secondOptions = options; secondOptions.remux.outputDirectory = root.appendingPathComponent("Second queued Generate")
    let secondTask = try GeneratePlan(source: mov, asset: movAsset, tracks: movAsset.tracks, options: secondOptions).task(tools: tools, service: service, configuration: configuration)
    let strictTask = try JobTask(kind: "Other", input: mov, sources: [mov], outputs: [], temp: root) { _, _ in [mov] }
    let beforeRepair = try service.mediaReport(mov, runner: runner)
    let initialMovies = try artifacts("mov").map(\.path)
    let result = try task.run(runner, verboseLog)[0]
    try expect(!FileManager.default.fileExists(atPath: result.deletingPathExtension().appendingPathExtension("xml").path),
               "Generate keeps the analysis XML in working files by default")
    let summary = try service.summary(result, runner: runner, log: verboseLog)
    try expect(summary.frames == 12 && summary.profile == 8 && summary.text.contains("CM v4.0"), "ready MOV generates one complete CM4 RPU")
    let areas = try service.activeArea(result, runner: runner).segments(frames: 12)
    try expect(areas.count == 3 && areas[0].frames == 0...3 && areas[1].frames == 4...7 && areas[1].area.top == 8 && areas[2].frames == 8...11, "A/B/A L5 is preserved at exact frame boundaries")
    try expect(try service.cuts(result, runner: runner).frames == [0, 2, 4, 6, 8, 10], "merged XML has all original cuts without duplicate seams")
    let repairedStamp = try FileStamp(mov)
    try expect(repairedStamp.identity == movStamp.identity && repairedStamp.size == movStamp.size && repairedStamp != movStamp,
               "ready MOV is repaired in place with a new metadata stamp, preserving inode and size")
    try expect(try FileStamp(source) == stamp && MOVMasteringMinimum.zeroOffsets(mov).isEmpty, "HEVC source remains unchanged and MOV minimum is fixed")
    var expectedBytes = originalBytes
    expectedBytes[minimum..<minimum + 4] = Data([0, 0, 0, 1])
    try expect(try Data(contentsOf: mov) == expectedBytes, "in-place repair preserves every compressed picture and metadata byte outside the zero minimum")
    try expect(try MOVMasteringMinimum.repairInPlace(mov) == 0 && FileStamp(mov) == repairedStamp, "repeating the repair performs no write and preserves the new checkpoint identity")
    let afterRepair = try service.mediaReport(mov, runner: runner)
    try expect(afterRepair.luminance != beforeRepair.luminance && afterRepair.luminance.contains("0.0001"), "repair invalidates metadata cached before the source changed")
    var rejectedStrict = false
    do { _ = try strictTask.run(runner, verboseLog) } catch { rejectedStrict = true }
    try expect(rejectedStrict, "source-repair allowance belongs only to Generate; other queued workflows remain strict")
    _ = try secondTask.run(runner, verboseLog)
    try expect(try artifacts("mov").map(\.path) == initialMovies, "Generate from ready ProRes creates no intermediate MOV")
    let unusedDonor = root.appendingPathComponent("Unused Donor.bin")
    try Data("Invalid unused Donor".utf8).write(to: unusedDonor)
    let unusedStamp = try FileStamp(unusedDonor)
    var unusedOptions = options
    unusedOptions.remux.outputDirectory = root.appendingPathComponent("Unused Donor output")
    unusedOptions.fix.fixL6 = false
    let unusedResult = try GeneratePlan(source: mov, options: unusedOptions, donor: unusedDonor)
        .task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    try expect(try service.summary(unusedResult, runner: runner).frames == 12 && FileStamp(unusedDonor) == unusedStamp,
               "MOV Generate neither validates nor changes a Donor unused by L5, L6 or cuts")
    try checkAutomaticProResIdentity(root, source: source, tools: tools, runner: runner)
    try checkPublishedGenerateIdentity(root, source: source, tools: tools, runner: runner)
    try checkGenerateChangingInputs(root, movie: mov, tools: tools)
    let xmlBefore = try artifacts("xml"), moviesBefore = try artifacts("mov"), outputStamp = try FileStamp(result)
    _ = try task.run(runner, verboseLog)
    try expect(try FileStamp(result) == outputStamp, "retrying the original queue entry accepts its own source repair and reuses the result")
    let freshAsset = try inspector.inspect(mov, runner: runner)
    let freshService = RPUService(tools: tools, temp: root)
    _ = try GeneratePlan(source: mov, asset: freshAsset, tracks: freshAsset.tracks, options: options)
        .task(tools: tools, service: freshService, configuration: configuration).run(runner, verboseLog)
    try expect(try FileStamp(result) == outputStamp && artifacts("xml") == xmlBefore && artifacts("mov") == moviesBefore,
               "a fresh metadata load and service reuse the repaired source checkpoints without another ProRes copy")
    options.remux.outputDirectory = root.appendingPathComponent("Different output L5"); options.fix.l5Mode = .manual; options.fix.area = ActiveArea(top: 4, bottom: 4)
    let changed = try GeneratePlan(source: mov, options: options).task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    try expect(try service.activeArea(changed, runner: runner).segments(frames: 12).count == 1 && service.activeArea(changed, runner: runner).segments(frames: 12)[0].area.top == 4, "independent output L5 is applied after analysis")
    try expect(try artifacts("xml") == xmlBefore && artifacts("mov") == moviesBefore, "changing only output L5 retains all analysis and ProRes checkpoints")
    let beforeL5Edit = try service.normalized(result, trimStart: 0, trimEnd: 0, runner: runner)
    let afterL5Edit = try service.normalized(changed, trimStart: 0, trimEnd: 0, runner: runner)
    try expect(try FileChecksum.sha256(beforeL5Edit) == FileChecksum.sha256(afterL5Edit),
               "Changing only output L5 preserves the generated RPU outside L5 and L6")
    options.tuning = 4; options.remux.outputDirectory = root.appendingPathComponent("Different tuning")
    _ = try GeneratePlan(source: mov, options: options).task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)
    try expect(try artifacts("mov") == moviesBefore && artifacts("xml").count > xmlBefore.count, "changing tuning repeats analysis, preserving ProRes")
    let revisedCuts = root.appendingPathComponent("Revised cuts.txt")
    try "0\n3\n4\n6\n8\n10\n12\n".write(to: revisedCuts, atomically: true, encoding: .utf8)
    var revisedOptions = options
    revisedOptions.cuts = .file(revisedCuts)
    revisedOptions.remux.outputDirectory = root.appendingPathComponent("Different cuts")
    let analysisRuns = Mutex(0)
    var publishXML = configuration
    publishXML.generateXMLInOutput = true
    let revisedTask = try GeneratePlan(source: mov, options: revisedOptions)
        .task(tools: tools, service: service, configuration: publishXML)
    let xml = revisedTask.outputs[0].deletingPathExtension().appendingPathExtension("xml")
    try expect(revisedTask.outputs.contains(xml), "Generate reserves XML alongside the main output")
    try FileManager.default.createDirectory(at: xml.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("existing".utf8).write(to: xml, options: .withoutOverwriting)
    let analyze: LogSink = { event in
        verboseLog(event)
        if event.level == .command, event.tool == "cm_analyze" { analysisRuns.withLock { $0 += 1 } }
    }
    do {
        _ = try revisedTask.run(runner, analyze)
        throw DoviRemuxerError("Expected an XML conflict")
    } catch let error as DoviRemuxerError {
        try expect(try error.message.contains(xml.path) && analysisRuns.withLock { $0 } == 0 && (try Data(contentsOf: xml)) == Data("existing".utf8),
                   "XML conflicts stop before cm_analyze and preserve existing files")
    }
    try FileManager.default.removeItem(at: xml)
    let revisedRPU = try revisedTask.run(runner, analyze)[0]
    try expect(try analysisRuns.withLock { $0 } == 1 && service.cuts(revisedRPU, runner: runner).frames == [0, 3, 4, 6, 8, 10],
               "Moving one cut recomputes only its L5 range and preserves all other cuts")
    let regenerated = root.appendingPathComponent("From published XML.bin")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["generate", "--xml", xml.path, "-o", regenerated.path]),
                       job: "Generate", stage: "Verify XML")
    try expect(try service.summary(regenerated, runner: runner).frames == 12 &&
               service.cuts(regenerated, runner: runner).frames == [0, 3, 4, 6, 8, 10],
               "Output contains the complete merged XML with the revised cuts")
    try FileManager.default.setAttributes([.modificationDate: repairedStamp.modified.addingTimeInterval(10)], ofItemAtPath: mov.path)
    var rejectedExternal = false
    do { _ = try task.run(runner, verboseLog) } catch { rejectedExternal = true }
    try expect(rejectedExternal, "unrelated later modification is rejected despite an earlier app-owned repair")
    var rejectedMetadata = false
    do { _ = try plan.prepare(service: service, runner: runner, log: verboseLog) } catch { rejectedMetadata = true }
    try expect(rejectedMetadata, "stale Generate metadata is rejected after an unrelated later modification")
    var encoded = GenerateOptions(input: source, configuration: configuration)
    encoded.encoder = .software; encoded.remux.outputDirectory = root.appendingPathComponent("generated")
    encoded.cuts = .file(cuts); encoded.fix.l5Mode = .manual; encoded.mastering = .p3_1000
    let encodedPlan = try GeneratePlan(source: source, options: encoded)
    let existingXML = try artifacts("xml")
    let editedXMLRPU = Mutex(false)
    let encodedRPU = try encodedPlan.task(tools: tools, service: service, configuration: configuration).run(runner) { event in
        verboseLog(event)
        if event.level == .command, event.stage == LogStage.rpuEditing, event.source?.lastPathComponent.contains(".XML RPU-") == true {
            editedXMLRPU.withLock { $0 = true }
        }
    }[0]
    try expect(try Set(artifacts("xml")).subtracting(existingXML).count == 1 && service.summary(encodedRPU, runner: runner).frames == 12,
               "Single-range analysis generates a complete RPU using only its original XML")
    try expect(try !editedXMLRPU.withLock { $0 } && service.activeArea(encodedRPU, runner: runner).segments(frames: 12).map(\.area) == [ActiveArea()],
               "An XML RPU with zero margins retains its L5 without an analysis editor pass")
    guard let prores = try encodedPlan.availableProRes(service: service, runner: runner).first?.url else {
        throw DoviRemuxerError("Generate did not retain its ProRes checkpoint")
    }
    try expect(try VideoDetails.read(prores, tools: tools, runner: runner).codec == "prores" && MOVMasteringMinimum.zeroOffsets(prores).isEmpty, "software ProRes fixes minimum in its own MOV")
    try checkEditedOriginalCuts(root, source: source, rpu: encodedRPU, options: encoded, configuration: configuration, service: service, runner: runner)
    try FileManager.default.removeItem(at: encodedRPU)
    encoded.output = .hevc; encoded.mastering = nil
    let prepared = try GeneratePlan(source: source, options: encoded).prepare(service: service, runner: runner, log: verboseLog)
    try expect(prepared.mastering == .p3_1000 && prepared.frames == 12 && prepared.fps == 24 && prepared.prores?.url == prores,
               "HDR10 preparation reuses the MOV header frame count alongside MDL/FPS without scanning source packets")
    let unsupported = try RPUSummary(text: "Frames: 12\nProfile: 8\nRPU mastering display: min: 0.0001 nits, max: 10000 nits\nL9 MDP: P3")
    try expect(try MasteringDisplay.detect(summary: unsupported, report: MediaReport.read(source, tools: tools, runner: runner)).0 == nil, "unsupported 10000-nit RPU is not guessed as a 1000-nit preset")
    let encodedOutput = try GeneratePlan(source: source, options: encoded).outputURL().deletingLastPathComponent()
    try FileManager.default.createDirectory(at: encodedOutput, withIntermediateDirectories: true)
    let existingHybrid = encodedOutput.appendingPathComponent("Zero minimum.hevc.Hybrid.hevc")
    try Data("Existing Hybrid output".utf8).write(to: existingHybrid)
    let hybridStamp = try FileStamp(existingHybrid)
    let video = try GeneratePlan(source: source, options: encoded).task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    try expect(try FileStamp(existingHybrid) == hybridStamp && video.lastPathComponent == "Zero minimum.hevc.Generated.hevc", "Generate stages its nested Hybrid directly without colliding with an existing user Hybrid result")
    let extractionCommands = Mutex<[LogEvent]>([])
    let videoRPU = try GeneratePlan(source: video, options: GenerateOptions(input: video, configuration: configuration))
        .extractRPU(service: service, runner: runner) { event in
            verboseLog(event)
            if event.stage == LogStage.rpuExtraction && event.level == .command { extractionCommands.withLock { $0.append(event) } }
        }
    try expect(try service.summary(videoRPU, runner: runner).frames == 12 && service.summary(videoRPU, runner: runner).profile == 8, "Generate creates and injects RPU into HDR10 HEVC as one job")
    let piped = try RPUService(tools: tools, temp: root.appendingPathComponent("RPU pipe reference")).extract(video, runner: runner)
    try expect(try Data(contentsOf: videoRPU) == Data(contentsOf: piped), "Direct Generate extraction yields the same RPU as the FFmpeg pipe")
    try expect(extractionCommands.withLock { $0.last?.tool == "dovi_tool" },
               "After confirming DV, Generate reads the full raw HEVC directly with dovi_tool")
    encoded.encoder = .videotoolbox; encoded.output = .rpu; encoded.remux.filename = "VideoToolbox generated"
    var vtOptions = encoded
    vtOptions.newProResID = UUID(); vtOptions.mastering = .bt2020_2000
    let vt = try GeneratePlan(source: source, options: vtOptions).task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    let vtSummary = try service.summary(vt, runner: runner)
    try expect(vtSummary.frames == 12, "VideoToolbox ProRes with zero MDCV is accepted by cm_analyze")
    try expect(vtSummary.text.contains("RPU mastering display: 0.0001/2000 nits") && vtSummary.text.contains("L9 MDP: BT.2020"),
               "The chosen MDL preset reaches cm_analyze: \(vtSummary.text)")
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    var profile7 = asset; profile7.tracks[0].dvProfile = 7
    var transfer = encoded; transfer.output = .mp4; transfer.transferLevels = true
    let rejectedMP4 = Result { try GeneratePlan(source: source, asset: profile7, tracks: profile7.tracks, options: transfer) }
    guard case .failure(let reason) = rejectedMP4 else { throw DoviRemuxerError("Generate accepted Profile 7 in MP4") }
    try expect(reason.localizedDescription.contains("DV Profile 7 requires MKV"), "Transfer to a Profile 7 Base cannot produce MP4")
    try checkGeneratedContainers(root, asset: asset, options: encoded, configuration: configuration, service: service, runner: runner)
    print("✓ Generate real ProRes/zero-MDL repair, variable L5 A/B/A/XML, exact cuts, independent invalidation and HEVC output passed.")
}

func checkGenerateGeometry(_ root: URL, cuts: URL, tools: Tools) throws {
    let runner = ToolRunner(timeout: 45)
    var configuration = Configuration(); configuration.tempDirectory = root.path
    let service = RPUService(tools: tools, temp: root)
    let unrotated = root.appendingPathComponent("Unrotated.mp4"), rotated = root.appendingPathComponent("Rotated.mp4")
    let cropped = root.appendingPathComponent("Display crop.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=130x98:rate=24",
        "-frames:v", "12", "-pix_fmt", "yuv420p10le", "-c:v", "libx265",
        "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc",
        unrotated.path]), job: "Rotated HDR10", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-display_rotation:v:0", "90", "-i", unrotated.path,
        "-c:v", "copy", rotated.path]), job: "Rotated HDR10", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", cropped.path, "--cropping", "0:8,4,0,0", unrotated.path]),
        job: "Cropped HDR10", stage: "fixture")
    let untagged = root.appendingPathComponent("Untagged.hevc"), containerTagged = root.appendingPathComponent("Container PQ.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", unrotated.path, "-c:v", "copy", "-bsf:v",
        "hevc_mp4toannexb,hevc_metadata=colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2", untagged.path]),
        job: "Container PQ", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", containerTagged.path, "--default-duration", "0:24fps",
        "--color-matrix-coefficients", "0:9", "--color-transfer-characteristics", "0:16", "--color-primaries", "0:9", untagged.path],
        allowedExitCodes: [0, 1]), job: "Container PQ", stage: "fixture")
    for input in [rotated, cropped, containerTagged] {
        var options = GenerateOptions(input: input, configuration: configuration)
        options.output = .rpu; options.encoder = .software
        options.cuts = .file(cuts); options.fix.l5Mode = .manual; options.mastering = .p3_1000
        options.remux.outputDirectory = root.appendingPathComponent("geometry")
        let plan = try GeneratePlan(source: input, options: options)
        try renderProRes(plan, service: service, configuration: configuration)
        guard let movie = try plan.availableProRes(service: service, runner: runner).first else {
            throw DoviRemuxerError("Generate did not retain ProRes for \(input.lastPathComponent)")
        }
        let video = try service.videoDetails(movie.url, runner: runner)
        try expect(video.width == 130 && video.height == 98 && movie.frames == 12,
                   "Generate keeps the HEVC picture and all frames of \(input.lastPathComponent)")
        try expect(video.transfer == "smpte2084", "ProRes declares PQ for cm_analyze even if only the container of \(input.lastPathComponent) does")
        if input == containerTagged {
            let stale = movie.url.deletingLastPathComponent().appendingPathComponent(input.lastPathComponent + ".ProRes-stale.mov")
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movie.url.path, "-c", "copy", "-map_metadata", "0",
                "-movflags", "use_metadata_tags", "-bsf:v", "prores_metadata=color_primaries=unknown:color_trc=unknown:colorspace=unknown", stale.path]),
                job: "Stale ProRes", stage: "fixture")
            try patchColor(in: stale)
            try expect(try service.videoDetails(stale, runner: runner).transfer != "smpte2084", "stale ProRes fixture has no PQ tag")
            try expect(try plan.availableProRes(service: service, runner: runner).map(\.url.lastPathComponent) == [movie.url.lastPathComponent],
                       "A render without PQ tags from an earlier version is not reused")
        }
    }
    print("✓ Generate renders rotated, cropped and container-tagged pictures in the HEVC coordinates.")
}

/// Raw HEVC, MKV and every set of already exported layers must give the same RPU, splitting only what is missing.
private func checkFELInputs(_ root: URL, clip: URL, container: URL, reference output: URL, options: GenerateOptions,
                            configuration: Configuration, service: RPUService) throws {
    let timeout: TimeInterval = 45, runner = ToolRunner(timeout: timeout), tools = service.tools
    let raw = root.appendingPathComponent("Fresh FEL.hevc")
    let exportedContainer = root.appendingPathComponent("Exported FEL.mkv")
    let exportedBL = root.appendingPathComponent("Exported BL.mkv")
    let exportedEL = root.appendingPathComponent("Exported EL.mkv")
    try FileManager.default.copyItem(at: clip, to: raw)
    for input in [exportedContainer, exportedBL, exportedEL] { try FileManager.default.copyItem(at: container, to: input) }
    let cases: [(URL, String?, [HEVCLayer])] = [
        (container, "ffmpeg", []), (raw, "dovi_tool", []),
        (exportedContainer, nil, [.enhancement, .base]), (exportedBL, "ffmpeg", [.base]), (exportedEL, "ffmpeg", [.enhancement])
    ]
    for (input, splitTool, exportedLayers) in cases {
        try runner.renewTimeout(timeout)
        var freshOptions = options
        freshOptions.remux.filename = input.deletingPathExtension().lastPathComponent
        let asset = try input.pathExtension == "mkv" ? Inspector(tools: tools, temp: root).inspect(input, runner: runner) : nil
        if asset != nil { freshOptions.output = .mkv }
        let freshPlan = try GeneratePlan(source: input, asset: asset, options: freshOptions)
        var exports: [FileStamp] = []
        if !exportedLayers.isEmpty {
            var export = ExportOptions(configuration: configuration)
            export.outputDirectory = root.appendingPathComponent("Exported full FEL layers")
            export.kinds = [.hevc]
            for layer in exportedLayers {
                export.layers = [layer]
                let plan = try ExportPlan(input: input, asset: asset, options: export)
                let files = try plan.task(tools: tools, service: service).run(runner, verboseLog)
                exports += try files.map(FileStamp.init)
                if layer == .enhancement {
                    try expect(freshPlan.exportedFELLayers() == nil, "One export does not supply the complete FEL pair")
                    let commands = Mutex<[LogEvent]>([])
                    let extracted = try freshPlan.extractRPU(service: service, runner: runner) { event in
                        verboseLog(event)
                        if event.level == .command, event.stage == LogStage.rpuExtraction { commands.withLock { $0.append(event) } }
                    }
                    let reference = try service.extract(container, runner: runner)
                    try expect(try Data(contentsOf: extracted) == Data(contentsOf: reference), "Exported EL preserves the complete Original RPU")
                    try expect(commands.withLock { events in
                        events.count == 1 && events[0].tool == "dovi_tool" && events[0].message.contains(files[0].path)
                    }, "A verified EL alone is enough for Generate to extract RPU without reopening the container")
                }
            }
            if exportedLayers.count == 2 {
                try expect(exports.count == 2 && freshPlan.exportedFELLayers()?.files == Array(exports.reversed()),
                           "Generate finds both full layers from verified Export checkpoints")
            }
        }
        if input == raw {
            let interrupted = ToolRunner(timeout: timeout)
            do {
                _ = try freshPlan.task(tools: tools, service: service, configuration: configuration).run(interrupted) { event in
                    if event.stage == "FEL BL and EL", event.level == .success { interrupted.cancel() }
                }
                throw DoviRemuxerError("Generate continued after cancellation between demux and ProRes")
            } catch is CancellationError { }
            let store = try WorkingFileStore(source: input, output: freshPlan.outputURL().deletingLastPathComponent(),
                                             temp: options.remux.tempDirectory, options: options.remux.workingFiles)
            let recipe = try freshPlan.felLayerRecipe()
            let base = try store.path(.felLayers, recipe: recipe, component: "BL"), el = try store.path(.felLayers, recipe: recipe, component: "EL")
            try expect(try FileStamp(base).size > 0, "An interrupted Generate retains the completed base layer")
            try FileManager.default.removeItem(at: el)
        }
        let commands = Mutex<[LogEvent]>([])
        let capture: LogSink = { event in
            verboseLog(event)
            if event.level == .command { commands.withLock { $0.append(event) } }
        }
        let task = try freshPlan.task(tools: tools, service: service, configuration: configuration)
        if exportedLayers == [.base] {
            let interrupted = ToolRunner(timeout: timeout)
            do {
                _ = try task.run(interrupted) { event in
                    capture(event)
                    if event.stage == "FEL BL and EL", event.level == .success { interrupted.cancel() }
                }
                throw DoviRemuxerError("Generate continued after cancellation between EL extraction and ProRes")
            } catch is CancellationError { }
        }
        let generated = try task.run(runner, capture)[0]
        let inputOriginal = generated.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(input))
        let originalStamp = try input == container ? FileStamp(inputOriginal) : nil
        if originalStamp != nil {
            do {
                _ = try service.extract(generated, allowExtraction: false, runner: runner)
                throw DoviRemuxerError("A Profile 7 sidecar was reused for a Profile 8 container")
            } catch is RPUExtractionRequired { }
            try expect(service.cachedExtraction(generated) == nil
                       && service.cachedExtraction(input, outputDirectory: generated.deletingLastPathComponent()) == inputOriginal,
                       "A rejected Original leaves the generated movie available for extraction and remains usable for its own input")
        }
        let generatedRPU = try service.extract(generated, runner: runner)
        try expect(try Data(contentsOf: generatedRPU) == Data(contentsOf: output),
                   "Fresh FEL reconstruction from \(input.lastPathComponent) matches the RPU generated from the borrowed layers")
        if let originalStamp {
            try expect(try FileStamp(inputOriginal) == originalStamp && service.summary(inputOriginal, runner: runner).profile == 7,
                       "Reading the generated Profile 8 leaves the same-named input's Profile 7 Original RPU intact")
        }
        try expect(commands.withLock { $0.filter { $0.stage == "FEL BL and EL" }.compactMap(\.tool) == [splitTool].compactMap { $0 } },
                   "Generate splits the FEL layers in one pass, or borrows the completed exports")
        try expect(try exports.allSatisfy { try FileStamp(URL(fileURLWithPath: $0.path)) == $0 },
                   "Generate preserves the borrowed Export files during cleanup")
        if exportedLayers.count == 1 {
            let missingFilter = exportedLayers == [.base] ? "el_rpu" : "bl"
            let existingFilter = exportedLayers == [.base] ? "bl" : "el_rpu"
            try expect(commands.withLock { events in
                let split = events.first { $0.stage == "FEL BL and EL" }?.message ?? ""
                return split.contains("dovi_split=mode=" + missingFilter) && !split.contains("dovi_split=mode=" + existingFilter)
            }, "Generate writes only the missing FEL layer, including across a retry")
            let store = try WorkingFileStore(source: input, output: freshPlan.outputURL().deletingLastPathComponent(),
                                             temp: freshOptions.remux.tempDirectory, options: freshOptions.remux.workingFiles)
            let missing = exportedLayers == [.base] ? HEVCLayer.enhancement : .base
            let workingFile = try store.path(.felLayers, recipe: freshPlan.felLayerRecipe(), component: missing.rawValue)
            try expect(!FileManager.default.fileExists(atPath: workingFile.path), "Generate cleans up the layer it created")
        }
        if exportedLayers.contains(.enhancement) {
            try expect(commands.withLock { !$0.contains { $0.stage == LogStage.rpuExtraction && $0.source == input } },
                       "Generate prefers an already extracted Original RPU to reading the exported EL again")
        }
        if asset != nil {
            try expect(commands.withLock { events in
                let timing = events.filter { $0.message.contains("-f framecrc") }
                return timing.count == 1 && timing[0].stage == (splitTool == nil ? "Base timestamps" : "FEL BL and EL")
            }, "FEL MKV captures the original timeline whether or not a layer split is needed")
            func pictureTimes(_ file: URL) throws -> [Substring] {
                let bytes = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-select_streams", "V:0", "-show_entries",
                    "packet=pts_time", "-of", "csv=p=0", file.path]), job: "FEL timing", stage: "Verify", capture: true)
                return String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).sorted()
            }
            try expect(try pictureTimes(input) == pictureTimes(generated), "Generate keeps the original FEL Matroska presentation timestamps")
        }
    }
}

private func checkFELFrameCounts(_ root: URL, clip: URL, movies stamps: [FileStamp], options: GenerateOptions,
                                 configuration: Configuration, service: RPUService, runner: ToolRunner) throws {
    let tools = service.tools
    func unchangedMovies() throws -> Bool { try stamps.allSatisfy { try FileStamp(URL(fileURLWithPath: $0.path)) == $0 } }
    let sourceRPU = try service.extract(clip, runner: runner)
    let extraFrame = try service.sync(sourceRPU, baseFrames: 5, shift: 0, runner: runner)
    let sibling = clip.deletingLastPathComponent().appendingPathComponent(try MediaName.derivedName(clip, suffix: "Original.bin"))
    try FileManager.default.copyItem(at: extraFrame, to: sibling)
    var mismatch = options; mismatch.tuning = 4; mismatch.remux.outputDirectory = root.appendingPathComponent("mismatched-rpu")
    var rejected = false
    do {
        _ = try GeneratePlan(source: clip, options: mismatch)
            .task(tools: tools, service: RPUService(tools: tools, temp: root), configuration: configuration).run(runner, verboseLog)
    } catch { rejected = error.localizedDescription.contains("ProRes and source RPU frame counts differ") }
    try expect(try rejected && unchangedMovies(),
               "a reused FEL MOV is checked against the full source RPU before analysis")
    let asset = try Inspector(tools: tools, temp: root).inspect(clip, runner: runner)
    mismatch.validateRPUFrames = false; mismatch.prores = stamps.first; mismatch.transferLevels = true
    for (name, original) in [("long", extraFrame), ("short", try service.sync(sourceRPU, baseFrames: 3, shift: 0, runner: runner))] {
        try FileManager.default.removeItem(at: sibling)
        try FileManager.default.copyItem(at: original, to: sibling)
        let before = try FileStamp(sibling)
        for format in [HybridOutput.rpu, .mkv] {
            mismatch.output = format; mismatch.remux.outputDirectory = root.appendingPathComponent("mismatch-\(name)-\(format.rawValue)")
            let fresh = RPUService(tools: tools, temp: root)
            let flexible = try GeneratePlan(source: clip, asset: asset, tracks: asset.tracks, options: mismatch)
            let preview = try flexible.prepare(service: fresh, runner: runner)
            try expect(preview.frames == 4 && preview.frameCountWarning != nil && preview.cuts.frames.last == 4,
                       "disabled frame validation uses full MOV length, warns and bounds cuts for \(name) RPU")
            // Exercise both freshly encoded and reused MOV length adaptation.
            var execution = mismatch
            if format == .rpu, name == "long" { execution.newProResID = UUID() }
            let output = try GeneratePlan(source: clip, asset: asset, tracks: asset.tracks, options: execution)
                .task(tools: tools, service: fresh, configuration: configuration).run(runner, verboseLog)[0]
            let actualRPU = try fresh.extract(output, runner: runner)
            let actual = try fresh.summary(actualRPU, runner: runner)
            try expect(actual.frames == 4 && actual.text.contains("CM v4.0") && (format == .rpu || actual.profile == 7),
                       "\(format.rawValue) with \(name) base RPU covers all four MOV frames and preserves P7 video")
        }
        try expect(try FileStamp(sibling) == before && unchangedMovies(),
                   "length adaptation preserves the original RPU and existing FEL ProRes")
    }
}

func checkGenerateFEL(_ root: URL, source: URL, service: RPUService) throws {
    let timeout: TimeInterval = 45
    let runner = ToolRunner(timeout: timeout)
    let clip = root.appendingPathComponent("FEL four frames.hevc"), tools = service.tools
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-frames:v", "4", "-c:v", "copy", clip.path]), job: "fixture", stage: "fixture", log: verboseLog)
    var configuration = Configuration(); configuration.tempDirectory = root.path
    if ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"] != nil {
        configuration.tools = try Configuration.load().tools
    }
    try checkPublishedFELIdentity(root, source: clip, tools: tools, configuration: configuration, runner: runner)
    var options = GenerateOptions(input: clip, configuration: configuration)
    options.encoder = .software; options.profile = 0
    options.remux.outputDirectory = root.appendingPathComponent("generated")
    let plan = try GeneratePlan(source: clip, options: options)
    let layerStore = try WorkingFileStore(source: clip, output: plan.outputURL().deletingLastPathComponent(), temp: configuration.tempURL, options: options.remux.workingFiles)
    let layerRecipe = try plan.felLayerRecipe()
    let borrowedLayers = try ["BL", "EL"].map { component in
        root.appendingPathComponent(try MediaName.derivedName(clip, suffix: "FEL." + component + ".hevc"))
    }
    _ = try runner.pipeline([
        ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", clip.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", "pipe:1"]),
        ToolCommand(tools["dovi_tool"], ["demux", "-i", "-", "--bl-out", borrowedLayers[0].path, "--el-out", borrowedLayers[1].path])
    ], job: "fixture", stage: "fixture", log: verboseLog)
    let rejectedLayers = try ["BL", "EL"].map { try layerStore.path(.felLayers, recipe: layerRecipe, component: $0) }
    try FileManager.default.createDirectory(at: rejectedLayers[0].deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: borrowedLayers[0], to: rejectedLayers[0])
    try Data("unreadable enhancement layer".utf8).write(to: rejectedLayers[1])
    let externalIndexes = (borrowedLayers + rejectedLayers).map { URL(fileURLWithPath: $0.path + ".ffindex") }
    for file in externalIndexes { try Data("Unowned FFMS2 index".utf8).write(to: file) }
    let indexStamps = try externalIndexes.map(FileStamp.init)
    let layerStamps = try (borrowedLayers + rejectedLayers).map(FileStamp.init)
    let prepared = try plan.prepare(service: service, runner: runner, log: verboseLog)
    try expect(prepared.fel && prepared.frames == 4, "FEL fixture is a complete four-frame source")
    let output = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    try expect(try service.summary(output, runner: runner).frames == 4 && service.summary(output, runner: runner).profile == 8 && service.summary(output, runner: runner).text.contains("CM v4.0"), "real VapourSynth/FFMS2/FELBaker → software ProRes → cm_analyze → complete generated Profile 8 works")

    let container = root.appendingPathComponent("FEL four frames.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-frames:v", "4", "-c:v", "copy", "-output_ts_offset", "0.525", container.path]),
                       job: "fixture", stage: "fixture", log: verboseLog)
    try expect(try service.videoDetails(container, runner: runner).dvProfile == 7, "The FEL MKV fixture signals DV7")
    try checkFELInputs(root, clip: clip, container: container, reference: output, options: options, configuration: configuration, service: service)
    try checkUppercaseFELSplit(root, clip: clip, layers: borrowedLayers, options: options, service: service, configuration: configuration)
    try runner.renewTimeout(timeout)
    try checkGeneratedTransportTiming(root, video: container, cuts: .base, reconstructFEL: true, tools: tools, runner: runner,
                                      configuration: configuration)
    try expect(try (borrowedLayers + rejectedLayers).map(FileStamp.init) == layerStamps,
               "FEL rendering skips an unreadable EL and preserves both the rejected and borrowed pairs")
    try expect(try externalIndexes.map(FileStamp.init) == indexStamps,
               "FEL rendering neither overwrites nor deletes adjacent unowned FFMS2 indexes")
    let externalIndexPaths = Set(indexStamps.map(\.path))
    let remainingIndexes = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        .filter { $0.pathExtension == "ffindex" && !externalIndexPaths.contains($0.resolvingSymlinksInPath().path) }
    try expect(remainingIndexes.isEmpty, "FEL rendering left private indexes: \(remainingIndexes.map(\.path))")
    let movies = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        .filter { $0.pathExtension == "mov" && $0.lastPathComponent.hasPrefix(clip.lastPathComponent + ".ProRes-") }
    let stamps = try movies.map(FileStamp.init)
    var missingTools = configuration
    for tool in ["vspipe", "ffms2", "felbaker"] { missingTools.tools[tool] = root.appendingPathComponent("missing-" + tool).path }
    do { try GenerateDependencies.requireFEL(prepared: prepared, reconstruct: plan.options.reconstructFEL, configuration: missingTools); throw NSError(domain: "Missing FEL tools accepted", code: 1) }
    catch is DoviRemuxerError { }
    var reuse = options; reuse.prores = stamps.first
    let reusePlan = try GeneratePlan(source: clip, options: reuse)
    let reusable = try reusePlan.prepare(service: service, runner: runner)
    try GenerateDependencies.requireFEL(prepared: reusable, reconstruct: reusePlan.options.reconstructFEL, configuration: missingTools)
    try expect(reusable.prores != nil, "A completed FEL ProRes needs no render-time FEL tools")
    var bl = options; bl.reconstructFEL = false; bl.remux.outputDirectory = root.appendingPathComponent("bl-only")
    let blPlan = try GeneratePlan(source: clip, options: bl)
    try expect(try blPlan.availableProRes(service: service, runner: runner).isEmpty,
               "BL-only mode cannot silently reuse a FEL-reconstructed MOV")
    let blOutput = try blPlan.task(tools: tools, service: service, configuration: missingTools).run(runner, verboseLog)[0]
    try expect(try service.summary(blOutput, runner: runner).frames == 4, "Explicit BL only works without FEL rendering tools")
    let felMovies = try plan.availableProRes(service: service, runner: runner)
    try expect(felMovies.count == movies.count && felMovies.allSatisfy { stamps.contains($0.stamp) },
               "FEL reconstruction cannot silently reuse a BL-only MOV")
    var isolated = configuration
    isolated.findRPUInOutput = false
    isolated.rpuLocation = .temp
    let fresh = RPUService(tools: tools, temp: root.appendingPathComponent("new-working-directory"), configuration: isolated)
    try expect(try fresh.videoDetails(clip, runner: runner).dvProfile == nil
               && fresh.existingOriginal(clip, outputDirectory: plan.outputURL().deletingLastPathComponent(), runner: runner) == nil,
               "raw FEL source has neither a profile in lightweight metadata nor Original RPU in the new working directory")
    let provisional = try plan.availableProRes(service: fresh, runner: runner)
    try expect(provisional.contains { stamps.contains($0.stamp) },
               "unknown-profile discovery retains a provenance-verified FEL MOV without Original RPU")
    let automatic = try plan.prepare(service: fresh, runner: runner)
    try expect(automatic.prores.map { stamps.contains($0.stamp) } == true && automatic.fel,
               "automatic reuse chooses FEL reconstruction after full RPU establishes the source mode")
    let shortMovie = root.appendingPathComponent(clip.lastPathComponent + ".ProRes-000.mov")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", movies[0].path, "-map", "0:v:0", "-frames:v", "3", "-c:v", "copy", "-movflags", "use_metadata_tags", shortMovie.path]), job: "fixture", stage: "fixture")
    let withShort = try plan.availableProRes(service: fresh, runner: runner)
    try expect(withShort.first?.frames == 3, "a shorter otherwise compatible MOV precedes the complete candidate")
    let complete = try plan.prepare(service: fresh, runner: runner)
    try expect(complete.prores?.frames == 4, "automatic selection tries the complete MOV before rejecting a shorter candidate")
    var shortSelection = options; shortSelection.prores = try FileStamp(shortMovie)
    var shortRejected = false
    do { _ = try GeneratePlan(source: clip, options: shortSelection).prepare(service: fresh, runner: runner) }
    catch { shortRejected = error.localizedDescription.contains("ProRes and source RPU frame counts differ") }
    try expect(shortRejected, "an explicitly selected short MOV retains the frame-count validation error")
    shortSelection.validateRPUFrames = false
    try expect(try GeneratePlan(source: clip, options: shortSelection).prepare(service: fresh, runner: runner).prores?.frames == 3,
               "disabling frame-count validation still permits the explicitly selected shorter MOV")
    try FileManager.default.removeItem(at: shortMovie)
    let blMovies = try blPlan.availableProRes(service: fresh, runner: runner)
    var incompatible = options; incompatible.prores = blMovies.first?.stamp
    try expect(incompatible.prores != nil, "a separate BL-only MOV is available for explicit mismatch validation")
    var incompatibleRejected = false
    do { _ = try GeneratePlan(source: clip, options: incompatible).prepare(service: fresh, runner: runner) }
    catch { incompatibleRejected = error.localizedDescription.contains("Selected ProRes") }
    try expect(incompatibleRejected, "an explicitly selected BL-only MOV is rejected for FEL reconstruction")
    try checkFELFrameCounts(root, clip: clip, movies: stamps, options: options, configuration: configuration, service: service, runner: runner)
    try checkHybridProfile7Copy(root, base: container, donor: output, tools: tools)
    print("✓ Real four-frame FEL reconstruction, software ProRes, cm_analyze, FEL/BL cache separation and Generate transfer/full modes passed.")
}

/// An uppercase extension only selects another split command, so the render that follows is not repeated.
private func checkUppercaseFELSplit(_ root: URL, clip: URL, layers: [URL], options: GenerateOptions,
                                    service: RPUService, configuration: Configuration) throws {
    let input = root.appendingPathComponent("Uppercase FEL.HEVC"), runner = ToolRunner(timeout: 45)
    try FileManager.default.copyItem(at: clip, to: input)
    var options = options; options.remux.filename = "Uppercase FEL"
    let plan = try GeneratePlan(source: input, options: options), split = Mutex<[String]>([])
    do {
        _ = try plan.task(tools: service.tools, service: service, configuration: configuration).run(runner) { event in
            guard event.stage == "FEL BL and EL" else { return }
            if event.level == .command, let tool = event.tool { split.withLock { $0.append(tool) } }
            if event.level == .success { runner.cancel() }
        }
        throw DoviRemuxerError("Generate continued after the FEL split")
    } catch is CancellationError {}
    let store = try WorkingFileStore(source: input, output: plan.outputURL().deletingLastPathComponent(),
                                     temp: options.remux.tempDirectory, options: options.remux.workingFiles)
    for (component, reference) in zip(["BL", "EL"], layers) {
        let file = try store.path(.felLayers, recipe: plan.felLayerRecipe(), component: component)
        try expect(try FileChecksum.sha256(file) == FileChecksum.sha256(reference), "An uppercase extension keeps the exact \(component)")
    }
    try expect(split.withLock { $0 } == ["ffmpeg | dovi_tool"], "An uppercase extension is split through ffmpeg")
}

func checkRPUPadding(_ rpu: URL, service: RPUService, runner: ToolRunner) throws {
    let count = try service.summary(rpu, runner: runner).frames
    let edged = try service.edit(rpu, json: JSONSerialization.data(withJSONObject: ["scene_cuts": ["all": false, "0-0": true, "\(count - 1)-\(count - 1)": true]]), runner: runner)
    let original = try FileStamp(edged)
    for padding in [1, 3] {
        let tail = try service.sync(edged, baseFrames: count + padding, shift: 0, runner: runner)
        try expect(try service.cuts(tail, runner: runner).frames == [0, count - 1], "appending \(padding) RPUs preserves real cuts without copying the final cut flag")
        let head = try service.sync(edged, baseFrames: count + padding, shift: -padding, runner: runner)
        try expect(try service.cuts(head, runner: runner).frames == [0, count - 1 + padding], "prepending \(padding) RPUs retains the cut at zero without duplicating it")
    }
    let one = try service.sync(edged, baseFrames: 1, shift: 0, runner: runner)
    let both = try service.sync(one, baseFrames: 5, shift: -2, runner: runner)
    try expect(try service.cuts(both, runner: runner).frames == [0] && service.summary(both, runner: runner).frames == 5,
               "a single-frame RPU pads both edges without introducing scene cuts")
    let unflagged = try service.edit(edged, json: Data(#"{"scene_cuts":{"all":false}}"#.utf8), runner: runner)
    _ = try service.cuts(unflagged, runner: runner)
    let commands = Mutex<[String]>([])
    let quiet = try service.sync(unflagged, baseFrames: count + 2, shift: -1, runner: runner) { event in
        if event.level == .command && event.tool == "dovi_tool" { commands.withLock { $0.append(event.message) } }
    }
    try expect(commands.withLock { $0.filter { $0.contains("editor -i") }.count == 1 && !$0.contains { $0.contains("export -i") } },
               "Cached unflagged edges need only the resize pass, without another cut export")
    try expect(try service.cuts(quiet, runner: runner).frames.isEmpty && FileStamp(edged) == original,
               "padding does not invent a first cut or modify its original input")
}

func checkProResLocations(_ root: URL, source: URL, cuts: URL, tools: Tools) throws {
    let manager = FileManager.default, runner = ToolRunner(timeout: 45)
    let base = root.appendingPathComponent("prores-locations"), temp = base.appendingPathComponent("temp")
    let output = base.appendingPathComponent("output"), custom = base.appendingPathComponent("custom")
    var kept: [URL] = []
    func movies(_ directory: URL) -> [URL] {
        let files: [URL]
        if directory.path == temp.path {
            files = manager.enumerator(at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        } else { files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] }
        return files.filter { $0.pathExtension == "mov" && $0.lastPathComponent.contains("ProRes-") }.sorted { $0.path < $1.path }
    }
    for (index, location) in ArtifactLocation.allCases.enumerated() {
        // Each placement needs a fresh source; an existing render takes precedence over a new location.
        let name = location == .custom ? String(repeating: "L", count: 220) + ".hevc" : source.lastPathComponent
        let input = base.appendingPathComponent("Source \(index)").appendingPathComponent(name)
        try manager.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: source, to: input)
        var config = Configuration(); config.tempDirectory = temp.path
        config.workingFiles.prores.location = location; config.workingFiles.prores.customDirectory = custom.path
        var options = GenerateOptions(input: input, configuration: config)
        options.fix.l5Mode = .manual
        options.encoder = .software; options.profile = 0; options.cuts = .file(cuts)
        options.remux.outputDirectory = output.appendingPathComponent("Location \(index)")
        let plan = try GeneratePlan(source: input, options: options)
        let directory = try location == .temp ? temp : location == .source ? input.deletingLastPathComponent()
            : location == .output ? plan.outputURL().deletingLastPathComponent() : custom
        let renders = Mutex(0)
        func render() throws {
            try renderProRes(plan, service: RPUService(tools: tools, temp: temp, configuration: config), configuration: config) { event in
                if event.level == .command, event.message.contains("prores_ks") { renders.withLock { $0 += 1 } }
            }
        }
        try render()
        let found = movies(directory), stamps = try found.map(FileStamp.init)
        try expect(!found.isEmpty && (try VideoDetails.read(found[0], tools: tools, runner: runner)).codec == "prores", "real ProRes intermediate is written at selected location \(location.rawValue)")
        if location == .custom {
            var discovery = options
            discovery.remux.workingFiles.prores = WorkingFileDestination()
            discovery.remux.outputDirectory = output.appendingPathComponent("Different output")
            let recovered = try GeneratePlan(source: input, options: discovery).availableProRes(service: RPUService(tools: tools, temp: temp, configuration: config), runner: runner)
            try expect(recovered.contains { stamps.contains($0.stamp) }, "A bounded private index recovers long-name ProRes from a previous custom directory")
        }
        try render()
        try expect(try renders.withLock { $0 } == 1 && movies(directory).map(FileStamp.init) == stamps,
                   "Restarting an interrupted Generate reuses the costly ProRes in \(location.rawValue)")
        if location != .temp { kept += found }
    }
    _ = try TemporaryStorage.clean(temp)
    try expect(movies(temp).isEmpty && kept.allSatisfy { manager.fileExists(atPath: $0.path) }, "cleanup deletes managed ProRes and preserves all external ProRes locations")
    print("✓ Real ProRes temp/source/output/custom placement, checkpoint reuse and cleanup passed.")
}

/// Clears the primaries, transfer and matrix in the MOV color atom.
private func patchColor(in movie: URL) throws {
    var data = try Data(contentsOf: movie)
    guard let atom = data.range(of: Data("colrnclc".utf8)) else { throw DoviRemuxerError("ProRes fixture has no color atom") }
    data.replaceSubrange(atom.upperBound..<atom.upperBound + 6, with: [0, 2, 0, 2, 0, 2])
    try data.write(to: movie)
}
