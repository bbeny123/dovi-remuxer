import Foundation
import Synchronization
import DoviRemuxerCore

func checkRPUFixBatching(_ root: URL, rpu: URL, service: RPUService, runner: ToolRunner) throws {
    let bytes = try Data(contentsOf: rpu)
    let editor = root.appendingPathComponent("batch-editor.json")
    let custom = Data(#"{"scene_cuts":{"0-11":false},"duplicate":[{"source":11,"offset":12,"length":1}]}"#.utf8)
    try custom.write(to: editor)
    for ownJSON in [false, true] {
        let count = ownJSON ? 13 : 12
        let expectedCuts = ownJSON ? [5, 11] : [5, 9, 10]
        var reference = try ownJSON ? service.edit(rpu, json: custom, runner: runner) : rpu
        let metadata: [String: Any] = [
            "active_area": ["presets": [["id": 0, "top": 2, "bottom": 3, "left": 1, "right": 2]], "edits": ["all": 0]],
            "level6": ["min_display_mastering_luminance": 50, "max_display_mastering_luminance": 4000,
                       "max_content_light_level": 2500, "max_frame_average_light_level": 600],
            "scene_cuts": ["0-\(count - 1)": false]
        ]
        reference = try service.edit(reference, json: JSONSerialization.data(withJSONObject: metadata), runner: runner)
        reference = try service.edit(reference, json: JSONSerialization.data(withJSONObject: [
            "scene_cuts": Dictionary(uniqueKeysWithValues: expectedCuts.map { ("\($0)-\($0)", true) })
        ]), runner: runner)
        let expectedBytes = try Data(contentsOf: reference)
        let folder = root.appendingPathComponent("batch-\(ownJSON)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("Input.bin")
        try bytes.write(to: input)
        let cold = RPUService(tools: service.tools, temp: folder)
        var options = RPUFixOptions()
        options.l5Mode = .manual; options.area = ActiveArea(top: 2, bottom: 3, left: 1, right: 2)
        options.l6Mode = .constant; options.l6 = L6Metadata(minimum: 50, maximum: 4000, cll: 2500, fall: 600)
        options.clearCuts = "0-2,1-3,0-2"; options.addCuts = "5,\(count - 2),5"
        options.editorFile = ownJSON ? editor : nil
        let commands = Mutex<[String]>([])
        let log: LogSink = { event in
            if event.level == .command, event.tool == "dovi_tool" { commands.withLock { $0.append(event.message) } }
        }
        let fixed = try cold.fixed(input, base: input, donor: nil, options: options,
                                   runner: runner, log: log)
        try expect(commands.withLock { $0.filter { $0.contains("editor -i") }.count } == (ownJSON ? 2 : 1),
                   "All GUI fixes take one editor pass, after the optional custom JSON pass")
        try expect(try cold.summary(fixed.rpu, runner: runner).frames == count
                   && cold.cuts(fixed.rpu, runner: runner).frames == expectedCuts
                   && Data(contentsOf: fixed.rpu) == expectedBytes,
                   "Batching preserves RPU bytes, edited frame count, L5/L6 and scene-cut priorities")
        try expect(commands.withLock { $0.filter { $0.contains("export -i") }.count } == 1,
                   "Fixes export source metadata once, without exporting an intermediate edited RPU")
        options.editorFile = nil
        commands.withLock { $0.removeAll() }
        let stamp = try FileStamp(fixed.rpu)
        let unchanged = try cold.fixed(fixed.rpu, base: fixed.rpu, donor: nil, options: options,
                                       runner: runner, log: log)
        try expect(try FileStamp(unchanged.rpu) == stamp
                   && !commands.withLock { $0.contains { $0.contains("editor -i") } },
                   "Matching fixes preserve the original file, including First cut overridden by Clear ranges")
    }
    let direct = root.appendingPathComponent("direct-cut-fixes.bin")
    try bytes.write(to: direct)
    var options = RPUFixOptions()
    options.l5Mode = .keep; options.fixL6 = false
    options.firstCut = false; options.edgeCuts = false; options.lastCut = false
    options.clearCuts = "1-2,2-3"; options.addCuts = "4,6"
    let fixed = try service.fixed(direct, base: direct, donor: nil, options: options, runner: runner)
    let repeated = try service.fixed(fixed.rpu, base: direct, donor: nil, options: options, runner: runner)
    try expect(repeated.rpu == fixed.rpu, "Repeating explicit cuts reuses the unchanged RPU")
    try expect(try service.cuts(fixed.rpu, runner: runner).frames == [0, 4, 6, 9, 10, 11],
               "Overlapping clear ranges and disjoint additions preserve untouched cuts")
    let consecutive = try service.edit(rpu, json: Data(#"{"scene_cuts":{"0-11":true}}"#.utf8), runner: runner)
    options = RPUFixOptions(); options.l5Mode = .keep; options.fixL6 = false; options.addCuts = "5"
    let cleaned = try service.fixed(consecutive, base: consecutive, donor: nil, options: options, runner: runner)
    try expect(try service.cuts(cleaned.rpu, runner: runner).frames == [0, 5],
               "Overlapping edge-run cleanup, last-frame clearing and explicit additions resolve before editing")
    // Fix must leave nothing that Check reports as consecutive cuts.
    for (start, end) in [([1], [10, 11]), ([0, 1], [10]), ([0, 1, 2], [8, 9, 10, 11]), ([], [])] {
        for clearsLast in [true, false] {
            var fixes = RPUFixOptions(); fixes.lastCut = clearsLast
            let cuts = try SceneCuts(start + [5] + end), edits = try fixes.cutEdits(cuts, frames: 12)
            var frames = Set(cuts.frames)
            for (range, value) in edits {
                let bounds = range.split(separator: "-").compactMap { Int($0) }
                for frame in bounds[0]...bounds[1] { if value { frames.insert(frame) } else { frames.remove(frame) } }
            }
            var facts = CheckFacts(); facts.summary = try RPUSummary(text: "Frames: 12\nProfile: 8"); facts.cuts = try SceneCuts(frames.sorted())
            let result = facts.evaluate(source: URL(fileURLWithPath: "/Film.bin"), options: CheckOptions()).filter { [.startCuts, .endCuts].contains($0.rule) }
            try expect(result.count == 2 && result.allSatisfy { $0.status == .ok } && frames.contains(0) && frames.contains(5) && frames.contains(11) == (!clearsLast && end.last == 11),
                       "Fixed cuts \(start) … \(end) pass Check: \(frames.sorted()) \(result.map(\.detail))")
        }
    }
    let single = try RPUFixtures.file("profile8.bin")
    options.addCuts = ""
    let last = try service.fixed(single, base: single, donor: nil, options: options, runner: runner)
    try expect(try service.summary(last.rpu, runner: runner).frames == 1 && service.cuts(last.rpu, runner: runner).frames.isEmpty,
               "For a one-frame RPU, last-frame clearing takes precedence over first-frame setting")
    print("✓ RPU fixes preserve bytes and priorities with one editor pass, or two with custom JSON; matching fixes skip editing.")
}
