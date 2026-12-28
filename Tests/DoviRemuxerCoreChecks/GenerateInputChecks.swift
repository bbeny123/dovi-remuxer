import Foundation
import DoviRemuxerCore
import Synchronization

func checkGenerateHLGProRes(_ root: URL, source: URL, movie: URL, cuts: URL, configuration: Configuration,
                            service: RPUService, runner: ToolRunner) throws {
    let hlg = root.appendingPathComponent("Unsupported HLG.mov"), tools = service.tools
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", movie.path, "-map", "0:V:0", "-c:v", "copy",
        "-bsf:v", "prores_metadata=color_trc=arib-std-b67", "-color_trc", "arib-std-b67", "-movflags", "write_colr", hlg.path])
    let stamp = try FileStamp(hlg)
    try expect(try service.videoDetails(hlg, runner: runner).transfer == "arib-std-b67"
        && !MOVMasteringMinimum.zeroOffsets(hlg).isEmpty,
        "The HLG ProRes fixture declares HLG and has a zero mastering minimum")
    for input in [hlg, source] {
        var options = GenerateOptions(input: input, configuration: configuration)
        options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual
        options.remux.outputDirectory = root.appendingPathComponent("Rejected HLG ProRes")
        if input == source { options.prores = stamp }
        let task = try GeneratePlan(source: input, options: options).task(tools: tools, service: service, configuration: configuration)
        let analyzed = Mutex(false)
        let result = Result { try task.run(runner) { event in
            if event.level == .command, event.tool == "cm_analyze" { analyzed.withLock { $0 = true } }
        } }
        guard case .failure(let error) = result else { throw DoviRemuxerError("Generate accepted HLG ProRes: \(input.lastPathComponent)") }
        try expect(error.localizedDescription.contains("HLG") && !analyzed.withLock { $0 } && (try FileStamp(hlg)) == stamp,
            "An HLG ProRes Base or explicitly selected ProRes is rejected before modification or analysis: \(error.localizedDescription)")
    }
}

