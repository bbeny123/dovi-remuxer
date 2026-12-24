import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkTimingTags(root: URL) async throws {
        let anchor = SubtitleScrollAnchor<Int>()
        func updateVisible(_ ordered: [Int], requested: Int?) -> Bool {
            anchor.updateVisible(Set(ordered), first: ordered.first, requested: requested)
        }
        _ = updateVisible([1, 2, 3], requested: nil)
        anchor.beginNavigation(to: 10, visible: [1, 2, 3])
        try expect(!updateVisible([7, 8, 9], requested: 10)
                   && !updateVisible([9, 10, 11], requested: 10)
                   && !updateVisible([10, 11, 12], requested: 10),
                   "Changes during a programmed jump preserve the navigation cue")
        anchor.beginNavigation(to: 12, visible: [10, 11, 12])
        try expect(!updateVisible([11, 12, 13], requested: 12), "The newer jump settles with its destination visible")
        try expect(updateVisible([10, 11, 12], requested: 12),
                   "A new viewport top invalidates the last jump even if its cue is still visible")
        anchor.beginNavigation(to: 20, visible: [10, 11, 12])
        try expect(!updateVisible([18, 19, 20], requested: 20), "A jump clamped at the bottom preserves the cue")
        anchor.isAtBottom = true
        anchor.beginNavigation(to: 19, visible: [18, 19, 20])
        try expect(updateVisible([17, 18, 19], requested: 19),
                   "Scrolling after a stationary jump at the bottom resets the cue")

        let imageOrder = [8, 2, 5].enumerated().map { index, id in
            SRTCue(id: id, start: Int64(index * 1000), end: Int64(index * 1000 + 1), text: "\(id).png")
        }
        let images = SubtitleModel.TimingCues(cues: imageOrder, isText: false)
        let visible = Set([2, 5, 8])
        let first = images.firstVisibleIndex(in: visible).map { images.cues[$0].id }
        let imageAnchor = SubtitleScrollAnchor<Int>()
        _ = imageAnchor.updateVisible(visible, first: 8, requested: nil)
        imageAnchor.beginNavigation(to: 8, visible: visible)
        try expect(!imageAnchor.updateVisible(visible, first: first, requested: 8) && imageAnchor.id == 8,
                   "A visibility report preserves the top cue and navigation in display order even with unordered image IDs")

        let files = ["Tag target.srt", "Tag reference.srt"].map { root.appendingPathComponent($0) }
        let left = ["First", "{\\an8}<I>Cue</I> 1 <i>tail</i>", "{\\an8}Cue 2", "<i>Cue 3</i>"]
        let right = ["First", "{/an8}Cue 1", "Cue 2", "Cue 3"]
        let tail = (4..<16).map { "Cue \($0)" }
        for (file, lines) in zip(files, [left, right]) {
            let srt = (lines + tail).enumerated().map { id, text in
                let start = Int64(id * 2000)
                return "\(id + 1)\n\(SRTDocument.timestamp(start)) --> \(SRTDocument.timestamp(start + 1000))\n\(text)\n"
            }.joined(separator: "\n")
            try srt.write(to: file, atomically: true, encoding: .utf8)
        }
        let model = SubtitleModel()
        _ = model.acceptDrop(files, session: SourceSession())
        try await waitUntil { !model.anyLoading && !model.busy && model.reference != nil && model.difference != nil }
        let hosting = NSHostingView(rootView: AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance())))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await waitUntil { window.isKeyWindow && model.visibleTargetCues.contains(3) && model.visibleReferenceCues.contains(3) }

        let italics = "Highlight <i> in Target", placement = "Highlight an8 in Reference"
        try expect(model.timingCues(on: .target).italicsCount == 2 && model.timingCues(on: .reference).topCount == 1,
                   "The counts include each matching cue once, even with multiple tag pairs")
        func highlightedTags(in source: SubtitleSource?) -> [String] {
            guard let editor = subtitleEditors(hosting).first(where: { $0.source === source && $0.cueID == 1 }),
                  let storage = editor.textStorage else { return [] }
            var highlighted: [String] = []
            storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if value as? NSColor == .systemBlue { highlighted.append((storage.string as NSString).substring(with: range)) }
            }
            return highlighted
        }
        try await pressControl(italics, in: window, role: .button)
        try await waitUntil { highlightedTags(in: model.target) == ["<I>", "</I>", "<i>", "</i>"] }
        try expect(highlightedTags(in: model.reference).isEmpty, "Highlighting italics affects only the target column")
        try await pressControl(placement, in: window, role: .button)
        try await waitUntil { highlightedTags(in: model.reference) == ["{/an8}"] }
        try await pressControl(italics, in: window, role: .button)
        try await waitUntil { highlightedTags(in: model.target).isEmpty && highlightedTags(in: model.reference) == ["{/an8}"] }
        let target = model.target!, reference = model.reference!
        hosting.rootView = AnyView(Color.clear)
        try await waitUntil { model.visibleTargetCues.isEmpty && model.visibleReferenceCues.isEmpty }
        model.select(target)
        try await waitUntil { !model.busy && model.reference == nil }
        model.select(reference)
        try await waitUntil { !model.busy && model.reference === reference }
        hosting.rootView = AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance()))
        try await waitUntil { highlightedTags(in: model.target).isEmpty && highlightedTags(in: reference) == ["{/an8}"] }

        for (action, cue) in [("Next", 1), ("Next", 2), ("Previous", 1), ("Previous", 2)] {
            try await pressControl("\(action) an8 in Target", in: window, role: .button)
            try await waitUntil { model.targetScrollCue == cue }
        }
        try await waitUntil { (model.visibleTargetCues.min() ?? 0) > 0 && model.visibleTargetCues.contains(2) }
        guard let targetScroll = subtitleScrollViews(hosting).filter({ !$0.hasHorizontalScroller })
            .min(by: { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }) else {
            throw DoviRemuxerError("Missing target scroll view")
        }
        // A user scroll releases SwiftUI's position; moving the clip view directly would be reverted to the last jump.
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 2_000, wheel2: 0, wheel3: 0),
              let wheel = NSEvent(cgEvent: cg) else { throw DoviRemuxerError("Cannot create a native wheel event") }
        targetScroll.scrollWheel(with: wheel)
        try await waitUntil { model.visibleTargetCues.min() == 0 && model.targetScrollCue == nil }
        try await pressControl("Next an8 in Target", in: window, role: .button)
        try await waitUntil { model.targetScrollCue == 1 }
        model.setOffset("-4000", for: reference)
        try await waitUntil { !model.busy && model.timingCues(on: .reference).topCount == 0 }
        print("✓ Timing highlights tags independently, counts matching cues, and navigates one tagged cue at a time.")
    }

    @MainActor static func checkSubtitleViewport(root: URL, interactive: Bool = false) async throws {
        if interactive { try await checkTimingTags(root: root) }
        try await checkSubtitleDiffWidth(root: root)
        try await checkShortFilteredComparison(root: root)
        try await checkUnwrappedCaret(root: root)
        let files = ["Viewport target.srt", "Viewport reference.srt"].map { root.appendingPathComponent($0) }
        for (index, file) in files.enumerated() {
            let text = (0..<1600).map { id in
                let extraLines = id < 600 ? "" : String(repeating: "\nMore text", count: id % 4)
                let line = index == 0 && id == 45 ? "<i>Cue \(id)</i>" : "Cue \(id)"
                return "\(id + 1)\n\(SRTDocument.timestamp(Int64(id * 3000))) --> \(SRTDocument.timestamp(Int64(id * 3000 + 2000)))\n{\\an8}\(line)\(extraLines)\n"
            }.joined(separator: "\n")
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        var configuration = Configuration()
        configuration.subtitleComparison.ignoreItalics = true
        let model = SubtitleModel(configuration: configuration), session = SourceSession()
        try expect(model.options.ignoreItalics, "The subtitle session starts with the configured Ignore defaults")
        model.options.ignoreItalics = false
        try expect(SubtitleModel(configuration: configuration).options.ignoreItalics, "Session toggles leave defaults in place for the next launch")
        try expect(model.acceptDrop(files, session: session), "Viewport accepts real subtitle sources")
        try await waitUntil { !model.anyLoading && !model.busy && model.difference != nil }
        let hosting = NSHostingView(rootView: AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance())))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.close() }
        try await waitUntil { !model.visibleTargetCues.isEmpty && !model.visibleReferenceCues.isEmpty }
        func verticalScrolls() -> [NSScrollView] {
            subtitleScrollViews(hosting).filter { !$0.hasHorizontalScroller }
                .sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }
        }
        func firstVisibleCue(for source: SubtitleSource?) -> Int? {
            subtitleEditors(hosting).filter { $0.source === source && !$0.visibleRect.isEmpty }.map(\.cueID).min()
        }
        hosting.layoutSubtreeIfNeeded()
        let timing = verticalScrolls()
        try expect(timing.count == 2, "Timing opens two independent vertical scroll areas")
        timing[0].contentView.scroll(to: NSPoint(x: 0, y: 21_137))
        timing[1].contentView.scroll(to: NSPoint(x: 0, y: 42_868))
        try await waitUntil { (firstVisibleCue(for: model.target) ?? 0) > 100 && (model.visibleReferenceCues.min() ?? 0) > 600 }
        let targetCue = firstVisibleCue(for: model.target)!
        let referenceCue = model.visibleReferenceCues.min()!
        let comparePreferences = TextDisplayPreferences()
        func showCompare() {
            hosting.rootView = AnyView(SubtitleDiffView(model: model, difference: model.difference!,
                                                       preferences: comparePreferences, appearance: DiffAppearance()) { EmptyView() })
        }
        showCompare()
        try await waitUntil { model.visibleTargetCues.isEmpty && model.visibleReferenceCues.isEmpty }
        try await waitUntil { verticalScrolls().count == 1 && firstVisibleCue(for: model.target) == 0 }
        verticalScrolls()[0].contentView.scroll(to: NSPoint(x: 0, y: 28_635))
        try await waitUntil { (firstVisibleCue(for: model.target) ?? 0) > 100 }
        let comparisonCue = firstVisibleCue(for: model.target)!
        hosting.rootView = AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance()))
        try await waitUntil { firstVisibleCue(for: model.target) == targetCue && model.visibleReferenceCues.min() == referenceCue }
        model.navigate(1, tag: .top, from: .reference)
        try expect(model.referenceScrollCue == referenceCue + 1, "Next tag starts from the restored first visible cue")
        showCompare()
        try await waitUntil { verticalScrolls().count == 1 && firstVisibleCue(for: model.target) == comparisonCue }
        print("✓ Compare and both Timing columns return to their visible cues on long variable-height lists.")

        guard interactive else { return }
        window.setContentSize(NSSize(width: 488, height: 340))
        hosting.rootView = AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance()))
        func button(_ title: String) -> NSObject? { windowControl(window, title: title, role: .button) }
        func enabled(_ title: String) -> Bool? { button(title).flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } }
        try await waitUntil { enabled("Next <i> in Target") == true && enabled("Next <i> in Reference") == false }
        try expect(enabled("Previous <i> in Reference") == false && enabled("Next an8 in Reference") == true &&
                   enabled("Align target") == false && enabled("Align reference") == false,
                   "Each Timing toolbar disables missing tags and aligns only with two selected timestamps")
        let leftTag = controlFrame(button("Next an8 in Target")!)
        let rightTag = controlFrame(button("Next an8 in Reference")!)
        let leftCopy = controlFrame(button("Copy target text")!)
        let rightCopy = controlFrame(button("Copy reference text")!)
        try expect(leftTag.maxX < rightTag.minX && abs(leftTag.midY - rightTag.midY) < 1 &&
                   abs((leftTag.maxX - leftCopy.maxX) - (rightTag.maxX - rightCopy.maxX)) < 1 &&
                   leftTag.minY > leftCopy.maxY && rightTag.minY > rightCopy.maxY,
                   "Both Timing toolbars use the same end inset and sit above their own headers at the narrow width")
        try await pressControl("Next <i> in Target", in: window, role: .button)
        try await waitUntil { model.visibleTargetCues.contains(45) && model.visibleReferenceCues.contains(45) }
        try expect(model.targetScrollCue == 45 && model.referenceScrollCue == 44,
                   "The Target toolbar finds a tag on the left and follows its time on the right")
        try await pressControl("Copy target text", in: window, role: .button)
        try expect(NSPasteboard.general.string(forType: .string) == model.left.map(\.text).joined(separator: "\n\n"),
                   "Copy in the Target header copies only that side's prepared text")
        try await pressControl("Copy reference text", in: window, role: .button)
        try expect(NSPasteboard.general.string(forType: .string) == model.right.map(\.text).joined(separator: "\n\n"),
                   "Copy in the Reference header copies the other side")
        let target = model.target!, reference = model.reference!
        model.setAnchor(model.left[0], source: target); model.setAnchor(model.right[1], source: reference)
        try await pressControl("Align reference", in: window, role: .button)
        try await waitUntil { !model.busy && model.offset(for: reference) == "-3000" }
        hosting.rootView = AnyView(Color.clear)
        model.select(target)
        try await waitUntil { !model.busy && model.visibleTargetCues.isEmpty }
        hosting.rootView = AnyView(SubtitleTimingView(model: model, appearance: DiffAppearance()))
        try await waitUntil { model.visibleTargetCues.contains(0) && button("Next an8 in Reference") == nil }
        try await pressControl("Next <i> in Target", in: window, role: .button)
        try await waitUntil { model.visibleTargetCues.contains(45) }
        print("✓ Timing aligns and copies from each header and navigates both paired and solo sources at narrow width.")
    }

    @MainActor private static func checkSubtitleDiffWidth(root: URL) async throws {
        let file = root.appendingPathComponent("Wide subtitle.srt")
        let latin = String(repeating: "W", count: 60)
        try "1\n00:00:01,000 --> 00:00:02,000\n\(latin)\n\(String(repeating: "界", count: 50))\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let model = SubtitleModel(), preferences = TextDisplayPreferences()
        preferences.wraps = false
        _ = model.acceptDrop([file], session: SourceSession())
        try await waitUntil { !model.anyLoading && !model.busy && model.difference != nil }
        var appearance = DiffAppearance()
        let host = NSHostingView(rootView: SubtitleDiffView(model: model, difference: model.difference!, preferences: preferences, appearance: appearance) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }

        func checkWidth(_ characters: Int) async throws {
            host.rootView = SubtitleDiffView(model: model, difference: model.difference!, preferences: preferences, appearance: appearance) { EmptyView() }
            let size = CGFloat(appearance.fontSize)
            let text = String(repeating: "界", count: characters)
            let expected = (text as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular)]).width
            try await waitUntil {
                host.layoutSubtreeIfNeeded()
                guard let editor = subtitleEditors(host).first, editor.font?.pointSize == size else { return false }
                return editor.bounds.width - 16 >= expected
            }
        }
        try await checkWidth(50)
        appearance.fontSize = 18
        try await checkWidth(50)
        model.target!.setText(latin + "\n" + String(repeating: "界", count: 100), cueID: 0)
        try await waitUntil { !model.busy && model.left.first?.text.hasSuffix(String(repeating: "界", count: 100)) == true }
        try await checkWidth(100)
        print("✓ Subtitle no-wrap width fits native fallback glyphs and updates after font/text changes.")
    }

    @MainActor private static func checkShortFilteredComparison(root: URL) async throws {
        let files = ["Short comparison target.srt", "Short comparison reference.srt"].map { root.appendingPathComponent($0) }
        let changedCue = 12
        let common = (0..<changedCue).map { cue in
            "\(cue + 1)\n\(SRTDocument.timestamp(Int64(cue * 3000))) --> \(SRTDocument.timestamp(Int64(cue * 3000 + 2000)))\nSame cue \(cue)\n\n"
        }.joined()
        let different = "\(changedCue + 1)\n00:00:40,000 --> 00:00:41,000\n"
        try (common + different + String(repeating: "Wide ", count: 32) + "\n").write(to: files[0], atomically: true, encoding: .utf8)
        try (common + different + String(repeating: "Changed ", count: 12) + "\n").write(to: files[1], atomically: true, encoding: .utf8)
        let model = SubtitleModel(), preferences = TextDisplayPreferences()
        preferences.onlyDifferences = true
        preferences.wraps = false
        _ = model.acceptDrop(files, session: SourceSession())
        try await waitUntil { !model.anyLoading && !model.busy && model.reference != nil && model.difference != nil }
        let host = NSHostingView(rootView: SubtitleDiffView(model: model, difference: model.difference!, preferences: preferences, appearance: DiffAppearance()) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return subtitleScrollView(host)?.documentView != nil && subtitleEditors(host).contains { $0.cueID == changedCue }
        }
        let clip = subtitleScrollView(host)!.contentView
        let editor = subtitleEditors(host).first { $0.cueID == changedCue }!
        let topGap = clip.convert(clip.bounds, to: nil).maxY - editor.convert(editor.bounds, to: nil).maxY
        try expect(topGap >= 0 && topGap < 40, "Short filtered subtitles start at the top with Wrap off, gap: \(topGap)")

        func horizontalScrolls(_ view: NSView) -> [NSScrollView] { subtitleScrollViews(view).filter(\.hasHorizontalScroller) }
        func editors() -> [SubtitleTextView] {
            [model.target, model.reference].compactMap { source in
                subtitleEditors(host).first { $0.source === source && $0.cueID == changedCue }
            }
        }
        func editorOrigins() -> [CGFloat] { editors().map { $0.convert(.zero, to: nil).x } }
        let bars = horizontalScrolls(host).sorted { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }
        let start = editorOrigins()
        try expect(bars.count == 2 && start.count == 2 && abs(start[1] - start[0] - 290.5) < 2,
                   "Both overflowing subtitles scroll horizontally in fixed half-width columns, origins: \(start)")
        let right = editors()[1]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await waitUntil { window.isKeyWindow }
        let rightFrame = right.convert(right.bounds, to: nil)
        click(window, at: NSPoint(x: rightFrame.minX + 16, y: rightFrame.midY))
        try expect(window.firstResponder === right, "The overflowing left editor does not intercept clicks in the right column")

        for side in bars.indices {
            let before = editorOrigins()
            bars[side].contentView.scroll(to: NSPoint(x: 80, y: 0))
            try await waitUntil {
                host.layoutSubtreeIfNeeded()
                let origins = editorOrigins()
                return origins.count == 2 && abs(origins[side] - before[side] + 80) < 1
                    && abs(origins[1 - side] - before[1 - side]) < 1
            }
        }
        window.setContentSize(NSSize(width: 1780, height: 420))
        try await waitUntil { host.layoutSubtreeIfNeeded(); return horizontalScrolls(host).count == 1 }
        window.setContentSize(NSSize(width: 580, height: 420))
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return horizontalScrolls(host).count == 2 && editorOrigins().last == start.last
        }
        preferences.wraps = true
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return horizontalScrolls(host).isEmpty && editorOrigins() == start
        }
        func titleOrigins() -> [CGFloat] {
            files.compactMap { file in controlElement(host, title: file.lastPathComponent).map { controlFrame($0).minX } }
        }
        let filteredTitles = titleOrigins()
        preferences.onlyDifferences = false
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return (subtitleScrollView(host)?.documentView?.frame.height ?? 0) > clip.bounds.height
        }
        try expect(filteredTitles.count == 2 && titleOrigins() == filteredTitles,
                   "A vertical scrollbar leaves both subtitle titles in their original positions")
        try await waitUntil { (subtitleScrollView(host)?.frame.width ?? .infinity) <= host.bounds.width + 0.5 }
        print("✓ Unwrapped subtitle columns have independent horizontal positions, fixed alignment and no bars when wrapped.")
    }

    @MainActor static func checkSubtitleDiffNavigation(root: URL) async throws {
        let changed = Array(stride(from: 2, through: 98, by: 6))
        let files = ["Diff target.srt", "Diff reference.srt"].map { root.appendingPathComponent($0) }
        for (side, file) in files.enumerated() {
            let text = (0..<100).map { id in
                let cue = side == 1 && changed.contains(id) ? "Changed cue \(id)" : "Cue \(id)"
                return "\(id + 1)\n\(SRTDocument.timestamp(Int64(id * 3000))) --> \(SRTDocument.timestamp(Int64(id * 3000 + 2000)))\n\(cue)\n"
            }.joined(separator: "\n")
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        for filtered in [false, true] {
            let model = SubtitleModel()
            _ = model.acceptDrop(files, session: SourceSession())
            try await waitUntil { !model.anyLoading && !model.busy && model.difference != nil }
            try expect(model.reference != nil && model.difference!.rows.filter(\.different).count == changed.count,
                       "Subtitle navigation has a paired comparison with isolated changed blocks")
            let preferences = TextDisplayPreferences(); preferences.onlyDifferences = filtered
            let host = NSHostingView(rootView: SubtitleDiffView(model: model, difference: model.difference!, preferences: preferences, appearance: DiffAppearance()) { EmptyView() })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            defer { window.close() }
            try await waitUntil { host.layoutSubtreeIfNeeded(); return subtitleScrollView(host)?.documentView != nil && !subtitleEditors(host).isEmpty }
            let scroll = subtitleScrollView(host)!
            try await waitUntil { NSApp.isActive && window.isKeyWindow && controlElement(host, title: "Next change", role: .button) != nil }
            func press(_ forward: Bool) async throws {
                try await pressControl(forward ? "Next change" : "Previous change", in: window)
                // Allow the native scroll transaction to settle, including a clamped/no-op jump.
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
            }
            func showsCue(_ id: Int) -> Bool {
                subtitleEditors(host).contains { $0.cueID == id && !$0.visibleRect.isEmpty }
            }
            func atEnd() -> Bool {
                let bottom = scroll.documentView!.bounds.height - scroll.contentView.bounds.height
                return bottom > 100 && abs(scroll.contentView.bounds.minY - bottom) < 2
            }
            for id in filtered ? Array(changed.dropFirst()) : changed {
                try await press(true)
                try await waitUntil { showsCue(id) }
            }
            try await waitUntil { atEnd() }
            try await press(true)
            try await waitUntil { showsCue(changed[0]) && !showsCue(changed.last!) }
            try await press(false)
            // Lazy rows remeasure after wrapping, so the bottom can have a new pixel offset.
            try await waitUntil { showsCue(changed.last!) && atEnd() }
        }
        print("✓ Subtitle change navigation wraps at a clamped end, also with differences only.")
    }

    @MainActor private static func checkUnwrappedCaret(root: URL) async throws {
        let files = ["Caret target.srt", "Caret reference.srt"].map { root.appendingPathComponent($0) }
        for (index, file) in files.enumerated() {
            try "1\n00:00:01,000 --> 00:00:02,000\nSubtitle \(index)\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let model = SubtitleModel(), preferences = TextDisplayPreferences()
        preferences.wraps = false
        _ = model.acceptDrop(files, session: SourceSession())
        try await waitUntil { !model.anyLoading && !model.busy && model.reference != nil && model.difference != nil }
        let host = NSHostingView(rootView: SubtitleDiffView(model: model, difference: model.difference!, preferences: preferences, appearance: DiffAppearance()) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return subtitleEditors(host).count == 2 && window.isKeyWindow
        }
        let left = subtitleEditors(host).first { $0.source === model.target }!
        let right = subtitleEditors(host).first { $0.source === model.reference }!
        let leftX = left.convert(.zero, to: nil).x, rightX = right.convert(.zero, to: nil).x
        window.makeFirstResponder(right)
        right.moveToEndOfLine(nil)
        let appended = String(repeating: "W", count: 100)
        right.insertText(appended, replacementRange: right.selectedRange())
        try expect(right.string.hasSuffix(appended), "Text entry can extend a line beyond the original editor width")
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return right.convert(.zero, to: nil).x < rightX - 100
                && (subtitleScrollView(host, horizontal: true)?.contentView.bounds.minX ?? 0) > 100
        }
        let caret = right.firstRect(forCharacterRange: right.selectedRange(), actualRange: nil)
        let caretX = window.convertFromScreen(caret).minX
        try expect(caret.height > 0 && caretX >= rightX && caretX < host.bounds.width && left.convert(.zero, to: nil).x == leftX,
                   "The active column reveals a caret in extended text without shifting the other column")
        right.moveToBeginningOfLine(nil)
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return right.convert(.zero, to: nil).x == rightX
                && subtitleScrollView(host, horizontal: true)?.contentView.bounds.minX == 0
        }
        print("✓ Unwrapped subtitle editing follows the caret past the edge and updates the active column's scrollbar.")
    }

    @MainActor private static func subtitleScrollView(_ view: NSView, horizontal: Bool = false) -> NSScrollView? {
        subtitleScrollViews(view).first { $0.hasHorizontalScroller == horizontal }
    }

    @MainActor private static func subtitleScrollViews(_ view: NSView) -> [NSScrollView] {
        let descendants = view.subviews.flatMap(subtitleScrollViews)
        if let scroll = view as? NSScrollView { return [scroll] + descendants }
        return descendants
    }
}
