import Foundation
import Synchronization
import DoviRemuxerCore

func checkHybridMetadataBatching(_ root: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    var fixes = RPUFixOptions()
    fixes.l5Mode = .manual; fixes.area = ActiveArea(top: 4, bottom: 4); fixes.fixL6 = false
    fixes.edgeCuts = false
    let original = try service.fixed(rpu, base: rpu, donor: nil, options: fixes, runner: runner).rpu
    let bytes = try Data(contentsOf: original)
    let variable = root.appendingPathComponent("selected-L5.json")
    try L5Configuration(area: fixes.area).data().write(to: variable)
    for mode in [L5Mode.keep, .manual, .base, .detection, .file] {
        let folder = root.appendingPathComponent("hybrid-metadata-\(mode.rawValue)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = folder.appendingPathComponent("Base.bin"), donor = folder.appendingPathComponent("Donor.bin")
        try bytes.write(to: base); try bytes.write(to: donor)
        var configuration = Configuration(); configuration.tempDirectory = folder.appendingPathComponent("temp").path
        let cold = RPUService(tools: service.tools, temp: configuration.tempURL, configuration: configuration)
        var options = HybridOptions(input: base, configuration: configuration)
        options.output = .rpu; options.useDonorRPU = false; options.sync = .manual
        options.fix = fixes; options.fix.l5Mode = mode; options.fix.detectionArea = fixes.area; options.fix.l5File = variable
        let exports = Mutex<[String]>([])
        let prepared = try HybridPlan(base: base, donor: donor, options: options).prepare(service: cold, runner: runner) { event in
            if event.level == .command, event.tool == "dovi_tool", event.message.contains("export -i") {
                exports.withLock { $0.append(event.message) }
            }
        }
        try expect(exports.withLock { $0.count == 1 && $0[0].contains("scenes=") && $0[0].contains("level5=") == (mode != .keep) },
                   "Hybrid \(mode.rawValue) batches cuts with L5 only when needed for selection or unchanged-output detection")
        try expect(try Data(contentsOf: prepared.fixed.rpu) == bytes,
                   "Deferring preliminary L5 preserves the prepared RPU byte for byte")
    }
    for (mode, zeroBase) in [(L5Mode.keep, false), (.manual, false), (.file, false), (.detection, false), (.donor, false), (.auto, false), (.auto, true)] {
        let folder = root.appendingPathComponent("lazy-L5-\(mode.rawValue)" + (zeroBase ? "-zero-base" : ""))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = folder.appendingPathComponent("Base.bin"), donor = folder.appendingPathComponent("Donor.bin")
        try bytes.write(to: base); try bytes.write(to: donor)
        let cold = RPUService(tools: service.tools, temp: folder)
        let selectedBase = try zeroBase
            ? cold.edit(base, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
            : base
        var options = fixes
        options.l5Mode = mode; options.l5File = variable; options.detectionArea = fixes.area
        options.firstCut = false; options.lastCut = false
        let commands = Mutex<[LogEvent]>([])
        let fixed = try cold.fixed(selectedBase, base: selectedBase, donor: donor, options: options, runner: runner) { event in
            if event.level == .command { commands.withLock { $0.append(event) } }
        }
        let exports = commands.withLock { $0.filter { $0.tool == "dovi_tool" && $0.message.contains("export -i") } }
        let expectedSources: [URL]
        switch mode {
        case .auto: expectedSources = zeroBase ? [selectedBase, donor] : [selectedBase]
        case .donor: expectedSources = [selectedBase, donor]
        case .keep: expectedSources = []
        default: expectedSources = [selectedBase]
        }
        try expect(exports.compactMap(\.source) == expectedSources,
                   "\(mode.rawValue) reads L5 only for the selected source and unchanged-output check")
        if mode == .auto, !zeroBase {
            try expect(!commands.withLock { $0.contains { $0.source == donor } },
                       "Non-zero Base L5 avoids all Donor metadata commands")
        }
        try expect(try Data(contentsOf: fixed.rpu) == bytes,
                   "Lazy L5 source selection preserves RPU bytes for \(mode.rawValue)")
    }
    let frameCount = try service.summary(original, runner: runner).frames
    let cuts = [0, 3, 8]
    let marked = try service.edit(original, json: JSONSerialization.data(withJSONObject: [
        "scene_cuts": Dictionary(uniqueKeysWithValues: (0..<frameCount).map { ("\($0)-\($0)", cuts.contains($0)) })
    ]), runner: runner)
    let automaticDonor = root.appendingPathComponent("Automatic Donor.bin")
    try FileManager.default.copyItem(at: marked, to: automaticDonor)
    var automatic = HybridOptions(input: marked, configuration: Configuration())
    automatic.output = .rpu; automatic.wholeRPU = true
    automatic.fix = fixes; automatic.fix.l5Mode = .auto; automatic.fix.lastCut = false
    let baseExports = Mutex<[String]>([])
    let synchronized = try HybridPlan(base: marked, donor: automaticDonor, options: automatic).prepare(service: service, runner: runner) { event in
        if event.level == .command, event.source == marked, event.tool == "dovi_tool", event.message.contains("export -i") {
            baseExports.withLock { $0.append(event.message) }
        }
    }
    try expect(baseExports.withLock { $0.count == 1 && $0[0].contains("scenes=") && $0[0].contains("level5=") },
               "Auto Shift and automatic Base L5 share the Base RPU export")
    try expect(synchronized.fixed.rpu == automaticDonor, "Matching Donor L5 and scene cuts reuse the synchronized RPU without editing")
    try expect(try synchronized.automaticShift == 0 && synchronized.matches == cuts.count
               && synchronized.fixed.l5?.segments(frames: frameCount).map(\.area) == [fixes.area]
               && service.cuts(synchronized.fixed.rpu, runner: runner).frames == cuts,
               "The combined export preserves alignment, scene cuts and the selected L5")

    let zero = try service.edit(marked, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":0}}}"#.utf8), runner: runner)
    let variableDonor = try service.edit(zero, json: Data(#"{"active_area":{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0},{"id":1,"top":2,"bottom":2,"left":0,"right":0}],"edits":{"all":0,"6-11":1}}}"#.utf8), runner: runner)
    var sample = automatic
    sample.fps = "24"; sample.remux.sampleSeconds = 0.2
    let samplePlan = try HybridPlan(base: zero, donor: variableDonor, options: sample)
    let samplePreview = try samplePlan.preview(service: service, runner: runner)
    sample.automaticShift = samplePreview.automaticShift
    let sampleOutput = try HybridPlan(base: zero, donor: variableDonor, options: sample).prepare(service: service, runner: runner)
    try expect(try samplePreview.frames == 5 && samplePreview.l5.usesDonor
               && samplePreview.l5.configuration?.segments(frames: 5) == sampleOutput.fixed.l5?.segments(frames: 5),
               "Auto L5 recognizes a variable Donor even when its first nonzero area follows the sample")

    var transfer = automatic
    transfer.wholeRPU = false; transfer.sync = .manual; transfer.shift = -2
    transfer.fix.addCuts = "6"; transfer.fix.l5Mode = .donor
    transfer.remux.outputDirectory = root.appendingPathComponent("preview-output")
    transfer.remux.tempDirectory = root
    let plan = try HybridPlan(base: marked, donor: automaticDonor, options: transfer)
    let edited = Mutex(false)
    let capture: LogSink = { event in
        if event.level == .command, event.message.contains(" editor ") { edited.withLock { $0 = true } }
    }
    let preview = try plan.preview(service: service, runner: runner, log: capture)
    let task = try plan.task(tools: service.tools, service: service)
    try expect(try preview.frames == frameCount && preview.l5.configuration?.segments(frames: frameCount).first?.area == fixes.area
               && !edited.withLock { $0 } && !FileManager.default.fileExists(atPath: plan.outputURL().path),
               "Hybrid preview and task creation read metadata without editing RPU or publishing output")
    _ = try task.run(runner, capture)
    try expect(try edited.withLock { $0 } && service.cuts(plan.outputURL(), runner: runner).frames.contains(6),
               "Running the task synchronizes and edits the RPU with the requested cut")

    let last = frameCount - 1
    let flagged = try service.edit(original, json: JSONSerialization.data(withJSONObject: ["scene_cuts": ["\(last)-\(last)": true]]), runner: runner)
    var lastOnly = fixes
    lastOnly.l5Mode = .keep; lastOnly.firstCut = false
    let cleared = try service.fixed(flagged, base: flagged, donor: nil, options: lastOnly, runner: runner)
    try expect(try !service.cuts(cleared.rpu, runner: runner).frames.contains(last),
               "Last-cut removal still clears a real last-frame flag")
    print("✓ Hybrid batches required metadata, skips unused L5 sources and preserves RPU bytes.")
}