func checkGenerateCutSources(_ root: URL, source: URL, rpu: URL, tools: Tools) throws {
    let manager = FileManager.default, directory = root.appendingPathComponent("generate-cut-sources"), runner = ToolRunner(timeout: 30)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let service = RPUService(tools: tools, temp: directory), video = directory.appendingPathComponent("Base.hevc")
    try service.inject(rpu, into: source, output: video, source: source, runner: runner)
    let cleared = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-11":false}}"#.utf8), runner: runner)
    let donorCuts = [0, 2, 5, 8, 10], baseCuts = [0, 2, 4, 6, 8, 10]
    let fileCuts = [0, 3, 7, 9], file = directory.appendingPathComponent("Cuts.txt")
    try SceneCuts(fileCuts).txt.write(to: file, atomically: true, encoding: .utf8)
    let flags = Dictionary(uniqueKeysWithValues: donorCuts.map { ("\($0)-\($0)", true) })
    let donor = try service.edit(cleared, json: JSONSerialization.data(withJSONObject: ["scene_cuts": flags]), runner: runner)
    let originalHash = try FileChecksum.sha256(rpu), donorHash = try FileChecksum.sha256(donor)
    let selections: [(String, GenerateCutsSource, L5Mode, Bool)] = [
        ("donor-manual", .donor, .manual, false), ("base", .base, .manual, false),
        ("donor-auto", .donor, .manual, true), ("file", .file(file), .manual, false),
        ("base-l5", .base, .base, false), ("donor-l5", .donor, .donor, false)
    ]
    for (name, selection, l5, autoShift) in selections {
        let folder = directory.appendingPathComponent(name)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Base.hevc")
        try manager.copyItem(at: video, to: input)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        var options = GenerateOptions(input: input, configuration: configuration)
        options.mastering = .p3_1000; options.fix.l5Mode = l5; options.fix.fixL6 = false
        options.separateAnalysisL5 = l5 != .manual; options.analysisL5.l5Mode = .manual
        options.cuts = selection; options.donorShift = autoShift ? nil : 0
        let events = Recorder<LogEvent>(), cold = RPUService(tools: tools, temp: configuration.tempURL)
        let prepared = try GeneratePlan(source: input, options: options, donor: donor).prepare(service: cold, runner: runner) { event in events.append(event) }
        let expected = selection == .donor ? donorCuts : selection == .base ? baseCuts : fileCuts
        try expect(prepared.cuts.frames == expected + [12] && (selection != .donor || prepared.donorShift == 0),
                   "Generate prepares the selected cuts and retains automatic Donor alignment")
        let baseExports = events.values.filter { $0.level == .command && $0.source == prepared.rpu && $0.message.contains("scenes=") }
        try expect(baseExports.isEmpty == (selection != .base && !autoShift),
                   "Cold Generate exports Base cuts only when selected or needed for automatic shift")
        if l5 != .manual {
            let selectedRPU = l5 == .base ? prepared.rpu : prepared.donorRPU
            let exports = events.values.filter { $0.level == .command && $0.source == selectedRPU &&
                ($0.message.contains("level5=") || $0.message.contains("scenes=")) }
            try expect(exports.count == 1 && exports[0].message.contains("level5=") && exports[0].message.contains("scenes="),
                       "Generate exports cuts and L5 in one dovi_tool pass for \(l5.rawValue)")
            let expectedL5 = try service.activeArea(l5 == .base ? rpu : donor, runner: runner)
            try expect(try prepared.outputL5.segments(frames: 12).map(\.area) == expectedL5.segments(frames: 12).map(\.area),
                       "The combined export preserves the selected L5 for \(l5.rawValue)")
        }
    }
    let shortened = directory.appendingPathComponent("Shortened.hevc")
    let movie = directory.appendingPathComponent("Shortened.hevc.ProRes.mov")
    let longerBase = try service.edit(cleared, json: Data(#"{"scene_cuts":{"0-3":true,"10-11":true}}"#.utf8), runner: runner)
    let shifted = try service.edit(cleared, json: Data(#"{"scene_cuts":{"1-2":true,"4-4":true,"9-10":true}}"#.utf8), runner: runner)
    try service.inject(longerBase, into: source, output: shortened, source: source, runner: runner)
    try runner.media(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-frames:v", "10",
        "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", movie.path])
    var options = GenerateOptions(input: shortened, configuration: Configuration())
    options.remux.tempDirectory = directory; options.encoder = .software; options.profile = 3
    options.mastering = .p3_1000; options.fix.l5Mode = .manual; options.cuts = .donor
    options.validateRPUFrames = false; options.prores = try FileStamp(movie)
    options.donorShift = -1 // Previously detected for the full 12-frame source.
    let shortenedPlan = try GeneratePlan(source: shortened, options: options, donor: shifted)
    _ = try shortenedPlan.extractRPU(service: service, runner: runner)
    let preview = try shortenedPlan.preview(service: service, runner: runner)
    let execution = try shortenedPlan.prepare(service: service, runner: runner)
    try expect(preview.donorShift == 1 && execution.donorShift == 1 && preview.cuts.frames == [0, 1, 3, 8, 9, 10]
               && execution.cuts.frames == preview.cuts.frames, "Auto Sync ignores cuts beyond the selected ProRes in preview and execution")
    options.donorSync = .manual
    let manual = try GeneratePlan(source: shortened, options: options, donor: shifted).preview(service: service, runner: runner)
    try expect(manual.donorShift == -1 && manual.cuts.frames == [0, 2, 3, 5, 10], "Shorter ProRes preserves manual Donor shift")
    try expect(try FileChecksum.sha256(rpu) == originalHash && FileChecksum.sha256(donor) == donorHash,
               "Cut-source preparation leaves both original RPU streams byte-identical")
    print("✓ Generate cut-source preparation avoids unused Base exports and preserves Base/Donor/Auto results.")
}

/// FFmpeg reads what is left of a truncated movie and still succeeds.
func checkTruncatedVideoInputs(_ root: URL, source: URL, cuts: URL, rpu: URL, tools: Tools) throws {
    for suffix in ["mkv", "mp4"] {
        let directory = root.appendingPathComponent("truncated-inputs-" + suffix), runner = ToolRunner(timeout: 30)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let complete = directory.appendingPathComponent("Complete.mkv"), truncated = directory.appendingPathComponent("Truncated." + suffix)
        try runner.media(tools["mkvmerge"], ["-o", complete.path, "--default-duration", "0:24fps", source.path])
        let movie = directory.appendingPathComponent("Complete." + suffix)
        if suffix == "mp4" {
            try runner.media(tools["ffmpeg"], ["-v", "error", "-i", complete.path, "-c", "copy", "-movflags", "+faststart", movie.path])
        }
        let bytes = try Data(contentsOf: movie)
        try bytes.prefix(bytes.count * 2 / 3).write(to: truncated)
        var configuration = Configuration(); configuration.tempDirectory = directory.appendingPathComponent("temp").path
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        var generate = GenerateOptions(input: truncated, configuration: configuration)
        generate.output = .rpu; generate.cuts = .file(cuts); generate.fix.l5Mode = .manual; generate.mastering = .p3_1000
        var hybrid = HybridOptions(input: truncated, configuration: configuration)
        hybrid.output = .hevc; hybrid.wholeRPU = true; hybrid.sync = .manual; hybrid.fix.l5Mode = .manual
        var export = ExportOptions(configuration: configuration)
        export.kinds = [.hevc]; export.layers = [.combined]
        let asset = try Inspector(tools: tools, temp: configuration.tempURL).inspect(truncated, runner: runner)
        let tasks = try [
            ExportPlan(input: truncated, asset: asset, options: export).task(tools: tools, service: service),
            GeneratePlan(source: truncated, options: generate).task(tools: tools, service: service, configuration: configuration),
            HybridPlan(base: truncated, donor: rpu, options: hybrid).task(tools: tools, service: service)
        ]
        for task in tasks {
            let commands = Recorder<String>()
            let result = Result { try task.run(runner, commands.log) }
            guard case .failure(let error) = result else { throw DoviRemuxerError("\(task.kind) accepted a truncated movie") }
            try expect(error.localizedDescription.contains("before its declared") && commands.values.isEmpty,
                       "\(task.kind) rejects a truncated \(suffix) before any work: \(error.localizedDescription)")
        }
        // This MP4 is too short for a sample to end before the cut.
        guard suffix == "mkv" else { continue }
        export.sampleSeconds = 0.1
        export.outputDirectory = directory.appendingPathComponent("samples")
        let samples = try ExportPlan(input: truncated, asset: asset, options: export).task(tools: tools, service: service).run(runner) { _ in }
        try expect(samples.count == 1, "A sample still exports from the available part of a truncated movie")
    }
    print("✓ Generate, Hybrid and Export reject truncated MKV and MP4 before rendering or copying.")
}

func checkGenerateL5Sources(_ root: URL, source: URL, rpu: URL, tools: Tools) throws {
    let manager = FileManager.default, directory = root.appendingPathComponent("generate-l5-sources"), runner = ToolRunner(timeout: 30)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let service = RPUService(tools: tools, temp: directory)
    func withL5(_ area: ActiveArea) throws -> URL {
        let value = try JSONSerialization.jsonObject(with: L5Configuration(area: area).data())
        return try service.edit(rpu, json: JSONSerialization.data(withJSONObject: ["active_area": value]), runner: runner)
    }
    let manual = ActiveArea(top: 2, bottom: 3), fileArea = ActiveArea(top: 6, bottom: 6)
    let donorArea = ActiveArea(top: 12, bottom: 12), detected = ActiveArea(top: 10, bottom: 10), analysis = ActiveArea(top: 4, bottom: 4)
    let donor = try withL5(donorArea), zero = try withL5(ActiveArea())
    let originalHash = try FileChecksum.sha256(rpu), donorHash = try FileChecksum.sha256(donor)
    let cuts = directory.appendingPathComponent("cuts.txt"), json = directory.appendingPathComponent("L5.json")
    try "0\n4\n8\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    try L5Configuration(area: fileArea).data().write(to: json)
    let baseAreas = [ActiveArea(), ActiveArea(top: 8, bottom: 8), ActiveArea()]
    let cases: [(L5Mode, Bool, [ActiveArea])] = [
        (.base, false, baseAreas), (.auto, false, baseAreas), (.manual, false, [manual]),
        (.file, false, [fileArea]), (.donor, false, [donorArea]), (.detection, false, [detected]), (.auto, true, [donorArea])
    ]
    for (mode, zeroBase, expected) in cases {
        let folder = directory.appendingPathComponent("\(mode.rawValue)-\(zeroBase)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Base.hevc")
        try service.inject(zeroBase ? zero : rpu, into: source, output: input, source: source, runner: runner)
        let stamp = try FileStamp(input)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        var options = GenerateOptions(input: input, configuration: configuration)
        options.mastering = .p3_1000; options.cuts = .file(cuts); options.donorShift = 0
        options.fix.l5Mode = mode; options.fix.area = manual; options.fix.l5File = json
        options.fix.detectionArea = detected; options.fix.fixL6 = false
        options.separateAnalysisL5 = mode == .manual; options.analysisL5.area = analysis
        let events = Recorder<LogEvent>(), cold = RPUService(tools: tools, temp: configuration.tempURL)
        let prepared = try GeneratePlan(source: input, options: options, donor: donor).prepare(service: cold, runner: runner) { event in events.append(event) }
        try expect(try prepared.outputL5.segments(frames: 12).map(\.area) == expected
                   && prepared.analysisL5.segments(frames: 12).map(\.area) == (mode == .manual ? [analysis] : expected)
                   && FileStamp(input) == stamp,
                   "Generate resolves selected output/analysis L5 and preserves its video for \(mode.rawValue)")
        let baseExports = events.values.filter { $0.level == .command && $0.source == prepared.rpu && $0.message.contains("level5=") }
        try expect(baseExports.isEmpty == ![L5Mode.base, .auto].contains(mode),
                   "Cold Generate reads Base L5 only for Base/Auto, preserving zero-Base Auto fallback to Donor")
    }
    let misplaced = directory.appendingPathComponent("misplaced.txt"), input = directory.appendingPathComponent("Misplaced cuts.hevc")
    try "0\n6\n12\n".write(to: misplaced, atomically: true, encoding: .utf8)
    try service.inject(rpu, into: source, output: input, source: source, runner: runner)
    var options = GenerateOptions(input: input, configuration: Configuration())
    options.mastering = .p3_1000; options.cuts = .file(misplaced); options.fix.l5Mode = .base
    options.remux.tempDirectory = directory
    let preparation = Result { try GeneratePlan(source: input, options: options).prepare(service: service, runner: runner) }
    guard case .failure(let error) = preparation else { throw DoviRemuxerError("Generate accepted an L5 change inside a scene") }
    try expect(error.localizedDescription.contains("must coincide with a scene boundary"), "Analysis L5 can change only at a scene cut: \(error.localizedDescription)")
    try expect(try FileChecksum.sha256(rpu) == originalHash && FileChecksum.sha256(donor) == donorHash,
               "L5 preparation preserves both original RPU streams byte for byte")
    print("✓ Generate resolves every L5 source and independent analysis without exporting unused Base L5.")
}

/// Donor often has a different length, and a Base without RPU gives its frame count only after the ProRes render.
func checkGenerateDonorLength(_ root: URL, source: URL, tools: Tools) throws {
    let directory = root.appendingPathComponent("generate-donor-length"), runner = ToolRunner(timeout: 45)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let service = RPUService(tools: tools, temp: directory), area = ActiveArea(top: 12, bottom: 12)
    func generate(_ name: String, donor: URL?, edit: (inout GenerateOptions) -> Void) throws -> URL {
        var configuration = Configuration(); configuration.tempDirectory = directory.path
        var options = GenerateOptions(input: source, configuration: configuration)
        options.mastering = .p3_1000; options.output = .rpu; options.fix.fixL6 = false
        options.remux.outputDirectory = directory.appendingPathComponent(name)
        edit(&options)
        return try GeneratePlan(source: source, options: options, donor: donor)
            .task(tools: tools, service: service, configuration: configuration).run(runner, verboseLog)[0]
    }
    func check(_ result: URL, cuts: [Int], _ name: String) throws {
        let segments = try service.activeArea(result, runner: runner).segments(frames: 12)
        try expect(try service.summary(result, runner: runner).frames == 12 && segments.map(\.area) == [area]
                   && service.cuts(result, runner: runner).frames == cuts, "Generate covers the whole Base with \(name)")
    }
    // The longer Donor comes first, while no finished ProRes gives the frame count.
    for (frames, expected) in [(16, [0, 4, 8]), (8, [0, 4])] {
        let full = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: frames, shift: 0, runner: runner)
        let cuts = Dictionary(uniqueKeysWithValues: (0..<frames).map { ("\($0)-\($0)", $0.isMultiple(of: 4)) })
        let donor = try service.edit(full, json: JSONSerialization.data(withJSONObject: ["scene_cuts": cuts,
            "active_area": JSONSerialization.jsonObject(with: L5Configuration(area: area).data())]), runner: runner)
        try check(generate("donor-\(frames)", donor: donor) {
            $0.cuts = .donor; $0.donorSync = .manual; $0.donorShift = 0; $0.fix.l5Mode = .donor
        }, cuts: expected, "constant L5 and cuts from a \(frames)-frame Donor")
    }
    let cuts = directory.appendingPathComponent("cuts.txt"), json = directory.appendingPathComponent("L5.json")
    try "0\n4\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    try Data(#"{"presets":[{"id":0,"top":12,"bottom":12,"left":0,"right":0}],"edits":{"0-99":0}}"#.utf8).write(to: json)
    try check(generate("json", donor: nil) {
        $0.cuts = .file(cuts); $0.fix.l5Mode = .file; $0.fix.l5File = json
    }, cuts: [0, 4], "an L5 JSON range that passes its end")
    print("✓ Generate accepts constant L5 and cuts from a longer or shorter Donor and L5 JSON past the end.")
}

func checkGenerateDestinations(_ root: URL, source: URL, donorRPU: URL, tools: Tools) throws {
    let fm = FileManager.default, directory = root.appendingPathComponent("generate-destinations")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    var configuration = Configuration(); configuration.tempDirectory = directory.appendingPathComponent("temp").path
    let runner = ToolRunner(timeout: 45), service = RPUService(tools: tools, temp: configuration.tempURL)
    let cuts = directory.appendingPathComponent("cuts.txt")
    try "0\n2\n4\n6\n8\n10\n12\n".write(to: cuts, atomically: true, encoding: .utf8)
    let film = directory.appendingPathComponent("Movie.mkv")
    var overwriting = GenerateOptions(input: film, configuration: configuration)
    overwriting.output = .mkv; overwriting.remux.filename = "Movie"
    overwriting.remux.createSubfolder = false; overwriting.remux.outputDirectory = directory
    do {
        _ = try GeneratePlan(source: film, asset: MediaAsset(url: film, tracks: []), options: overwriting).outputURL()
        throw NSError(domain: "Generate can overwrite its source", code: 1)
    } catch let error as DoviRemuxerError { try expect(error.message.contains("overwrite the source"), "Generate never writes over its source: \(error.message)") }
    for kind in [HybridOutput.rpu, .hevc] {
        let input = directory.appendingPathComponent("Movie-\(kind.rawValue).hevc")
        try fm.copyItem(at: source, to: input)
        var options = GenerateOptions(input: input, configuration: configuration)
        options.output = kind; options.encoder = .software; options.profile = 0; options.fps = "24"
        options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual; options.fix.fixL6 = false
        options.remux.outputDirectory = directory.appendingPathComponent("output")
        options.remux.createSubfolder = true; options.remux.title = "  "
        let destination = try GeneratePlan(source: input, options: options).outputURL()
        let donor = destination.deletingLastPathComponent().appendingPathComponent(input.lastPathComponent + ".Hybrid." + (kind == .rpu ? "bin" : "hevc"))
        try fm.createDirectory(at: donor.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: kind == .rpu ? donorRPU : source, to: donor)
        let donorStamp = try FileStamp(donor)
        var collisionOptions = HybridOptions(remux: options.remux)
        collisionOptions.output = kind
        var rejectedCollision = false
        do { _ = try HybridPlan(base: input, donor: donor, options: collisionOptions, destination: donor) }
        catch let error as DoviRemuxerError { rejectedCollision = error.message.contains("overwrite") }
        try expect(try rejectedCollision && FileStamp(donor) == donorStamp,
                   "An explicit downstream destination still cannot overwrite an input")
        let plan = try GeneratePlan(source: input, options: options, donor: donor)
        try expect(try plan.availableProRes(service: service, runner: runner).isEmpty,
                   "ProRes discovery accepts the output subfolder's source-title fallback")
        let task = try plan.task(tools: tools, service: service, configuration: configuration)
        let output = try task.run(runner, { _ in })[0], checksum = try FileChecksum.sha256(destination)
        try expect(output == destination && (try service.summary(service.extract(output, runner: runner), runner: runner)).frames == 12,
                   "Generate publishes its actual destination when a Donor matches the unused Hybrid filename")
        let movies = try plan.availableProRes(service: service, runner: runner)
        try expect(movies.count == 1, "Automatic ProRes discovery reuses the source-title subfolder")
        try fm.removeItem(at: output)
        let commands = Recorder<String>()
        let retry = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, commands.log)[0]
        try expect(try FileChecksum.sha256(retry) == checksum && FileStamp(donor) == donorStamp
                   && FileStamp(movies[0].url) == movies[0].stamp,
                   "Generate recovery preserves the exact output bytes, Donor and ProRes")
        try expect(!commands.values.contains { $0.contains("cm_analyze") || $0.contains("prores_ks") },
                   "Generate recovery uses its downstream checkpoint without rendering or analysis")
    }
    print("✓ Generate actual destinations, blank-title subfolders and byte-identical checkpoint recovery passed.")
}

func checkGenerateDependencyDiscovery(_ root: URL) throws {
    let folder = root.appendingPathComponent("path-tools")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = "check-vspipe-" + UUID().uuidString, tool = folder.appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    let previous = ProcessInfo.processInfo.environment["PATH"]
    setenv("PATH", folder.path, 1)
    defer { if let previous { setenv("PATH", previous, 1) } else { unsetenv("PATH") } }
    var configuration = Configuration()
    try expect(GenerateDependencies.dependency("vspipe", filename: name, executable: true, configuration: configuration) == tool,
               "FEL executable discovery includes PATH")
    configuration.tools["vspipe"] = "  "
    try expect(GenerateDependencies.dependency("vspipe", filename: name, executable: true, configuration: configuration) == tool,
               "Blank FEL executable settings use automatic discovery")
    configuration.tools["vspipe"] = "/missing/vspipe"
    try expect(GenerateDependencies.dependency("vspipe", filename: name, executable: true, configuration: configuration) == nil,
               "An explicit invalid FEL tool path does not silently select another executable")
    try expect(GenerateDependencies.dependency("ffms2", filename: name, executable: false, configuration: configuration) == nil,
               "FEL libraries are not discovered as executables through PATH")
}

func checkGenerateChangingInputs(_ root: URL, movie: URL, tools: Tools) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    let runner = ToolRunner(timeout: 30), service = RPUService(tools: tools, temp: root)
    let cuts = root.appendingPathComponent("Changing Generate cuts.txt")
    try "0\n2\n4\n6\n8\n10\n".write(to: cuts, atomically: true, encoding: .utf8)
    var options = GenerateOptions(input: movie, configuration: configuration)
    options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("Changed during analysis")
    let plan = try GeneratePlan(source: movie, options: options)
    let replaced = Mutex(false), mutationError = Mutex<String?>(nil)
    let replacement = "0\n3\n7\n"
    let log: LogSink = { event in
        guard event.level == .command, event.tool == "cm_analyze",
              replaced.withLock({ value in if value { return false }; value = true; return true }) else { return }
        do { try replacement.write(to: cuts, atomically: true, encoding: .utf8) }
        catch { mutationError.withLock { $0 = error.localizedDescription } }
    }
    var rejected = false
    do { _ = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, log) }
    catch { rejected = true }
    try expect(replaced.withLock { $0 } && mutationError.withLock { $0 == nil }, "cuts changed during real analysis")
    try expect(rejected && !FileManager.default.fileExists(atPath: try plan.outputURL().path),
               "changing cuts during analysis rejects the job before final publication")
    let store = try WorkingFileStore(source: movie, output: plan.outputURL().deletingLastPathComponent(), temp: root, options: options.remux.workingFiles)
    let changedRecipe = try plan.workingRecipe()
    try expect(try store.candidates(.generatedRPU, recipe: changedRecipe).allSatisfy { !$0.verified },
               "old analysis is never registered under replacement cuts")
    options.remux.outputDirectory = root.appendingPathComponent("Fresh changed cuts")
    let fresh = try GeneratePlan(source: movie, options: options)
        .task(tools: tools, service: service, configuration: configuration).run(runner, { _ in })[0]
    try expect(try service.cuts(fresh, runner: runner).frames == [0, 3, 7], "fresh Generate uses the replacement cuts")
}

