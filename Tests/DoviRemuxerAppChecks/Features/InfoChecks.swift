import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfo(_ info: InfoModel, context: RemuxModel, queue: JobQueue, root: URL, a: URL, b: URL,
                                    window: NSWindow, navigation: CheckNavigation) async throws {
        try checkComparisonOptions(root: root, a: a, b: b)
        try await checkDiffScrolling()
        info.clearSources(context.session); info.setInputs([a, b], session: context.session)
        try await select(.info, window: window, navigation: navigation)
        try await checkInfoHeader(info, window: window)
        let count = queue.jobs.count
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy && !queue.hasWork }
        let fullMediaInfo = try ToolRunner().run(ToolCommand(context.tools!["mediainfo"], [a.path]), job: "reference", stage: "MediaInfo", capture: true)
        try expect(info.error == nil && info.reports.count == 2 && info.reports[0].contains(String(decoding: fullMediaInfo, as: UTF8.self))
                   && info.reports.allSatisfy { $0.contains("No Dolby Vision RPU") && $0.contains("MediaInfo\n\nGeneral") },
                   "One report combines the RPU result and the exact unfiltered mediainfo output for both sources")
        try expect(queue.jobs.count == count && context.lightRunners.isEmpty,
                   "Automatic reports inspect metadata without heavy work or extraction")
        try await checkAdaptiveSources(info, context: context, queue: queue, root: root, a: a, b: b, window: window)
        try await snapshot(window, name: "info-report")
        window.setContentSize(NSSize(width: 1050, height: 800))
        try await snapshot(window, name: "info-report-small")
        window.setContentSize(NSSize(width: 1200, height: 900))
        let preserved = info.inputs
        try await select(.remux, window: window, navigation: navigation)
        context.session.add([b])
        try await select(.info, window: window, navigation: navigation)
        try expect(info.inputs == preserved, "Switching modes does not overwrite an existing Info pair")
        if CommandLine.arguments.count > 2 {
            let fallback = context.configuration.comparisonAutoShiftFallback
            defer { context.configuration.comparisonAutoShiftFallback = fallback }
            let movie = URL(fileURLWithPath: CommandLine.arguments[2]), tools = context.tools!
            info.clearSources(context.session); info.setInputs([movie], session: context.session); info.sampleSeconds = 2
            info.extractRPU(context: context, queue: queue)
            try await waitUntil { !queue.hasWork && !info.busy }
            info.perform(.report, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.reports.count == 1 && info.reports[0].contains("Frames:") && info.reports[0].contains("Profile:"),
                       "GUI reads real sampled Dolby Vision metadata: \(info.error ?? info.status); reports=\(info.reports.map { String($0.prefix(180)) }); extraction=\(queue.jobs.last?.error ?? "OK")")
            let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
            guard let reference = service.cachedExtraction(movie, sampleSeconds: 2) else { throw DoviRemuxerError("Missing shared sampled RPU") }
            let second = root.appendingPathComponent("second.bin"), third = root.appendingPathComponent("third.bin")
            try FileManager.default.copyItem(at: reference, to: second); try FileManager.default.copyItem(at: reference, to: third)
            let retimed = root.appendingPathComponent("dv-25fps.mkv")
            _ = try ToolRunner().run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-r", "25", "-i", movie.path, "-t", "0.5", "-map", "0:v:0", "-c", "copy", retimed.path]), job: "fixture", stage: "Info FPS")
            info.clearSources(context.session); info.setInputs([retimed, reference], session: context.session); info.sampleSeconds = nil
            info.setShift("0", session: context.session)
            info.extractRPU(context: context, queue: queue)
            try await waitUntil { !queue.hasWork && !info.busy }
            info.perform(.cuts, context: context, queue: queue)
            try await waitUntil { !info.busy && !queue.hasWork }
            try expect(info.error == nil && info.cutResults.map(\.fps) == [25, MediaTime.defaultFPS], "Cuts retain each source FPS: detected container timing and fallback for standalone RPU")
            info.fps = "30"
            info.perform(.cuts, context: context, queue: queue)
            try await waitUntil { !info.busy && !queue.hasWork }
            try expect(info.error == nil && info.cutResults.map(\.fps) == [25, MediaTime.defaultFPS] && !info.needsFPSOverride, "Standalone RPU always uses 23.976; container FPS is detected and no irrelevant override is shown")
            info.perform(.report, context: context, queue: queue)
            try await waitUntil { !info.busy }
            let mixedDiff = TextDifference.compare(info.reports[0], info.reports[1])
            try expect(mixedDiff.contains { $0.left?.text == "MediaInfo" && $0.right?.text == "MediaInfo" && !$0.different },
                       "Container and standalone-RPU reports keep their MediaInfo section aligned")
            info.clearSources(context.session); info.setInputs([reference, second], session: context.session); info.sampleSeconds = nil; info.frameIndex = 5
            info.perform(.report, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.reports.count == 2 && info.reports.allSatisfy { $0.contains("Frames:") && $0.contains("MediaInfo\n\nNot applicable") },
                       "Standalone RPU reports retain the RPU summary and include a MediaInfo section anchor for mixed-source diffs")
            context.configuration.comparisonAutoShiftFallback = false
            info.showingFrame = true
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error != nil && info.frameReports.isEmpty, "Ambiguous short cuts require a manual shift")
            context.configuration.comparisonAutoShiftFallback = true
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.resolvedShift == 0 && !info.warnings.isEmpty && info.shift.isEmpty
                       && context.session.shift(reference, second) == nil,
                       "Optional Auto fallback shows a warning, leaves Auto empty and never remembers zero as a detected shift")
            try await snapshot(window, name: "info-fallback-footer")
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(!info.warnings.isEmpty && context.session.shift(reference, second) == nil,
                       "Cached fallback retains its warning and cannot poison the app-wide shift cache")
            context.session.rememberShift(1, a: reference, b: second)
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.resolvedShift == 1 && info.warnings.isEmpty && info.shift.isEmpty,
                       "A later app-wide detected shift supersedes a cached fallback while preserving Auto")
            info.setShift("", session: context.session)
            let fallbackComparison = try service.compare([RPUComparisonInput(reference, shift: 0), RPUComparisonInput(second)],
                trimStart: 0, trimEnd: 0, allowZeroShiftFallback: true, runner: ToolRunner())
            try expect(fallbackComparison[1].shiftFallback && !fallbackComparison[0].shiftFallback,
                       "RPU normalization identifies the specific donor that needed fallback")
            var hybridOptions = HybridOptions(input: reference, configuration: context.configuration)
            hybridOptions.output = .rpu
            let hybridPlan = try HybridPlan(base: reference, donor: second, options: hybridOptions)
            do { _ = try hybridPlan.prepare(service: service, runner: ToolRunner()); throw DoviRemuxerError("Hybrid used Info fallback") }
            catch CutAlignmentError.insufficientCuts { }
            context.configuration.comparisonAutoShiftFallback = false
            info.setShift("-", session: context.session)
            info.perform(.frame, context: context, queue: queue)
            try expect(!info.busy && info.error?.contains("Invalid shift") == true, "Incomplete manual shift is rejected rather than treated as Auto")
            info.frameIndex = 0; info.setShift("-1", session: context.session)
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.resolvedShift == -1 && info.frameReports.count == 2 && info.frameReports[1] == nil,
                       "Negative manual shift maps A frame zero outside B without substituting a different frame")
            info.setShift("", session: context.session)
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error != nil && info.resolvedShift == nil && info.shift.isEmpty, "Clearing shift restores automatic alignment instead of retaining the manual value")
            info.frameIndex = 5; info.setShift("0", session: context.session)
            info.perform(.frame, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.frameReports.count == 2 && info.frameReports[0] == info.frameReports[1], "Manual shift reads equivalent real RPU frames")
            try expect(info.showingFrame && info.reports.count == 2, "Frame inspection retains the combined reports")
            try await snapshot(window, name: "info-rpu-frame")
            info.sampleSeconds = 2
            window.setContentSize(NSSize(width: 1050, height: 800))
            try await snapshot(window, name: "info-sample-small")
            window.setContentSize(NSSize(width: 1200, height: 900))
            info.sampleSeconds = nil
            info.showingFrame = false
            try await waitUntil { !info.busy }
            info.perform(.cuts, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.cutResults.count == 2 && info.cutResults[0].cuts == info.cutResults[1].cuts,
                       "Paired cuts are available independently of export: \(info.error ?? info.status)")
            try await checkSelectedRPUAnalysis(context: context, queue: queue, root: root, sources: [reference, second, third], movie: retimed)
            info.tab = .plots; info.plotTrim = 0; info.perform(.plots, context: context, queue: queue)
            try await waitUntil { !info.busy }
            try expect(info.error == nil && info.plots.count == 2 && info.plots.allSatisfy { $0.flatMap(NSImage.init(contentsOf:)) != nil }, "Both real dovi_tool plots are cached and displayable")
            try await snapshot(window, name: "info-rpu-plots")
            let originalPlots = info.plots
            info.plotTrim = 1
            info.perform(.plots, context: context, queue: queue)
            try await waitUntil { !info.busy }
            let plotFrames = try service.summary(reference, runner: ToolRunner()).frames
            try expect(info.error == nil && info.plotCaption.hasPrefix("A: 1–\(plotFrames - 2)") && info.plots != originalPlots,
                       "Symmetric plot trim changes both ends of the aligned range and its cached PNGs")
            window.setContentSize(NSSize(width: 1050, height: 800))
            try await snapshot(window, name: "info-rpu-plots-small")
            window.setContentSize(NSSize(width: 1200, height: 900))
            info.visiblePlot = 1
            try expect(context.session.shift(reference, second) == 0, "The ordered pair retains its resolved shift for this session")
        } else { print("SKIP: Info with real Dolby Vision metadata requires --sample") }
        try await checkPlotAvailability(info, context: context, queue: queue, window: window)
        try await checkCutsShiftEditing(info, context: context, queue: queue, root: root, window: window)
        let l5Source = root.appendingPathComponent("info-l5-bars.mkv")
        try FileManager.default.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: l5Source)
        info.clearSources(context.session); info.setInputs([l5Source], session: context.session)
        info.tab = .l5; info.sampleSeconds = 1
        try await waitUntil { info.captureVideo?.duration == 4 && !info.busy }
        info.captureIndex = 10
        info.perform(.capture, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.captured?.video.width == 128 && info.area == ActiveArea(top: 8, bottom: 24, left: 12, right: 20) && info.error == nil,
                   "L5 decodes a bounded real keyframe and shows exact detected geometry without requiring Dolby Vision")
        try expect(info.captureFPS == 5 && abs((info.captured?.seconds ?? -1) - 2) < 0.001 && !info.needsFPSOverride,
                   "L5 selects frame 10 at 2 seconds without manual FPS: frame \(info.captureIndex), time \(info.captured?.seconds ?? -1), FPS \(info.captureFPS)")
        let preview = info.captured?.image
        info.area.top = 9; info.tab = .information; info.sampleSeconds = 2; info.tab = .l5
        try expect(info.captured?.image == preview && info.area.top == 9, "Global sample changes preserve the L5 preview and manual margins")
        info.sampleSeconds = nil; info.area.top = 8
        try await snapshot(window, name: "info-l5-corners")
        try await checkL5Presentation(info, context: context, window: window)
        context.configuration.l5ToneMap = .none
        try await waitUntil { info.captured == nil }
        try expect(context.session.history.contains { $0.url.lastPathComponent == "generic-job-copy.mkv" }, "Queue results are available in session source menus")
        try await select(.remux, window: window, navigation: navigation)
    }
    @MainActor private static func checkCutsShiftEditing(_ info: InfoModel, context: RemuxModel, queue: JobQueue, root: URL, window: NSWindow) async throws {
        let a = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin"), b = root.appendingPathComponent("cuts-donor.bin")
        try FileManager.default.copyItem(at: a, to: b)
        info.clearSources(context.session); info.setInputs([a, b], session: context.session); info.tab = .cuts
        info.setShift("0", session: context.session)
        info.perform(.cuts, context: context, queue: queue)
        try await waitUntil { !info.busy && info.cutResults.count == 2 }
        let originals = info.cutResults.map(\.cuts)
        try expect(originals.allSatisfy { !$0.frames.isEmpty }, "Both real RPU fixtures have cuts for Shift and export checks")
        let host = window.contentView!
        NSApplication.shared.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await snapshot(window, name: "info-cuts-export")
        func views<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, type) }
        }
        func shiftPoint() throws -> NSPoint {
            guard let field = controlElement(host, title: "Shift " + b.lastPathComponent, role: .textField) else {
                throw DoviRemuxerError("Missing Cuts Shift field")
            }
            let frame = controlFrame(field)
            return window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        }
        func tap(_ point: NSPoint) async throws {
            // Go through the application event loop, including its local mouse monitor.
            click(window, at: point, throughApplication: true)
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        func edit(_ text: String) async throws -> NSTextView {
            try await tap(shiftPoint())
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { throw DoviRemuxerError("Missing Cuts Shift editor") }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return editor
        }
        let backgroundEditor = try await edit("2")
        try expect(info.shift == "0", "Typing Shift does not commit before leaving the field")
        try await tap(host.convert(NSPoint(x: 5, y: 5), to: nil))
        try await waitUntil { !info.busy && info.shift == "2" && info.cutResults.count == 2 }
        try expect(window.firstResponder !== backgroundEditor && info.resolvedShift == 2, "Clicking application background dismisses the field and commits Shift")

        let editor = try await edit("4")
        try await tap(shiftPoint())
        try expect(window.firstResponder === editor && info.shift == "2", "Clicking within an edited field retains focus without committing")
        guard let diff = views(host, DiffColumnsView.self).first else { throw DoviRemuxerError("Missing Cuts diff") }
        let text = diff.textViews[0]
        try await tap(text.convert(NSPoint(x: 15, y: 8), to: nil))
        try await waitUntil { !info.busy && info.shift == "4" && info.cutResults.count == 2 }
        try expect(window.firstResponder !== editor && info.cutResults.map(\.cuts) == originals && info.resolvedShift == 4,
                   "Clicking the diff commits Shift, safely rebuilds Cuts menus and preserves original export frames")
        let expected = originals[1].frames.map { String($0 - 4) }.joined(separator: "\n")
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            guard let diff = views(host, DiffColumnsView.self).first, diff.textViews.count == 2 else { return false }
            return diff.textViews[1].string.trimmingCharacters(in: .newlines) == expected
        }
        guard let updated = views(host, DiffColumnsView.self).first else { throw DoviRemuxerError("Missing updated Cuts diff") }

        // Existing native text selection must keep working after the field has resigned.
        let selectable = updated.textViews[0]
        window.makeFirstResponder(selectable)
        selectable.setSelectedRange(NSRange(location: 0, length: selectable.string.utf16.count))
        try expect(selectable.selectedRange().length == selectable.string.utf16.count && selectable.isSelectable,
                   "Diff text remains selectable after Shift commit")
        info.setShift("0", session: context.session)
        try await waitUntil { !info.busy && info.cutResults.count == 2 }
        print("PASS: native background/diff clicks commit Cuts Shift without stale menu indexing; field clicks retain focus and original export frames stay unchanged")
    }
    @MainActor private static func checkPlotAvailability(_ info: InfoModel, context: RemuxModel, queue: JobQueue, window: NSWindow) async throws {
        let tools = context.tools!, runner = ToolRunner(timeout: 20)
        let service = context.rpuServiceFor(tools, temp: context.configuration.tempURL)
        let a = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        let b = try service.sync(RPUFixtures.file("cmv40_full_rpu.bin"), baseFrames: 108, shift: 0, runner: runner)
        info.clearSources(context.session); info.setInputs([a, b], session: context.session); info.sampleSeconds = nil
        info.tab = .plots; info.setShift("0", session: context.session)
        info.plotTrim = 0; info.plotType = .l2; info.plotTarget = 100
        info.perform(.plots, context: context, queue: queue)
        // The window can start its own refresh between this read and its results.
        try await waitUntil { !info.busy && (info.error != nil || info.availablePlotTypes == RPUPlot.allCases) }
        try expect(info.error == nil && info.availablePlotTargets(.l2) == [100, 600, 1000] && info.availablePlotTargets(.l8) == [100],
                   "Plot menus expose the union of each level's real targets across the current pair")
        try expect(info.plots.count == 2 && info.plots[0] != nil && info.plots[1] == nil && info.visiblePlot == 0,
                   "Missing L2 target leaves a placeholder for B, without fabricating or requesting a plot")
        window.setContentSize(NSSize(width: 1050, height: 800))
        try await snapshot(window, name: "info-plot-one-sided")
        func clickCanvas() {
            click(window, at: NSPoint(x: window.contentView!.bounds.midX, y: window.contentView!.bounds.height - 300))
        }
        let before = context.logs.filter { $0.level == .command }.count
        clickCanvas()
        try await waitUntil { info.visiblePlot == 1 }
        try await snapshot(window, name: "info-plot-missing")
        clickCanvas()
        try await waitUntil { info.visiblePlot == 0 }
        try expect(context.logs.filter { $0.level == .command }.count == before, "Clicking the plot and placeholder switches both ways without processing or writing files")
        info.plotTarget = 600; info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.plots.count == 2 && info.plots.allSatisfy { $0 != nil }, "A shared L2 target generates both corresponding plots")
        info.plotType = .l8
        try expect(info.plotTarget == 100, "Selecting L8 replaces an unavailable L2 target with L8's first available target")
        info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.plots.count == 2 && info.plots[0] == nil && info.plots[1] != nil && info.visiblePlot == 1,
                   "When only B has L8, the first displayed side is its real plot and A remains a clickable placeholder")
        try await snapshot(window, name: "info-plot-l8")
        info.plotTarget = 4000; info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.plotType == .l1 && info.plotTarget == 4000 && info.plots.allSatisfy { $0 != nil },
                   "An unavailable level/target falls back to L1 while retaining the last nit preference")
        info.clearSources(context.session); info.setInputs([a], session: context.session); info.plotType = .l8; info.plotTarget = 100
        info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.plotType == .l1 && info.availablePlotTypes == [.l1, .l2]
                   && info.plots.count == 1 && info.plots[0] != nil, "Removing the L8 source removes its plot types and falls back to single-source L1")
        info.plotTrim = 1000; info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error != nil && info.plots.isEmpty && info.availablePlotTargets(.l2) == [100, 600, 1000],
                   "Invalid trimming preserves discovered availability while reporting the range error")
        info.plotTrim = 0; info.perform(.plots, context: context, queue: queue)
        try await waitUntil { !info.busy }
        try expect(info.error == nil && info.plots.count == 1, "Correcting the range recovers from an uncached plot failure")
        window.setContentSize(NSSize(width: 1200, height: 900))
        print("PASS: real RPU plot availability, per-level target union, automatic target/fallback selection, clickable missing-side canvas and range-error recovery")
    }
    @MainActor private static func checkL5Presentation(_ info: InfoModel, context: RemuxModel, window: NSWindow) async throws {
        let modes = L5PreviewPreferences.Mode.allCases
        func find(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.segmentCount == modes.count,
               modes.indices.allSatisfy({ control.label(forSegment: $0) == modes[$0].title }) { return control }
            return view.subviews.lazy.compactMap(find).first
        }
        let host = window.contentView!
        try await waitUntil { host.layoutSubtreeIfNeeded(); return find(host) != nil }
        guard let control = find(host), let image = info.captured?.image, let source = info.captureSource else {
            throw DoviRemuxerError("Missing L5 presentation control or preview")
        }
        let stamp = try FileStamp(image), commands = context.logs.filter { $0.level == .command }.count
        for mode in [L5PreviewPreferences.Mode.topLeft, .full, .corners] {
            control.selectedSegment = modes.firstIndex(of: mode)!
            control.sendAction(control.action, to: control.target)
            try await waitUntil { context.l5Preview.mode(source) == mode }
            if mode == .topLeft { try await snapshot(window, name: "info-l5-single-corner") }
            if mode == .full { try await snapshot(window, name: "info-l5-full-frame") }
        }
        try expect(try FileStamp(image) == stamp && info.captured?.image == image
                   && context.logs.filter { $0.level == .command }.count == commands,
                   "L5 presentation changes reuse the same screenshot without tool calls or image writes")
    }
    @MainActor static func checkInfoAnalysisRetry(context configured: RemuxModel, sources: [URL]) async throws {
        let context = auditContext(configured), info = InfoModel(configuration: configured.configuration)
        context.session.add(sources)
        context.analysis.synchronize(context, preferred: [], loadAllReports: false)
        context.analysis.cancel()
        info.inherit(context.session)
        info.tab = .cuts
        let host = NSHostingView(rootView: InfoView(info: info, context: context, queue: JobQueue(), openSubtitles: { _ in false }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 515), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }

        let source = sources[1], retained = sources[0]
        try expect(context.analysis.issue(source) != nil && info.usesSourceList, "A cancelled analysis is shown in the Info source list")
        try await pressControl("Retry analysis for \(source.lastPathComponent)", in: window, role: .button)
        try await waitUntil { context.analysis.reads[source]?.status == .ready }
        try expect(context.analysis.issue(retained) != nil && info.comparisonSources == sources,
                   "Retry reads only the selected source and keeps all sources in the list")
        func referenceValue() -> String? {
            windowControl(window, title: "Reference \(source.lastPathComponent)", role: .button)
                .flatMap { controlAttribute($0, "accessibilityValue") as? String }
        }
        try expect(referenceValue() == "Not selected", "Accessibility identifies an inactive reference")
        try await pressControl("Reference \(source.lastPathComponent)", in: window, role: .button)
        try await waitUntil { info.analysisReference == source && referenceValue() == "Selected" }
        print("PASS: Info source-list Retry preserves other sources and announces the reference selection")
    }

    @MainActor private static func checkAdaptiveSources(_ info: InfoModel, context: RemuxModel, queue: JobQueue,
                                                        root: URL, a: URL, b: URL, window: NSWindow) async throws {
        let c = root.appendingPathComponent("C.2022.ts"), original = info.reports, jobs = queue.jobs.count
        info.selectAnalysisSource(a)
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.analysisInputs == [a] && info.reports == [original[0]] && queue.jobs.count == jobs,
                   "Selecting the reference previews one cached report without scheduling work")
        info.selectAnalysisSource(b); info.addComparisonInputs([c], session: context.session)
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.usesSourceList && info.analysisInputs == [a, b] && info.reports == original,
                   "Adding source three switches layouts without discarding the active pair or reports")
        info.selectAnalysisSource(c)
        info.perform(.report, context: context, queue: queue)
        try await waitUntil { !info.busy && !queue.hasWork }
        try expect(info.error == nil && info.reports.count == 2, "The third source can be compared with the reference")
        let thirdReport = info.reports[1]
        info.setAnalysisReference(c, session: context.session); info.selectAnalysisSource(b)
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.reports == [thirdReport, original[1]], "Changing the reference reuses each source report in the new order")
        try await snapshot(window, name: "info-report-source-list")
        info.setShift("4", session: context.session)
        info.removeComparisonInput(a, session: context.session)
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(!info.usesSourceList && info.inputs == [c, b] && info.analysisReference == c && info.shift == "4"
                   && info.reports == [thirdReport, original[1]], "Returning to two sources keeps the reference on the left, its shift and reports")
        info.swapInputs(context.session); info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.inputs == [b, c] && info.analysisReference == b && info.shift == "-4"
                   && info.reports == [original[1], thirdReport], "Swap reverses both report orientation and the manual shift")
        info.selectAnalysisSource(b); info.swapInputs(context.session)
        try expect(info.analysisInputs == [c] && info.analysisReference == c, "Swapping a single-source preview keeps single preview of the new reference")
        info.tab = .cuts
        try expect(info.usesSourceList, "Cuts keeps its source list with only two sources")
        info.tab = .information; info.clearSources(context.session); info.setInputs([a, b], session: context.session)
        info.setAnalysisReference(a, session: context.session); info.selectAnalysisSource(b)
        let before = context.logs.filter { $0.level == .command }.count
        info.perform(.report, context: context, queue: queue, cachedOnly: true)
        try expect(info.reports == original && context.logs.filter { $0.level == .command }.count == before,
                   "Restoring the original pair performs no external commands")
    }
    @MainActor static func checkComparisonCardClicks(context: RemuxModel, queue: JobQueue, sources: [URL]) async throws {
        let model = InfoModel(comparison: true)
        model.setInputs(sources, session: SourceSession())
        let host = NSHostingView(rootView: RPUComparisonView(info: model, context: context, queue: queue))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil { window.isKeyWindow && NSApp.isActive }
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        try await snapshot(window, name: "rpu-card-clicks")
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func referencePositions() throws -> [CGFloat] {
            try sources.map { source in
                guard let control = controlElement(host, title: "Comparison reference: \(source.lastPathComponent)") else {
                    throw DoviRemuxerError("Missing comparison reference")
                }
                return controlFrame(control).midY
            }
        }
        let initialPositions = try referencePositions()
        let compactStep = abs(initialPositions[0] - initialPositions[1])
        let controlsStep = abs(initialPositions[1] - initialPositions[2])
        try expect(controlsStep > compactStep + 20, "The Base card omits the unused controls row")
        model.originals = true
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        let originalPositions = try referencePositions()
        try expect(fields(host).allSatisfy { $0.placeholderString != "Auto" }
                   && abs(abs(originalPositions[1] - originalPositions[2]) - compactStep) < 0.5,
                   "Original RPU mode hides inactive Shift controls and keeps every card compact")
        model.originals = false
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        let shifts = fields(host).filter { $0.placeholderString == "Auto" }.sorted {
            let a = host.convert($0.bounds, from: $0).midY, b = host.convert($1.bounds, from: $1).midY
            return host.isFlipped ? a < b : a > b
        }
        try expect(shifts.count == 2, "Both donor cards expose a native Shift field")
        let second = host.convert(shifts[0].bounds, from: shifts[0])
        let third = host.convert(shifts[1].bounds, from: shifts[1])
        func tap(_ point: NSPoint) async throws {
            click(window, at: host.convert(point, to: nil))
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        try await pressControl(sources[1].lastPathComponent, in: window, role: .button, throughApplication: true)
        try await waitUntil { model.comparedSource == sources[1] }
        try await pressControl(sources[2].lastPathComponent, in: window, role: .button, throughApplication: true)
        try await waitUntil { model.comparedSource == sources[2] }
        try await waitUntil {
            [sources[1], sources[2]].map { source in
                controlElement(host, title: source.lastPathComponent, role: .button)
                    .flatMap { controlAttribute($0, "accessibilityValue") as? String }
            } == ["Not selected", "Selected"]
        }
        try await pressControl("Inject \(sources[1].lastPathComponent)", in: window)
        try await Task.sleep(for: .milliseconds(20))
        try expect(model.comparisonInject.contains(sources[1]) && model.comparedSource == sources[2], "Inject checkbox toggles without selecting its card")
        guard let inject = controlElement(host, title: "Inject \(sources[1].lastPathComponent)") else { throw DoviRemuxerError("Missing Inject control") }
        let injectFrame = controlFrame(inject)
        let labelPoint = window.convertPoint(fromScreen: NSPoint(x: injectFrame.maxX - 3, y: injectFrame.midY))
        try await tap(host.convert(labelPoint, from: nil))
        try expect(!model.comparisonInject.contains(sources[1]) && model.comparedSource == sources[2], "Inject label toggles without selecting its card")
        try await tap(NSPoint(x: second.minX - 20, y: second.midY))
        try expect(model.comparedSource == sources[2], "The Shift label does not select its card")
        try await tap(NSPoint(x: second.midX, y: second.midY))
        try expect(model.comparedSource == sources[2] && shifts[0].currentEditor() != nil, "Shift remains editable without selecting its card")
        guard let editor = shifts[0].currentEditor() as? NSTextView else { throw DoviRemuxerError("Missing native Shift editor") }
        editor.insertText("12", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(20))
        try expect(model.comparisonShifts[sources[1]] == nil, "Typing a numeric setting does not start analysis before commit")
        editor.insertNewline(nil)
        try await waitUntil { model.comparisonShifts[sources[1]] == "12" }
        try await tap(NSPoint(x: second.midX, y: second.midY))
        guard let nextEditor = fields(host).first(where: { $0.placeholderString == "Auto" && $0.currentEditor() != nil })?.currentEditor() as? NSTextView else { throw DoviRemuxerError("Missing reopened Shift editor") }
        nextEditor.insertText("15", replacementRange: NSRange(location: 0, length: nextEditor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(20))
        window.makeFirstResponder(nil)
        try await waitUntil { model.comparisonShifts[sources[1]] == "15" }
        try await tap(NSPoint(x: second.midX, y: second.midY))
        guard let transferEditor = shifts[0].currentEditor() as? NSTextView else { throw DoviRemuxerError("Missing Shift editor before focus transfer") }
        transferEditor.insertText("16", replacementRange: NSRange(location: 0, length: transferEditor.string.utf16.count))
        click(window, at: host.convert(NSPoint(x: third.midX, y: third.midY), to: nil), throughApplication: true)
        try await waitUntil { model.comparisonShifts[sources[1]] == "16" && shifts[1].currentEditor() != nil }
        try expect(model.comparedSource == sources[2], "A native click in another field commits the previous Shift and transfers focus without selecting its card")
        window.makeFirstResponder(nil)
        try await pressControl("Comparison reference: \(sources[1].lastPathComponent)", in: window)
        try await Task.sleep(for: .milliseconds(20))
        try expect(model.comparisonReference == sources[1] && model.comparedSource == sources[2], "The reference button changes only the comparison reference")
        try await pressControl("Remove \(sources[2].lastPathComponent)", in: window)
        try await Task.sleep(for: .milliseconds(20))
        try expect(!model.comparisonSources.contains(sources[2]) && model.comparedSource != sources[2], "Remove deletes the source without reselecting it")
        model.comparedSource = sources[0]
        model.comparisonInject = [sources[1]]; model.setComparisonShift("24", source: sources[1])
        try await pressControl("Working base: \(sources[1].lastPathComponent)", in: window)
        try await Task.sleep(for: .milliseconds(20))
        try expect(model.comparisonBase == sources[1] && model.comparisonReference == sources[1]
                   && model.comparedSource == sources[0] && model.comparisonInject.isEmpty,
                   "The Base pin changes the working base without selecting its card or changing the comparison reference")
        let pinned = try sources.prefix(2).map { source -> CGFloat in
            guard let control = controlElement(host, title: "Working base: \(source.lastPathComponent)") else {
                throw DoviRemuxerError("Missing Base pin")
            }
            return controlFrame(control).midY
        }
        try expect(pinned[1] > pinned[0] && model.comparisonSources == Array(sources.prefix(2)),
                   "The Base is displayed first without changing the stored insertion order")
        try await pressControl("Working base: \(sources[0].lastPathComponent)", in: window)
        try await Task.sleep(for: .milliseconds(20))
        guard let firstPin = controlElement(host, title: "Working base: \(sources[0].lastPathComponent)"),
              let secondPin = controlElement(host, title: "Working base: \(sources[1].lastPathComponent)") else {
            throw DoviRemuxerError("Missing Base pins after restoring Base")
        }
        try expect(controlFrame(firstPin).midY > controlFrame(secondPin).midY
                   && model.comparisonReference == sources[1] && model.comparedSource == sources[0],
                   "Changing Base back restores insertion order and preserves both preview choices")
        print("PASS: compact source cards preserve Inject, Shift editing, independent reference/Base selection, display-only pinning and removal")
        try await checkInfoSourceLayout(context: context, sources: sources, window: window)
    }

    @MainActor private static func infoTabsFrame(_ window: NSWindow) throws -> NSRect {
        func find(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == InfoTab.allCases.filter({ $0 != .levels }).count { return picker }
            return view.subviews.lazy.compactMap(find).first
        }
        let root = window.contentView!
        root.layoutSubtreeIfNeeded()
        guard let picker = find(root) else { throw DoviRemuxerError("Missing native Info tabs") }
        return root.convert(picker.bounds, from: picker)
    }

    @MainActor private static func checkSelectedRPUAnalysis(context: RemuxModel, queue: JobQueue, root: URL, sources: [URL], movie: URL) async throws {
        let invalid = root.appendingPathComponent("invalid-extra.bin")
        try Data("invalid RPU".utf8).write(to: invalid)
        let missing = root.appendingPathComponent("process-missing.mkv")
        try FileManager.default.linkItem(at: movie, to: missing)
        let model = InfoModel(comparison: true), session = SourceSession()
        model.setInputs(sources + [invalid, missing], session: session)
        model.tab = .information; model.comparisonTrim = 1; model.frameIndex = 5
        for source in sources.dropFirst() { model.setComparisonShift("0", source: source) }
        model.comparedSource = sources[1]
        let lastAvailabilityLog = context.logs.last?.id
        let fullStates = model.rpuAvailability(context: context, queue: queue)
        try expect(sources.allSatisfy { fullStates[$0] == .available } && fullStates[missing] == .missing
                   && context.logs.last?.id == lastAvailabilityLog,
                   "Source availability distinguishes ready raw RPU and missing container RPU without running tools")
        model.sampleSeconds = 0.137
        try expect(model.rpuAvailability(context: context, queue: queue)[sources[0]] == .missing,
                   "A full RPU does not masquerade as an available sample")
        model.extractRPU([sources[0]], context: context, queue: queue)
        try await waitUntil { !queue.hasWork }
        try expect(model.rpuAvailability(context: context, queue: queue)[sources[0]] == .available, "The exact requested RPU sample becomes available")
        model.fps = "30"
        try expect(model.rpuAvailability(context: context, queue: queue)[sources[0]] == .available && !model.needsFPSOverride, "Raw RPU always uses the same 23.976 sample, regardless of an irrelevant FPS override")
        model.fps = ""; model.sampleSeconds = nil
        let jobs = queue.jobs.count
        model.refresh(context: context, queue: queue)
        try await waitUntil { !model.busy }
        try expect(model.error == nil && Set(model.comparison.map(\.source)) == Set(sources.prefix(2)) && queue.jobs.count == jobs,
                   "Automatic RPU analysis prepares only the displayed pair, leaving other donors and the heavy queue untouched")
        model.setComparisonShift("0", source: missing)
        model.comparedSource = missing; model.refresh(context: context, queue: queue)
        try await waitUntil { !model.busy }
        try expect(model.error == nil && model.rpuAvailability(context: context, queue: queue)[missing] == .missing
                   && model.reports.isEmpty && model.frameReports.isEmpty && queue.jobs.count == jobs && context.lightRunners.isEmpty,
                   "Selecting a container without cached RPU requires explicit extraction and does not enqueue it automatically")
        model.comparedSource = invalid; model.refresh(context: context, queue: queue)
        try await waitUntil { !model.busy }
        try expect(model.error != nil, "An invalid selected RPU reports its failure")
        try await Task.sleep(for: .milliseconds(100))
        let lastLog = context.logs.last?.id
        model.comparedSource = sources[1]; model.refresh(context: context, queue: queue)
        try await waitUntil { !model.busy }
        try expect(model.error == nil && model.frameIndex == 5 && context.logs.last?.id == lastLog,
                   "Returning to a prepared pair uses its cache and preserves the chosen frame after another donor failed")
        model.processRPUs(context: context, queue: queue)
        try expect(model.rpuAvailability(context: context, queue: queue)[missing] == .queued,
                   "Process RPUs also marks its planned missing extraction as queued")
        try await waitUntil { !queue.hasWork }
        let processed = Array(queue.jobs.dropFirst(jobs))
        try expect(processed.count == 4 && processed.prefix(2).allSatisfy { $0.status == .done } && processed[2].status == .failed && processed[3].status == .done
                   && Set(model.comparison.map(\.source)) == Set(sources + [missing]),
                   "Process RPUs prepares every donor sequentially and retains successful results when one donor fails")
        let unused = model.comparison.first { $0.source == sources[2] }!.normalized
        try FileManager.default.removeItem(at: unused)
        model.comparedSource = sources[1]; model.frameIndex = 6
        model.perform(.frame, context: context, queue: queue)
        try await waitUntil { !model.busy }
        try expect(model.error == nil && model.frameReports.count == 2,
                   "Frame inspection leases only the displayed pair and ignores a deleted intermediate file belonging to another donor")
    }

    @MainActor private static func checkInfoHeader(_ info: InfoModel, window: NSWindow) async throws {
        for width in [1050.0, 1200.0] {
            window.setContentSize(NSSize(width: width, height: 900))
            info.tab = .information; info.sampleSeconds = nil
            try await Task.sleep(for: .milliseconds(50))
            let initial = try infoTabsFrame(window)
            try expect(abs(initial.midX - window.contentView!.bounds.midX) <= 0.5,
                       "Info tabs are centered on the window independently of Sample: \(initial), content \(window.contentView!.bounds)")
            for sample: Double? in [nil, 2] {
                info.sampleSeconds = sample
                for tab in InfoTab.allCases {
                    info.tab = tab
                    try await Task.sleep(for: .milliseconds(30))
                    try expect(windowControl(window, title: "Subfolders") != nil && controlElement(window.contentView!, title: "Subfolders") == nil,
                               "Subfolders stays in the window toolbar across all Info tabs")
                    try expect(try infoTabsFrame(window) == initial, "Info tabs stay in place across tabs with Sample on or off")
                }
                if width == 1050, sample != nil {
                    info.tab = .information
                    try await snapshot(window, name: "info-header-sample-small")
                }
            }
        }
        info.tab = .information; info.sampleSeconds = nil
    }

    @MainActor private static func checkComparisonOptions(root: URL, a: URL, b: URL) throws {
        let model = InfoModel(comparison: true), session = SourceSession(), c = root.appendingPathComponent("C.2022.ts")
        model.setInputs([a, b, c], session: session)
        try expect(try model.comparisonLevels() == [1, 2, 3, 8, 9, 10] && !model.injectL4 && model.comparisonInject.isEmpty,
                   "Comparison defaults to the CM4 preset with L4 and per-source injection off")
        model.injectL4 = true
        try expect(try model.comparisonLevels() == [1, 2, 3, 8, 9, 10, 4], "CM4 optionally includes L4")
        model.injectPreset = .cm29
        try expect(try model.comparisonLevels() == [1, 2, 4], "CM2.9 selects L1/L2 and the optional L4")
        model.injectPreset = .custom; model.customInjectLevels = "9,11,254"
        try expect(try model.comparisonLevels() == [9, 11, 254], "Custom levels replace the preset and ignore its separate L4 toggle")
        model.comparisonInject = [b]; model.setComparisonShift("24", source: b)
        model.toggleAllComparisonInject()
        try expect(model.comparisonInject == [b, c] && model.allComparisonInjected && model.comparisonShifts[b] == "24",
                   "Inject all completes a partial selection and excludes the working base without changing shifts")
        model.toggleAllComparisonInject()
        try expect(model.comparisonInject.isEmpty && !model.allComparisonInjected, "A second Inject all clears every donor")
        model.comparisonReference = b; model.comparedSource = a
        try expect(model.comparisonBase == a && model.comparisonReference == b && model.comparedSource == a,
                   "The working base can be the right-hand comparison against a separate checksum reference")
        model.comparisonInject = [b, c]; model.setComparisonBase(c)
        try expect(model.comparisonReference == b && model.comparisonInject == [b] && model.comparisonShifts.isEmpty,
                   "Changing the working base preserves the comparison reference, resets shifts and disables injection on the new base")
        model.removeComparisonInput(b, session: session)
        try expect(model.comparisonReference == c && model.comparisonInject.isEmpty,
                   "Removing the comparison reference falls back to the working base and removes stale inject selections")
    }
}
