import Foundation
import DoviRemuxerCore

func checkAnalysis() throws {
    let plotSummary = try RPUSummary(text: "Frames: 108\nProfile: 8\nL2 trims: 1000 nits, 100 nits, 600 nits, 100 nits\nL8 trims: 300 nits, 1000 nits")
    try expect(plotSummary.plotTargets(.l2) == [100, 600, 1000], "L2 targets are parsed, sorted and deduplicated independently of L8")
    try expect(plotSummary.plotTargets(.l8) == [300, 1000] && plotSummary.plotTargets(.saturation) == [300, 1000]
               && plotSummary.plotTargets(.hue) == [300, 1000], "All L8 plot types use the RPU's L8 targets")
    for (layers, layer) in [("FEL", "FEL"), ("MEL", "MEL"), ("FEL, MEL", "FEL")] {
        try expect(try RPUSummary(text: "Frames: 1\nProfile: 7 (\(layers))").enhancementLayer == layer, "DV7 layer: \(layers)")
    }
    let noTrims = try RPUSummary(text: "Frames: 1\nProfile: 8\nL2 trims: N/A\nL8 trims: ")
    try expect(noTrims.plotTargets(.l1).isEmpty && noTrims.plotTargets(.l2).isEmpty && noTrims.plotTargets(.l8).isEmpty,
               "Absent trim metadata exposes no target plots and L1 has no nit target")
    let cuts = try SceneCuts([0, 24, 240, 24 * 3661 + 23])
    let edl = try cuts.edl()
    let nominal = try SceneCuts.nominalFPS("23.98")
    try expect(edl.contains("01:01:01:23") && nominal == 24, "23.976 uses nominal 24fps NDF timecode")
    try expect(try SceneCuts(edl: edl).frames == cuts.frames && SceneCuts(txt: cuts.txt) == cuts, "TXT and EDL preserve original frame numbers in both directions")
    try expect(try SceneCuts(edl: SceneCuts([0, 25, 100]).edl(fps: "25"), fps: "25").frames == [0, 25, 100], "integer FPS round trip")
    for (rate, framesPerSecond) in [("29.97", 30), ("30000/1001", 30), ("59.94", 60), ("60000/1001", 60)] {
        let boundaries = try SceneCuts([0, framesPerSecond - 1, framesPerSecond * 60])
        let edl = try boundaries.edl(fps: rate)
        try expect(try edl.contains("00:01:00:00") && SceneCuts(edl: edl, fps: rate) == boundaries,
                   "Non-drop-frame EDL preserves frame numbers at \(rate) FPS")
    }
    for text in ["1\n1", "4\n3", "-1", "10oops"] {
        do { _ = try SceneCuts(txt: text); throw DoviRemuxerError("Bad cuts accepted") }
        catch let error as DoviRemuxerError { try expect(error.message != "Bad cuts accepted", "invalid cut numbers rejected") }
    }
    for text in ["FCM: DROP FRAME\n0001 001 V C 00:00:00:00 00:00:01:00 00:00:00:00 00:00:01:00",
                 "0001 001 V C 00:xx:00:00:00 00:00:01:00 00:00:00:00 00:00:01:00",
                 "0001 001 V C 00:00:00:24 00:00:01:00 00:00:00:00 00:00:01:00"] {
        do { _ = try SceneCuts(edl: text); throw DoviRemuxerError("Bad EDL accepted") }
        catch let error as DoviRemuxerError { try expect(error.message != "Bad EDL accepted", "invalid EDL rejected") }
    }
    let base = try SceneCuts([0, 45, 99, 173, 260, 340, 480, 530])
    let donor = try SceneCuts([0, 1, 24, 69, 123, 197, 284, 364, 504, 554])
    try expect(try base.alignment(donor: donor).shift == 24 && donor.alignment(donor: base).shift == -24, "cut alignment handles positive/negative shifts and inserted edge cuts")
    let tooShort = try SceneCuts([0, 3])
    do { _ = try tooShort.alignment(donor: tooShort); throw DoviRemuxerError("Implicit fallback accepted") }
    catch CutAlignmentError.insufficientCuts { }
    let fallback = try tooShort.alignment(donor: tooShort, allowZeroFallback: true)
    try expect(fallback.shift == 0 && fallback.usedFallback, "Explicit Info fallback marks an uncertain zero instead of a detected shift")
    let aligned = try base.alignment(donor: donor, allowZeroFallback: true)
    try expect(aligned.shift == 24 && !aligned.usedFallback, "Fallback option preserves a confidently detected shift")
    let film = (1...100).reduce(into: [0]) { $0.append($0.last! + 20 + $1 * $1 * $1 % 181) }, donorFilm = film.map { $0 < film[70] ? $0 : $0 + 1001 }
    try expect(try SceneCuts(film).alignment(donor: SceneCuts(donorFilm)).warning != nil,
               "A Donor with an extra scene matches only partly and is reported")
    let intro = [3, 11, 29, 47] + film.prefix(20).map { $0 + 240 }
    try expect(try SceneCuts(film).alignment(donor: SceneCuts(intro)).warning == nil && SceneCuts(film).alignment(donor: SceneCuts(film)).warning == nil,
               "A short Donor sample with its own intro is not reported as a different version")
    let ambiguous = try SceneCuts([0, 13, 27, 44, 60])
    try expect(try SceneCuts([0, 10, 20, 30, 40]).alignment(donor: ambiguous, allowZeroFallback: true).usedFallback,
               "Ambiguous valid cuts may use explicit fallback")
    do { _ = try SceneCuts([0, 10, 20, 30, 40]).alignment(donor: SceneCuts([0, 13, 27, 44, 60])); throw DoviRemuxerError("Unknown shift accepted") }
    catch CutAlignmentError.ambiguous { }
    try expect(try SceneCuts.commonRange(baseFrames: 2000, donorFrames: 100, shift: -500, trim: 0) == 500...599, "overlap handles a donor shorter than a negative shift")
    try expect(try SceneCuts.commonRange(baseFrames: 5000, donorFrames: 5024, shift: 24, trim: 1000) == 1000...3999, "plot trimming uses corresponding content")
    try expect(try SceneCuts.commonRange(baseFrames: 5000, donorFrames: 5024, shift: 24, trimStart: 100, trimEnd: 200) == 100...4799,
               "Plot start and end trims independently bound the aligned overlap")
    try expect(try SceneCuts.commonRange(baseFrames: 2000, donorFrames: 100, shift: -500, trimStart: 3, trimEnd: 7) == 503...592,
               "Asymmetric trimming follows the shared range even with a negative shift")
    let rows = TextDifference.compare("head\nFrames: 120\nend", "head\nextra\nFrames: 121\nend")
    try expect(rows.count == 4 && rows[1].left == nil && rows[1].right?.text == "extra", "diff aligns inserted lines")
    try expect(rows[2].left?.text == "Frames: 120" && rows[2].right?.text == "Frames: 121" && rows[2].left?.changed == [NSRange(location: 10, length: 1)], "diff emphasizes a changed digit within a changed line")
    let unicode = TextDifference.compare("Żółć 👨‍👩‍👧‍👦 A", "Żółć 👨‍👩‍👧‍👦 B")[0]
    try expect(unicode.left?.changed == [NSRange(location: 17, length: 1)], "diff ranges are UTF-16 safe across Polish letters and emoji")
    let deletion = TextDifference.compare("a\nremoved\nb", "a\nb")
    try expect(deletion[1].right == nil && deletion[2].left?.text == "b", "diff aligns deleted lines")
    let changedRun = TextDifference.compare(["Episode 1: original", "Episode 2: original", "Episode 3: original"],
                                            ["Episode 1: revised", "Extra note", "Episode 2: revised", "Episode 3: revised"])
    try expect(changedRun.count == 4 && changedRun[1].left == nil && changedRun[1].right?.text == "Extra note"
               && changedRun[2].left?.number == 2 && changedRun[2].right?.number == 3,
               "diff keeps related changed lines together across an inserted line without exact anchors")
    let big = (0..<10_000).map { "Line \($0)" }.joined(separator: "\n")
    try expect(TextDifference.compare(big, "Inserted\n" + big).filter(\.different).count == 1, "large report insertion is aligned without marking every following line")
    let shiftedCuts = TextDifference.compare(["0", "24", "48", ""], ["0", "25", "49", ""])
    try expect(shiftedCuts.map(\.different) == [false, true, true, false],
               "Cuts keep an exact first frame and trailing newline around changed frame numbers")
    let variable = try L5Configuration.example.segments(frames: 3000)
    try expect(variable.map(\.frames) == [0...999,1000...1999,2000...2999] && variable[0].area == variable[2].area && variable[1].area == ActiveArea(), "variable L5 expands all plus explicit overrides without flattening the timeline")
    try expect(try L5Configuration(data: L5Configuration.example.data()).segments(frames: 1500).last?.frames == 1000...1499, "sample L5 clips imported whole-film ranges")
    for data in [#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"all":1}}"#,
                 #"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"0-10":0,"10-20":0}}"#] {
        do { _ = try L5Configuration(data: Data(data.utf8)); throw DoviRemuxerError("Invalid L5 accepted") }
        catch let error as DoviRemuxerError { try expect(error.message != "Invalid L5 accepted", "variable L5 rejects missing presets and overlapping ranges") }
    }
    let gap = try L5Configuration(data: Data(#"{"presets":[{"id":0,"top":0,"bottom":0,"left":0,"right":0}],"edits":{"0-9":0,"20-29":0}}"#.utf8))
    do { _ = try gap.segments(frames: 30); throw DoviRemuxerError("L5 gap accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("frame 10"), "Ranges without a default preset must cover every frame: \(error.message)") }
    for (prefix, expected) in [(true, "L5: Top + Bottom must be < 96"), (false, "Top + Bottom must be < 96")] {
        do { try ActiveArea(top: 48, bottom: 48).validate(width: 128, height: 96, includeL5Prefix: prefix); throw NSError(domain: "Invalid L5 area accepted", code: 1) }
        catch let error as DoviRemuxerError { try expect(error.message == expected, "L5-only previews omit the redundant prefix while other contexts retain it") }
    }
    print("✓ Cuts/EDL round trips, content alignment, Unicode diff and SRT comparison passed.")
}