func checkGenerateChangingMuxInputs(_ root: URL, source: URL, tools: Tools) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    let runner = ToolRunner(timeout: 30), service = RPUService(tools: tools, temp: root)
    let cuts = root.appendingPathComponent("Changing mux cuts.txt")
    try "0\n2\n4\n6\n8\n10\n".write(to: cuts, atomically: true, encoding: .utf8)
    let asset = try Inspector(tools: tools, temp: root).inspect(source, runner: runner)
    var options = GenerateOptions(input: source, configuration: configuration)
    options.output = .hevc; options.encoder = .software; options.fps = "24"
    options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual
    options.remux.outputDirectory = root.appendingPathComponent("Changed during mux")
    let generated = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
    let ready = try generated.task(tools: tools, service: service, configuration: configuration).run(runner, { _ in })[0]
    let readyStamp = try FileStamp(ready)
    options.output = .mkv
    let plan = try GeneratePlan(source: source, asset: asset, tracks: asset.tracks, options: options)
    let replaced = Mutex(false), mutationError = Mutex<String?>(nil)
    let log: LogSink = { event in
        guard event.level == .command, event.tool == "mkvmerge", event.stage == LogStage.mux,
              replaced.withLock({ value in if value { return false }; value = true; return true }) else { return }
        do { try "0\n3\n7\n".write(to: cuts, atomically: true, encoding: .utf8) }
        catch { mutationError.withLock { $0 = error.localizedDescription } }
    }
    var rejected = false
    do { _ = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, log) }
    catch { rejected = true }
    try expect(replaced.withLock { $0 } && mutationError.withLock { $0 == nil }, "cuts changed during nested real mux")
    try expect(try rejected && !FileManager.default.fileExists(atPath: plan.outputURL().path) && FileStamp(ready) == readyStamp,
               "nested mux rejects changed parent inputs before movie publication and retains the old video")
    let store = try WorkingFileStore(source: source, output: plan.outputURL().deletingLastPathComponent(), temp: root, options: options.remux.workingFiles)
    try expect(try store.candidates(.hybridHEVC, recipe: plan.workingRecipe()).allSatisfy { !$0.verified },
               "old Hybrid video is not registered under replacement cuts")
}

