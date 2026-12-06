import Foundation
import DoviRemuxerCore

func checkExportCheckpointDependencies(_ root: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    var configuration = Configuration(); configuration.tempDirectory = root.path
    var options = ExportOptions(configuration: configuration)
    options.outputDirectory = root.appendingPathComponent("checkpoint-samples")
    options.kinds = [.rpu]; options.sampleSeconds = 0.1; options.fps = "10"
    let first = try ExportPlan(input: rpu, asset: nil, options: options)
        .task(tools: service.tools, service: service).run(runner, { _ in })[0]
    let stamp = try FileStamp(first), bytes = try Data(contentsOf: first)
    try expect(try service.summary(first, runner: runner).frames == 1, "A raw-RPU sample uses its configured FPS")

    options.fps = "20"
    let changed = try ExportPlan(input: rpu, asset: nil, options: options)
    try expect(changed.reusableOutputs(in: [first]).isEmpty, "Preflight rejects the earlier raw-RPU sample at a different FPS")
    var rejected = false
    do { _ = try changed.task(tools: service.tools, service: service).run(runner, { _ in }) }
    catch { rejected = true }
    try expect(try rejected && FileStamp(first) == stamp && Data(contentsOf: first) == bytes,
               "Changed sample FPS cannot reuse or overwrite an incompatible published RPU")
    try FileManager.default.removeItem(at: first)
    let second = try changed.task(tools: service.tools, service: service).run(runner, { _ in })[0]
    try expect(try second == first && service.summary(second, runner: runner).frames == 2
               && Data(contentsOf: second).starts(with: bytes), "After removing the old output, the new FPS produces the longer original prefix")
    let secondStamp = try FileStamp(second)
    options.fps = "20/1"
    let equivalent = try ExportPlan(input: rpu, asset: nil, options: options)
    try expect(equivalent.reusableOutputs(in: [second]) == [second], "Preflight accepts an equivalent raw-RPU sample FPS")
    _ = try equivalent.task(tools: service.tools, service: service).run(runner, { _ in })
    try expect(try FileStamp(second) == secondStamp, "Equivalent raw-RPU sample FPS reuses the same checkpoint")

    let cuts = root.appendingPathComponent("Checkpoint cuts.txt")
    try "0\n24\n48\n".write(to: cuts, atomically: true, encoding: .utf8)
    options.outputDirectory = root.appendingPathComponent("checkpoint-cuts")
    options.kinds = [.cuts]; options.fps = "24"; options.sampleSeconds = nil
    let txt = try ExportPlan(input: cuts, asset: nil, options: options)
        .task(tools: service.tools, service: service).run(runner, { _ in })[0]
    let txtStamp = try FileStamp(txt), txtBytes = try Data(contentsOf: txt)
    options.kinds.insert(.edl); options.fps = "25"
    let outputs = try ExportPlan(input: cuts, asset: nil, options: options)
        .task(tools: service.tools, service: service).run(runner, { _ in })
    let edl = outputs.first { $0.pathExtension == "edl" }!
    try expect(try FileStamp(txt) == txtStamp && Data(contentsOf: txt) == txtBytes
               && String(contentsOf: edl, encoding: .utf8).contains("00:00:00:24"),
               "Adding an EDL at a different FPS retains the existing frame-based TXT and uses the new EDL rate")
}
