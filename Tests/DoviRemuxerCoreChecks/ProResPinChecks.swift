import Foundation
import Synchronization
import DoviRemuxerCore

func checkProResPins(_ root: URL, source: URL, movie: URL, options original: GenerateOptions, tools: Tools, configuration: Configuration) throws {
    let manager = FileManager.default, runner = ToolRunner(timeout: 45)
    let directory = root.appendingPathComponent("explicit-prores-pins")
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let pins = ["A.mov", "B.mov"].map { directory.appendingPathComponent($0) }
    for pin in pins { try manager.copyItem(at: movie, to: pin) }
    let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
    let events = Mutex<[LogEvent]>([])
    let capture: LogSink = { event in events.withLock { $0.append(event) } }
    var options = original; options.prores = try FileStamp(pins[0]); options.remux.outputDirectory = directory.appendingPathComponent("A")
    let first = try GeneratePlan(source: source, options: options)
    let queued = try first.task(tools: tools, service: service, configuration: configuration)
    _ = try queued.run(runner, capture)
    options.prores = try FileStamp(pins[1]); options.remux.outputDirectory = directory.appendingPathComponent("B")
    let second = try GeneratePlan(source: source, options: options)
    try expect(try second.inputFiles().contains(pins[1]), "explicit MOV is a queued input for RPU output too")
    events.withLock { $0.removeAll() }
    _ = try second.task(tools: tools, service: service, configuration: configuration).run(runner, capture)
    try expect(events.withLock { $0.contains { $0.level == .command && $0.tool == "cm_analyze" && $0.message.contains(pins[1].path) } },
               "switching an explicit MOV analyzes the selected pin instead of resuming the earlier pin's RPU")
    try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: pins[0].path)
    var rejectedQueue = false, rejectedResume = false
    do { _ = try queued.run(runner, capture) } catch { rejectedQueue = true }
    do { _ = try GenerateJob(plan: first, tools: tools, service: service, configuration: configuration, runner: runner).run() }
    catch { rejectedResume = error.localizedDescription.contains("Selected ProRes changed") }
    try expect(rejectedQueue && rejectedResume, "a changed explicit MOV cannot bypass validation through queued or completed-output recovery")
    try checkZeroMinimumProRes(directory, source: source, movie: movie, options: original, tools: tools, configuration: configuration)
    print("✓ Explicit ProRes selection binds recovery and immutable queued inputs.")
}

/// cm_analyze rejects a 0-nit minimum, including in a MOV rendered by another application.
private func checkZeroMinimumProRes(_ root: URL, source: URL, movie: URL, options original: GenerateOptions, tools: Tools, configuration: Configuration) throws {
    var bytes = try Data(contentsOf: movie)
    let minimum = bytes.range(of: Data("mdcv".utf8))!.upperBound + 20
    bytes.replaceSubrange(minimum..<minimum + 4, with: [0, 0, 0, 0])
    for selected in [true, false] {
        let folder = root.appendingPathComponent(selected ? "Selected zero MDL" : "Discovered zero MDL")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Film.hevc"), zero = folder.appendingPathComponent(selected ? "Graded.mov" : "Film.hevc.ProRes.mov")
        try FileManager.default.copyItem(at: source, to: input)
        try bytes.write(to: zero)
        let before = try FileStamp(zero), runner = ToolRunner(timeout: 45), analyses = Mutex<[String]>([])
        var options = GenerateOptions(input: input, configuration: configuration)
        options.encoder = original.encoder; options.profile = original.profile; options.mastering = original.mastering
        options.cuts = original.cuts; options.fix = original.fix
        options.prores = selected ? before : nil
        options.remux.outputDirectory = folder.appendingPathComponent("output")
        let service = RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration)
        let task = try GeneratePlan(source: input, options: options).task(tools: tools, service: service, configuration: configuration)
        let log: LogSink = { event in
            if event.level == .command, ["cm_analyze", "ffmpeg"].contains(event.tool), event.message.contains("cm_analyze") || event.message.contains("prores_ks") {
                analyses.withLock { $0.append(event.message) }
            }
        }
        let output = try task.run(runner, log)
        let after = try FileStamp(zero)
        try expect(after != before && after.size == before.size && (try MOVMasteringMinimum.zeroOffsets(zero).isEmpty),
                   "Generate repairs a zero minimum MDL in a \(selected ? "selected" : "discovered") ProRes")
        try expect(analyses.withLock { $0.count == 1 && $0[0].contains(zero.path) }, "The repaired ProRes is analyzed without rendering another one")
        let result = try FileStamp(output[0])
        try expect(try task.run(runner, log).map(FileStamp.init) == [result] && analyses.withLock { $0.count } == 1,
                   "The queued job accepts its own repair and resumes its completed output")
    }
}
