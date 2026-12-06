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
    print("✓ Explicit ProRes selection binds recovery and immutable queued inputs.")
}
