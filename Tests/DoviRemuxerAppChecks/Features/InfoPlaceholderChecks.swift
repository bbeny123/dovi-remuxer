import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfoPlaceholders(context: RemuxModel, sources fixtures: [URL]) async throws {
        // Earlier scenarios can persist a confirmed no-RPU result for the shared fixtures.
        let root = fixtures[0].deletingLastPathComponent().appendingPathComponent("info-placeholders")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sources = try fixtures.map { fixture in
            let source = root.appendingPathComponent(fixture.lastPathComponent)
            try FileManager.default.copyItem(at: fixture, to: source)
            return source
        }
        let local = RemuxModel(), info = InfoModel(), queue = JobQueue()
        local.configuration = context.configuration
        local.tools = context.tools
        local.session.add(sources)
        info.setInputs(sources, session: local.session)
        let status = info.status
        for tab in [InfoTab.cuts, .plots, .information] {
            info.tab = tab
            info.showingFrame = tab == .information
            info.refresh(context: local, queue: queue)
            try expect(!info.busy && info.status == status && local.lightRunners.isEmpty,
                       "Automatic \(tab) analysis must stay idle when the required RPU is missing")
        }
        info.showingFrame = false
        info.tab = .cuts
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: InfoView(info: info, context: local, queue: queue, openSubtitles: { _ in false })
            .frame(width: 1200, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { NSApp.isActive && window.isKeyWindow && !info.inputs.isEmpty }
        func placeholderAction(_ node: Any) -> NSObject? {
            guard let node = node as? NSObject else { return nil }
            if controlAttribute(node, "accessibilityIdentifier") as? String == "analysis-placeholder-action" { return node }
            for child in controlAttribute(node, "accessibilityChildren") as? [Any] ?? [] {
                if let found = placeholderAction(child) { return found }
            }
            return nil
        }
        for (tab, title) in [(InfoTab.cuts, "Read scene cuts"), (.plots, "Plot RPU metadata"), (.cuts, "Read scene cuts")] {
            info.tab = tab
            try await waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return controlElement(window.contentView!, title: title) != nil && placeholderAction(window.contentView!) != nil
            }
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(20))
                try expect(!info.busy && info.status == status && local.lightRunners.isEmpty && placeholderAction(window.contentView!) != nil,
                           "Missing RPU must not cause temporary loading, footer actions or placeholder changes")
            }
        }
        try expect(local.logs.isEmpty && queue.jobs.isEmpty, "Missing-RPU placeholders must not run tools or extract RPU")
        let originalHost = window.contentView
        for states: [URL: RPUAvailability] in [[sources[0]: .noDV, sources[1]: .missing], [sources[0]: .missing, sources[1]: .noDV]] {
            for tab in [InfoTab.cuts, .plots, .information] {
                info.tab = tab
                info.showingFrame = tab == .information
                window.contentView = NSHostingView(rootView: InfoResultsView(info: info, context: local, queue: queue, availability: states))
                try await waitUntil { controlElement(window.contentView!, title: "No RPU in this source") != nil }
                try expect(placeholderAction(window.contentView!) == nil,
                           "Confirmed absence of RPU on either side removes impossible frame, Cuts and Plots actions")
                if info.showingFrame {
                    let read = controlElement(window.contentView!, title: "Read", role: .button)
                    try expect(read.map { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false,
                               "The frame toolbar cannot read a source with no RPU either")
                }
            }
        }
        info.tab = .information
        info.showingFrame = false
        window.contentView = NSHostingView(rootView: InfoResultsView(info: info, context: local, queue: queue,
                                                                  availability: [sources[0]: .noDV, sources[1]: .noDV]))
        try expect(controlElement(window.contentView!, title: "No RPU in this source") == nil,
                   "A regular MediaInfo report remains available without RPU")
        info.tab = .plots
        window.contentView = NSHostingView(rootView: InfoResultsView(info: info, context: local, queue: queue,
                                                                  availability: [sources[0]: .missing, sources[1]: .missing]))
        try await waitUntil { controlElement(window.contentView!, title: "Extract RPUs", role: .button) != nil }
        let originalDetection = info.detectionAllowed
        info.detectionAllowed = true
        info.error = "Could not read the RPU"
        window.contentView = NSHostingView(rootView: InfoResultsView(info: info, context: local, queue: queue,
                                                                  availability: [sources[0]: .available, sources[1]: .available]))
        try await waitUntil { controlElement(window.contentView!, title: "Retry", role: .button) != nil }
        local.tools = nil
        info.tab = .information
        try await waitUntil { controlElement(window.contentView!, title: "Tools unavailable") != nil }
        let read = controlElement(window.contentView!, title: "Read", role: .button)
        try expect(read.map { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false
                   && placeholderAction(window.contentView!) == nil, "Missing tools explain why the report and frame cannot be read")
        local.tools = context.tools
        info.error = nil; info.detectionAllowed = originalDetection; info.tab = .information; window.contentView = originalHost
        let hybrid = HybridModel(configuration: local.configuration)
        hybrid.load(base: sources[0], donor: nil, context: local, detect: false)
        hybrid.options.output = .rpu
        hybrid.detectionAllowed = true
        _ = try hybrid.plan.get()
        let hybridStatus = hybrid.status
        await hybrid.refresh(context: local, queue: queue)
        try expect(!hybrid.analyzing && !hybrid.busy && hybrid.status == hybridStatus && local.lightRunners.isEmpty,
                   "Hybrid must not start preparation or footer activity while RPU is missing")
        info.tab = .information
        info.detect(context: local, queue: queue)
        try await waitUntil { !info.busy && !info.reports.isEmpty }
        try expect(info.error == nil && placeholderAction(window.contentView!) == nil, "A ready report replaces the placeholder")
        let commands = local.logs.filter { $0.level == .command }.count
        info.tab = .plots
        try await waitUntil { controlElement(window.contentView!, title: "No RPU in this source") != nil }
        try expect(placeholderAction(window.contentView!) == nil && !info.busy,
                   "Returning to Plots after a report confirms no RPU shows its idle placeholder without a retry action")
        info.selectAnalysisSource(sources[0])
        info.tab = .information
        try await Task.sleep(for: .milliseconds(50))
        try expect(placeholderAction(window.contentView!) == nil, "Cached report navigation never exposes a transient read action")
        try await waitUntil { !info.busy && !info.reports.isEmpty }
        try expect(info.reports.count == 1 && local.logs.filter { $0.level == .command }.count == commands && queue.jobs.isEmpty,
                   "Returning to a cached report must not run tools or extract RPU")
        try await checkInfoFrameAlignment(context: context, root: root)
        try await checkReportFrameTransition(context: context, root: root)
        try await checkInfoSplitWidths(context: context, sources: sources)
        try await checkInfoReimport(context: local, root: root, window: window)
        print("PASS: Info displays the missing-RPU placeholder without starting analysis or footer activity; cached reports still load without tools")
    }

    @MainActor private static func checkInfoReimport(context: RemuxModel, root: URL, window: NSWindow) async throws {
        let oldRPU = try Data(contentsOf: RPUFixtures.file("profile8.bin"))
        let newRPU = try Data(contentsOf: RPUFixtures.file("fel_orig.bin"))
        let reference = root.appendingPathComponent("Reimport Reference.bin")
        try FileManager.default.copyItem(at: RPUFixtures.file("profile5.bin"), to: reference)
        let local = RemuxModel(), queue = JobQueue()
        local.configuration = context.configuration; local.tools = context.tools
        for comparison in [false, true] {
            let source = root.appendingPathComponent(comparison ? "Compare Source.bin" : "Info Source.bin")
            try oldRPU.write(to: source, options: .atomic)
            let info = InfoModel(comparison: comparison)
            info.tab = .information; info.originals = true
            info.showingFrame = false
            try expect(info.acceptDrop(comparison ? [reference, source] : [source], session: local.session), "Initial RPU drop is accepted")
            if comparison {
                window.contentView = NSHostingView(rootView: RPUComparisonView(info: info, context: local, queue: queue))
            } else {
                window.contentView = NSHostingView(rootView: InfoView(info: info, context: local, queue: queue, openSubtitles: { _ in false }))
            }
            try await waitUntil { !info.busy && info.reports.count == (comparison ? 2 : 1) && info.reports.last?.contains("Profile: 8") == true }
            let sources = info.comparisonSources
            try newRPU.write(to: source, options: .atomic)
            try expect(info.acceptDrop([source], session: local.session), "Same-path RPU drop is accepted")
            try await waitUntil { !info.busy && info.reports.last?.contains("Profile: 7") == true }
            try expect(info.comparisonSources == sources, "Reimport refreshes the report without duplicating sources")
        }
        let plain = root.deletingLastPathComponent().appendingPathComponent("replacement.HEVC")
        let source = root.appendingPathComponent("Cuts Source.hevc")
        let service = local.rpuServiceFor(local.tools!, temp: try local.directories.info.workingDirectory)
        let runner = ToolRunner()
        let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 25, shift: 0, runner: runner)
        try service.inject(rpu, into: plain, output: source, source: plain, runner: runner)
        _ = try service.extract(source, runner: runner)
        let cuts = InfoModel()
        cuts.clearSources(local.session)
        cuts.tab = .cuts
        try expect(cuts.acceptDrop([source], session: local.session), "DV source drop is accepted")
        window.contentView = NSHostingView(rootView: InfoView(info: cuts, context: local, queue: queue, openSubtitles: { _ in false }))
        try await waitUntil { !cuts.busy && !cuts.cutResults.isEmpty }
        try Data(contentsOf: plain).write(to: source, options: .atomic)
        try expect(cuts.acceptDrop([source], session: local.session), "SDR replacement is accepted")
        try await waitUntil { !cuts.busy && cuts.cutResults.isEmpty }
        try expect(queue.jobs.isEmpty && cuts.rpuAvailability(context: local, queue: queue)[source] == .missing,
                   "Reimport drops stale cuts without extracting a new RPU")
        print("PASS: Info and RPU Compare refresh a replaced file dropped at the same path")
    }

    @MainActor static func checkInfoFrameAlignment(context configured: RemuxModel, root: URL) async throws {
        let context = RemuxModel(), info = InfoModel(), queue = JobQueue()
        context.configuration = configured.configuration; context.tools = configured.tools
        context.configuration.comparisonAutoShiftFallback = false
        let folder = root.appendingPathComponent("info-frame-alignment")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let service = context.rpuServiceFor(context.tools!, temp: context.configuration.tempURL)
        let rpu = try service.sync(RPUFixtures.file("profile8.bin"), baseFrames: 6, shift: 0, runner: ToolRunner())
        let a = folder.appendingPathComponent("A.bin"), b = folder.appendingPathComponent("B.bin")
        for source in [a, b] { try FileManager.default.copyItem(at: rpu, to: source) }
        info.setInputs([a, b], session: context.session); info.frameIndex = 0
        info.perform(.frame, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error != nil && info.resolvedShift == nil && !info.analysisShiftUsesFallback(b)
                   && info.analysisShiftWarning(b) == info.error && info.analysisShiftWarning(a) == nil,
                   "Failed Auto alignment marks the affected Shift without silently substituting zero when fallback is off")
        info.perform(.frame, context: context, queue: queue, cachedOnly: true)
        try expect(!info.busy && info.analysisShiftWarning(b) == info.error,
                   "An idle cache lookup preserves the failed alignment warning")
        for action in [InfoAction.cuts, .plots] {
            info.perform(action, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error != nil && info.analysisShiftWarning(b) == info.error && info.plotTrimError == nil,
                       "Cuts and Plots preserve the reason for failed automatic alignment beside Shift")
        }
        info.setShift("-", session: context.session)
        info.perform(.plots, context: context, queue: queue)
        try expect(!info.busy && info.error != nil && info.analysisShiftError(b) == info.error
                   && info.analysisShiftError(a) == nil && info.analysisShiftWarning(b) == nil,
                   "An invalid manual Shift identifies its field instead of showing an automatic alignment warning")
        info.setShift("0", session: context.session); info.plotTrim = 3
        info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error != nil && info.plotTrimError == info.error && info.analysisShiftError(b) == nil,
                   "Trimming all six frames identifies Trim while explicit zero Shift remains valid")
        info.plotTrim = 2
        try expect(info.plotTrimError == nil, "Reducing Trim to leave overlapping frames immediately clears its field error")
        info.plotTrim = -1
        try expect(info.plotTrimError != nil, "Negative Trim is invalid before processing")
        info.plotTrim = 0; info.setShift("", session: context.session)
        context.configuration.comparisonAutoShiftFallback = true
        for _ in 0..<2 {
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            info.inherit(context.session)
            try expect(info.error == nil && info.analysisShiftPlaceholder(b) == "Auto: 0" && info.analysisShiftUsesFallback(b)
                       && info.analysisShiftWarning(b) != nil && info.shift.isEmpty && context.session.shift(a, b) == nil,
                       "Fresh and cached fallback retain their warning and placeholder across view inheritance without remembering a detected zero")
        }
        context.session.rememberShift(1, a: a, b: b)
        info.perform(.frame, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.resolvedShift == 1 && info.analysisShiftPlaceholder(b) == "Auto: 1" && !info.analysisShiftUsesFallback(b)
                   && info.analysisShiftWarning(b) == nil && info.warnings.isEmpty,
                   "A reliable shared shift replaces the fallback and clears its warning")
        info.setShift("-1", session: context.session)
        try expect(info.analysisShiftWarning(b) == nil, "Entering a manual Shift immediately clears its automatic alignment warning")
        info.perform(.frame, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.frameReports.count == 2 && info.frameReports[0] != nil && info.frameReports[1] == nil && !info.analysisShiftUsesFallback(b),
                   "A frame outside the shifted source is absent while manual Shift clears the fallback warning")
        let preferences = context.textDisplay
        preferences.onlyDifferences = true
        info.showingFrame = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: InfoResultsView(info: info, context: context, queue: queue, availability: [:]).frame(width: 1050, height: 650))
        window.contentView = host; window.orderBack(nil)
        func diff(_ node: NSView) -> DiffColumnsView? {
            if let view = node as? DiffColumnsView { return view }
            return node.subviews.lazy.compactMap(diff).first
        }
        try await waitUntil { diff(host)?.textViews.count == 2 && diff(host)?.textViews[1].string.contains("No matching frame in this source.") == true }
        try expect(diff(host)?.textViews[0].string.contains("dovi_profile") == true
                   && diff(host)?.textViews[1].lines.first?.number == 1
                   && diff(host)?.textViews.allSatisfy({ $0.lines.allSatisfy { !$0.different } }) == true && preferences.onlyDifferences,
                   "An unmatched frame shows the full JSON and a plain message from the first line without highlights or changing Diff only")
        info.setShift("0", session: context.session)
        info.perform(.frame, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.frameReports.count == 2 && info.frameReports[0] == info.frameReports[1] && !info.analysisShiftUsesFallback(b),
                   "Explicit manual zero reads matching frames without an Auto warning")
        try await waitUntil { diff(host)?.textViews.count == 2 && diff(host)?.textViews.allSatisfy({ $0.string.isEmpty }) == true }
        try expect(preferences.onlyDifferences, "Valid matching frames restore the saved Diff only filter")
        info.frameIndex = 6
        info.perform(.frame, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.frameReports.count == 2 && info.frameReports.allSatisfy { $0 == nil },
                   "A frame beyond both RPUs remains absent on both sides")
        try await waitUntil { diff(host)?.textViews.count == 2 && diff(host)?.textViews.allSatisfy({ $0.string.contains("No matching frame in this source.") }) == true }
        print("PASS: Info Auto shift placeholders, cached fallback, reliable shift recovery and unmatched-frame display")
    }

    @MainActor private static func checkInfoSplitWidths(context configured: RemuxModel, sources: [URL]) async throws {
        let context = RemuxModel(), info = InfoModel(), queue = JobQueue()
        context.configuration = configured.configuration; context.tools = configured.tools
        let third = sources[0].deletingLastPathComponent().appendingPathComponent("info-third.mkv")
        try FileManager.default.copyItem(at: sources[0], to: third)
        info.setInputs(sources + [third], session: context.session); info.detectionAllowed = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: InfoView(info: info, context: context, queue: queue, openSubtitles: { _ in false }))
        window.orderBack(nil)
        func split(_ view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical { return split }
            return view.subviews.lazy.compactMap(split).first
        }
        func width() -> CGFloat {
            window.contentView?.layoutSubtreeIfNeeded()
            return split(window.contentView!)?.arrangedSubviews.first?.frame.width ?? 0
        }
        func show(_ tab: InfoTab, width expected: CGFloat) async throws {
            let previous = info.tab
            var widths: [CGFloat] = []
            let observer = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main) { notification in
                MainActor.assumeIsolated {
                    guard let view = notification.object as? NSSplitView, view.window === window, view.isVertical else { return }
                    // Measure completed layouts, not intermediate frames within AppKit's layout pass.
                    DispatchQueue.main.async {
                        if view.window === window { widths.append(width()) }
                    }
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            info.tab = tab
            // Allow the tab transition and its resize observations to finish.
            try await Task.sleep(for: .milliseconds(50))
            do { try await waitUntil { abs(width() - expected) < 1 } }
            catch { throw DoviRemuxerError("Info \(tab) divider: expected \(expected), got \(width())") }
            if previous != tab {
                try expect(widths.allSatisfy { abs($0 - expected) < 1 }, "Info \(previous) → \(tab) must not flash a different source width: \(widths)")
            }
        }
        func resize(_ expected: CGFloat) async throws {
            split(window.contentView!)!.setPosition(expected, ofDividerAt: 0)
            try await Task.sleep(for: .milliseconds(50))
            try expect(abs(width() - expected) < 1, "Native divider must resize to \(expected), got \(width())")
        }
        try await show(.information, width: 350)
        // AppKit asks this while validating menus. A split view that is its own delegate overflows the stack here.
        _ = split(window.contentView!)!.responds(to: #selector(NSSplitViewController.toggleSidebar(_:)))
        try await resize(385)
        try await show(.cuts, width: 385)
        try await show(.check, width: 385)
        try await resize(335)
        try await show(.plots, width: 335)
        try await show(.check, width: 335)
        try await show(.information, width: 335)
        try await resize(320)
        try await show(.cuts, width: 320)
        try await show(.check, width: 320)
        try await resize(400)
        try await show(.plots, width: 400)
        var selectorWidth: CGFloat?
        for (type, target, title) in [(RPUPlot.l1, 4000, "L1 Brightness"), (.saturation, 4000, "L8 Saturation · 4,000 nits"), (.l2, 4000, "L2 Trims · 4,000 nits"), (.saturation, 10000, "L8 Saturation · 10k nits")] {
            info.plotType = type; info.plotTarget = target
            try await waitUntil { controlElement(window.contentView!, title: title, role: .popUpButton) != nil }
            window.contentView?.layoutSubtreeIfNeeded()
            guard let selector = controlElement(window.contentView!, title: title, role: .popUpButton),
                  let trim = controlElement(window.contentView!, title: "Plot trim") else { throw DoviRemuxerError("Missing Plot controls") }
            let frame = controlFrame(selector), trimFrame = controlFrame(trim)
            if let selectorWidth { try expect(abs(frame.width - selectorWidth) < 1, "Plot selector width must not depend on level or target: \(selectorWidth), \(frame.width)") }
            else { selectorWidth = frame.width }
            try expect(frame.width > 0 && abs(frame.midY - trimFrame.midY) < 1,
                       "At minimum window width and maximum source width, the Plot selector and Trim stay on one row: \(frame), \(trimFrame)")
        }
        var previousPosition: CGFloat?
        for width in stride(from: 1050, through: 1250, by: 10) {
            window.setContentSize(NSSize(width: width, height: 650))
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
            guard let selector = controlElement(window.contentView!, title: "L8 Saturation · 10k nits", role: .popUpButton),
                  let trim = controlElement(window.contentView!, title: "Plot trim") else { throw DoviRemuxerError("Missing Plot controls after resizing") }
            let frame = controlFrame(selector), trimFrame = controlFrame(trim)
            let position = window.convertPoint(fromScreen: frame.origin).x
            guard let resultsPane = split(window.contentView!)?.arrangedSubviews.last else { throw DoviRemuxerError("Missing Info results pane") }
            let resultsFrame = window.convertToScreen(resultsPane.convert(resultsPane.bounds, to: nil))
            // Results content has 10 points of padding at its leading edge.
            try expect(abs(frame.midX - (resultsFrame.midX + 5)) < 1,
                       "Plot selector stays centered in the full results column: \(frame), \(resultsFrame)")
            if let previousPosition {
                try expect(abs(position - previousPosition) <= 11, "Resizing by 10 points must not make the Plot selector jump: \(previousPosition) → \(position)")
            }
            try expect(abs(frame.midY - trimFrame.midY) < 1, "Plot controls stay on one row during resizing")
            previousPosition = position
        }
        info.clearSources(context.session)
        info.setInputs([try RPUFixtures.file("cmv40_full_rpu.bin")], session: context.session)
        info.detectionAllowed = false; info.plotType = .l1; info.plotTarget = 100; info.plotTrim = 0
        info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && !info.plots.isEmpty, "Real RPU provides Plot menu targets: \(info.error ?? info.status)")
        func popup(_ view: NSView) -> NSPopUpButton? {
            if let popup = view as? NSPopUpButton, popup.accessibilityLabel() == "Plot" { return popup }
            return view.subviews.lazy.compactMap(popup).first
        }
        try await waitUntil { popup(window.contentView!)?.menu?.item(withTitle: "L8 Hue")?.submenu != nil }
        guard let option = popup(window.contentView!)?.menu?.item(withTitle: "L8 Hue")?.submenu?.items.first else {
            throw DoviRemuxerError("Missing native Plot submenu")
        }
        try expect(option.title == "100 nits" && NSApp.sendAction(option.action!, to: option.target, from: option),
                   "Native target menu dispatches the selected plot and target")
        try await waitUntil { info.plotType == .hue && info.plotTarget == 100
            && controlElement(window.contentView!, title: "L8 Hue · 100 nits", role: .popUpButton) != nil }
        let menu = popup(window.contentView!)?.menu
        try expect(menu?.item(withTitle: "L1 Brightness")?.state == .off
                   && menu?.item(withTitle: "L8 Hue")?.submenu?.items.first?.state == .on,
                   "Only the selected submenu target is checked")
        print("PASS: Report/Plots/Cuts/Check share the session divider down to 320 px; Plot selection stays fixed-width on one row")
    }
}
