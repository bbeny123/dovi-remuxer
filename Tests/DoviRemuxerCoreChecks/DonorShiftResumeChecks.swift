import Foundation
import DoviRemuxerCore

func checkDonorShiftResumption(_ directory: URL, raw: URL, tools: Tools, runner: ToolRunner) throws {
    let root = directory.appendingPathComponent("donor-shift-resume")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var config = Configuration(); config.tempDirectory = root.appendingPathComponent("temp").path
    let service = RPUService(tools: tools, temp: config.tempURL, configuration: config)
    let source = root.appendingPathComponent("Base.hevc"), donor = root.appendingPathComponent("Donor.mkv")
    let subtitles = root.appendingPathComponent("Donor.eng.srt")
    let repeated = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: runner)
    let cleared = try service.edit(repeated, json: Data(#"{"scene_cuts":{"0-5":false}}"#.utf8), runner: runner)
    let rpu = try service.edit(cleared, json: Data(#"{"scene_cuts":{"0-0":true,"2-2":true,"4-4":true},"level6":{"min_display_mastering_luminance":1,"max_display_mastering_luminance":1000,"max_content_light_level":1000,"max_frame_average_light_level":400}}"#.utf8), runner: runner)
    try service.inject(rpu, into: raw, output: source, source: raw, runner: runner)
    try "1\n00:00:00,125 --> 00:00:00,200\nDonor text\n".write(to: subtitles, atomically: true, encoding: .utf8)
    try runner.media(tools["mkvmerge"], ["-o", donor.path, "--default-duration", "0:24fps", "=" + source.path,
        subtitles.path])
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    let asset = try inspector.inspect(source, runner: runner), donorAsset = try inspector.inspect(donor, runner: runner)
    let tracks = (asset.tracks + donorAsset.tracks.filter { $0.kind == .subtitles }).map { track in
        var track = track; track.selected = true; return track
    }
    var fix = RPUFixOptions(); fix.l5Mode = .manual; fix.area = ActiveArea(top: 2)
    fix.fixL6 = false; fix.firstCut = false; fix.edgeCuts = false; fix.lastCut = false
    try checkTimedDonorL6(root, base: source, raw: raw, rpu: rpu, asset: asset, subtitles: subtitles, configuration: config, tools: tools, runner: runner)
    var automaticL6 = HybridOptions(input: source, configuration: config)
    automaticL6.useDonorRPU = false; automaticL6.output = .mkv; automaticL6.fps = "24"
    automaticL6.sync = .manual; automaticL6.shift = 1; automaticL6.donorSources = [donor]
    automaticL6.fix = fix; automaticL6.fix.fixL6 = true; automaticL6.fix.l6Mode = .auto
    automaticL6.remux.outputDirectory = root.appendingPathComponent("auto-l6"); automaticL6.remux.keepChapters = false
    let baseL6 = try service.level6(rpu, runner: runner).value
    try expect(baseL6.complete, "Track-timing fixture has complete Base L6")
    let prepared = try HybridPlan(base: source, donor: donor, asset: asset, tracks: tracks, options: automaticL6, donorAsset: donorAsset)
        .prepare(service: service, runner: runner)
    try expect(prepared.fixed.l6 == baseL6 && service.cachedExtraction(donor) == nil,
               "Complete Base L6 in Auto does not read an unused Donor RPU for manual track timing")

    for generated in [false, true] {
        let output = root.appendingPathComponent(generated ? "generated" : "hybrid")
        func job(_ shift: Int?, _ name: String, service: RPUService, knownAutomatic: Bool = false) throws -> (JobTask, String) {
            if generated {
                var options = GenerateOptions(input: source, configuration: config)
                options.output = .mkv; options.encoder = .software; options.profile = 0; options.fps = "24"
                options.mastering = .p3_1000; options.fix = fix; options.donorShift = shift; options.donorSources = [donor]
                options.donorSync = shift == nil || knownAutomatic ? .auto : .manual
                options.remux.outputDirectory = output; options.remux.filename = name; options.remux.keepChapters = false
                let plan = try GeneratePlan(source: source, asset: asset, tracks: tracks, options: options, donor: donor, donorAsset: donorAsset)
                return (try plan.task(tools: tools, service: service, configuration: config), try plan.workingRecipe())
            }
            var options = HybridOptions(input: source, configuration: config)
            options.output = .mkv; options.useDonorRPU = false; options.fps = "24"; options.fix = fix
            options.sync = shift == nil || knownAutomatic ? .auto : .manual
            options.shift = knownAutomatic ? 0 : shift ?? 0
            options.automaticShift = knownAutomatic ? shift : nil; options.donorSources = [donor]
            options.remux.outputDirectory = output; options.remux.filename = name; options.remux.keepChapters = false
            let plan = try HybridPlan(base: source, donor: donor, asset: asset, tracks: tracks, options: options, donorAsset: donorAsset)
            return (try plan.task(tools: tools, service: service), try plan.workingRecipe())
        }
        @discardableResult
        func start(_ request: (JobTask, String), expected: Int64, log: @escaping LogSink = { _ in }) throws -> URL {
            let result = try request.0.run(runner, log)[0]
            let data = try runner.media(tools["ffmpeg"], ["-v", "error", "-i", result.path, "-map", "0:s:0", "-f", "srt", "-"])
            let document = try SRTDocument(String(decoding: data, as: UTF8.self))
            try expect(document.cues.first.map { abs($0.start - expected) <= 1 } == true,
                       "\(generated ? "Generate" : "Hybrid") \(request.0.outputs[0].lastPathComponent): expected \(expected) ms, got \(String(describing: document.cues.first?.start))")
            return result
        }
        let first = try job(1, "Manual", service: service)
        let firstOutput = try start(first, expected: 83)
        if !generated {
            try expect(service.cachedExtraction(donor) == nil,
                       "Manual Hybrid track timing does not extract an unused full Donor RPU")
        }
        let store = try WorkingFileStore(source: source, output: output, temp: config.tempURL, options: WorkingFiles())
        guard let final = try store.candidates(.finalRPU, recipe: first.1).first else { throw DoviRemuxerError("Timing fixture has no Final RPU metadata") }
        let retained = try store.path(.hybridHEVC, recipe: first.1)
        // Keep a borrowed video with the metadata produced by the real manual run.
        try runner.media(tools["ffmpeg"], ["-v", "error", "-i", firstOutput.path, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", retained.path])
        try store.remember(.hybridHEVC, recipe: first.1, files: [retained], owned: false, metadata: final.metadata)
        guard let video = try store.candidates(.hybridHEVC, recipe: first.1).first else { throw DoviRemuxerError("Timing fixture has no retained Hybrid HEVC") }
        let stamp = try FileStamp(video.url)

        if generated {
            let originals = [service.cachedExtraction(source), service.cachedExtraction(donor)].compactMap { $0 }
                .map { ($0, $0.appendingPathExtension("hidden")) }
            for (file, hidden) in originals { try FileManager.default.moveItem(at: file, to: hidden) }
            let fresh = RPUService(tools: tools, temp: config.tempURL, configuration: config)
            let missing = try job(nil, "Missing Auto", service: fresh), events = Recorder<LogEvent>()
            do {
                _ = try missing.0.run(runner, events.fullLog)
                throw DoviRemuxerError("Generate reused a manual shift as Auto without full RPU")
            } catch is DonorShiftRequired { }
            try expect(!events.values.contains { $0.level == .command && $0.tool == "ffmpeg" },
                       "Generate resume does not extract a full Donor merely to resolve track timing")
            for (file, hidden) in originals { try FileManager.default.moveItem(at: hidden, to: file) }
        }

        _ = try service.extract(source, runner: runner); _ = try service.extract(donor, runner: runner)
        let automatic = try job(nil, "Automatic", service: RPUService(tools: tools, temp: config.tempURL, configuration: config))
        try expect(automatic.1 == first.1, "Track-only sync changes preserve the video recipe")
        try start(automatic, expected: 125)
        for file in Set([service.cachedExtraction(source), service.cachedExtraction(donor)].compactMap { $0 }) { try FileManager.default.removeItem(at: file) }
        let fresh = RPUService(tools: tools, temp: config.tempURL, configuration: config)
        try expect(fresh.cachedExtraction(source) == nil && fresh.cachedExtraction(donor) == nil, "Timing resume fixture has no full Original RPU")
        try start(job(nil, "Cached Auto", service: fresh), expected: 125)
        try start(job(1, "Current known Auto", service: fresh, knownAutomatic: true), expected: 83)
        try start(job(0, "Current known zero", service: fresh, knownAutomatic: true), expected: 125)
        try start(job(2, "Current manual", service: fresh), expected: 42)
        try expect(try FileStamp(video.url) == stamp && fresh.cachedExtraction(source) == nil && fresh.cachedExtraction(donor) == nil,
                   "Auto proof and current manual timing reuse video without rebuilding Original RPU")
        if generated {
            func removeWorking(_ kinds: [WorkingFileKind]) throws {
                for kind in kinds {
                    for candidate in try store.candidates(kind, recipe: first.1) {
                        for file in candidate.files { try FileManager.default.removeItem(atPath: file.path) }
                    }
                }
            }
            _ = try fresh.extract(source, runner: runner); _ = try fresh.extract(donor, runner: runner)
            try removeWorking([.finalRPU, .hybridHEVC, .muxMKV, .generatedRPU])
            try start(job(0, "Fresh known Auto", service: fresh, knownAutomatic: true), expected: 125)
            try removeWorking([.finalRPU, .hybridHEVC, .muxMKV])
            try start(job(1, "Rebuilt manual", service: fresh), expected: 83)
            for file in Set([fresh.cachedExtraction(source), fresh.cachedExtraction(donor)].compactMap({ $0 })) {
                try FileManager.default.removeItem(at: file)
            }
            let resumed = RPUService(tools: tools, temp: config.tempURL, configuration: config)
            try start(job(nil, "Retained Auto", service: resumed), expected: 125)
            try expect(resumed.cachedExtraction(donor) == nil, "Manual rebuild preserves the earlier Generated RPU Auto result")
        }
    }
}

private func checkTimedDonorL6(_ root: URL, base: URL, raw: URL, rpu: URL, asset: MediaAsset, subtitles: URL,
                               configuration: Configuration, tools: Tools, runner: ToolRunner) throws {
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    func level6(_ frames: Int, cll: Int) throws -> URL {
        let repeated = try service.sync(rpu, baseFrames: frames, shift: 0, runner: runner)
        return try service.edit(repeated, json: JSONSerialization.data(withJSONObject: ["level6": [
            "min_display_mastering_luminance": 1, "max_display_mastering_luminance": 1000,
            "max_content_light_level": cll, "max_frame_average_light_level": 400]]), runner: runner)
    }
    let variable = root.appendingPathComponent("Variable L6.bin"), donor = root.appendingPathComponent("Variable L6.hevc")
    var data = try Data(contentsOf: level6(1, cll: 3000))
    data.append(try Data(contentsOf: level6(5, cll: 1000)))
    try data.write(to: variable)
    try expect(try service.level6(variable, runner: runner).variable, "L6 timing fixture has a first-frame peak")
    try service.inject(variable, into: raw, output: donor, source: raw, runner: runner)
    func plan(_ shift: Int, tracks: Bool, name: String, automatic: Bool = false) throws -> HybridPlan {
        var options = HybridOptions(input: base, configuration: configuration)
        options.useDonorRPU = false; options.output = .mkv; options.fps = "24"
        options.sync = automatic ? .auto : .manual; options.shift = automatic ? 0 : shift
        options.automaticShift = automatic ? shift : nil; options.donorSources = [subtitles]
        options.fix.l5Mode = .keep; options.fix.fixL6 = true; options.fix.l6Mode = .donor
        options.fix.firstCut = false; options.fix.edgeCuts = false; options.fix.lastCut = false
        options.remux.outputDirectory = root.appendingPathComponent("timed-l6"); options.remux.filename = name
        options.remux.keepChapters = false
        return try HybridPlan(base: base, donor: donor, asset: asset,
                              tracks: asset.tracks + (tracks ? [Subtitles.track(at: subtitles)] : []), options: options)
    }
    let first = try plan(0, tracks: true, name: "Peak")
    for (request, cll) in [(first, 3000), (try plan(1, tracks: true, name: "Trimmed peak"), 1000),
                           (try plan(0, tracks: false, name: "Unshifted L6"), 3000),
                           (try plan(1, tracks: false, name: "Shifted L6 without tracks"), 1000)] {
        let output = try request.task(tools: tools, service: service).run(runner, { _ in })[0]
        let result = try service.level6(service.extract(output, runner: runner), runner: runner)
        try expect(result.value.max_content_light_level == cll,
                   "Hybrid \(output.lastPathComponent) uses L6 for its current Donor timing, expected \(cll), got \(result.value.max_content_light_level)")
    }
    try expect(try plan(0, tracks: true, name: "Auto zero", automatic: true).workingRecipe()
               != plan(1, tracks: true, name: "Auto one", automatic: true).workingRecipe(),
               "Known Auto timing participates in synchronized Donor L6 recovery")

    func generate(_ shift: Int, name: String, donorCuts: Bool = false, tracks: Bool = true) throws -> GeneratePlan {
        var options = GenerateOptions(input: base, configuration: configuration)
        options.output = .mkv; options.encoder = .software; options.profile = 0; options.fps = "24"
        options.mastering = .p3_1000; options.donorSync = .manual; options.donorShift = shift
        if donorCuts { options.cuts = .donor }
        let timed = try plan(shift, tracks: tracks, name: name)
        options.fix = timed.options.fix; options.fix.l5Mode = .manual
        options.donorSources = timed.options.donorSources; options.remux = timed.options.remux
        return try GeneratePlan(source: base, asset: asset, tracks: timed.tracks, options: options, donor: donor)
    }
    let generated = try generate(0, name: "Generated peak")
    let shifted = try generate(1, name: "Generated trimmed peak")
    let cutsOnly = try generate(1, name: "Donor cuts only", donorCuts: true, tracks: false)
    let cutsAndTracks = try generate(1, name: "Donor cuts and subtitles", donorCuts: true)
    for (request, cll) in [(generated, 3000), (shifted, 1000), (cutsOnly, 1000), (cutsAndTracks, 1000)] {
        let output = try request.task(tools: tools, service: service, configuration: configuration).run(runner, { _ in })[0]
        let result = try service.level6(service.extract(output, runner: runner), runner: runner)
        try expect(result.value.max_content_light_level == cll,
                   "Generate \(output.lastPathComponent) uses synchronized Donor L6, expected \(cll), got \(result.value.max_content_light_level)")
    }
    try expect(try generated.workingRecipe() != shifted.workingRecipe(),
               "Generate recovery distinguishes shifts that change Donor L6")
}
