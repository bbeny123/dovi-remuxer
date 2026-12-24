import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkDiffScrolling() async throws {
        let countLabels = [9_999, 10_000, 10_999, 99_000, 99_001, 999_999].map(TextDifferenceFilter.compactCount)
        try expect(countLabels == ["9999", "10k", "10k", "99k", "99k+", "99k+"],
                   "Difference counts abbreviate large values and stop growing past 99,000")
        let report = (0..<120).map { "Field \($0): " + String(repeating: "wrapped text ", count: $0 % 7 + 1) }.joined(separator: "\n")
        let preferences = TextDisplayPreferences()
        let host = NSHostingView(rootView: TextDiffView(texts: [report, report], preferences: preferences).frame(width: 1050, height: 650))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(NSSize(width: 1050, height: 650)); window.orderBack(nil)
        defer { window.close() }
        func find(_ view: NSView) -> DiffColumnsView? {
            if let diff = view as? DiffColumnsView { return diff }
            return view.subviews.lazy.compactMap(find).first
        }
        try await waitUntil { find(host)?.textViews.first?.lines.count == 120 }
        host.layoutSubtreeIfNeeded(); host.display()
        guard var view = find(host) else { throw DoviRemuxerError("Missing hosted diff") }
        func headerImage() throws -> Data {
            host.display()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw DoviRemuxerError("Cannot render diff header") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let header = host.convert(NSRect(x: 0, y: -16, width: view.bounds.width, height: 16), from: view)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let crop = CGRect(x: header.minX * scale, y: (host.isFlipped ? header.minY : host.bounds.height - header.maxY) * scale,
                              width: header.width * scale, height: header.height * scale)
            guard let image = bitmap.cgImage?.cropping(to: crop),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw DoviRemuxerError("Cannot capture diff header") }
            return png
        }
        let header = try headerImage()
        for offset in [6.0, 10.0, 16.0] {
            view.scrollViews[0].contentView.scroll(to: NSPoint(x: 0, y: offset))
            let scrolled = try headerImage()
            try expect(header == scrolled, "Scrolling a partially visible line must not draw gutter numbers over the header (offset \(offset))")
        }
        view.scrollViews[0].contentView.scroll(to: .zero)
        print("PASS: partially scrolled gutter numbers remain clipped below the diff header")
        let widths = view.textViews.map { $0.textContainer!.containerSize.width }
        let rowTops = view.textViews[0].lines.map(\.rect.minY)
        for style in [NSScroller.Style.legacy, .overlay] {
            for scroll in view.scrollViews { scroll.scrollerStyle = style }
            for side in view.textViews.indices {
                window.makeFirstResponder(view.textViews[side])
                view.scrollViews[side].flashScrollers()
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -90, wheel2: 0, wheel3: 0),
                      let event = NSEvent(cgEvent: cg) else { throw DoviRemuxerError("Cannot create a native wheel event") }
                view.scrollViews[side].scrollWheel(with: event)
                host.display(); host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                try expect(view.textViews.map { $0.textContainer!.containerSize.width } == widths
                           && view.textViews[0].lines.map(\.rect.minY) == rowTops,
                           "Focus, wheel scrolling and scrollbar appearance must not rewrap the report")
                try checkRowAlignment(view)
                for (index, text) in view.textViews.enumerated() {
                    let origin = view.convert(text.textContainerOrigin, from: text)
                    try expect(abs(origin.x - (CGFloat(index) * view.bounds.width / 2 + 54)) < 0.1,
                               "Scrolling keeps the text outside its fixed line-number gutter")
                    let used = text.layoutManager!.usedRect(for: text.textContainer!).maxX
                    try expect(used + text.textContainerOrigin.x <= view.scrollViews[index].contentView.bounds.width + 0.1,
                               "Wrapped glyphs fit inside the viewport even when a scrollbar is visible")
                }
                let point = NSPoint(x: CGFloat(side) * view.bounds.width / 2 + 20, y: 30)
                let before = view.scrollViews[side].contentView.bounds.minY
                view.hitTest(view.convert(point, to: view.superview))?.scrollWheel(with: event)
                try expect(view.scrollViews[side].contentView.bounds.minY > before,
                           "Wheel scrolling also works over the fixed line-number gutter")
            }
        }
        let changed = report.replacingOccurrences(of: "Field 20:", with: "Changed 20:")
            .replacingOccurrences(of: "Field 21:", with: "Changed 21:")
            .replacingOccurrences(of: "Field 80:", with: "Changed 80:")
        host.rootView = TextDiffView(texts: [report, changed], preferences: preferences).frame(width: 1050, height: 650)
        try await waitUntil { find(host)?.textViews.last?.string.contains("Changed 80:") == true }
        host.layoutSubtreeIfNeeded()
        guard let changedView = find(host) else { throw DoviRemuxerError("Missing updated diff") }
        view = changedView
        view.scrollViews[0].contentView.scroll(to: .zero)
        func clickArrow(forward: Bool, row: Int) async throws {
            try await pressControl(forward ? "Next change" : "Previous change", in: window, role: .button)
            try await waitUntil { abs(view.scrollViews[0].contentView.bounds.minY - view.textViews[0].lines[row].rect.minY) < 0.1 }
        }
        try await clickArrow(forward: true, row: 20)
        try await clickArrow(forward: true, row: 80)
        try await clickArrow(forward: false, row: 20)
        print("PASS: hosted diff keeps wrapping and gutters stable during focus, native wheel events and scrollbar style changes")

        for offset in [NSPoint.zero, NSPoint(x: -8, y: 0), NSPoint(x: 8, y: 0), NSPoint(x: 0, y: -9), NSPoint(x: 0, y: 9)] {
            guard let wrap = controlElement(host, title: "Wrap text", role: .button) else { throw DoviRemuxerError("Missing wrapping control") }
            let frame = controlFrame(wrap), previous = preferences.wraps
            click(window, at: window.convertPoint(fromScreen: NSPoint(x: frame.midX + offset.x, y: frame.midY + offset.y)))
            try await waitUntil { preferences.wraps != previous && view.scrollViews.allSatisfy { $0.hasHorizontalScroller == !preferences.wraps } }
        }
        try expect(controlElement(host, title: "Disabled", role: .button) != nil, "Wrapping control exposes its current state")
        try await pressControl("Differences only", in: window, role: .button)
        try await waitUntil { view.scrollViews.allSatisfy(\.hasHorizontalScroller) && view.textViews[0].lines.count == 3 }
        try expect(preferences.onlyDifferences, "The shared filter icon enables changed rows without changing wrapping")
        try await pressControl("Differences only", in: window, role: .button)
        try await waitUntil { !preferences.onlyDifferences && view.textViews[0].lines.count == 120 }
        try await pressControl("Differences only", in: window, role: .button)
        try await waitUntil { preferences.onlyDifferences && view.textViews[0].lines.count == 3 }
        host.rootView = TextDiffView(texts: [report], preferences: preferences).frame(width: 1050, height: 650)
        try await waitUntil {
            guard let diff = find(host), diff.textViews.count == 1 else { return false }
            return diff.textViews[0].lines.count == 120 && diff.scrollViews[0].hasHorizontalScroller
        }
        func wrapBeforeCopy(_ title: String) -> Bool {
            host.layoutSubtreeIfNeeded()
            guard let wrap = controlElement(host, title: "Wrap text", role: .button),
                  let copy = controlElement(host, title: title, role: .button) else { return false }
            let wrapFrame = controlFrame(wrap), copyFrame = controlFrame(copy)
            return wrapFrame.width > 0 && copyFrame.width > 0 && wrapFrame.maxX <= copyFrame.minX
                && abs(wrapFrame.midY - copyFrame.midY) < 3 && controlElement(host, title: "Differences only") == nil
        }
        try await waitUntil { wrapBeforeCopy("Copy text A") }
        host.rootView = TextDiffView(texts: [report, "No matching frame"], preferences: preferences, compares: false).frame(width: 1050, height: 650)
        try await waitUntil {
            guard let diff = find(host), diff.textViews.count == 2 else { return false }
            return diff.textViews[1].string.hasPrefix("No matching frame") && wrapBeforeCopy("Copy text B")
        }
        host.rootView = TextDiffView(texts: [report, changed], preferences: preferences).frame(width: 1050, height: 650)
        try await waitUntil {
            guard let diff = find(host), diff.textViews.count == 2 else { return false }
            return diff.textViews[0].lines.count == 3 && diff.scrollViews.allSatisfy(\.hasHorizontalScroller)
        }
        host.rootView = TextDiffView(texts: [report, changed], preferences: TextDisplayPreferences()).frame(width: 1050, height: 650)
        try await waitUntil {
            guard let diff = find(host) else { return false }
            return diff.textViews[0].lines.count == 120 && diff.scrollViews.allSatisfy { !$0.hasHorizontalScroller }
        }
        print("PASS: text display preferences survive report changes, leave single reports unfiltered and reset for a new session")

        let left = "head\nValue: 1\nend", right = "head\nValue: 2\nend"
        var appearance = DiffAppearance(); appearance.fontSize = 18
        host.rootView = TextDiffView(texts: [left, right], preferences: preferences, appearance: appearance).frame(width: 1050, height: 650)
        try await waitUntil { find(host)?.textViews.first?.baseFont.pointSize == 18 }
        let selection = NSRange(location: 0, length: 4)
        find(host)!.textViews[0].setSelectedRange(selection)
        appearance.fontSize = 24; appearance.colorText = false; appearance.background = false; appearance.bold = false
        host.rootView = TextDiffView(texts: [left, right], preferences: preferences, appearance: appearance).frame(width: 1050, height: 650)
        try await waitUntil { find(host)?.textViews.first?.baseFont.pointSize == 24 }
        try expect(find(host)?.textViews.first?.selectedRange() == selection,
                   "Changing appearance in a hosted diff updates immediately without replacing the selected report")
        host.rootView = TextDiffView(texts: [left], preferences: preferences, appearance: appearance).frame(width: 1050, height: 650)
        try await waitUntil { find(host)?.textViews.count == 1 }
        try expect(find(host)?.textViews.first?.baseFont.pointSize == 12, "Diff appearance never changes single-report typography")
        print("PASS: hosted diff appearance changes immediately, preserves selection and leaves single reports unchanged")

        let large = (0..<6000).map { String($0 * 47) }.joined(separator: "\n")
        let different = (0..<6000).map { (index: Int) -> String in
            String(index * 47 + (index % 20 == 0 ? 0 : 2))
        }.joined(separator: "\n")
        host.rootView = TextDiffView(texts: [large, different], preferences: preferences).frame(width: 1050, height: 650)
        func loading(_ view: NSView) -> Bool {
            view is NSProgressIndicator || view.subviews.contains(where: loading)
        }
        try await waitUntil { loading(host) || find(host)?.textViews.first?.lines.count == 5700 }
        host.rootView = TextDiffView(texts: ["Latest A", "Latest B"], preferences: preferences).frame(width: 1050, height: 650)
        try await waitUntil {
            guard let diff = find(host) else { return false }
            return diff.textViews.first?.string == "Latest A" && diff.textViews.last?.string == "Latest B"
        }
        host.rootView = TextDiffView(texts: [large, different], preferences: preferences).frame(width: 1050, height: 650)
        try await waitUntil { find(host)?.textViews.first?.lines.count == 5700 }
        try expect(find(host)?.textViews.last?.lines.count == 5700, "The large diff eventually applies the active differences filter")

        let cues = (0..<6000).map { "\($0),1" }.joined(separator: "\n")
        host.rootView = TextDiffView(texts: [cues, cues + "\n6000,1"], preferences: TextDisplayPreferences(), level: 1).frame(width: 1050, height: 650)
        try await waitUntil { controlElement(host, title: "Next page", role: .button) != nil && find(host)?.textViews.first?.lines.count == 2000 }
        guard let next = controlElement(host, title: "Next page", role: .button), let text = find(host)?.textViews.last else { throw DoviRemuxerError("Missing diff pages") }
        let button = window.convertPoint(fromScreen: NSPoint(x: controlFrame(next).midX, y: controlFrame(next).midY))
        let visible = text.convert(text.visibleRect, to: nil)
        for (point, covered) in [(button, true), (NSPoint(x: visible.midX, y: visible.midY), false)] {
            NSCursor.crosshair.set()
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { throw DoviRemuxerError("Cannot create a mouse event") }
            text.mouseMoved(with: event)
            try expect((NSCursor.current == .arrow) == covered, "Diff text forces the arrow only under the page toolbar")
        }
        print("PASS: asynchronous large diffs render correctly and update when the selected sources change")
    }

    @MainActor static func checkTextSelection() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 180),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = DiffColumnsView()
        window.contentView = view
        try checkHorizontalScrolling(view)
        let long = String(repeating: "Żółć 👨‍👩‍👧‍👦 długi tekst ", count: 18)
        let left = "Początek\n\(long)\nKoniec A\nKrótko\nOstatni\n"
        let right = "Początek\nKrótko\nKoniec B\n\(long)\nOstatni\n"
        let rows = TextDifference.compare(left, right)
        view.update(rows: rows, columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        let a = view.textViews[0], b = view.textViews[1]
        for text in [a, b] {
            let middle = text.lines[text.lines.count / 2].rect
            let regions = [NSRect(x: 0, y: -20, width: 100, height: 10),
                           NSRect(x: 0, y: middle.minY, width: 100, height: middle.height),
                           NSRect(x: 0, y: middle.maxY - 1, width: 100, height: 2),
                           NSRect(x: 0, y: text.bounds.maxY, width: 100, height: 20), .zero]
            for region in regions {
                let expected = text.lines.filter { region.height > 0 && $0.rect.maxY > region.minY && $0.rect.minY < region.maxY }
                try expect(text.visibleLines(in: region).map(\.range) == expected.map(\.range),
                           "Diff drawing includes every intersecting wrapped row, including partial rows and exact edges")
            }
        }
        let narrowRowHeight = a.lines.map(\.rect.height).max()!
        try expect(a.lines.count == rows.count && a.lines.contains { $0.rect.height > 50 }, "Long report lines wrap")
        try expect(a.isSelectable && !a.isEditable && b.isSelectable && !b.isEditable, "Reports support native read-only selection")
        let text = a.string as NSString
        let selection = NSRange(location: text.range(of: "Początek").location, length: text.range(of: "Koniec A").upperBound)
        a.setSelectedRange(selection)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try expect(a.writeSelection(to: pasteboard, types: a.writablePasteboardTypes), "Native copy accepts a selection across wrapped paragraphs")
        try expect(pasteboard.string(forType: .string) == text.substring(with: selection)
                   && pasteboard.string(forType: .string)?.hasPrefix("Początek\n") == true,
                   "Copy preserves Unicode and newlines without gutter numbers")
        view.update(rows: rows, columns: 2, wraps: true)
        try expect(a.selectedRange() == selection, "Unrelated SwiftUI updates preserve native selection")
        view.scrollViews[1].contentView.scroll(to: NSPoint(x: 0, y: 60))
        try expect(view.scrollViews[0].contentView.bounds.origin.y == view.scrollViews[1].contentView.bounds.origin.y,
                   "Scrolling the right report keeps aligned rows together")
        view.scrollViews[0].contentView.scroll(to: NSPoint(x: 0, y: 100))
        try expect(view.scrollViews[0].contentView.bounds.origin.y == view.scrollViews[1].contentView.bounds.origin.y,
                   "Scrolling the left report also synchronizes the right")

        window.setContentSize(NSSize(width: 950, height: 180))
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        try expect(a.lines.map(\.rect.height).max()! < narrowRowHeight, "An actual column resize rewraps the text")
        view.update(rows: rows, columns: 2, wraps: false)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        try expect(a.selectedRange() == selection, "Changing wrapping preserves the selected text")
        try expect(a.lines.map(\.rect.height).max()! < 30 && a.frame.width > view.scrollViews[0].contentSize.width
                   && view.scrollViews.allSatisfy(\.hasHorizontalScroller), "Disabling wrap enables horizontal scrolling")
        view.update(rows: rows.filter(\.different), columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        try expect(a.lines.first?.number == rows.first(where: \.different)?.left?.number,
                   "Difference filtering keeps original source line numbers")

        for (lhs, rhs) in [("one\n", "one\nextra\n"), ("", ""), ("\n\n", "\n"), ("extra\n\n", "\nextra")] {
            view.update(rows: TextDifference.compare(lhs, rhs), columns: 2, wraps: true)
            view.layoutSubtreeIfNeeded()
            try checkRowAlignment(view)
        }
        view.update(rows: [], columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        try expect(view.textViews.allSatisfy { $0.string.isEmpty }, "An empty differences filter renders safely")
        view.update(rows: TextDifference.compare(left, left), columns: 1, wraps: true)
        view.layoutSubtreeIfNeeded()
        try expect(view.textViews.count == 1 && view.textViews[0].string == left, "A single report retains exact selectable text, including trailing empty lines")
        let large = (0..<10_000).map { "Report line \($0)" }.joined(separator: "\n")
        view.update(rows: TextDifference.compare(large, large), columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        try expect(view.textViews[0].string == large, "Large reports retain all selectable lines")
        for (lhs, rhs) in [("head\nend", "head\nnew line\nend"), ("head\nremoved line\nend", "head\nend"),
                           ("head\n  AAA AAA\nend", "head\n  BBB BBB\nend")] {
            view.update(rows: TextDifference.compare(lhs, rhs), columns: 2, wraps: true)
            view.layoutSubtreeIfNeeded()
            for text in view.textViews {
                var inlineHighlight = false
                text.textStorage!.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.textStorage!.length)) { value, _, _ in
                    if value != nil { inlineHighlight = true }
                }
                try expect(!inlineHighlight, "Inserted, deleted and wholly changed lines use row color without character highlights")
                try expect(text.lines.contains(where: \.different), "Whole-line changes still retain their row highlight")
            }
        }
        view.update(rows: TextDifference.compare("head\nValue: 1\nend", "head\nValue: 2\nend"), columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        for (index, text) in view.textViews.enumerated() {
            let changed = (text.string as NSString).range(of: index == 0 ? "1" : "2").location
            try expect(text.textStorage!.attribute(.backgroundColor, at: changed, effectiveRange: nil) == nil
                       && text.textStorage!.attribute(.foregroundColor, at: changed, effectiveRange: nil) as? NSColor == text.differenceColor
                       && text.textStorage!.attribute(.underlineStyle, at: changed, effectiveRange: nil) == nil,
                       "Default partial character differences use color without a background or underline")
        }
        try checkDiffAppearance(view)
        try checkDiffNavigation(view, window: window)
        print("PASS: native multiline copy, Unicode, gutters, wrapped alignment, horizontal mode, resize, synchronized scrolling and 10k report lines")
    }

    @MainActor private static func checkDiffAppearance(_ view: DiffColumnsView) throws {
        let rows = TextDifference.compare("head\nValue: 1\nend", "head\nValue: 2\nend")
        for mask in 0..<32 {
            var style = DiffAppearance(); style.fontSize = 18
            style.colorText = mask & 1 != 0; style.background = mask & 2 != 0; style.bold = mask & 4 != 0
            style.underline = mask & 8 != 0; style.italic = mask & 16 != 0
            view.update(rows: rows, columns: 2, wraps: true, appearance: style)
            view.layoutSubtreeIfNeeded()
            try checkRowAlignment(view)
            for (side, text) in view.textViews.enumerated() {
                let offset = (text.string as NSString).range(of: side == 0 ? "1" : "2").location
                let attributes = text.textStorage!.attributes(at: offset, effectiveRange: nil)
                guard let font = attributes[.font] as? NSFont else { throw DoviRemuxerError("Missing styled font") }
                let traits = NSFontManager.shared.traits(of: font)
                try expect(font.pointSize == 18 && traits.contains(.boldFontMask) == style.bold
                           && traits.contains(.italicFontMask) == style.italic, "Font size, bold and italic are independent")
                try expect(attributes[.foregroundColor] as? NSColor == (style.colorText ? text.differenceColor : .labelColor)
                           && (attributes[.backgroundColor] != nil) == style.background
                           && (attributes[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue) == style.underline,
                           "Text color, fragment background and underline are independent")
                let unchanged = text.textStorage!.attributes(at: 0, effectiveRange: nil)
                try expect(unchanged[.font] as? NSFont == text.baseFont && unchanged[.foregroundColor] as? NSColor == .labelColor
                           && unchanged[.backgroundColor] == nil && unchanged[.underlineStyle] == nil,
                           "Inline styling never affects unchanged text")
                try expect(text.lines[1].different, "Row difference highlighting remains available with any inline style")
            }
        }
        let long = String(repeating: "wide report text ", count: 16)
        let a = (0..<1100).map { "Record \($0): " + ($0 == 5 ? long : "value") }.joined(separator: "\n")
        let b = a.replacingOccurrences(of: "Record 5:", with: "Record X:")
        let largeRows = TextDifference.compare(a, b)
        var large = DiffAppearance(); large.fontSize = 32; large.italic = true; large.underline = true
        view.update(rows: largeRows, columns: 2, wraps: true, appearance: large)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        let text = view.textViews[0], height = text.lines[5].rect.height
        let numberWidth = ("1100" as NSString).size(withAttributes: [.font: text.baseFont]).width
        try expect(text.string == a && text.baseFont.pointSize == 32 && view.scrollViews[0].frame.minX >= numberWidth + 15,
                   "Large text preserves content and reserves enough space for line numbers")
        let selection = NSRange(location: 0, length: 10)
        text.setSelectedRange(selection)
        var small = DiffAppearance(); small.fontSize = 8; small.background = false; small.bold = false
        view.update(rows: largeRows, columns: 2, wraps: false, appearance: small)
        view.layoutSubtreeIfNeeded()
        try checkRowAlignment(view)
        try expect(text.baseFont.pointSize == 8 && text.lines[5].rect.height < height && text.selectedRange() == selection
                   && view.scrollViews.allSatisfy(\.hasHorizontalScroller),
                   "Changing font size/style reflows existing rows, preserves selection and supports horizontal mode")
        print("PASS: all 32 independent inline styles, font sizes 8–32, unchanged text, wide gutters, wrapping and selection")
    }

    @MainActor private static func checkHorizontalScrolling(_ view: DiffColumnsView) throws {
        for style in [NSScroller.Style.legacy, .overlay] {
            for report in ["Short", "Short\n", ""] {
                view.update(rows: TextDifference.compare(report, report), columns: 2, wraps: false)
                for scroll in view.scrollViews { scroll.scrollerStyle = style }
                view.layoutSubtreeIfNeeded()
                for scroll in view.scrollViews {
                    scroll.layoutSubtreeIfNeeded()
                    try expect(scroll.documentView!.frame.width <= scroll.contentSize.width + 0.1
                               && scroll.horizontalScroller?.isHidden != false,
                               "Short and empty unwrapped reports have no horizontal scroll range or visible scrollbar")
                }
            }
            let wide = String(repeating: "W", count: 400)
            let rows = TextDifference.compare("Short\n", wide + "\n")
            view.update(rows: rows, columns: 2, wraps: false)
            view.layoutSubtreeIfNeeded()
            for scroll in view.scrollViews { scroll.layoutSubtreeIfNeeded() }
            let left = view.scrollViews[0], right = view.scrollViews[1]
            let measured = (wide as NSString).size(withAttributes: [.font: view.textViews[1].baseFont]).width + 16
            try expect(left.horizontalScroller?.isHidden != false
                       && abs(view.textViews[1].frame.width - ceil(measured)) < 2,
                       "Only the overflowing column gets a horizontal range matching its actual text width")
            let clip = right.contentView
            clip.scroll(to: NSPoint(x: view.textViews[1].frame.width - clip.bounds.width, y: 0))
            try expect(clip.bounds.minX > 0, "Long unwrapped lines can scroll to their end")
            view.update(rows: rows, columns: 2, wraps: true)
            view.layoutSubtreeIfNeeded()
            try expect(view.scrollViews.allSatisfy { !$0.hasHorizontalScroller && $0.contentView.bounds.minX == 0 },
                       "Re-enabling wrap removes horizontal scrolling and returns the text to the left edge")

            let leftReport = (0..<80).map { "Row \($0)" }.joined(separator: "\n")
            view.update(rows: TextDifference.compare(leftReport, leftReport + "\n" + wide), columns: 2, wraps: false)
            view.layoutSubtreeIfNeeded()
            for scroll in view.scrollViews { scroll.layoutSubtreeIfNeeded() }
            let end = right.documentView!.bounds.height - right.contentView.bounds.height
            right.contentView.scroll(to: NSPoint(x: 80, y: end))
            try expect(right.contentView.bounds.minX > 0 && left.contentView.bounds.minX == 0
                       && abs(left.contentView.bounds.minY - right.contentView.bounds.minY) < 0.1,
                       "A scrollbar in only one report leaves horizontal positions independent and the last rows aligned (\(style))")
        }
        print("PASS: horizontal scrolling fits actual line widths, ignores trailing newlines and hides bars for short text")
    }

    @MainActor private static func checkDiffNavigation(_ view: DiffColumnsView, window: NSWindow) throws {
        let left = (0..<150).map { "Record \($0)" }
        var right = left
        for index in [8, 9, 148] { right[index] = "Changed \(index)" }
        right.remove(at: 70)
        right.insert(contentsOf: ["Inserted one", "Inserted two"], at: 100)
        let rows = TextDifference.compare(left.joined(separator: "\n"), right.joined(separator: "\n"))
        view.update(rows: rows, columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        view.scrollViews[0].contentView.scroll(to: .zero)
        func jump(forward: Bool, row: Int) throws {
            let request = DiffNavigationRequest(forward: forward)
            view.navigate(request)
            let clip = view.scrollViews[0].contentView
            let target = min(view.textViews[0].lines[row].rect.minY, view.textViews[0].bounds.height - clip.bounds.height)
            try expect(abs(clip.bounds.minY - target) < 0.1
                       && abs(clip.bounds.minY - view.scrollViews[1].contentView.bounds.minY) < 0.1,
                       "Difference navigation scrolls both columns to the expected block (row \(row))")
            view.navigate(request)
            try expect(abs(clip.bounds.minY - target) < 0.1, "A SwiftUI redraw does not replay a navigation request")
        }
        for row in [8, 70, 101, 150, 8] { try jump(forward: true, row: row) }
        try jump(forward: false, row: 150)
        view.scrollViews[0].contentView.scroll(to: NSPoint(x: 0, y: view.textViews[0].lines[50].rect.minY))
        try jump(forward: true, row: 70)
        view.scrollViews[1].contentView.scroll(to: NSPoint(x: 0, y: view.textViews[1].lines[50].rect.minY))
        try jump(forward: false, row: 8)

        var byLine = DiffAppearance(); byLine.jumpByLine = true
        view.update(rows: rows, columns: 2, wraps: true, appearance: byLine)
        view.layoutSubtreeIfNeeded()
        view.scrollViews[0].contentView.scroll(to: .zero)
        for row in [8, 9, 70, 101, 102, 150, 8] { try jump(forward: true, row: row) }
        try jump(forward: false, row: 150)

        window.setContentSize(NSSize(width: 950, height: 50))
        view.update(rows: rows.filter(\.different), columns: 2, wraps: false)
        view.layoutSubtreeIfNeeded()
        view.scrollViews[0].contentView.scroll(to: .zero)
        for row in [2, 3, 5, 0] { try jump(forward: true, row: row) }
        view.update(rows: TextDifference.compare("same", "same"), columns: 2, wraps: true)
        view.layoutSubtreeIfNeeded()
        view.navigate(DiffNavigationRequest(forward: true))
        try expect(view.scrollViews.allSatisfy { $0.contentView.bounds.minY == 0 }, "Equal reports have no navigation targets")
        var destination: Int?
        let blocks = [8, 70, 101, 150]
        let first = DiffPage(start: 0, targets: { blocks }, destination: nil) { destination = $0 }
        view.update(rows: Array(rows.prefix(65)), columns: 2, wraps: false)
        view.layoutSubtreeIfNeeded()
        view.scrollViews[0].contentView.scroll(to: .zero)
        view.navigate(DiffNavigationRequest(forward: true), page: first)
        view.navigate(DiffNavigationRequest(forward: true), page: first)
        try expect(destination == 70, "Next difference crosses the page boundary")
        let second = DiffPage(start: 65, targets: { blocks }, destination: destination) { destination = $0 }
        view.update(rows: Array(rows[65..<100]), columns: 2, wraps: false)
        view.navigate(DiffNavigationRequest(forward: true), page: second)
        view.layoutSubtreeIfNeeded()
        try expect(abs(view.scrollViews[0].contentView.bounds.minY - view.textViews[0].lines[5].rect.minY) < 0.1,
                   "The new page opens at the requested block")
        let previous = DiffPage(start: 65, targets: { blocks }, destination: nil) { destination = $0 }
        view.navigate(DiffNavigationRequest(forward: false), page: previous)
        try expect(destination == 8, "Previous difference returns to the preceding page")
        print("PASS: diff block navigation, added/deleted rows, both directions, end wrapping, manual scroll and differences-only filtering")
    }

    @MainActor private static func checkRowAlignment(_ view: DiffColumnsView) throws {
        let a = view.textViews[0], b = view.textViews[1]
        for index in a.lines.indices {
            let tops = [a, b].map { text -> CGFloat in
                let offset = text.lines[index].range.location
                if offset == text.string.utf16.count { return text.layoutManager!.extraLineFragmentRect.minY }
                let glyph = text.layoutManager!.glyphIndexForCharacter(at: offset)
                return text.layoutManager!.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            }
            try expect(abs(tops[0] - tops[1]) < 0.1, "Actual wrapped glyphs in row \(index) align on both sides: \(tops)")
        }
    }
}
