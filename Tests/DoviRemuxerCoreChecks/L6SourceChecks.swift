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
    let fixed = try service.fixed(unchanged, base: unchanged, donor: nil, options: options, skipUnchanged: true, runner: runner,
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
    for (name, head, variable) in [("constant", matchingDonor, false), ("variable", alternateDonor, true)] {
        let input = root.appendingPathComponent("Hybrid L6 \(name).bin")
        try (Data(contentsOf: head) + tail).write(to: input)
        let synchronized = Mutex(false)
        let result = try HybridPlan(base: base, donor: input, options: options)
            .prepare(service: service, runner: runner) { event in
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
                _ = try plan.prepare(service: service, allowExtraction: false, runner: runner)
                throw DoviRemuxerError("L6 preparation bypassed the extraction policy")
            } catch let required as RPUExtractionRequired {
                try expect(required.source == donor, "L6 preparation identifies the uncached Donor requiring extraction")
            }
            try expect(service.cachedExtraction(donor, outputDirectory: options.remux.outputDirectory) == nil,
                       "Extraction-disabled L6 preparation leaves no full Donor RPU")
            _ = try service.extract(donor, outputDirectory: options.remux.outputDirectory, runner: runner)
        }
        let prepared = try plan.prepare(service: service, allowExtraction: false, runner: runner)
        try expect(prepared.fixed.l6 == (needsDonor ? donorL6 : baseL6),
                   "L6 preparation reuses explicit Donor extraction while complete Base Auto remains first")
        if !needsDonor {
            try expect(service.cachedExtraction(donor, outputDirectory: options.remux.outputDirectory) == nil,
                       "Complete Base Auto L6 avoids full Donor extraction")
        }
    }
}
