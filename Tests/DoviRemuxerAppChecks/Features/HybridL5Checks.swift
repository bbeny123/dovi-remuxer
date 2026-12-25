import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridL5(context: RemuxModel, root: URL) async throws {
        context.configuration.logCollapsed = true
        context.configuration.l5SampleCount = 3
        var configuration = context.configuration
        configuration.hybrid.fix.l5Mode = .detection
        let hybrid = HybridModel(configuration: configuration), info = InfoModel(), queue = JobQueue()
        let navigation = CheckNavigation()
        let source = root.appendingPathComponent("l5-bars.mkv")
        info.tab = .cuts
        navigation.section = .hybrid
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 1000),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); context.cancelLightOperations() }
        window.contentView = NSHostingView(rootView: AppView(model: context, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), info: info, hybrid: hybrid)
            .preferredColorScheme(.dark))
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { l5Picker(window.contentView!)?.title == "Detection" }
        try expect(["L5 not detected", "Extract RPU to preview L6 values."].allSatisfy { controlElement(window.contentView!, title: $0) == nil },
                   "Hybrid without sources shows no L5 warning or L6 extraction hint")
        hybrid.setOperation(.generateInject)
        try await waitUntil {
            ["Detect", "Inspect L5"].allSatisfy { title in
                controlElement(window.contentView!, title: title, role: .button).flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false
            }
        }
        hybrid.setBase(source, context: context)
        func l5Picker(_ view: NSView) -> NSPopUpButton? {
            if let picker = view as? NSPopUpButton, picker.accessibilityLabel() == "L5 source" { return picker }
            return view.subviews.lazy.compactMap(l5Picker).first
        }
        func l6Picker(_ view: NSView) -> NSPopUpButton? {
            if let picker = view as? NSPopUpButton, picker.accessibilityLabel() == "L6 source" { return picker }
            return view.subviews.lazy.compactMap(l6Picker).first
        }
        func rpuSelector(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.accessibilityLabel() == "RPU source" { return picker }
            return view.subviews.lazy.compactMap(rpuSelector).first
        }
        func checkInspectionButtons(_ sheet: NSWindow, samples: Bool) throws {
            sheet.contentView?.layoutSubtreeIfNeeded()
            let titles = ["Close", "Use L5", "Add sample"]
                + (samples ? ["1", "2", "3", "Detected", "Remove sample"] : ["Auto detect", "Replace sample"])
            let frames = try titles.map { title in
                guard let node = controlElement(sheet.contentView!, title: title, role: .button) else {
                    throw DoviRemuxerError("Missing inspection button: \(title)")
                }
                return controlFrame(node)
            }
            try expect(frames.allSatisfy { $0.height > 0 && abs($0.height - frames[0].height) < 1 },
                       "Inspection buttons share one height: \(zip(titles, frames).map { "\($0): \($1.height)" })")
            guard let use = controlElement(sheet.contentView!, title: "Use L5", role: .button),
                  let add = controlElement(sheet.contentView!, title: "Add sample", role: .button),
                  let change = controlElement(sheet.contentView!, title: samples ? "Remove sample" : "Replace sample", role: .button) else {
                throw DoviRemuxerError("Missing inspection sample/apply buttons")
            }
            try expect(abs(controlFrame(add).width - controlFrame(change).width) < 1
                       && abs(controlFrame(use).width - (controlFrame(change).maxX - controlFrame(add).minX)) < 1,
                       "The sample symbols have equal widths; Use L5 spans both buttons and their spacing")

        }
        try await waitUntil { !hybrid.busy && !hybrid.analyzing && !context.analysis.busy }
        try await waitUntil { l5Picker(window.contentView!)?.title == "Detection" }
        try await waitUntil { controlElement(window.contentView!, title: "L5 not detected") != nil }
        // Native menus may still show the previous availability while SwiftUI applies the new metadata.
        try await waitUntil {
            let l5 = l5Picker(window.contentView!), l6 = l6Picker(window.contentView!), rpu = rpuSelector(window.contentView!)
            return hybrid.baseRPUState == .absent
                && l5?.item(withTitle: "Base")?.isEnabled == false && l5?.item(withTitle: "Donor")?.isEnabled == false
                && l6?.item(withTitle: "Base")?.isEnabled == false && l6?.item(withTitle: "Donor")?.isEnabled == false
                && l6?.item(withTitle: "Auto")?.isEnabled == true
                && rpu?.isEnabled(forSegment: 0) == false && rpu?.isEnabled(forSegment: 1) == false
        }
        hybrid.setDonor(root.appendingPathComponent("B.2023.mp4"), context: context)
        try await waitUntil { !hybrid.busy && !hybrid.analyzing && !context.analysis.busy && hybrid.donorRPUState == .absent }
        try await waitUntil {
            rpuSelector(window.contentView!)?.isEnabled(forSegment: 1) == false
                && l5Picker(window.contentView!)?.item(withTitle: "Donor")?.isEnabled == false
                && l6Picker(window.contentView!)?.item(withTitle: "Donor")?.isEnabled == false
        }
        hybrid.setDonor(nil, context: context)
        try await waitUntil { !hybrid.busy && !hybrid.analyzing && !context.analysis.busy }
        try expect(l5Picker(window.contentView!)?.selectedItem?.isEnabled == false,
                   "An App Settings Detection default remains visible but cannot be selected manually")
        try await pressControl("Inspect L5", in: window)
        try await waitUntil { window.attachedSheet != nil }
        guard let manual = window.attachedSheet else { throw DoviRemuxerError("Missing Hybrid L5 sheet") }
        try await waitUntil { controlElement(manual.contentView!, title: "Add sample") != nil }
        try checkInspectionButtons(manual, samples: false)
        try await snapshot(manual, name: "hybrid-manual-l5-sheet")
        // The initial frame's own capture must be logged before counting commands.
        try await waitUntil { controlElement(manual.contentView!, title: "Frame: 00:00:02.000 · 128 × 96") != nil }
        let beforeSave = context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count
        try await pressControl("Add sample", in: manual)
        try await waitUntil { controlElement(manual.contentView!, title: "1", role: .button) != nil }
        try await waitUntil { controlElement(manual.contentView!, title: "Add sample", role: .button).flatMap {
            controlAttribute($0, "isAccessibilityEnabled") as? Bool
        } == false }
        try expect(controlElement(manual.contentView!, title: "2", role: .button) == nil
                   && controlElement(manual.contentView!, title: "Frame: 00:00:02.000 · 128 × 96") != nil,
                   "Saving retains the displayed frame and disables addition of the same keyframe")
        try await pressControl("Remove sample", in: manual)
        try await waitUntil { controlElement(manual.contentView!, title: "1", role: .button) == nil }
        try expect(controlElement(manual.contentView!, title: "Frame: 00:00:02.000 · 128 × 96") != nil,
                   "Removing the last sample preserves its preview")
        try await pressControl("Add sample", in: manual)
        try await waitUntil { controlElement(manual.contentView!, title: "1", role: .button) != nil }
        try expect(context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count == beforeSave,
                   "Adding, removing and re-adding samples do not invoke FFmpeg")
        try await pressControl("Use L5", in: manual)
        try await waitUntil { window.attachedSheet == nil }
        let area = ActiveArea(top: 8, bottom: 24, left: 12, right: 20)
        try expect(hybrid.options.fix.l5Mode == .manual && hybrid.options.fix.area == area,
                   "Inspect without detection captures a frame and applies output L5")
        try expect(navigation.section == .hybrid && info.tab == .cuts && info.captured == nil,
                   "Hybrid inspection leaves navigation and the independent Info workspace untouched")
        try await waitUntil { l5Picker(window.contentView!)?.title == "Constant" }
        try expect(l5Picker(window.contentView!)?.itemTitles.contains("Detection") == false,
                   "Leaving the Detection default removes it from the session choices")

        hybrid.detectL5(analysis: false, context: context)
        try await waitUntil { !hybrid.analyzing }
        try expect(hybrid.l5Detection?.consensus == area, "Hybrid detects real samples before analysis review")
        if let frame = hybrid.l5Detection?.samples.first?.frame {
            try await checkL5FullZoom(frame: frame, source: source)
            try await checkL5PreviewLayout(frame: frame, source: source)
        }
        try await waitUntil { l5Picker(window.contentView!)?.title == "Detected" }
        hybrid.options.fix.area = ActiveArea()
        guard let picker = l5Picker(window.contentView!) else { throw DoviRemuxerError("Missing L5 source picker") }
        picker.selectItem(withTitle: "Constant"); NSApp.sendAction(picker.action!, to: picker.target, from: picker)
        try expect(hybrid.options.fix.l5Mode == .manual && hybrid.options.fix.area == area,
                   "Choosing Constant after Detect starts from the detected margins")
        hybrid.detectL5(analysis: false, context: context)
        hybrid.generationOptions.mastering = .p3_1000
        hybrid.cancel(context: context)
        try expect(!hybrid.previewCancelled && hybrid.lastAutomaticKey == nil,
                   "Stopping L5 Detect does not mark newly edited settings as already analyzed")
        try await waitUntil { !hybrid.analyzing }
        hybrid.detectL5(analysis: true, context: context)
        try await waitUntil { !hybrid.analyzing }
        hybrid.setOperation(.generateInject)
        hybrid.generationOptions.separateAnalysisL5 = true
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.area = ActiveArea(top: 2)
        let outputArea = hybrid.options.fix.area
        try await waitUntil { l5Picker(window.contentView!)?.title == "Detected" }
        let commandCount = context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count
        try await pressControl("Inspect L5", in: window)
        try await waitUntil { window.attachedSheet != nil }
        guard let analysis = window.attachedSheet else { throw DoviRemuxerError("Missing Analysis L5 sheet") }
        try checkInspectionButtons(analysis, samples: true)
        try await snapshot(analysis, name: "hybrid-analysis-l5-sheet")
        try expect(context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count == commandCount
                   && controlElement(analysis.contentView!, title: "L5 frame number") != nil,
                   "Hybrid inspection opens the first detected sample without recapturing")
        try await pressControl("Use L5", in: analysis)
        try await waitUntil { window.attachedSheet == nil }
        try expect(hybrid.generationOptions.analysisL5.l5Mode == .manual && hybrid.generationOptions.analysisL5.area == area
                   && hybrid.options.fix.area == outputArea, "Analysis L5 applies only to its own settings")
        try await waitUntil {
            ["L5", "Analysis L5"].allSatisfy { section in
                ["Top", "Bottom", "Left", "Right"].allSatisfy {
                    controlElement(window.contentView!, title: "\(section) \($0)", role: .textField) != nil
                }
            }
        }
        try await pressControl("Inspect L5", in: window)
        try await waitUntil { window.attachedSheet != nil }
        guard let dismissed = window.attachedSheet else { throw DoviRemuxerError("Missing reopened L5 sheet") }
        try await pressControl("Close", in: dismissed)
        try await waitUntil { window.attachedSheet == nil }
        try expect(hybrid.options.fix.area == outputArea && hybrid.generationOptions.analysisL5.area == area
                   && navigation.section == .hybrid && info.tab == .cuts, "Closing inspection preserves both L5 settings and navigation")
        try await pressControl("Inspect L5", in: window)
        try await waitUntil { window.attachedSheet != nil }
        guard let backdrop = window.attachedSheet else { throw DoviRemuxerError("Missing L5 sheet for outside click") }
        SimulatedFocus.setActive(false)
        try await Task.sleep(for: .milliseconds(50))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { NSApp.isActive && backdrop.isKeyWindow }
        try expect(window.attachedSheet === backdrop, "Returning to the app preserves the open L5 inspector")
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: backdrop.frame.midX, y: backdrop.frame.midY)), throughApplication: true)
        try await Task.sleep(for: .milliseconds(150))
        try expect(window.attachedSheet === backdrop,
                   "An activation click routed to the parent inside the sheet must not count as an outside click")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let activation = NSEvent.mouseEvent(with: type, location: NSPoint(x: CGFloat.nan, y: CGFloat.nan), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0)!
            NSApp.postEvent(activation, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(150))
        try expect(window.attachedSheet === backdrop,
                   "BetterCmdTab activation clicks with NaN coordinates cannot dismiss Inspect")
        try await pressControl("2", in: backdrop)
        try expect(context.l5Preview.lastFrame(source, settings: context.configuration.l5Settings)?.frame.seconds == 2,
                   "Inspection remembers the selected sample before dismissal")
        guard let settings = windowControl(window, title: "Settings", role: .button) else { throw DoviRemuxerError("Missing Settings button") }
        let settingsFrame = controlFrame(settings)
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: settingsFrame.midX, y: settingsFrame.midY)), throughApplication: true)
        try await waitUntil { window.attachedSheet == nil }
        try expect(navigation.section == .hybrid && hybrid.options.fix.area == outputArea && hybrid.generationOptions.analysisL5.area == area,
                   "Clicking outside closes Inspect without applying L5 or activating Settings underneath")
        try await pressControl("Settings", in: window, role: .button)
        try await waitUntil { navigation.section == .settings }
        try await pressControl("Settings", in: window, role: .button)
        try await waitUntil { navigation.section == .hybrid }
        let beforeReopen = context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count
        try await pressControl("Inspect L5", in: window)
        try await waitUntil { window.attachedSheet != nil }
        guard let restored = window.attachedSheet else { throw DoviRemuxerError("Missing restored L5 sheet") }
        try await waitUntil { controlElement(restored.contentView!, title: "Frame: 00:00:02.000 · 128 × 96") != nil }
        try expect(context.logs.filter { $0.level == .command && $0.tool == "ffmpeg" }.count == beforeReopen,
                   "Reopening after outside click restores the last frame without FFmpeg")
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: restored.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        NSApp.postEvent(escape, atStart: false)
        try await waitUntil { window.attachedSheet == nil }
        print("PASS: Hybrid L5 sheets, uniform buttons, stable preview, cached frames, outside-click consumption, Escape and independent L5 settings")
    }
}
