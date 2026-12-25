import Foundation
import DoviRemuxerCore
import Synchronization

/// Reads the first frame's offsets from dovi_tool's frame report, independently of its L5 export.
func reportedActiveArea(_ rpu: URL, service: RPUService, runner: ToolRunner) throws -> ActiveArea {
    let report = try service.frame(rpu, index: 0, runner: runner)
    func offset(_ side: String) throws -> Int {
        let regex = try Regex("\"active_area_\(side)_offset\"\\s*:\\s*([0-9]+)", as: (Substring, Substring).self)
        guard let match = report.firstMatch(of: regex), let value = Int(match.1) else { throw DoviRemuxerError("The sample's first frame has no L5 \(side) offset") }
        return value
    }
    return try ActiveArea(top: offset("top"), bottom: offset("bottom"), left: offset("left"), right: offset("right"))
}

func checkRPUOperations(_ root: URL) throws {
    let service = RPUService(tools: try Tools(configuration: Configuration()), temp: root), runner = ToolRunner(timeout: 60)
    let rpu = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
    let original = try FileStamp(rpu)
    let count = try service.summary(rpu, runner: runner).frames
    let l5 = try service.activeArea(rpu, runner: runner)
    try expect(try l5.segments(frames: count).first?.area == reportedActiveArea(rpu, service: service, runner: runner), "real dovi_tool L5 export preserves original offsets")
    let cuts = try service.cuts(rpu, runner: runner)
    let lastFlagged = try service.edit(rpu, json: Data(#"{"scene_cuts":{"\#(count - 1)-\#(count - 1)":true}}"#.utf8), runner: runner)
    try expect(try cuts.frames.first == 0 && service.cuts(lastFlagged, runner: runner).frames == cuts.frames.filter { $0 < count - 1 } + [count - 1],
               "real exported scene flags, including one on the last frame")
    let json: [String: Any] = [
        "active_area": ["presets": [["id": 0, "top": 10, "bottom": 12, "left": 0, "right": 0]], "edits": ["all": 0]],
        "level6": ["min_display_mastering_luminance": 50, "max_display_mastering_luminance": 4000,
                   "max_content_light_level": 1234, "max_frame_average_light_level": 300]
    ]
    let variant = try service.edit(rpu, json: JSONSerialization.data(withJSONObject: json), runner: runner)
    try checkFrameCache(root, rpu: rpu, variant: variant)
    let normalized = try service.normalized(rpu, trimStart: 2, trimEnd: 2, runner: runner)
    let normalizedVariant = try service.normalized(variant, trimStart: 2, trimEnd: 2, runner: runner)
    try expect(try FileChecksum.sha256(normalized) == FileChecksum.sha256(normalizedVariant), "L5/L6 variants normalize to identical bytes")
    try expect(try service.summary(normalized, runner: runner).frames == count - 4, "normalization physically removes both edge ranges")
    let untrimmed = try service.normalized(rpu, trimStart: 0, trimEnd: 0, runner: runner)
    try expect(try service.summary(untrimmed, runner: runner).frames == count && service.cuts(untrimmed, runner: runner) == cuts, "zero trim preserves every frame and its scene flag")
    try expect(try service.frame(normalized, index: 0, runner: runner) == service.frame(untrimmed, index: 2, runner: runner)
               && service.frame(normalized, index: count - 5, runner: runner) == service.frame(untrimmed, index: count - 3, runner: runner),
               "trimmed endpoints contain the exact corresponding RPU metadata, not substituted edge frames")
    for (start, end) in [(1, 3), (0, 3), (3, 0), (count - 1, 0)] {
        let trimmed = try service.normalized(rpu, trimStart: start, trimEnd: end, runner: runner)
        try expect(try service.summary(trimmed, runner: runner).frames == count - start - end
                   && service.frame(trimmed, index: 0, runner: runner) == service.frame(untrimmed, index: start, runner: runner)
                   && service.frame(trimmed, index: count - start - end - 1, runner: runner) == service.frame(untrimmed, index: count - end - 1, runner: runner),
                   "Independent and one-sided trimming preserves exactly the requested frames, including a one-frame result")
    }
    for trim in [-1, (count + 1) / 2, Int.max] {
        var rejected = false
        do { _ = try service.normalized(rpu, trimStart: trim, trimEnd: trim, runner: runner) } catch { rejected = true }
        try expect(rejected, "negative or empty normalized ranges are rejected, including huge values")
    }
    let changed = try service.edit(rpu, json: Data(#"{"scene_cuts":{"20-20":\#(!cuts.frames.contains(20))}}"#.utf8), runner: runner)
    let normalizedChanged = try service.normalized(changed, trimStart: 2, trimEnd: 2, runner: runner)
    try expect(try FileChecksum.sha256(normalized) != FileChecksum.sha256(normalizedChanged), "normalization retains interior scene differences")
    let comparison = try service.compare([RPUComparisonInput(rpu), RPUComparisonInput(variant, shift: 0), RPUComparisonInput(changed, shift: 0)], trimStart: 2, trimEnd: 2, runner: runner)
    try expect(comparison.count == 3 && comparison[0].checksum == comparison[1].checksum && comparison[0].checksum != comparison[2].checksum, "multi-RPU comparison normalizes every input relative to the first")
    try expect(comparison.allSatisfy { $0.frames == count - 4 }, "every comparison reports the trimmed count, without progressively shortening subsequent inputs")
    let reportA = try service.frame(normalized, index: 18, runner: runner)
    let reportB = try service.frame(normalizedChanged, index: 18, runner: runner)
    try expect(TextDifference.compare(reportA, reportB).contains(where: \.different), "one aligned frame can show the remaining metadata difference")
    let padded = try service.sync(rpu, baseFrames: count + 11, shift: -5, runner: runner)
    try expect(try service.frame(padded, index: 15, runner: runner) == service.frame(rpu, index: 10, runner: runner), "negative shift pads metadata and preserves exact interior alignment")
    let restored = try service.sync(padded, baseFrames: count, shift: 5, runner: runner)
    try expect(try service.frame(restored, index: 10, runner: runner) == service.frame(rpu, index: 10, runner: runner), "positive shift trims prefix/suffix without moving interior metadata")
    let shiftedComparison = try service.compare([RPUComparisonInput(rpu), RPUComparisonInput(padded, shift: 5)], trimStart: 2, trimEnd: 2, runner: runner)
    try expect(shiftedComparison[0].checksum == shiftedComparison[1].checksum && shiftedComparison[1].frames == count - 4, "shift is applied before physical trimming and checksums remain aligned")
    for (shift, fitsOriginalDonor) in [(-1, true), (1, true), (-2, false), (4, false)] {
        let edits = Mutex(0)
        let result = try service.compare([RPUComparisonInput(rpu), RPUComparisonInput(changed, shift: shift)],
                                         trimStart: 2, trimEnd: 2, runner: runner) { event in
            if event.level == .command, event.stage == LogStage.rpuEditing { edits.withLock { $0 += 1 } }
        }
        let aligned = try service.sync(changed, baseFrames: count, shift: shift, runner: runner)
        let expected = try service.normalized(aligned, trimStart: 2, trimEnd: 2, runner: runner)
        try expect(try Data(contentsOf: result[1].normalized) == Data(contentsOf: expected),
                   "Trim after donor shift \(shift) preserves the exact RPU, including any retained edge edits")
        if fitsOriginalDonor {
            try expect(edits.withLock { $0 } == 1, "Discarded donor padding and cut edits need only one editor pass")
        }
    }
    try checkComparisonInjection(service: service, source: rpu, runner: runner)
    let plot = try service.plot(rpu, type: .l1, range: 0...(count - 1), runner: runner)
    let png = try Data(contentsOf: plot)
    try expect(png.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]), "real dovi_tool plot produces PNG")
    let plotStamp = try FileStamp(plot)
    try expect(try service.plot(rpu, type: .l1, target: 1000, range: 0...(count - 1), runner: runner) == plot && FileStamp(plot) == plotStamp,
               "L1 reuses the same image across trim targets")
    try expect(try FileStamp(rpu) == original, "analysis never edits the original RPU")

    let special = try service.edit(padded, json: Data(#"{"scene_cuts":{"5-5":false}}"#.utf8), runner: runner)
    let strict = try service.sync(special, baseFrames: count, shift: 5, runner: runner)
    let first = try service.frame(strict, index: 0, runner: runner)
    try expect(try first == service.frame(special, index: 5, runner: runner) && first != service.frame(special, index: 0, runner: runner),
               "Strict sync maps the first output frame to the requested Donor frame even when its scene flag differs")
    print("✓ Real RPU normalization/checksums, shift/padding, scene flags and cached plots passed.")
}

private func checkFrameCache(_ root: URL, rpu: URL, variant: URL) throws {
    let service = RPUService(tools: try Tools(configuration: Configuration()), temp: root)
    let runner = ToolRunner(), events = Mutex<[LogEvent]>([])
    let log: LogSink = { event in events.withLock { $0.append(event) } }
    func commands() -> Int { events.withLock { $0.filter { $0.level == .command && $0.stage == LogStage.metadata && $0.message.contains(" info -f ") }.count } }
    let copy = root.appendingPathComponent("frame-cache-copy.bin")
    try Data(contentsOf: rpu).write(to: copy, options: .atomic)
    let first = try service.frame(rpu, index: 0, runner: runner, log: log)
    try expect(try service.frame(rpu, index: 0, runner: runner, log: log) == first
               && service.frame(copy, index: 0, runner: runner, log: log) == first && commands() == 1,
               "Repeated requests and byte-identical RPU copies share a checksum/frame report without another dovi_tool command")
    let second = try service.frame(rpu, index: 1, runner: runner, log: log)
    try expect(try service.frame(copy, index: 1, runner: runner, log: log) == second && commands() == 2,
               "A new frame is read once and then reused across identical RPUs")
    try Data(contentsOf: variant).write(to: copy, options: .atomic)
    let changed = try service.frame(copy, index: 0, runner: runner, log: log)
    let unchanged = try service.frame(rpu, index: 0, runner: runner, log: log)
    try expect(changed != first && unchanged == first && commands() == 3,
               "Replacing a file invalidates its checksum, while the unchanged original retains its cached report")
    let cancelled = ToolRunner(); cancelled.cancel()
    var rejected = false
    do { _ = try service.frame(rpu, index: 0, runner: cancelled) } catch { rejected = true }
    try expect(rejected, "Cached frame requests still honor cancellation")
    for _ in 0..<2 {
        var failed = false
        do { _ = try service.frame(copy, index: Int.max, runner: runner, log: log) } catch { failed = true }
        try expect(failed, "An invalid frame is rejected")
    }
    try expect(commands() == 5, "Failed frame reads are not cached")
}

private func checkComparisonInjection(service: RPUService, source: URL, runner: ToolRunner) throws {
    let base = try service.edit(source, json: Data(#"{"remove_cmv4":true}"#.utf8), runner: runner)
    let fixture = try RPUFixtures.file("cmv40_full_rpu.bin")
    let frames = try service.summary(base, runner: runner).frames
    let donor = try service.sync(fixture, baseFrames: frames, shift: 0, runner: runner)
    let ignored = try service.edit(donor, json: Data(#"{"level11":{"content_type":2,"whitepoint":1,"reference_mode_flag":false}}"#.utf8), runner: runner)
    let different = try service.edit(donor, json: Data(#"{"level9":"BT2020"}"#.utf8), runner: runner)
    let stamps = try [base, donor, ignored, different].map { try FileStamp($0) }
    let inputs = [RPUComparisonInput(base), RPUComparisonInput(donor, shift: 0, inject: true),
                  RPUComparisonInput(ignored, shift: 0, inject: true), RPUComparisonInput(different, shift: 0, inject: true),
                  RPUComparisonInput(donor, shift: 0)]
    let result = try service.compare(inputs, trimStart: 1, trimEnd: 2, levels: [1, 2, 3, 5, 6, 8, 9, 10], runner: runner)
    try expect(result[1].checksum == result[2].checksum && result[1].checksum != result[3].checksum,
               "CM4 transfer into CM2.9 ignores omitted L11 but detects a selected L9 difference")
    try expect(result.map(\.injected) == [false, true, true, true, false] && result.allSatisfy { $0.frames == frames - 3 },
               "Per-source injection preserves the trimmed common range and unchecked sources remain independent")
    func metadata(_ file: URL) throws -> [String: Any] {
        let frame = try service.frame(file, index: 0, runner: runner)
        let json = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as! [String: Any]
        return json["vdr_dm_data"] as! [String: Any]
    }
    let injected = try metadata(result[1].normalized)
    try expect(injected["cmv40_metadata"] is [String: Any] && service.summary(result[1].normalized, runner: runner).profile == service.summary(base, runner: runner).profile,
               "allow_cmv4_transfer creates CM4 metadata while retaining the base's Dolby Vision profile")
    let legacyMetadata = injected["cmv29_metadata"] as! [String: Any]
    let cm4Metadata = injected["cmv40_metadata"] as! [String: Any]
    let legacyBlocks = legacyMetadata["ext_metadata_blocks"] as! [[String: Any]]
    let cm4Blocks = cm4Metadata["ext_metadata_blocks"] as! [[String: Any]]
    let level1 = legacyBlocks.compactMap { $0["Level1"] as? [String: Any] }.first!
    try expect(level1["max_pq"] as? Int == 2081 && level1["avg_pq"] as? Int == 819
               && cm4Blocks.contains { $0["Level10"] != nil } && !cm4Blocks.contains { $0["Level11"] != nil },
               "The checksum RPU exposes the donor's actual selected L1/L10 values and excludes L11")
    let legacy = try service.compare([RPUComparisonInput(base), RPUComparisonInput(donor, shift: 0, inject: true)],
                                     trimStart: 1, trimEnd: 2, levels: [1, 2], runner: runner)
    try expect(!(try metadata(legacy[1].normalized)["cmv40_metadata"] is [String: Any]),
               "The CM2.9 preset does not accidentally create CM4 metadata when the donor is CM4")
    let withL4 = try service.compare([RPUComparisonInput(base), RPUComparisonInput(donor, shift: 0, inject: true)],
                                     trimStart: 1, trimEnd: 2, levels: [1, 2, 4], runner: runner)
    let withL4Blocks = (try metadata(withL4[1].normalized)["cmv29_metadata"] as! [String: Any])["ext_metadata_blocks"] as! [[String: Any]]
    let level4 = withL4Blocks.compactMap { $0["Level4"] as? [String: Any] }.first!
    try expect(level4["anchor_pq"] as? Int == 0 && level4["anchor_power"] as? Int == 0,
               "Optional L4 transfers the donor's actual anchor fields through the standard CLI")
    let cm4Base = try service.compare([RPUComparisonInput(donor), RPUComparisonInput(ignored, shift: 0, inject: true)],
                                      trimStart: 1, trimEnd: 2, runner: runner)
    try expect(cm4Base[0].checksum == cm4Base[1].checksum, "CM4 bases also retain their omitted L11 while selected grading data agrees")
    let independent = try service.compare([RPUComparisonInput(base), RPUComparisonInput(different, shift: 0, inject: true), RPUComparisonInput(base, shift: 0, inject: true)],
                                         trimStart: 1, trimEnd: 2, levels: [9], runner: runner)
    try expect(independent[0].checksum != independent[1].checksum && independent[0].checksum == independent[2].checksum,
               "Each hybrid starts from the original normalized base; a missing donor block follows dovi_tool fallback without inheriting another donor")
    let saved = try result.map { try FileStamp($0.normalized) }
    let repeatResult = try service.compare(inputs, trimStart: 1, trimEnd: 2, levels: [1, 2, 3, 5, 6, 8, 9, 10], runner: runner)
    try expect(try repeatResult.map { try FileStamp($0.normalized) } == saved && [base, donor, ignored, different].map { try FileStamp($0) } == stamps,
               "Repeated injection reuses cached copies and never changes the input RPUs")
    for levels in [[], [5, 6], [99], [-1]] {
        var rejected = false
        do { _ = try service.compare(inputs, trimStart: 1, trimEnd: 2, levels: levels, runner: runner) } catch { rejected = true }
        try expect(rejected, "Invalid custom levels are rejected before processing")
    }
}

func checkLevelComparison(service: RPUService, source: URL) throws {
    let runner = ToolRunner(timeout: 30)
    let levels = try service.comparisonLevels(source, runner: runner)
    try expect(levels.keys.sorted() == [1, 2, 3, 4, 8, 9, 10, 11] && levels[1]?.text().hasPrefix("frame,") == true,
               "Comparison exports the eight selected CSV levels")
    try expect(try service.comparisonLevels(source, runner: runner) == levels, "Cached CSV files include empty levels")
    let other = try service.comparisonLevels(RPUFixtures.file("profile8.bin"), runner: runner)
    try expect(other[8]!.match(other[8]!) == .absent && levels[8]!.match(other[8]!) == .different && levels[1]!.match(levels[1]!) == .same,
               "Missing on both sides is distinct from a level present on only one side")
    let mixed = service.temp.appendingPathComponent("mixed CM4.bin")
    try (Data(contentsOf: source) + Data(contentsOf: RPUFixtures.file("cmv4_0_2_custom_displays_xml_rpu.bin"))).write(to: mixed)
    let messages = Mutex<[String]>([])
    let variable = try service.comparisonLevels(mixed, runner: runner) { event in
        messages.withLock { $0.append(event.message) }
    }
    try expect(!messages.withLock { $0.contains { $0.contains("CSV error: found record with") } },
               "A recovered variable-width level export does not report a CSV failure")
    for (number, width) in [(8, 23), (10, 14)] {
        let lines = try variable[number]!.text().split(separator: "\n")
        try expect(lines.count > 2 && lines.allSatisfy { $0.split(separator: ",", omittingEmptySubsequences: false).count == width }
                   && lines[1].hasSuffix(",") && !lines[2].hasSuffix(","),
                   "Variable L\(number) keeps all fields and aligns shorter records")
    }
    try expect(try variable[8]!.text().contains("hue_vector_field5") && variable[8]!.text().contains(",128,160,128,128,128,128\n")
               && variable[1]!.text().hasPrefix("frame,min_pq") && service.comparisonLevels(mixed, runner: runner) == variable,
               "Mixed CM4 preserves long trim vectors, regular levels and cache reuse")
    let mixedIndex = try RPUComparisonLevel.Index(levels[8]!.text(), variable[8]!.text(), level: 8)
    try expect(!mixedIndex.rows(1..<2, differencesOnly: false)[0].different,
               "Extra optional columns do not mark the unchanged first frame as different")
    let index = try RPUComparisonLevel.Index("frame,target,value\n0,10,5\n0,20,7\n1,10,3", "frame,target,value\n0,20,7\n1,10,4", level: 2)
    let rows = index.rows(0..<4, differencesOnly: false)
    try expect(index.changedPage(from: 0, size: 2, forward: true) == 2 &&
               index.changedPage(from: 2, size: 2, forward: false) == 0 &&
               index.changedPage(from: 1, size: 1, forward: true) == 3 &&
               index.changedPage(from: 3, size: 1, forward: true) == nil,
               "Page jumps skip unchanged pages and stop at the edge")
    try expect(index.targets(byLine: false, differencesOnly: false) == [1, 3] && index.targets(byLine: false, differencesOnly: true) == [0, 1] && index.added == 1 && index.removed == 2,
               "Level navigation keeps separated blocks in the full and filtered views")
    try expect(index.rows(1..<2, differencesOnly: true).first == rows[3] && !rows[3].left!.changed.isEmpty,
               "A filtered page retains the original line numbers and highlights")
    try expect(rows.count == 4 && rows[1].right == nil && !rows[2].different && rows[3].different,
               "Missing targets do not offset subsequent CSV rows")
}
