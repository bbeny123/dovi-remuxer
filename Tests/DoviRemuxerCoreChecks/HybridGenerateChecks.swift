import Foundation
import Synchronization
import DoviRemuxerCore

func checkHybridGenerate(_ root: URL) throws {
    try checkHybridTrackDefaults()
    let tools = try Tools(configuration: Configuration()), runner = ToolRunner(timeout: 90)
    let service = RPUService(tools: tools, temp: root)
    for (operation, base, donor, hasDonor, available) in [
        (HybridOperation.transfer, SourceRPUState.present, SourceRPUState.present, true, true),
        (.transfer, .present, .unknown, true, false), (.transfer, .absent, .present, true, false),
        (.donor, .absent, .present, true, true), (.donor, .present, .absent, true, false),
        (.generateTransfer, .present, .absent, false, true), (.generateTransfer, .unknown, .present, true, false),
        (.generateInject, .absent, .absent, false, true)
    ] {
        try expect(operation.available(base: base, donor: donor, hasDonor: hasDonor) == available,
                   "\(operation) with Base RPU \(base) and Donor RPU \(donor)")
    }
    let fixture = try RPUFixtures.file("profile8.bin")
    let repeated = try service.sync(fixture, baseFrames: 12, shift: 0, runner: runner)
    try checkRPUPadding(repeated, service: service, runner: runner)
    try checkHybridMetadataBatching(root, rpu: repeated, service: service, runner: runner)
    let cleared = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-11":false}}"#.utf8), runner: runner)
    let edges = try service.edit(cleared, json: Data(#"{"scene_cuts":{"0-2":true,"9-11":true}}"#.utf8), runner: runner)
    try checkRPUFixBatching(root, rpu: edges, service: service, runner: runner)
    var fixes = RPUFixOptions(); fixes.l5Mode = .keep; fixes.fixL6 = false; fixes.addCuts = "5"
    let fixed = try service.fixed(edges, base: edges, donor: nil, options: fixes, runner: runner)
    try expect(try service.cuts(fixed.rpu, runner: runner).frames == [0, 2, 5, 9], "By default, the last cut is removed after edge-run cleanup; manual interior cuts survive")
    fixes.clearCuts = "5"
    do { try fixes.validate(); throw NSError(domain: "Contradictory cuts accepted", code: 1) } catch is DoviRemuxerError { }
    for (add, clear) in [("12", ""), ("", "10-12"), ("11", "")] {
        fixes.addCuts = add; fixes.clearCuts = clear
        do { try fixes.validate(frames: 12); throw NSError(domain: "Cut outside the editable range accepted", code: 1) } catch is DoviRemuxerError { }
    }
    fixes.addCuts = "10"; fixes.clearCuts = "9,11"
    try fixes.validate(frames: 12)
    fixes = RPUFixOptions(); fixes.l5Mode = .manual; fixes.area = ActiveArea(); fixes.fixL6 = false
    let zero = try service.resolveL5(base: nil, donor: nil, video: nil, options: fixes, runner: runner)
    try expect(zero.configuration?.hasNonzeroArea == false, "Explicit 0000 is valid for Generate")
    fixes.l5Mode = .detection; fixes.detectionArea = ActiveArea(top: 4, bottom: 4, left: 0, right: 0); fixes.detectionWarning = true
    let majority = try service.resolveL5(base: nil, donor: nil, video: nil, options: fixes, runner: runner)
    try expect(majority.warning != nil && majority.configuration?.hasNonzeroArea == true, "Detected majority is usable with Review")
    let zeroDonor = root.appendingPathComponent("Zero Donor.bin")
    try FileManager.default.copyItem(at: repeated, to: zeroDonor)
    for mode in [L5Mode.auto, .detection] {
        var unresolved = HybridOptions(input: repeated, configuration: service.configuration)
        unresolved.output = .rpu; unresolved.sync = .manual; unresolved.shift = 0
        unresolved.fix.l5Mode = mode
        unresolved.remux.outputDirectory = root.appendingPathComponent("Unresolved L5")
        let plan = try HybridPlan(base: repeated, donor: zeroDonor, options: unresolved)
        let commands = Recorder<String>()
        do {
            _ = try plan.task(tools: tools, service: service).run(runner, commands.log)
            throw NSError(domain: "Unresolved Hybrid L5 accepted", code: 1)
        } catch is L5ResolutionError { }
        try expect(try !FileManager.default.fileExists(atPath: plan.outputURL().path)
                   && !commands.values.contains { $0.contains(" editor ") },
                   "Unresolved \(mode.rawValue) aborts before editing or publishing RPU")
    }
    func l6(_ source: URL, _ value: L6Metadata) throws -> URL {
        try service.edit(source, json: JSONSerialization.data(withJSONObject: ["level6": [
            "min_display_mastering_luminance": value.min_display_mastering_luminance, "max_display_mastering_luminance": value.max_display_mastering_luminance,
            "max_content_light_level": value.max_content_light_level, "max_frame_average_light_level": value.max_frame_average_light_level]]), runner: runner)
    }
    let baseL6 = L6Metadata(minimum: 1, maximum: 1000, cll: 900, fall: 300)
    let donorL6 = L6Metadata(minimum: 50, maximum: 4000, cll: 2500, fall: 600)
    let base = try l6(repeated, baseL6), donor = try l6(repeated, donorL6)
    try checkL6SourcePrefetch(root, base: base, donor: donor, baseL6: baseL6, donorL6: donorL6, service: service, runner: runner)
    try checkHybridDonorL6Alignment(root, base: repeated, matchingDonor: base, alternateDonor: donor, expected: baseL6, service: service, runner: runner)
    fixes = RPUFixOptions(); fixes.l5Mode = .keep
    let preferred = try service.fixed(base, base: base, donor: donor, options: fixes, runner: runner)
    try expect(preferred.l6 == baseL6 && !preferred.l6Warning, "Complete Base L6 wins over complete Donor")
    let partial = try l6(repeated, L6Metadata(minimum: 1, maximum: 1000, cll: 0, fall: 0))
    let donorFallback = try service.fixed(partial, base: partial, donor: donor, options: fixes, runner: runner)
    try expect(donorFallback.l6 == donorL6, "A complete Donor L6 wins over partial Base L6")
    for (input, mode) in [(base, L6Mode.donor), (partial, .auto)] {
        var options = HybridOptions(input: input, configuration: service.configuration)
        options.output = .rpu
        options.useDonorRPU = false
        options.fix.l5Mode = .keep
        options.fix.l6Mode = mode
        options.remux.outputDirectory = root.appendingPathComponent("Standalone Donor L6")
        let prepared = try HybridPlan(base: input, donor: donor, options: options)
            .preview(service: service, runner: runner)
        try expect(prepared.l6?.value == donorL6 && prepared.automaticShift == nil,
                   "A standalone Donor supplies L6 for Base processing without cuts or extraction")
    }
    let withoutBase = try service.fixed(base, base: nil, donor: donor, options: fixes, runner: runner)
    try expect(withoutBase.l6 == donorL6, "Generated output L6 is not mistaken for absent Base metadata")
    let empty = L6Metadata(minimum: 0, maximum: 0, cll: 0, fall: 0)
    let noL6 = try l6(repeated, empty)
    let fromL1 = try service.fixed(noL6, base: noL6, donor: nil, options: fixes, runner: runner)
    try expect(fromL1.l6 == L6Metadata(minimum: 1, maximum: 1000, cll: 1976, fall: 2) && fromL1.l6Warning,
               "Real L1 fills missing content light and coherent mastering, with Review")
    let plain = root.appendingPathComponent("Plain.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=24", "-frames:v", "12", "-vf", "format=yuv420p10le", "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error", plain.path])
    for (rpu, expected) in [(base, baseL6), (noL6, nil)] {
        let input = root.appendingPathComponent("Generate L6 \(expected != nil).hevc")
        try service.inject(rpu, into: plain, output: input, source: plain, runner: runner)
        var options = GenerateOptions(input: input, configuration: service.configuration)
        options.mastering = .p3_1000; options.fix.l5Mode = .manual
        options.remux.outputDirectory = root.appendingPathComponent("Generate L6")
        _ = try service.extract(input, outputDirectory: options.remux.outputDirectory, runner: runner)
        let preview = try GeneratePlan(source: input, options: options).preview(service: service, runner: runner)
        try expect(preview.l6?.value == expected && preview.l6NeedsL1 == (expected == nil),
                   "Generate previews the L6 of Base, unless it depends on the RPU still to be generated")
    }
    let hdr = root.appendingPathComponent("HDR.hevc"), shortHDR = root.appendingPathComponent("Short HDR.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=24", "-frames:v", "12", "-vf", "format=yuv420p10le", "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(40000000,1):max-cll=2000,600", hdr.path])
    let fromHDR = try service.fixed(noL6, base: noL6, donor: nil, baseVideo: hdr, options: fixes, runner: runner)
    try checkL6ExtractionPolicy(root, base: base, partial: partial, donorRPU: donor, video: hdr,
                                baseL6: baseL6, donorL6: donorL6, service: service, runner: runner)
    try expect(fromHDR.l6 == L6Metadata(minimum: 1, maximum: 4000, cll: 2000, fall: 600) && !fromHDR.l6Warning,
               "Raw HEVC HDR values take priority over the L1 heuristic")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", hdr.path, "-frames:v", "1", "-c:v", "copy", shortHDR.path])
    let shortFallback = try service.fixed(noL6, base: noL6, donor: nil, baseVideo: shortHDR, options: fixes, runner: runner)
    try expect(shortFallback.l6 == fromL1.l6 && shortFallback.l6Warning,
               "A tiny HEVC unrecognised by MediaInfo still uses the explicit L1 fallback with Review")
    try expect(empty.fillingFromL1(cll: 2500, fall: 500) == L6Metadata(minimum: 50, maximum: 4000, cll: 2500, fall: 500), "L1 heuristic selects coherent 4000/0.005 mastering")
    try expect(empty.fillingFromL1(cll: 1500, fall: 200) == L6Metadata(minimum: 1, maximum: 1000, cll: 1500, fall: 200), "L1 heuristic selects coherent 1000/0.0001 mastering")
    let variableL6 = try RPUL6(values: [L6Metadata(minimum: 1, maximum: 1000, cll: 1000, fall: 200), L6Metadata(minimum: 50, maximum: 4000, cll: 2500, fall: 600)])
    try expect(variableL6.value == L6Metadata(minimum: 1, maximum: 1000, cll: 2500, fall: 600), "Variable L6 uses independent content maxima and one coherent mastering pair")
    let editor = root.appendingPathComponent("editor.json")
    try Data(#"{"scene_cuts":{"0-11":false}}"#.utf8).write(to: editor)
    fixes = RPUFixOptions(); fixes.l5Mode = .keep; fixes.fixL6 = false; fixes.editorFile = editor; fixes.lastCut = true; fixes.addCuts = "5"
    let precedence = try service.fixed(edges, base: edges, donor: nil, options: fixes, runner: runner)
    try expect(try service.cuts(precedence.rpu, runner: runner).frames == [0, 5], "GUI fixes run after editor JSON")
    try Data(#"{"duplicate":[{"source":11,"offset":12,"length":1}]}"#.utf8).write(to: editor)
    let finiteBase = try service.edit(repeated, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":4,"bottom":4,"left":0,"right":0}],"edits":{"0-10":0,"11-11":1}}}"#.utf8), runner: runner)
    var editedOptions = HybridOptions(input: repeated, configuration: Configuration())
    editedOptions.output = .rpu; editedOptions.fix.editorFile = editor
    editedOptions.fix.l5Mode = .manual; editedOptions.fix.area = ActiveArea(top: 2, bottom: 3, left: 1, right: 2)
    let extended = try HybridPlan(base: finiteBase, options: editedOptions).prepare(service: service, runner: runner)
    let extendedL5 = try service.activeArea(extended.fixed.rpu, runner: runner).segments(frames: 13)
    try expect(extended.summary.frames == 13
               && extendedL5.map(\.frames) == [0...12] && extendedL5.first?.area == editedOptions.fix.area,
               "RPU-only editor duplication accepts finite Base L5 and applies Constant L5 to the edited length")
    let editedVideo = root.appendingPathComponent("Edited-length Base.hevc")
    try service.inject(finiteBase, into: hdr, output: editedVideo, source: hdr, runner: runner)
    editedOptions.output = .hevc
    do {
        _ = try HybridPlan(base: editedVideo, options: editedOptions).prepare(service: service, runner: runner)
        throw NSError(domain: "Mismatched edited video accepted", code: 1)
    } catch let failure as DoviRemuxerError {
        try expect(failure.localizedDescription.contains("Edited RPU has 13 frames, but video output requires 12"),
                   "Video output still rejects editor duplication that changes its frame count")
    }
    var config = Configuration(); config.hybrid.audioLanguages = ["eng"]; config.hybrid.fix.l5Mode = .detection
    config.hybrid.nearbySRTLanguages = ["pol"]; config.hybrid.nearbySRTAllLanguages = false
    config.hybrid.showDonor = true
    let file = root.appendingPathComponent("configuration.json")
    try config.save(to: file)
    let loaded = try Configuration.load(from: file)
    try expect(loaded.hybrid.audioLanguages == ["eng"] && loaded.hybrid.fix.l5Mode == .detection
               && loaded.hybrid.nearbySRTLanguages == ["pol"] && !loaded.hybrid.nearbySRTAllLanguages && loaded.hybrid.showDonor,
               "Merged defaults round-trip through real JSON")
    let example = URL(fileURLWithPath: "config.example.json")
    try expect(FileManager.default.fileExists(atPath: example.path), "The example configuration is available")
    _ = try Configuration.load(from: example)
    config.tools["cm_analyze"] = root.appendingPathComponent("missing-cm-analyze").path
    let optional = try Tools(configuration: config)
    try expect(optional.paths["cm_analyze"] == nil, "Missing cm_analyze does not disable unrelated tools")
    do { try GenerateDependencies.requireAnalysis(tools: optional); throw NSError(domain: "Missing analysis tool accepted", code: 1) }
    catch is DoviRemuxerError { }
    config.tools["mkvpropedit"] = root.appendingPathComponent("missing-mkvpropedit").path
    do { _ = try Tools(configuration: config); throw NSError(domain: "Missing mkvpropedit accepted", code: 1) }
    catch let error as DoviRemuxerError {
        try expect(error.localizedDescription.contains("mkvpropedit"), "Missing mkvpropedit is reported as a required tool")
    }
    try checkReusedRPUIdentity(root, source: hdr, rpu: repeated, tools: tools, runner: runner)
    try checkPublishedHybridIdentity(root, source: hdr, rpu: repeated, tools: tools, runner: runner)
    try checkDonorMuxTiming(root, tools: tools, runner: runner)
    try checkDonorChapterRequirements(root, raw: hdr, rpu: repeated, tools: tools, runner: runner)
    try checkShiftedSidecarPreflight(root, base: hdr, rpu: repeated, tools: tools, runner: runner)
    try checkGeneratedRPURoles(root, tools: tools, runner: runner)
    print("✓ Hybrid/Generate availability, L5 preparation, L6 priority, final-cut ordering and real Donor timing passed.")
}

private func checkHybridTrackDefaults() throws {
    let source = URL(fileURLWithPath: "/Base.mkv")
    func track(_ index: Int, _ kind: TrackKind, _ codec: String, _ language: String, external: Bool = false) -> Track {
        var result = Track(source: external ? URL(fileURLWithPath: "/Base.pl.srt") : source, index: index, kind: kind, codec: codec)
        result.language = language; result.isExternal = external
        return result
    }
    let tracks = [track(0, .audio, "truehd", "eng"), track(1, .audio, "ac3", "eng"), track(2, .audio, "dts", "pol"),
                  track(3, .subtitles, "subrip", "eng"), track(4, .subtitles, "hdmv_pgs_subtitle", "eng"), track(0, .subtitles, "subrip", "pol", external: true)]
    var defaults = HybridDefaults()
    defaults.audioLanguages = ["pl"]; defaults.srtLanguages = ["eng"]
    defaults.nearbySRTLanguages = ["pl"]; defaults.nearbySRTAllLanguages = false
    let selected = defaults.select(tracks, donor: false).filter(\.selected)
    try expect(Set(selected.map(\.id)) == Set([tracks[0], tracks[1], tracks[2], tracks[3], tracks[5]].map(\.id)),
               "Base filters keep first audio + TrueHD compatibility and filter embedded/nearby SRT independently")
    defaults.srtLanguages = ["pol"]
    let independent = defaults.select(tracks, donor: false)
    try expect(!independent[3].selected && independent[5].selected, "Embedded SRT languages do not change Nearby SRT selection")
    defaults.nearbySRT = false
    try expect(!defaults.select(tracks, donor: false)[5].selected, "Nearby SRT off leaves the track available but unchecked")
    defaults.audioAllLanguages = true; defaults.srtAllLanguages = true; defaults.pgsAllLanguages = true
    defaults.nearbySRT = true; defaults.nearbySRTAllLanguages = true
    try expect(defaults.select(tracks, donor: false).allSatisfy(\.selected), "Each Base language filter supports All")
    try expect(defaults.select(tracks, donor: true).allSatisfy { !$0.selected }, "Donor audio, embedded subtitles and Nearby SRT start unchecked even with All")
}

private func checkDonorChapterRequirements(_ root: URL, raw: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let source = root.appendingPathComponent("Chapter base.hevc")
    try runner.media(tools["dovi_tool"], ["inject-rpu", "-r", rpu.path, "-o", source.path, raw.path])
    let inspector = Inspector(tools: tools, temp: root), service = RPUService(tools: tools, temp: root)
    let asset = try inspector.inspect(source, runner: runner)
    for donor in [raw, root.appendingPathComponent("Donor.mkv")] {
        let donorAsset = try inspector.inspect(donor, runner: runner)
        var options = HybridOptions(input: source, configuration: Configuration())
        options.output = .mkv; options.useDonorRPU = false; options.fps = "24"
        options.fix.l5Mode = .keep; options.fix.fixL6 = false
        options.remux.tempDirectory = root; options.remux.keepChapters = true; options.remux.chapterSource = donor
        let plan = try HybridPlan(base: source, donor: donor, asset: asset, options: options, donorAsset: donorAsset)
        if donorAsset.chapterCount == 0 {
            let prepared = try plan.prepare(service: service, runner: runner)
            try expect(prepared.automaticShift == nil,
                       "Absent Donor chapters do not require Donor RPU or alignment")
        } else {
            let container = root.appendingPathComponent("Chapter base.mkv")
            try runner.media(tools["mkvmerge"], ["-o", container.path, "--default-duration", "0:24fps", "=" + source.path])
            let containerAsset = try inspector.inspect(container, runner: runner)
            let original = try service.extract(container, runner: runner)
            options.sync = .manual; options.fps = "25"
            options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
            options.fix.l5Mode = .base; options.shift = 6
            options.remux.outputDirectory = root.appendingPathComponent("Chapter timing")
            for changed in [false, true] {
                let first = try service.cuts(original, runner: runner).frames.contains(0)
                options.fix.clearCuts = changed && first ? "0" : ""
                options.fix.firstCut = changed && !first
                let timed = try HybridPlan(base: container, donor: donor, asset: containerAsset, options: options, donorAsset: donorAsset)
                let preview = try timed.preview(service: service, runner: runner)
                let run = try timed.prepare(service: service, runner: runner)
                try expect(preview.usesOriginalTiming == !changed && run.unchangedBaseRPU == !changed,
                           "An explicit FPS override applies only when fixes replace the original Base video")
                let movie = try HybridJob(plan: timed, tools: tools, service: service, runner: runner).run()[0]
                let data = try runner.media(tools["ffprobe"], ["-v", "error", "-show_chapters", "-of", "json", movie.path])
                let chapters = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["chapters"] as? [[String: Any]]
                let start = (chapters?.first?["start_time"] as? String).flatMap(Double.init)
                let expected = 0.5 - 6.0 / (changed ? 25 : 24)
                try expect(start.map { abs($0 - expected) < 0.002 } == true,
                           "Donor chapters shift at the frame rate of the output video: \(start ?? -1) instead of \(expected)")
                try FileManager.default.removeItem(at: movie)
            }
            do { _ = try plan.prepare(service: service, runner: runner); throw DoviRemuxerError("Unaligned Donor chapters accepted") }
            catch is DonorShiftRequired { }
        }
    }
}

private func checkShiftedSidecarPreflight(_ root: URL, base: URL, rpu: URL, tools: Tools, runner: ToolRunner) throws {
    let donor = root.appendingPathComponent("Donor.mkv"), sidecar = root.appendingPathComponent("Donor.en.srt")
    let original = Data("1\n00:00:00,500 --> 00:00:01,500\nDonor text\n".utf8)
    try original.write(to: sidecar)
    let cuts = root.appendingPathComponent("conflict-cuts.txt")
    try "0\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    let inspector = Inspector(tools: tools, temp: root)
    let asset = try inspector.inspect(base, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    let tracks = [Subtitles.track(at: sidecar)]
    for generate in [false, true] {
        var config = Configuration(); config.tempDirectory = root.appendingPathComponent(generate ? "conflict-generate" : "conflict-hybrid").path
        config.createSubfolder = false
        var remux = RemuxOptions(input: base, configuration: config)
        remux.outputDirectory = root; remux.filename = "Donor"; remux.format = .mp4
        let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        let outputs: [URL]
        do {
            if generate {
                var options = GenerateOptions(input: base, configuration: config)
                options.remux = remux; options.output = .mp4; options.encoder = .software; options.profile = 0
                options.transferLevels = false
                options.cuts = .file(cuts)
                options.mastering = .p3_1000; options.fix.l5Mode = .manual; options.fix.fixL6 = false
                options.donorSources = [sidecar]; options.donorSync = .manual; options.donorShift = 6
                let plan = try GeneratePlan(source: base, asset: asset, tracks: tracks, options: options, donor: donor, donorAsset: donorAsset)
                outputs = try GenerateJob(plan: plan, tools: tools, service: service, configuration: config, runner: runner).run()
            } else {
                var options = HybridOptions(remux: remux)
                options.output = .mp4; options.wholeRPU = true; options.sync = .manual; options.shift = 6
                options.donorSources = [sidecar]; options.fix.l5Mode = .manual; options.fix.fixL6 = false
                let plan = try HybridPlan(base: base, donor: donor, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset, generatedRPU: rpu)
                outputs = try HybridJob(plan: plan, tools: tools, service: service, runner: runner).run()
            }
            throw NSError(domain: "Shifted source sidecar accepted: \(outputs)", code: 1)
        } catch is RemuxConflict {}
        let files = FileManager.default.enumerator(at: config.tempURL, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        try expect(!files.contains { ["hevc", "mov", "mkv", "mp4"].contains($0.pathExtension) }
                   && !FileManager.default.fileExists(atPath: root.appendingPathComponent("Donor.mp4").path),
                   "Sidecar conflicts stop \(generate ? "Generate before ProRes" : "Hybrid before HEVC preparation")")
        try expect(try Data(contentsOf: sidecar) == original, "Sidecar preflight never modifies source subtitles")
    }
}

func hybridRaw(_ folder: URL, tools: Tools, runner: ToolRunner) throws -> URL {
    let raw = folder.appendingPathComponent("HDR10.hevc")
    try runner.media(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=white:size=128x128:rate=24", "-frames:v", "6", "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-x265-params", "pools=1:frame-threads=1:log-level=error", raw.path])
    return raw
}

private func checkGeneratedRPURoles(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    let directory = root.appendingPathComponent("generated-roles")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var config = Configuration(); config.tempDirectory = directory.appendingPathComponent("temp").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let raw = try hybridRaw(directory, tools: tools, runner: runner), source = directory.appendingPathComponent("Base.HEVC")
    let repeated = try service.sync(RPUFixtures.file("fel_rpu.bin"), baseFrames: 6, shift: 0, runner: runner)
    let original = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-0":true}}"#.utf8), runner: runner)
    try runner.media(tools["dovi_tool"], ["inject-rpu", "-r", original.path, "-o", source.path, raw.path])
    try checkHybridDonorFreshness(directory, base: source, service: service, runner: runner)
    try runner.renewTimeout(90)
    let before = try FileStamp(source)
    var invalid = HybridOptions(input: raw, configuration: config)
    invalid.output = .hevc; invalid.wholeRPU = true; invalid.sync = .manual; invalid.fix.l5Mode = .manual; invalid.fix.fixL6 = false
    do {
        _ = try HybridPlan(base: raw, donor: original, options: invalid).prepare(service: service, runner: runner)
        throw NSError(domain: "Profile 7 injected into HDR10", code: 1)
    } catch let error as DoviRemuxerError { try expect(error.message.contains("enhancement layer"), "P7 injection requires an actual P7 Base") }
    var options = GenerateOptions(input: source, configuration: config)
    options.encoder = .software; options.profile = 0; options.reconstructFEL = false; options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.mastering = .p3_1000
    try checkShiftPreviewAndCancellation(directory, source: source, baseRPU: original, tools: tools, options: options)
    for transfer in [true, false] {
        options.transferLevels = transfer
        options.output = transfer ? .hevc : .rpu
        options.remux.outputDirectory = directory.appendingPathComponent(transfer ? "transfer" : "full")
        let plan = try GeneratePlan(source: source, options: options)
        let output = try plan.task(tools: tools, service: service, configuration: config).run(runner, { _ in })[0]
        let summary = try service.summary(service.extract(output, runner: runner), runner: runner)
        try expect(summary.profile == (transfer ? 7 : 8) && summary.frames == 6 && summary.text.contains("CM v4.0"),
                   "Generate transfer preserves Base RPU profile; full inject uses complete generated profile 8")
    }
    try expect(try FileStamp(source) == before, "Generating metadata never modifies Base video")
    let unusedOriginal = raw.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(raw))
    try Data("invalid unused Donor RPU".utf8).write(to: unusedOriginal)
    let unusedStamp = try FileStamp(unusedOriginal)
    let unused = try GeneratePlan(source: source, options: options, donor: raw)
    let ready = try unused.preview(service: service, runner: runner)
    try expect(try ready.donorShift == nil && ready.donorRPU == nil && FileStamp(unusedOriginal) == unusedStamp,
               "An unused Donor creates no timing, RPU validation or extraction dependency")
    try FileManager.default.removeItem(at: unusedOriginal)
    let donor = root.appendingPathComponent("Donor.mkv")
    let donorAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(donor, runner: runner)
    options.output = .mkv; options.donorSources = [donor]
    let baseAsset = try Inspector(tools: tools, temp: config.tempURL).inspect(source, runner: runner)
    let tracks = donorAsset.tracks.filter { $0.kind == .audio }.map { track in var selected = track; selected.selected = true; return selected }
    do {
        _ = try GeneratePlan(source: source, asset: baseAsset, tracks: tracks, options: options, donor: donor, donorAsset: donorAsset).preview(service: service, runner: runner)
        throw NSError(domain: "Missing Donor timing accepted", code: 1)
    } catch is DonorShiftRequired { }
    options.donorSync = .manual; options.donorShift = 0
    let manual = try GeneratePlan(source: source, asset: baseAsset, tracks: tracks, options: options, donor: donor, donorAsset: donorAsset).preview(service: service, runner: runner)
    try expect(manual.donorShift == 0 && manual.donorRPU == nil, "Explicit zero permits Donor audio without extracting its RPU")
}

private func checkShiftPreviewAndCancellation(_ root: URL, source: URL, baseRPU: URL, tools: Tools, options: GenerateOptions) throws {
    let setup = ToolRunner(), service = RPUService(tools: tools, temp: root.appendingPathComponent("shift-fixture"))
    let donor = try service.edit(baseRPU, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":2,"bottom":2,"left":0,"right":0}],"edits":{"all":0,"3-5":1}}}"#.utf8), runner: setup)
    var previewOptions = options
    previewOptions.fix.l5Mode = .donor
    previewOptions.separateAnalysisL5 = true; previewOptions.analysisL5.l5Mode = .manual
    for (shift, frames) in [(1, [0...1, 2...5]), (-1, [0...3, 4...5])] {
        previewOptions.donorShift = shift
        let previewPlan = try GeneratePlan(source: source, options: previewOptions, donor: donor)
        _ = try previewPlan.extractRPU(service: service, runner: setup)
        let edited = Mutex(false)
        let preview = try previewPlan.preview(service: service, runner: setup) { event in
            if event.level == .command, event.message.contains(" editor ") { edited.withLock { $0 = true } }
        }
        try expect(try !edited.withLock { $0 } && preview.outputL5.segments(frames: 6).map(\.frames) == frames,
                   "Generate previews Donor L5 at shift \(shift) with edge padding without editing an RPU")
    }
    for generating in [false, true] {
        let runner = ToolRunner(), sawCuts = Mutex(false)
        let service = RPUService(tools: tools, temp: root.appendingPathComponent(generating ? "cancel-generate-shift" : "cancel-hybrid-shift"))
        let log: LogSink = { event in
            if event.level == .command, event.message.contains("scenes=") {
                sawCuts.withLock { $0 = true }; runner.cancel()
            }
        }
        do {
            if generating {
                var options = options
                options.cuts = .donor; options.donorShift = nil; options.donorSync = .auto; options.output = .rpu
                _ = try GeneratePlan(source: source, options: options, donor: donor).prepare(service: service, runner: runner, log: log)
            } else {
                var hybrid = HybridOptions(input: baseRPU, configuration: Configuration())
                hybrid.useDonorRPU = false; hybrid.output = .rpu; hybrid.fix.l5Mode = .donor; hybrid.fix.fixL6 = false
                _ = try HybridPlan(base: baseRPU, donor: donor, options: hybrid).prepare(service: service, runner: runner, log: log)
            }
            throw DoviRemuxerError("Cancelled cut matching completed")
        } catch is CancellationError { }
        try expect(sawCuts.withLock { $0 }, "cancellation reached cut export inside Hybrid/Generate auto alignment")
    }
}

private func checkDonorMuxTiming(_ root: URL, tools: Tools, runner: ToolRunner) throws {
    func run(_ tool: String, _ arguments: [String]) throws -> Data { try runner.media(tools[tool], arguments) }
    let base = root.appendingPathComponent("Base.mkv"), donor = root.appendingPathComponent("Donor.mkv")
    let subtitles = root.appendingPathComponent("Donor.eng.srt"), chapters = root.appendingPathComponent("chapters.ffmetadata")
    try "1\n00:00:00,500 --> 00:00:01,500\nDonor text\n".write(to: subtitles, atomically: true, encoding: .utf8)
    try ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=500\nEND=1000\ntitle=Donor chapter\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=1000\nEND=1800\ntitle=Second chapter\n".write(to: chapters, atomically: true, encoding: .utf8)
    _ = try run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=size=128x128:rate=24", "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "2", "-c:v", "libx264", "-c:a", "aac", base.path])
    _ = try run("ffmpeg", ["-v", "error", "-i", base.path, "-i", subtitles.path, "-f", "ffmetadata", "-i", chapters.path, "-map", "0", "-map", "1", "-map_chapters", "2", "-c", "copy", donor.path])
    let inspector = Inspector(tools: tools, temp: root)
    let baseAsset = try inspector.inspect(base, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    try expect(donorAsset.chapterCount == 2, "Donor fixture contains its chapter")
    try checkChapterPublication(root, asset: donorAsset, tools: tools, runner: runner)
    var config = Configuration(); config.tempDirectory = root.path
    let cases: [(OutputFormat, Double)] = [OutputFormat.mkv, .mp4].flatMap { format in [-0.25, 0.0, 0.25].map { (format, $0) } }
    for (format, offset) in cases {
        let expected = 0.5 + offset, expectedMilliseconds = Int64((expected * 1000).rounded())
        var options = RemuxOptions(input: base, configuration: config)
        options.outputDirectory = root.appendingPathComponent("out"); options.filename = "Shifted-\(offset)-" + format.rawValue
        options.format = format; options.chapterSource = donor; options.keepChapters = true
        options.sourceOffsets = [donor.path: offset, subtitles.path: offset]
        let tracks = (baseAsset.tracks.filter { $0.kind == .video } + donorAsset.tracks.filter { $0.kind != .video } + [Subtitles.track(at: subtitles)]).map { track in var t = track; t.selected = true; return t }
        let request = RemuxRequest(asset: baseAsset, tracks: tracks, options: options, additionalAssets: [donorAsset])
        let result = try RemuxJob(tools: tools, runner: runner).run(request)
        let sub = try SRTDocument(String(decoding: run("ffmpeg", ["-v", "error", "-i", result.output.path, "-map", "0:s:0", "-f", "srt", "-" ]), as: UTF8.self))
        try expect(sub.cues.first.map { abs($0.start - expectedMilliseconds) <= 1 } == true, "Muxed Donor subtitle uses Base time in \(format.rawValue), offset \(offset)")
        let copy = try result.subtitles.first.map { try SRTDocument(String(contentsOf: $0.destination, encoding: .utf8)) }
        try expect(copy?.cues.first?.start == expectedMilliseconds, "Adjacent Donor SRT receives the same shift in \(format.rawValue), offset \(offset)")
        let data = try run("ffprobe", ["-v", "error", "-show_chapters", "-of", "json", result.output.path])
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        guard let chapter = (json["chapters"] as? [[String: Any]])?.first(where: { ($0["tags"] as? [String: String])?["title"] == "Donor chapter" }) else { throw DoviRemuxerError("Shifted Donor chapter missing in \(format.rawValue)") }
        try expect(abs(Double(chapter["start_time"] as! String)! - expected) < 0.002, "Donor chapters use Base time in \(format.rawValue), offset \(offset)")
        try expect(try String(contentsOf: subtitles, encoding: .utf8).contains("00:00:00,500"), "Source subtitle is never modified")
    }
    let early = root.appendingPathComponent("Early.eng.srt")
    try "1\n00:00:00,200 --> 00:00:00,400\nCredit\n\n2\n00:00:01,000 --> 00:00:01,500\nLine\n".write(to: early, atomically: true, encoding: .utf8)
    for sample in [nil, 1.0] {
        var options = RemuxOptions(input: base, configuration: config)
        options.outputDirectory = root.appendingPathComponent("out"); options.filename = "Early cue"; options.format = .mp4
        options.sampleSeconds = sample; options.sourceOffsets = [early.path: -0.5]
        let tracks = (baseAsset.tracks.filter { $0.kind == .video } + [Subtitles.track(at: early)]).map { track in var t = track; t.selected = true; return t }
        let output = try RemuxJob(tools: tools, runner: runner).run(RemuxRequest(asset: baseAsset, tracks: tracks, options: options)).output
        let sub = try SRTDocument(String(decoding: run("ffmpeg", ["-v", "error", "-i", output.path, "-map", "0:s:0", "-f", "srt", "-"]), as: UTF8.self))
        try expect(sub.cues.map(\.text) == ["Line"] && abs(sub.cues[0].start - 500) <= 1,
                   "A cue before the start of an MP4 does not shift later ones: \(sub.cues)")
    }
    try checkMatroskaDonorChapters(root, base: baseAsset, tools: tools, runner: runner)
}

private func checkMatroskaDonorChapters(_ root: URL, base: MediaAsset, tools: Tools, runner: ToolRunner) throws {
    guard let extractor = tools.paths["mkvextract"] else { print("SKIP: multilingual Donor chapters require mkvextract"); return }
    let xml = root.appendingPathComponent("multilingual.xml"), donor = root.appendingPathComponent("Multilingual.mkv")
    try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Chapters><EditionEntry><EditionUID>8686</EditionUID>
          <ChapterAtom><ChapterUID>1001</ChapterUID>
            <ChapterTimeStart>00:00:00.000</ChapterTimeStart><ChapterTimeEnd>00:00:00.150</ChapterTimeEnd>
            <ChapterDisplay><ChapterString>Intro</ChapterString><ChapterLanguage>eng</ChapterLanguage></ChapterDisplay>
          </ChapterAtom>
          <ChapterAtom><ChapterUID>2002</ChapterUID>
            <ChapterTimeStart>00:00:00.150</ChapterTimeStart><ChapterTimeEnd>00:00:01.750</ChapterTimeEnd>
            <ChapterFlagHidden>1</ChapterFlagHidden>
            <ChapterDisplay><ChapterString>Main</ChapterString><ChapterLanguage>eng</ChapterLanguage></ChapterDisplay>
            <ChapterDisplay><ChapterString>Rozdział</ChapterString><ChapterLanguage>pol</ChapterLanguage></ChapterDisplay>
            <ChapterAtom><ChapterUID>3003</ChapterUID><ChapterTimeStart>00:00:00.750</ChapterTimeStart></ChapterAtom>
          </ChapterAtom>
        </EditionEntry></Chapters>
        """.write(to: xml, atomically: true, encoding: .utf8)
    try runner.media(tools["mkvmerge"], ["--quiet", "-o", donor.path, "--chapters", xml.path, base.url.path])
    let asset = try Inspector(tools: tools, temp: root).inspect(donor, runner: runner)
    var config = Configuration(); config.tempDirectory = root.path
    for (shift, start, chapterIDs) in [(0.0, "00:00:00.150000000", ["1001", "2002"]),
                                       (0.25, "00:00:00.400000000", ["1001", "2002"]),
                                       (-0.25, "00:00:00.000000000", ["2002"])] {
        var options = RemuxOptions(input: base.url, configuration: config)
        options.outputDirectory = root.appendingPathComponent("out"); options.filename = "Multilingual-\(shift)"
        options.format = .mkv; options.keepChapters = true; options.chapterSource = donor
        options.sourceOffsets[donor.path] = shift
        let tracks = base.tracks.filter { $0.kind == .video }.map { track in var t = track; t.selected = true; return t }
        let output = try RemuxJob(tools: tools, runner: runner).run(RemuxRequest(asset: base, tracks: tracks, options: options, additionalAssets: [asset])).output
        let data = try runner.media(extractor, [output.path, "chapters", "-"])
        let document = try XMLDocument(data: data)
        func values(_ path: String) throws -> [String] { try document.nodes(forXPath: path).compactMap(\.stringValue) }
        let edition = "/Chapters/EditionEntry", chapter = edition + "/ChapterAtom[ChapterUID='2002']"
        try expect(try values(edition + "/EditionUID") == ["8686"] && values(edition + "/ChapterAtom/ChapterUID") == chapterIDs
                   && values(chapter + "/ChapterTimeStart") == [start] && values(chapter + "/ChapterFlagHidden") == ["1"]
                   && values(chapter + "/ChapterDisplay/ChapterLanguage") == ["eng", "pol"]
                   && values(chapter + "/ChapterDisplay/ChapterString") == ["Main", "Rozdział"]
                   && values(chapter + "/ChapterAtom/ChapterUID") == ["3003"],
                   "Matroska Donor keeps chapter names, languages, edition, hierarchy and correct clipping at shift \(shift)")
    }
}
