import Foundation
import Synchronization
import DoviRemuxerCore

func checkL6SourcePrefetch(_ root: URL, base: URL, donor: URL, baseL6: L6Metadata, donorL6: L6Metadata,
                           service: RPUService, runner: ToolRunner) throws {
    for mode in [L6Mode.constant, .donor] {
        let input = root.appendingPathComponent("L6-" + mode.rawValue + ".bin")
        try FileManager.default.copyItem(at: base, to: input)
        var options = RPUFixOptions()
        options.l5Mode = .keep; options.l6Mode = mode; options.l6 = donorL6
        let events = Mutex<[LogEvent]>([])
        let fixed = try service.fixed(input, base: input, donor: donor, options: options, runner: runner,
            log: { event in events.withLock { $0.append(event) } })
        let actual = try service.level6(fixed.rpu, runner: runner).value
        try expect(fixed.l6 == donorL6 && actual == donorL6,
                   "\(mode.rawValue) L6 applies the selected values")
        try expect(!events.withLock { $0.contains { $0.level == .command && $0.source == input && $0.message.contains("level6=") } },
                   "\(mode.rawValue) L6 does not export an unused per-frame Base L6 CSV")
    }
    let unchanged = root.appendingPathComponent("L6-unchanged.bin")
    try FileManager.default.copyItem(at: base, to: unchanged)
    let original = try FileStamp(unchanged)
    var options = RPUFixOptions()
    options.l5Mode = .keep; options.l6Mode = .constant; options.l6 = baseL6
    options.firstCut = false; options.edgeCuts = false; options.lastCut = false
    let events = Mutex<[LogEvent]>([])
    let fixed = try service.fixed(unchanged, base: unchanged, donor: nil, options: options, runner: runner,
        log: { event in events.withLock { $0.append(event) } })
    try expect(try FileStamp(fixed.rpu) == original, "Matching Constant L6 preserves the original RPU without editing")
    try expect(!events.withLock { $0.contains { $0.level == .command && $0.tool == "dovi_tool" && $0.message.contains("export") } },
               "Unchanged Constant L6 with Keep L5 uses only the summary, without exporting metadata")
}

