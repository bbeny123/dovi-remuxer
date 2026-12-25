import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func subtitleEditors(_ view: NSView) -> [SubtitleTextView] {
        (view as? SubtitleTextView).map { [$0] } ?? view.subviews.flatMap(subtitleEditors)
    }

    @MainActor static func checkSubtitles(_ model: SubtitleModel, context: RemuxModel, root: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        try await checkSubtitleViewport(root: root)
        try await checkSubtitleDiffNavigation(root: root)
        try await checkSubtitleEdits(root: root)
        try await checkSubtitleDrops(context: context, root: root)
        try await checkSubtitleAlignment(context: context, root: root)
        try await checkSubtitleTags(context: context, root: root)
        try await checkSubtitleEncoding(context: context, root: root)
        try await checkSubtitleRecovery(context: context, root: root)
        try await checkLargeSubtitles(context: context, root: root)
        let options = model.options
        model.options.ignoreDashes = false; model.options.ignoreEllipsis = false
        defer { model.options = options }
        let a = root.appendingPathComponent("reference.srt"), b = root.appendingPathComponent("translated.txt"), c = root.appendingPathComponent("related.srt")
        let first = "7\n00:00:01,000 --> 00:00:02,000\n<i>Żółw</i>\n\n8\n00:00:04,000 --> 00:00:05,000\n{\\an8}Two\nlines\n\n"
        let second = "9\n00:00:03,000 --> 00:00:04,000\n{\\an8}Żółw\n\n10\n00:00:06,000 --> 00:00:07,000\nTwo\nlines\n\n"
        try first.write(to: a, atomically: true, encoding: .utf8)
        try second.write(to: b, atomically: true, encoding: .utf8)
        try first.replacingOccurrences(of: "00:00:01,000", with: "00:00:01,010").write(to: c, atomically: true, encoding: .utf8)
        try await select(.subtitles, window: window, navigation: navigation)
        let pair = context.session.inputs
        try expect(model.acceptDrop([a, b], session: context.session) && model.inputs == [a, b] && context.session.inputs == pair,
                   "SRT/TXT drops fill their own workspace without altering the media pair")
        try await waitUntil { !model.anyLoading && !model.busy && model.difference != nil }
        try expect(model.difference!.rows.contains(where: \.different), "Default comparison retains italics and placement differences")
        try await snapshot(window, name: "subtitles-workshop-compare")
        guard let originalTarget = model.target, let other = model.reference else { throw DoviRemuxerError("Missing subtitle pair") }
        try await pressControl("Ignore italics", in: window, role: .button)
        try await pressControl("Ignore placement tags", in: window, role: .button)
        try await waitUntil { !model.busy }
        try expect(model.options.ignoreItalics && model.options.ignorePosition && model.difference!.rows.allSatisfy { !$0.different },
                   "Ignoring markup changes only matching, preserving editable raw text")
        for title in ["Ignore hyphen and en dash differences", "Ignore ellipsis differences"] {
            try await pressControl(title, in: window, role: .button)
            try await waitUntil {
                windowControl(window, title: title, role: .button).flatMap { controlAttribute($0, "accessibilityValue") as? String } == "Enabled"
            }
            try await pressControl(title, in: window, role: .button)
        }
        func selectTimestamp(_ cue: SRTCue, source: SubtitleSource) async throws {
            try await pressControl("Select timestamp: \(source.url.lastPathComponent) · \(cue.timeLabel)", in: window, role: .button)
        }
        try await selectTimestamp(model.left[0], source: originalTarget)
        try await selectTimestamp(model.right[0], source: other)
        try await waitUntil { model.canAlign }
        let nextCue = model.left[1]
        try await selectTimestamp(nextCue, source: originalTarget)
        try await waitUntil { model.anchors[originalTarget.id] == nextCue.id }
        try await selectTimestamp(nextCue, source: originalTarget)
        try await waitUntil {
            !model.canAlign && ["Align target", "Align reference"].allSatisfy { title in
                windowControl(window, title: title, role: .button).flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false
            }
        }
        try expect(model.anchors[other.id] == model.right[0].id, "Deselecting a timestamp preserves the other column's selection")
        try await selectTimestamp(model.left[0], source: originalTarget)
        try await pressControl("Align reference", in: window, role: .button)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: other) == "-2000" && model.left[0].start == model.right[0].start, "Timestamp anchors calculate signed millisecond shift")
        try await pressControl("Target shift", in: window, role: .textField)
        // Let SwiftUI observe the new field focus before editing and dispatching the next click.
        try await Task.sleep(for: .milliseconds(50))
        guard let shiftEditor = window.firstResponder as? NSTextView, shiftEditor.isFieldEditor else {
            throw DoviRemuxerError("Missing target shift editor")
        }
        shiftEditor.insertText("250", replacementRange: NSRange(location: 0, length: shiftEditor.string.utf16.count))
        try expect(originalTarget.shift.isEmpty && model.offset(for: other) == "-2000", "Typing a target shift does not move saved offsets before commit")
        click(window, at: NSPoint(x: 5, y: 5), throughApplication: true)
        try await waitUntil { !model.busy && originalTarget.shift == "250" }
        try expect(model.offset(for: other) == "-1750" && model.left[0].start == model.right[0].start, "Leaving the Shift field moves both aligned previews together")
        model.setShift("", for: originalTarget)
        other.fps = "25"; model.targetFPS = "24"; model.refresh()
        try await waitUntil { !model.busy }
        try expect(model.right[0].start == 1125, "Input / target FPS conversion precedes the shift")
        other.fps = "23.976"; model.targetFPS = "23.976"; model.refresh()
        try await waitUntil { !model.busy }
        context.textDisplay.onlyDifferences = false
        try await waitUntil { window.contentView.map(subtitleEditors)?.contains(where: { $0.source === other && $0.cueID == 0 }) == true }
        guard let editor = subtitleEditors(window.contentView!).first(where: { $0.source === other && $0.cueID == 0 }) else { throw DoviRemuxerError("Missing native subtitle editor") }
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        other.undoManager.beginUndoGrouping()
        editor.insertText("\nEdited", replacementRange: editor.selectedRange())
        other.undoManager.endUndoGrouping()
        try await waitUntil { other.document?.cues[0].text.contains("Edited") == true && !model.busy }
        let edited = other.document!.cues[0].text
        try expect(editor.string == edited && editor.selectedRange().location == (edited as NSString).length, "Diff refresh preserves the native text buffer and caret")
        editor.undo(nil)
        try await waitUntil { other.document?.cues[0].text.contains("Edited") == false && !model.busy }
        editor.redo(nil)
        try await waitUntil { other.document?.cues[0].text == edited && !model.busy }
        editor.selectAll(nil); editor.copy(nil)
        try expect(NSPasteboard.general.string(forType: .string) == edited, "Native copy includes multiline cue text without indices / timestamps")
        func shortcut(_ key: String, _ flags: NSEvent.ModifierFlags = .control) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
        }
        try expect(editor.performKeyEquivalent(with: shortcut("z")), "Ctrl-Z is accepted by the native editor")
        try await waitUntil { other.document?.cues[0].text.contains("Edited") == false && !model.busy }
        _ = editor.performKeyEquivalent(with: shortcut("z", [.control, .shift]))
        try await waitUntil { other.document?.cues[0].text == edited && !model.busy }
        editor.selectAll(nil); _ = editor.performKeyEquivalent(with: shortcut("c"))
        try expect(NSPasteboard.general.string(forType: .string) == edited, "Ctrl-C copies native selected text")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("\nPasted", forType: .string)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        other.undoManager.beginUndoGrouping(); _ = window.performKeyEquivalent(with: shortcut("v")); other.undoManager.endUndoGrouping()
        try await waitUntil { other.document?.cues[0].text.hasSuffix("Pasted") == true && !model.busy }
        _ = editor.performKeyEquivalent(with: shortcut("z"))
        try await waitUntil { other.document?.cues[0].text == edited && !model.busy }
        model.setTarget(other); model.select(originalTarget)
        try await waitUntil { !model.busy }
        model.setAnchor(model.left[0], source: other); model.setAnchor(model.right[0], source: originalTarget)
        try await pressControl("Align target", in: window, role: .button)
        try await waitUntil { !model.busy }
        try expect(other.shift == "-2000" && model.left[0].start == model.right[0].start, "Align target updates only the target export shift")
        model.tab = .timing
        try await snapshot(window, name: "subtitles-workshop-timing")
        let italics = "Toggle italics in cue 2", placement = "Toggle top placement in cue 2"
        func isOn(_ title: String) -> Bool? {
            windowControl(window, title: title, role: .button)
                .flatMap { (controlAttribute($0, "accessibilityValue") as? String).map { $0 == "Enabled" } }
        }
        func toggleCueTag(_ title: String, expecting text: String) async throws {
            // The application event loop closes each click's undo group.
            try await pressControl(title, in: window, role: .button, throughApplication: true)
            try await waitUntil { !model.busy && other.document?.cues[1].text == text }
        }
        other.setText("{\\an7}<i>Two</i>\nlines", cueID: 1)
        try await waitUntil { !model.busy && isOn(italics) == false && isOn(placement) == false }
        try await toggleCueTag(italics, expecting: "{\\an7}<i>Two\nlines</i>")
        try await waitUntil { isOn(italics) == true && isOn(placement) == false }
        try await toggleCueTag(placement, expecting: "{\\an8}<i>Two\nlines</i>")
        try await waitUntil { isOn(italics) == true && isOn(placement) == true }
        try await toggleCueTag(italics, expecting: "{\\an8}Two\nlines")
        try await waitUntil { isOn(italics) == false && isOn(placement) == true }
        other.undoManager.undo()
        try await waitUntil { !model.busy && other.document?.cues[1].text == "{\\an8}<i>Two\nlines</i>" && isOn(italics) == true }
        try await toggleCueTag(placement, expecting: "<i>Two\nlines</i>")
        try await waitUntil { isOn(italics) == true && isOn(placement) == false }
        other.undoManager.undo()
        try await waitUntil { !model.busy && other.document?.cues[1].text == "{\\an8}<i>Two\nlines</i>" && isOn(placement) == true }
        try await select(.info, window: window, navigation: navigation)
        try await select(.subtitles, window: window, navigation: navigation)
        try expect(other.document!.cues[0].text == edited && other.shift == "-2000", "Edits and timing survive main-view navigation")
        other.undoManager.redo(); model.tab = .compare
        _ = model.acceptDrop([c], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        try await waitUntil { model.sources.first(where: { $0.url == c })?.group == originalTarget.group }
        try expect(model.sources.count == 3 && model.targetID == other.id, "A third source switches layout without changing the export target")
        try expect(windowControl(window, title: "Regroup", role: .button) == nil, "Grouping does not require a separate toolbar action")
        model.setGroup(3, source: other)
        try expect(other.group == 3, "Manual grouping remains available")
        model.targetFPS = "25"; model.setTarget(originalTarget)
        try await waitUntil { !model.busy }
        try expect(model.targetFPS == "25" && originalTarget.shift.isEmpty && other.shift == "-2000", "Changing target preserves each source shift and leaves output FPS independent")
        model.setTarget(other); model.select(originalTarget); model.targetFPS = "23.976"; model.refresh()
        try await waitUntil { !model.busy }
        let output = root.appendingPathComponent("edited-export.srt")
        try model.export(other, to: output)
        let exported = try Data(contentsOf: output)
        try expect(String(data: exported, encoding: .utf8)?.contains("Edited") == true, "SRT export includes session edits")
        let exportedDocument = try SRTDocument(String(decoding: exported, as: UTF8.self))
        try expect(exportedDocument.cues[0].start == 1000 && exportedDocument.cues[0].end == 2000, "Export uses the same prepared timestamps as the preview")
        try Data("Previous export".utf8).write(to: output)
        try model.export(other, to: output, replacingExisting: true)
        try expect(try Data(contentsOf: output) == exported, "An approved Save panel replacement writes the complete edited subtitle")
        let alias = root.appendingPathComponent("source-link.srt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: b)
        do { try model.export(other, to: alias, replacingExisting: true); throw DoviRemuxerError("Overwrote source alias") }
        catch { try expect(error.localizedDescription != "Overwrote source alias", "A Save panel replacement cannot target an alias of a source subtitle") }
        try expect(try String(contentsOf: b, encoding: .utf8) == second, "Editing and export leave original files unchanged")
        try await snapshot(window, name: "subtitles-workshop-many")
        let invalid = root.appendingPathComponent("not-srt.txt")
        try "{123}{456}Frame-based text".write(to: invalid, atomically: true, encoding: .utf8)
        _ = model.acceptDrop([invalid], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        try expect(model.selected?.failure?.contains("Not SRT") == true, "TXT content is inspected rather than treated as SRT by extension")
        if let source = model.selected { model.remove(source) }
        model.select(other)
        try await pressControl("Show edits", in: window, role: .button)
        try await waitUntil { !model.busy }
        try expect(model.reference == nil && model.difference?.rows.allSatisfy({ $0.right == nil }) == true,
                   "The target can be edited in one column with Show edits off even with multiple inputs")
        let imageFolder = root.appendingPathComponent("topsubs/Y-600")
        try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 24, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        memset(bitmap.bitmapData!, 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
        let png = bitmap.representation(using: .png, properties: [:])!
        let images = [1000, 4000, 8000].enumerated().map { index, time in TopsubsIndex.Image(id: index, file: "image-\(index).png", milliseconds: Int64(time)) }
        for image in images { try png.write(to: imageFolder.appendingPathComponent(image.file)) }
        try TopsubsIndex(source: "movie.mkv", images: images).data().write(to: imageFolder.appendingPathComponent(TopsubsIndex.filename))
        _ = model.acceptDrop([imageFolder.deletingLastPathComponent()], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy && model.reference?.isImages == true }
        try await waitUntil { !model.busy }
        try expect(model.tab == .timing && model.right.map(\.start) == [1000, 4000, 8000] && model.target === other,
            "An indexed TopSubs folder becomes the read-only right reference without replacing the target")
        let count = model.sources.count
        try expect(model.acceptDrop([imageFolder], session: context.session) && model.sources.count == count, "Re-dropping the package folder preserves one source regardless of URL directory hints")
        try expect(model.acceptDrop([imageFolder.appendingPathComponent(TopsubsIndex.filename)], session: context.session) && model.sources.count == count && model.reference?.isImages == true, "Dropping the TopSubs index selects the existing package without importing it twice")
        try expect(context.session.history.contains(where: { $0.url.path == imageFolder.path }), "TopSubs packages participate in the common source history")
        model.setTarget(model.reference!)
        try expect(model.target === other, "A TopSubs image reference cannot become the export target")
        try expect(!subtitleEditors(window.contentView!).contains { $0.source?.isImages == true }, "Image references never become editable text")
        try await snapshot(window, name: "subtitles-workshop-topsubs")
        context.textDisplay.wraps = true; context.textDisplay.onlyDifferences = false
        try await select(.remux, window: window, navigation: navigation)
        print("PASS: subtitle workshop import, independent FPS, anchor shifts, native multiline editing, Undo/Redo, grouping, preserved navigation, UTF-8 export and collision safety")
    }

    @MainActor private static func checkSubtitleTags(context: RemuxModel, root: URL) async throws {
        let tagsA = root.appendingPathComponent("tags-a.srt"), tagsB = root.appendingPathComponent("tags-b.srt")
        let tagText = (0..<80).map { index in
            let text = (10...60).contains(index) ? "{\\an8}Line \(index)" : ((70...71).contains(index) ? "<i>Line \(index)</i>" : "Line \(index)")
            return "\(index + 1)\n\(SRTDocument.timestamp(Int64(index * 1000))) --> \(SRTDocument.timestamp(Int64(index * 1000 + 900)))\n\(text)\n"
        }.joined(separator: "\n")
        try tagText.write(to: tagsA, atomically: true, encoding: .utf8); try tagText.write(to: tagsB, atomically: true, encoding: .utf8)
        let tags = SubtitleModel(); _ = tags.acceptDrop([tagsA, tagsB], session: context.session)
        try await waitUntil { !tags.anyLoading && !tags.busy && tags.difference != nil }
        tags.visibleReferenceCues = Set(10...14); tags.navigate(1, tag: .top, from: .reference)
        try expect(tags.referenceScrollCue == 11 && tags.targetScrollCue == 10, "Next advances to the next visible tag and preserves context in the other column")
        tags.navigate(1, tag: .top, from: .reference)
        try expect(tags.referenceScrollCue == 12, "Repeated next advances one cue even before the viewport updates")
        tags.navigate(-1, tag: .top, from: .reference)
        try expect(tags.referenceScrollCue == 11, "Previous returns to the preceding tag within the run")
        tags.clearScrollCue(on: .reference); tags.visibleReferenceCues = Set(10...14)
        tags.navigate(-1, tag: .top, from: .reference)
        try expect(tags.referenceScrollCue == 60, "Previous after manual scrolling starts from the first visible cue and wraps to the last match")
        tags.clearScrollCue(on: .reference)
        tags.visibleReferenceCues = Set(0...9); tags.navigate(1, tag: .italics, from: .reference)
        try expect(tags.referenceScrollCue == 70, "Italic navigation uses tagged reference cues")
        tags.setOffset("-20000", for: tags.reference!)
        try await waitUntil { !tags.busy }
        try expect(tags.right.count == 60, "Negative shifts clip only the prepared preview")
        tags.setOffset("0", for: tags.reference!)
        try await waitUntil { !tags.busy }
        try expect(tags.right.count == 80, "Returning to zero restores previously clipped cues")
        // Removing the target never rebases the remaining files' export shifts.
        let tagsC = root.appendingPathComponent("tags-c.srt"); try tagText.write(to: tagsC, atomically: true, encoding: .utf8)
        _ = tags.acceptDrop([tagsC], session: context.session)
        try await waitUntil { !tags.anyLoading && !tags.busy }
        let nextBase = tags.sources[1], lastSource = tags.sources[2]
        tags.setShift("-2000", for: nextBase); tags.setShift("1000", for: lastSource)
        tags.remove(tags.target!)
        try await waitUntil { !tags.busy }
        try expect(tags.target === nextBase && nextBase.shift == "-2000" && lastSource.shift == "1000", "Deleting the target preserves remaining sources' export shifts")
        tags.setShift("", for: lastSource)
        try tags.export(lastSource, to: root.appendingPathComponent("blank-shift.srt"))
    }

    @MainActor private static func checkSubtitleEncoding(context: RemuxModel, root: URL) async throws {
        let legacy = root.appendingPathComponent("legacy.srt"), model = SubtitleModel()
        try "1\n00:00:01,000 --> 00:00:02,000\nGęślą jaźń\n".data(using: SubtitleEncoding.windows1250.encoding)!.write(to: legacy)
        _ = model.acceptDrop([legacy], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        let source = model.sources[0]
        model.reloadEncoding(source, encoding: .latin2)
        try await waitUntil { !model.anyLoading && !model.busy }
        try expect(source.cues[0].text != "Gęślą jaźń", "A wrong manual encoding is applied as chosen")
        model.reloadEncoding(source, encoding: .windows1250)
        try await waitUntil { !model.anyLoading && !model.busy }
        try expect(source.cues[0].text == "Gęślą jaźń" && source.detectedEncoding == .windows1250, "Manual legacy encoding reload recovers accented text")
    }

    @MainActor private static func checkSubtitleRecovery(context: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("subtitle-recovery"), manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = "1\n00:00:01,000 --> 00:00:02,000\nText\n"
        let a = root.appendingPathComponent("First.srt"), b = root.appendingPathComponent("Second.srt"), notes = folder.appendingPathComponent("Notes.txt")
        for file in [a, b] { try text.write(to: file, atomically: true, encoding: .utf8) }
        let pair = SubtitleModel()
        _ = pair.acceptDrop([a, b], session: context.session, asTarget: true)
        try await waitUntil { !pair.anyLoading && !pair.busy }
        try expect(pair.target?.url == a && pair.reference?.url == b && pair.difference != nil, "Dropping a pair on the empty Target compares it")

        let model = SubtitleModel(), initialStatus = model.status
        try "Release notes".write(to: notes, atomically: true, encoding: .utf8)
        _ = model.acceptDrop([folder], session: context.session)
        try await waitUntil { !model.scanning && !model.anyLoading && !model.busy }
        try expect(model.sources[0].failure != nil && model.status == "Sources: 1", "An unreadable folder does not leave a searching status: \(model.status)")
        let source = model.sources[0]
        try text.write(to: notes, atomically: true, encoding: .utf8)
        _ = model.acceptDrop([notes], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        try expect(model.sources.count == 1 && model.sources[0] === source && source.isReady && source.failure == nil && model.target === source,
                   "Adding a failed subtitle again rereads it")
        model.remove(source)
        try expect(model.sources.isEmpty && model.status == initialStatus && model.error == nil, "Removing the last source resets the footer")
    }

    @MainActor private static func checkLargeSubtitles(context: RemuxModel, root: URL) async throws {
        // Check a live edit and its resulting comparison in a realistic collection.
        let model = SubtitleModel()
        let largeA = root.appendingPathComponent("large-a.srt"), largeB = root.appendingPathComponent("large-b.srt")
        let largeText = (0..<4000).map { "\($0 + 1)\n\(SRTDocument.timestamp(Int64($0 * 2000))) --> \(SRTDocument.timestamp(Int64($0 * 2000 + 1500)))\nSubtitle line \($0)\n" }.joined(separator: "\n")
        try largeText.write(to: largeA, atomically: true, encoding: .utf8); try largeText.write(to: largeB, atomically: true, encoding: .utf8)
        let largeStart = Date(); _ = model.acceptDrop([largeA, largeB], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy && model.left.count == 4000 }
        let largeSource = model.reference!
        largeSource.undoManager.beginUndoGrouping(); largeSource.setText("Changed first cue", cueID: 0); largeSource.undoManager.endUndoGrouping()
        try await waitUntil { !model.busy && model.difference?.added == 1 }
        try expect(model.left.count == 4000 && model.right.count == 4000, "A large comparison keeps all cue identities after editing")
        print("Subtitle GUI: 4000-cue import and live edit in \(String(format: "%.2f", Date().timeIntervalSince(largeStart)))s")
    }

    @MainActor private static func checkSubtitleDrops(context: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("subtitle-drop"), child = folder.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let a = child.appendingPathComponent("A.srt"), b = child.appendingPathComponent("B.txt")
        let text = "1\n00:00:01,000 --> 00:00:02,000\nText\n"
        try text.write(to: a, atomically: true, encoding: .utf8); try text.write(to: b, atomically: true, encoding: .utf8)
        let model = SubtitleModel(), oldRecursive = context.session.recursive, shared = context.session.inputs
        context.session.recursive = false
        defer { context.session.recursive = oldRecursive }
        try expect(model.acceptDrop([folder], session: context.session), "Subtitles accepts ordinary folders")
        try await waitUntil { !model.scanning && !model.anyLoading && !model.busy }
        try expect(context.session.recursive && model.target?.url == a && model.reference?.url == b && context.session.inputs == shared,
                   "Subtitle folder discovery enables global Subfolders and keeps subtitle sources private")
        let original = model.target!, other = model.reference!
        original.undoManager.beginUndoGrouping(); original.setText("Edited", cueID: 0); original.undoManager.endUndoGrouping()
        original.fps = "25"; model.setShift("100", for: original); model.setOffset("200", for: other)
        try expect(model.acceptDrop([b], session: context.session, asTarget: true), "Target field accepts an existing text")
        try expect(model.target === other && model.acceptDrop([a], session: context.session, asTarget: true), "Explicit drops change Target")
        try await waitUntil { !model.busy }
        try expect(model.target === original && original.document?.cues[0].text == "Edited" && original.fps == "25" && original.shift == "100" && model.offset(for: other) == "200" && original.undoManager.canUndo, "A → B → A preserves edits, Undo, FPS, shift and pair offset")
        try expect(model.acceptDrop([a], session: context.session) && model.sources.count == 2 && model.reference == nil, "Re-dropping the Target selects single preview without duplicating or rereading it")
        original.undoManager.undo()
        try expect(original.document?.cues[0].text == "Text", "Undo still works after Target changes and duplicate drops")
        print("PASS: isolated Subtitle folder imports, Target roles, duplicate drops and retained editing state")
    }

    @MainActor private static func checkSubtitleAlignment(context: RemuxModel, root: URL) async throws {
        let files = ["Target A", "Reference B", "Target C"].map { root.appendingPathComponent($0 + ".srt") }
        for (file, seconds) in zip(files, [10, 13, 14]) {
            try "1\n00:00:\(seconds),000 --> 00:00:\(seconds + 1),000\nText\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let model = SubtitleModel(); _ = model.acceptDrop(files, session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        let a = model.sources[0], b = model.sources[1], c = model.sources[2]
        model.select(b); model.setOffset("-3000", for: b)
        try await waitUntil { !model.busy }
        model.setShift("500", for: a)
        try await waitUntil { !model.busy }
        try expect(model.left[0].start == 10500 && model.right[0].start == 10500 && model.offset(for: b) == "-2500" && model.offset(for: c).isEmpty,
                   "A target shift moves the saved reference offset and leaves empty offsets empty")
        model.setOffset("0", for: c)
        model.setShift("-", for: a)
        try await waitUntil { !model.busy }
        try expect(model.error != nil && model.offset(for: c) == "0", "An invalid target shift leaves explicit zero offsets intact")
        try expect(model.left.first?.start == 10500, "A partly typed shift keeps the last preview")
        model.setShift("800", for: a)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-2200" && model.offset(for: c) == "300" && model.error == nil,
                   "Correcting a shift uses the last valid value and moves explicitly zero offsets for inactive references")
        let empty = root.appendingPathComponent("Nothing left.srt")
        model.setShift("-20000", for: a)
        do { try model.export(a, to: empty); throw DoviRemuxerError("Exported an empty SRT") }
        catch { try expect(error.localizedDescription.hasPrefix("No subtitles to export") && !FileManager.default.fileExists(atPath: empty.path),
                           "A shift that removes every cue does not save an empty file") }
        model.setShift("800", for: a)
        model.setShift(String(Int64.min), for: a)
        try expect(a.shift == "800" && model.offset(for: b) == "-2200" && model.offset(for: c) == "300" && model.error != nil,
                   "An out-of-range offset rejects the shift without partially moving the pair offsets")
        model.offsetsFollowShift = false
        model.setShift("500", for: a)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-2200" && model.offset(for: c) == "300", "Disabling the setting leaves every reference offset unchanged")
        model.offsetsFollowShift = true
        model.setAnchor(model.left[0], source: a); model.setAnchor(model.right[0], source: b)
        model.alignAnchors(.reference)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-2500" && a.shift == "500" && b.shift.isEmpty, "Align reference changes only the pair offset, accounting for target shift")
        model.setOffset("-4000", for: b); model.alignAnchors(.target)
        try await waitUntil { !model.busy }
        try expect(a.shift == "-1000" && model.left[0].start == 9000 && model.right[0].start == 9000 && model.offset(for: b) == "-4000", "Align target changes its export shift while preserving the reference offset")
        try expect(model.offset(for: c) == "-1200", "Other saved offsets still follow a shift from Align target")
        let output = root.appendingPathComponent("target-alignment-export.srt")
        try model.export(a, to: output)
        try expect(try SRTDocument(String(contentsOf: output, encoding: .utf8)).cues[0].start == 9000, "Export includes only the target shift, never the pair offset")
        model.select(c); model.setOffset("300", for: c)
        try await waitUntil { !model.busy }
        try expect(model.left[0].start == 9000 && model.right[0].start == 14300, "Switching references leaves the target timeline unchanged")
        model.select(b); model.setShift("2000", for: c); model.setTarget(c); model.setOffset("700", for: b)
        try await waitUntil { !model.busy }
        try expect(model.left[0].start == 16000 && model.right[0].start == 13700, "The same reference has an independent offset for another target")
        model.setTarget(a)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-4000" && a.shift == "-1000" && c.shift == "2000", "Returning to a target restores the pair offset without rebasing any export shifts")
        model.setTarget(b); model.select(a)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: a).isEmpty, "Reversing the pair does not borrow its forward offset")
        model.setTarget(a); model.select(b); a.fps = "25"; b.fps = "24"; model.targetFPS = "24"; model.setShift("500", for: a)
        model.alignAnchors(.reference)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-2083" && model.left[0].start == 10917 && model.right[0].start == 10917, "Anchor alignment converts FPS before adding the target shift")
        model.setOffset("1000", for: b); model.alignAnchors(.target)
        try await waitUntil { !model.busy }
        try expect(a.shift == "3583" && model.left[0].start == 14000 && model.right[0].start == 14000, "Target alignment accounts for converted times and the reference offset")
        model.setTarget(c)
        try expect(model.offset(for: b) == "700", "Changing another target shift leaves the saved offset for this pair unchanged")
        let pending = SubtitleModel(); _ = pending.acceptDrop([files[0], files[1]], session: context.session)
        pending.remove(pending.sources[0])
        try await waitUntil { !pending.anyLoading && !pending.busy }
        try expect(pending.target === pending.sources.first && pending.target?.document != nil && pending.selectedID == pending.targetID,
                   "Removing the target during import promotes the remaining SRT after it loads")
        print("PASS: independent Target shift/export and Reference pair offsets, both anchor actions, FPS conversion, target switching and import removal")
    }

    @MainActor static func checkClippedSubtitleAnchors(context: RemuxModel, root: URL) async throws {
        let target = root.appendingPathComponent("Clipped target.srt"), reference = root.appendingPathComponent("Clipped reference.srt")
        try "1\n00:00:00,500 --> 00:00:02,000\nTarget\n".write(to: target, atomically: true, encoding: .utf8)
        try "1\n00:00:05,000 --> 00:00:05,200\nReference\n".write(to: reference, atomically: true, encoding: .utf8)
        let model = SubtitleModel()
        _ = model.acceptDrop([target, reference], session: context.session)
        try await waitUntil { !model.anyLoading && !model.busy }
        let a = model.target!, b = model.reference!
        model.setShift("-1000", for: a)
        try await waitUntil { !model.busy }
        model.setAnchor(model.left[0], source: a); model.setAnchor(model.right[0], source: b)
        model.alignAnchors(.reference)
        try await waitUntil { !model.busy }
        try expect(model.offset(for: b) == "-5000" && model.left.first?.start == 0 && model.right.first?.start == 0,
                   "Reference alignment uses the visible clipped target time without dropping the selected cue")
        model.setOffset("-5100", for: b)
        try await waitUntil { !model.busy }
        model.alignAnchors(.target)
        try await waitUntil { !model.busy }
        try expect(a.shift == "-500" && model.left.first?.start == 0 && model.right.first?.start == 0,
                   "Target alignment uses the visible clipped reference time")
    }
}
