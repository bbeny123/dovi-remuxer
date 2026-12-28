import Foundation
import DoviRemuxerCore

func checkSubtitleWorkshop() throws {
    let source = "\u{feff}7\r\n00:00:01,000 --> 00:00:02,000\r\n<i>First…</i>\r\n<i>Second</i>\r\n\r\n\r\n12\r\n00:00:03,000 --> 00:00:04,000\r\n\r\n13\r\n00:00:05,000 --> 00:00:06,000\r\nLast\r\n"
    let original = try SRTDocument(source)
    try expect(original.cues.count == 2 && original.cues[1].start == 5000, "Import drops empty blocks, tolerates extra separators and preserves original times")
    let prepared = try original.prepared(inputFPS: 24, targetFPS: 25, shift: -1500, normalization: SubtitleNormalization())
    try expect(prepared.cues[0].start == 0 && prepared.cues[0].end == 420 && prepared.cues[0].text == "<i>First...\nSecond</i>", "FPS conversion precedes shift; partial negative cue is clipped and default normalization uses dots / whole-cue italics")
    try expect(prepared.srt.hasPrefix("1\n00:00:00,000 --> 00:00:00,420") && prepared.srt.contains("\n2\n00:00:03,300"), "Output reindexes nonempty cues and serializes millisecond timestamps")
    let clipped = try original.prepared(inputFPS: 24, targetFPS: 24, shift: -3000, normalization: SubtitleNormalization())
    try expect(clipped.cues.count == 1 && original.cues[0].start == 1000, "Fully negative cues disappear without destructive changes to source timing")
    try expect(try SRTDocument(prepared.srt).cues.map(\.text) == prepared.cues.map(\.text), "Export remains valid multiline SRT")
    let tagLine = try SRTDocument("1\n00:00:01,000 --> 00:00:02,000\n<i>One\n</i>\n<i>Two</i>\n")
    for (style, text) in [(SubtitleItalicsStyle.cue, "<i>One\nTwo</i>"), (.line, "<i>One</i>\n<i>Two</i>")] {
        var normalization = SubtitleNormalization(); normalization.italics = style
        let cues = try tagLine.prepared(inputFPS: 24, targetFPS: 24, shift: 0, normalization: normalization).cues
        try expect(cues.map(\.text) == [text], "Joined italics leave no blank line inside a cue: \(cues.map(\.text))")
    }
    let partial = "Some <i>italic</i> text\nPlain"
    try expect(SubtitleNormalization().apply(partial) == partial, "Partial italics survive normalization")
    try expect(SubtitleNormalization.normalizeItalics("<i>One\nTwo</i>", style: .line) == "<i>One</i>\n<i>Two</i>", "Per-line italics preserve the same emphasized text")
    try expect(SubtitleNormalization().apply("{\\an8}<i>One</i>\n<i>Two</i>") == "{\\an8}<i>One\nTwo</i>", "Top placement stays before the normalized wrapper")
    let lines = "{\\an8}<I>One</I>\n<i>Two</i>"
    try expect(SubtitleNormalization.isFullyItalic(lines) && !SubtitleNormalization.isFullyItalic(partial) &&
               !SubtitleNormalization.isFullyItalic("<i> \n </i>"), "Whole-cue italics includes separately tagged lines and excludes partial or blank text")
    let madeItalic = SubtitleNormalization.settingItalics(true, in: "{\\an8}<i>One</i>\nTwo")
    try expect(madeItalic == "{\\an8}<i>One\nTwo</i>" &&
               SubtitleNormalization.settingItalics(false, in: lines) == "{\\an8}One\nTwo",
               "Toggling italics preserves layout tags and newlines without duplicate wrappers")
    var filters = SubtitleCompareOptions(); filters.ignorePosition = true; filters.ignoreItalics = true
    try expect(filters.text("{\\an8}<i>One</i>\nTwo") == "One\nTwo" && filters.text("{/an8}Text") == "Text", "Ignoring tags preserves real text lines and accepts either placement spelling")
    var options = SubtitleCompareOptions()
    try expect(options.text("<i>One</i>\n<i>Two</i>") == options.text("<i>One\nTwo</i>"), "Equivalent full-cue italics compare equally without ignoring all italics")
    try expect(options.text("One–two…") == options.text("One-two..."), "Default comparison treats dashes and ellipses as equivalent")
    var literal = options; literal.ignoreDashes = false; literal.ignoreEllipsis = false
    try expect(literal.text("One–two…") != literal.text("One-two..."), "Punctuation filters can be turned off")
    let gaps = try SRTDocument("1\n00:00:01,000 --> 00:00:02,000\nOne\n\n 2\n\n\n2\n00:00:03,000 --> 00:00:04,000\n\nThree\n\n00:00:05,000 --> 00:00:06,000\nFour\n\n")
    try expect(gaps.cues.map(\.text) == ["One\n 2", "Three", "Four"], "A blank line inside a cue keeps the text after it: \(gaps.cues.map(\.text))")
    let joined = try SRTDocument("1\n00:00:01,000 --> 00:00:02,000\nOne\n1984\n2\n00:00:03,000 --> 00:00:04,000\nTwo\n00:00:05,000 --> 00:00:06,000\nThree\n")
    try expect(joined.cues.map(\.text) == ["One\n1984", "Two", "Three"], "Cues without a blank line between them stay separate: \(joined.cues.map(\.text))")
    for bad in ["{123}{456}Not SRT", "Ordinary text", "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n2\n0:0:3 --> 0:0:4\nMalformed", "1\n٠٠:٠٠:٠١,٠٠٠ --> ٠٠:٠٠:٠٢,٠٠٠\nUnsupported digits", "1\n00:90:00,000 --> 00:91:00,000\nInvalid", "1\n00:00:02,000 --> 00:00:01,000\nBackwards"] {
        do { _ = try SRTDocument(bad); throw DoviRemuxerError("Accepted invalid SRT") }
        catch let failure as DoviRemuxerError { try expect(failure.message != "Accepted invalid SRT", "Invalid input has format diagnostics") }
    }
    let text = "1\n00:00:01,000 --> 00:00:02,000\nZażółć gęślą jaźń\n"
    for encoding in [SubtitleEncoding.utf8, .utf16LE, .utf16BE, .utf32LE, .utf32BE, .windows1250, .latin2] {
        var data = text.data(using: encoding.encoding)!
        let boms: [SubtitleEncoding: [UInt8]] = [.utf8: [0xef, 0xbb, 0xbf], .utf16LE: [0xff, 0xfe], .utf16BE: [0xfe, 0xff], .utf32LE: [0xff, 0xfe, 0, 0], .utf32BE: [0, 0, 0xfe, 0xff]]
        try expect(try SubtitleEncoding.decode(data).text == text, "Auto recognizes \(encoding.title) without a BOM")
        if let bom = boms[encoding] { data = Data(bom) + data }
        try expect(try SubtitleEncoding.decode(data, as: encoding).text == text, "Manual encoding imports Unicode and Polish legacy text without replacement")
        if boms[encoding] != nil { try expect(try SubtitleEncoding.decode(data).text == text, "Unicode BOM detection precedes UTF-8 / legacy guesses") }
    }
    do { _ = try SubtitleEncoding.decode(Data([0xff]), as: .utf8); throw DoviRemuxerError("Lossy UTF-8 accepted") }
    catch let error as DoviRemuxerError { try expect(error.message != "Lossy UTF-8 accepted", "Invalid bytes never become replacement characters") }
    let damaged = "1\n00:00:01,000 --> 00:00:02,000\nCaf\u{fffd}\n"
    try expect(try SubtitleEncoding.decode(Data(damaged.utf8)).text == damaged, "UTF-8 keeps a replacement character that the file already contains")
    try expect(try SRTDocument(text.replacingOccurrences(of: "\n", with: "\r\r\n")) == SRTDocument(text), "Doubled carriage returns do not separate a cue from its timestamp")
    let a = SubtitleFingerprint(cues: original.cues)
    var same = original.cues; same[0].text = "First…\nSecond"; same[0].start = 9999
    try expect(a.similarity(to: SubtitleFingerprint(cues: same)) == 1, "Grouping ignores times, tags and line layout")
    try expect(a.similarity(to: SubtitleFingerprint(cues: [SRTCue(id: 0, start: 0, end: 1000, text: "Completely different dialogue")])) < 0.8, "Unrelated subtitle texts do not share a group")
    let difference = try SubtitleDifference(left: [SRTCue(id: 0, start: 100, end: 200, text: "One\nTwo"), SRTCue(id: 1, start: 300, end: 400, text: "Last")],
        right: [SRTCue(id: 0, start: 100, end: 200, text: "New\nFirst\nLines"), SRTCue(id: 1, start: 300, end: 400, text: "Last")], options: SubtitleCompareOptions())
    try expect(difference.removed == 2 && difference.added == 3 && difference.rows.last?.different == false,
        "Counts describe changed text lines, while cue identity and the unchanged following cue remain aligned")
    let filtered = try SubtitleDifference(left: [SRTCue(id: 0, start: 0, end: 100, text: "<i>Same old word</i>")],
        right: [SRTCue(id: 0, start: 0, end: 100, text: "Same new word")], options: {
            var value = SubtitleCompareOptions(); value.ignoreItalics = true; return value
        }())
    let highlighted = filtered.rows[0].leftChanges.map { ("<i>Same old word</i>" as NSString).substring(with: $0) }.joined()
    try expect(highlighted == "old", "Ignored tags do not shift inline highlights into the wrong source characters")
    options.ignoreItalics = true
    for (left, right, expected) in [("Hello–", "Hello!", "–"), ("Hello…", "Hello!", "…"), ("… Hi…", "! Hi!", "……"),
                                   ("<i>–</i>Hi", "<i>!</i>Hi", "–"), ("<i>…</i>Hi", "<i>!</i>Hi", "…"),
                                   ("–---", "---!", "-"), ("😀…", "😀!", "…")] {
        let difference = try SubtitleDifference(left: [SRTCue(id: 0, start: 0, end: 100, text: left)],
            right: [SRTCue(id: 0, start: 0, end: 100, text: right)], options: options)
        let highlighted = difference.rows[0].leftChanges.map { (left as NSString).substring(with: $0) }.joined()
        try expect(highlighted == expected, "Normalized punctuation keeps its original source highlight, including expanded ellipses")
        let equal = try SubtitleDifference(left: [SRTCue(id: 0, start: 0, end: 100, text: left)],
            right: [SRTCue(id: 0, start: 0, end: 100, text: options.text(left))], options: options)
        try expect(equal.rows.allSatisfy { !$0.different && $0.leftChanges.isEmpty && $0.rightChanges.isEmpty },
                   "Equivalent normalized punctuation stays unhighlighted")
    }
    let markup = try SubtitleDifference(left: [SRTCue(id: 0, start: 0, end: 100, text: "<i>i</i>Hi")],
        right: [SRTCue(id: 0, start: 0, end: 100, text: "<i>!</i>Hi")], options: options)
    try expect(markup.rows[0].leftChanges == [NSRange(location: 3, length: 1)],
               "An ignored tag's letter cannot be highlighted instead of an identical visible letter")
    var unchangedFormatting = SubtitleNormalization()
    unchangedFormatting.ellipsis = .off; unchangedFormatting.italics = .off
    var ignoringPunctuation = SubtitleCompareOptions()
    ignoringPunctuation.ignoreDashes = true; ignoringPunctuation.ignoreEllipsis = true
    let edits = try SubtitleDifference(edited: [
        SRTCue(id: 12, start: 100, end: 200, text: "<i>One–two…\nThree</i>"),
        SRTCue(id: 17, start: 200, end: 400, text: "{\\an8}New wording"),
        SRTCue(id: 21, start: 400, end: 600, text: ""),
        SRTCue(id: 22, start: 600, end: 900, text: "Last"),
    ], originalText: [12: "<i>One-two...</i>\n<i>Three</i>", 17: "Old text", 21: "Deleted text"],
       normalization: unchangedFormatting, options: ignoringPunctuation)
    try expect(edits.rows.map(\.different) == [false, true, true, false] && edits.added == 1 && edits.removed == 2,
               "Show edits counts content and placement changes, including empty cues, and ignores equivalent punctuation and italics")
    try expect(edits.rows.map { $0.right?.id } == [12, 17, 21, 22] && edits.rows.map { $0.right?.timeLabel } == edits.rows.map { $0.left?.timeLabel },
               "Replaced and cleared cues retain their IDs and share the current timestamps")
    let dash = [SRTCue(id: 3, start: 0, end: 100, text: "One–two")]
    var exact = SubtitleCompareOptions(); exact.ignoreDashes = false
    let strict = try SubtitleDifference(edited: dash, originalText: [3: "One-two"], normalization: unchangedFormatting, options: exact)
    try expect(strict.rows[0].different, "Show edits reports a dash replacement when dashes are not ignored")
    let changedItalics = try SubtitleDifference(edited: [SRTCue(id: 2, start: 0, end: 100, text: "Plain")],
                                               originalText: [2: "<i>Plain</i>"], normalization: unchangedFormatting,
                                               options: SubtitleCompareOptions())
    try expect(changedItalics.rows[0].different && !changedItalics.rows[0].rightChanges.isEmpty, "Adding or removing visible italics still counts as an edit")
    try expect(try SRTDocument.frameRate("29.97") == 30_000.0 / 1_001.0, "Common fractional FPS presets use their exact rates")
    let edited = SRTDocument(cues: [SRTCue(id: 90, start: 0, end: 1000, text: "One\n\nTwo\n"), SRTCue(id: 91, start: 1000, end: 2000, text: "  ")])
    let cleaned = try edited.prepared(inputFPS: 24, targetFPS: 24, shift: 0, normalization: SubtitleNormalization())
    try expect(cleaned.cues.count == 1 && cleaned.srt == "1\n00:00:00,000 --> 00:00:01,000\nOne\nTwo\n", "Export removes editor-created empty lines/cues and reindexes without flattening text")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-settings-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var configuration = Configuration(); configuration.subtitleNormalization.ellipsis = .character; configuration.subtitleNormalization.italics = .line
    let settings = folder.appendingPathComponent("config.json")
    try #"{"wrap_text":true}"#.write(to: settings, atomically: true, encoding: .utf8)
    let defaults = try Configuration.load(from: settings)
    try expect(defaults.subtitleOffsetsFollowShift && defaults.subtitleComparison == SubtitleCompareOptions(),
               "Omitted settings retain subtitle shift and formatting defaults")
    try #"{"subtitle_comparison":{"ignore_italics":true}}"#.write(to: settings, atomically: true, encoding: .utf8)
    let partialConfiguration = try Configuration.load(from: settings)
    try expect(partialConfiguration.subtitleComparison.ignoreItalics && partialConfiguration.subtitleComparison.ignoreDashes,
               "Partial comparison settings use defaults for omitted toggles")
    configuration.subtitleComparison.ignoreItalics = true
    configuration.subtitleComparison.ignoreDashes = true
    configuration.subtitleOffsetsFollowShift = false
    try configuration.save(to: settings)
    let restored = try Configuration.load(from: settings)
    try expect(restored.subtitleNormalization == configuration.subtitleNormalization, "Global subtitle normalization preferences survive restart")
    try expect(restored.subtitleComparison == configuration.subtitleComparison, "Global Ignore defaults survive restart")
    try expect(!restored.subtitleOffsetsFollowShift, "A disabled subtitle offset preference survives restart")
    print("✓ Subtitle workshop rules passed.")
}