func checkHybridDonorL6Alignment(_ root: URL, base: URL, matchingDonor: URL, alternateDonor: URL, expected: L6Metadata,
                                 service: RPUService, runner: ToolRunner) throws {
    let tail = try Data(contentsOf: matchingDonor)
    var options = HybridOptions(input: base, configuration: service.configuration)
    options.output = .rpu
    options.useDonorRPU = false
    options.sync = .manual
    options.shift = try service.summary(base, runner: runner).frames
    options.fix.l5Mode = .donor
    options.fix.l6Mode = .donor
    var unshifted = options
    unshifted.shift = 0
    let reference = try HybridPlan(base: base, donor: matchingDonor, options: unshifted).prepare(service: service, runner: runner)
    let referenceBytes = try Data(contentsOf: reference.fixed.rpu)
    let longer = root.appendingPathComponent("Longer Donor L6.bin")
    try (tail + Data(contentsOf: alternateDonor)).write(to: longer)
    unshifted.fix.l5Mode = .keep
    let zero = try HybridPlan(base: base, donor: longer, options: unshifted)
    try expect(try zero.preview(service: service, runner: runner).l6?.approximate == true,
               "A longer variable Donor is trimmed even at zero shift")
    try expect(try zero.prepare(service: service, runner: runner).fixed.l6 == expected,
               "Donor peaks beyond the Base do not affect L6 with Keep L5")

    let cuts = Data(#"{"scene_cuts":{"0-0":true,"3-3":true,"8-8":true}}"#.utf8)
    let fullBase = root.appendingPathComponent("Sample Base L6.bin")
    try (tail + tail).write(to: fullBase)
    let sampleBase = try service.edit(fullBase, json: cuts, runner: runner)
    let sampleDonor = try service.edit(longer, json: cuts, runner: runner)
    var sample = unshifted
    sample.useDonorRPU = true; sample.sync = .auto; sample.fps = "24"; sample.remux.sampleSeconds = 0.2
    for (known, whole) in [(nil, false), (0, false), (nil, true)] as [(Int?, Bool)] {
        sample.automaticShift = known; sample.wholeRPU = whole
        let plan = try HybridPlan(base: sampleBase, donor: sampleDonor, options: sample)
        let result = try plan.prepare(service: service, runner: runner)
        try expect(result.summary.frames == 5 && result.shift == 0 && result.fixed.l6 == expected,
                   "Sample L6 excludes later peaks with both detected and remembered Auto Sync")
    }
    var auto = options
    auto.useDonorRPU = true; auto.fix.l6Mode = .auto
    let baseFirst = try HybridPlan(base: longer, donor: sampleBase, options: auto)
    let preview = try baseFirst.preview(service: service, runner: runner)
    try expect(preview.l6?.source == localized("Base RPU L6") && preview.l6?.approximate == false,
               "Auto uses the complete variable Base without a warning when only Donor is shifted")
    for (name, head, variable) in [("constant", matchingDonor, false), ("variable", alternateDonor, true)] {
        let input = root.appendingPathComponent("Hybrid L6 \(name).bin")
        try (Data(contentsOf: head) + tail).write(to: input)
        let synchronized = Mutex(false)
        let plan = try HybridPlan(base: base, donor: input, options: options)
        let preview = try plan.preview(service: service, runner: runner)
        try expect(preview.l6?.approximate == variable, "Shifted variable Donor L6 is marked for review until Run")
        let result = try plan.prepare(service: service, runner: runner) { event in
            if event.source == input && event.stage == LogStage.rpuEditing && event.level == .command {
                synchronized.withLock { $0 = true }
            }
        }
        try expect(try result.fixed.l6 == expected && Data(contentsOf: result.fixed.rpu) == referenceBytes,
                   "Hybrid uses the L6 from the matching Donor frames and keeps the same output")
        try expect(synchronized.withLock { $0 } == variable, "Only variable Donor L6 requires a synchronized RPU")
    }
}

func checkL6ExtractionPolicy(_ root: URL, base: URL, partial: URL, donorRPU: URL, video: URL,
                             baseL6: L6Metadata, donorL6: L6Metadata, service: RPUService, runner: ToolRunner) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    for (name, input, mode, needsDonor) in [("donor", base, L6Mode.donor, true), ("auto-partial", partial, .auto, true), ("auto-complete", base, .auto, false)] {
        let donor = root.appendingPathComponent("L6-policy-\(name).hevc")
        try service.inject(donorRPU, into: video, output: donor, source: video, runner: runner)
        var options = HybridOptions(input: input, configuration: configuration)
        options.useDonorRPU = false; options.output = .rpu
        options.remux.outputDirectory = root.appendingPathComponent("L6-policy-output-\(name)")
        options.fix.l5Mode = .keep; options.fix.l6Mode = mode
        let plan = try HybridPlan(base: input, donor: donor, options: options)
        if needsDonor {
            do {
                _ = try plan.preview(service: service, runner: runner)
                throw DoviRemuxerError("L6 preparation bypassed the extraction policy")
            } catch let required as RPUExtractionRequired {
                try expect(required.source == donor, "L6 preparation identifies the uncached Donor requiring extraction")
            }
            try expect(service.cachedExtraction(donor, outputDirectory: options.remux.outputDirectory) == nil,
                       "Extraction-disabled L6 preparation leaves no full Donor RPU")
            _ = try service.extract(donor, outputDirectory: options.remux.outputDirectory, runner: runner)
        }
        let prepared = try plan.preview(service: service, runner: runner)
        try expect(prepared.l6?.value == (needsDonor ? donorL6 : baseL6),
                   "L6 preparation reuses explicit Donor extraction while complete Base Auto remains first")
        if !needsDonor {
            try expect(service.cachedExtraction(donor, outputDirectory: options.remux.outputDirectory) == nil,
                       "Complete Base Auto L6 avoids full Donor extraction")
        }
    }
}