func checkGenerateChangingRenderInputs(_ root: URL, source: URL, tools: Tools) throws {
    let folder = root.appendingPathComponent("changing-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let input = folder.appendingPathComponent("Render.hevc"), cuts = folder.appendingPathComponent("cuts.txt")
    try FileManager.default.copyItem(at: source, to: input)
    try "0\n2\n4\n6\n8\n10\n".write(to: cuts, atomically: true, encoding: .utf8)
    var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
    let runner = ToolRunner(timeout: 30), service = RPUService(tools: tools, temp: configuration.tempURL)
    var options = GenerateOptions(input: input, configuration: configuration)
    options.encoder = .software; options.profile = 0; options.newProResID = UUID()
    options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual
    options.remux.outputDirectory = folder.appendingPathComponent("output")
    let plan = try GeneratePlan(source: input, options: options)
    let renders = Mutex(0), mutationError = Mutex<String?>(nil)
    let log: LogSink = { event in
        guard event.level == .command, event.tool == "ffmpeg", event.stage == "ProRes" else { return }
        let first = renders.withLock { $0 += 1; return $0 == 1 }
        guard first else { return }
        do { try "0\n3\n7\n".write(to: cuts, atomically: true, encoding: .utf8) }
        catch { mutationError.withLock { $0 = error.localizedDescription } }
    }
    var rejected = false
    do { _ = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, log) }
    catch { rejected = true }
    try expect(rejected && renders.withLock { $0 == 1 } && mutationError.withLock { $0 == nil }
               && !FileManager.default.fileExists(atPath: try plan.outputURL().path), "changed cuts stop Generate after rendering")
    let movies = try plan.availableProRes(service: service, runner: runner)
    try expect(movies.count == 1 && movies[0].frames == 12, "completed independent ProRes survives changed cuts")
    let movieStamp = movies[0].stamp
    let output = try plan.task(tools: tools, service: service, configuration: configuration).run(runner, log)[0]
    try expect(try renders.withLock { $0 == 1 } && FileStamp(movies[0].url) == movieStamp
               && service.cuts(output, runner: runner).frames == [0, 3, 7], "retry reuses the rendered MOV and analyzes new cuts")
}
