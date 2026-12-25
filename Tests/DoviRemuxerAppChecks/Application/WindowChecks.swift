import AppKit
import Observation
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor @Observable private final class LogFollowCheckState {
    var mode = LogFollowMode.following
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkComparisonColumn() async throws {
        let context = RemuxModel(), navigation = CheckNavigation(), info = InfoModel()
        navigation.section = .comparison
        info.tab = .cuts
        let host = NSHostingView(rootView: AppView(model: context, queue: JobQueue(),
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), info: info))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func splitter() -> NSSplitView? {
            host.layoutSubtreeIfNeeded()
            return splitViews(in: host).first { $0.isVertical }
        }
        func width() -> CGFloat { splitter()?.arrangedSubviews.first?.frame.width ?? 0 }
        try await waitUntil { abs(width() - 390) < 1 }
        guard let split = splitter() else { throw DoviRemuxerError("Missing RPU Compare splitter") }
        split.setPosition(420, ofDividerAt: 0)
        try await waitUntil { abs(width() - 420) < 1 }

        navigation.section = .info
        try await waitUntil { splitter() !== split && abs(width() - 350) < 1 }
        navigation.section = .comparison
        try await waitUntil { splitter() !== split && abs(width() - 420) < 1 }
        print("PASS: RPU Compare restores its source width after navigation and keeps a separate width from Info")
    }

    @MainActor static func checkLogLayout() async throws {
        try await checkSharedRulesColumn()
        let model = RemuxModel(), navigation = CheckNavigation()
        model.configuration.logCollapsed = false
        let host = NSHostingView(rootView: AppView(model: model, queue: JobQueue(),
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 })))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
        defer { window.close() }
        func splitter() -> NSSplitView? {
            host.layoutSubtreeIfNeeded()
            return splitViews(in: host).first { !$0.isVertical }
        }
        try await waitUntil { (splitter()?.arrangedSubviews.last?.frame.height).map { (200...300).contains($0) } == true }
        guard let split = splitter(), let log = split.arrangedSubviews.last else { throw DoviRemuxerError("Missing log splitter") }
        split.setPosition(split.bounds.height - 90, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(50)); host.layoutSubtreeIfNeeded()
        let height = log.frame.height
        try expect((72...120).contains(height), "Native log resizes below its initial height")
        navigation.section = .settings
        try await waitUntil { splitter() == nil }
        navigation.section = .remux
        try await waitUntil { splitter() != nil }
        try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
        let restored = splitter()?.arrangedSubviews.last?.frame.height ?? 0
        try expect(abs(restored - height) < 2, "Settings preserves session log height: expected \(height), got \(restored)")
        try await checkStartingLogHeight()
        print("PASS: native log height survives Settings navigation without foreground interaction")
    }

    @MainActor private static func checkStartingLogHeight() async throws {
        for collapsed in [false, true] {
            let model = RemuxModel(), navigation = CheckNavigation()
            model.configuration.logCollapsed = collapsed; model.configuration.logHeight = 400
            let host = NSHostingView(rootView: AppView(model: model, queue: JobQueue(),
                section: Binding(get: { navigation.section }, set: { navigation.section = $0 })))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
            defer { window.close() }
            func height() -> CGFloat {
                host.layoutSubtreeIfNeeded()
                return splitViews(in: host).first { !$0.isVertical }?.arrangedSubviews.last?.frame.height ?? 0
            }
            if collapsed {
                try await waitUntil { height() == 34 }
                try await pressControl("Expand log", in: window)
            }
            do { try await waitUntil { abs(height() - 400) < 2 } }
            catch { throw DoviRemuxerError("Starting log height (collapsed: \(collapsed)): expected 400, got \(height())") }
        }
    }

    @MainActor static func checkLogFollow() async throws {
        let model = RemuxModel(), state = LogFollowCheckState()
        let host = NSHostingView(rootView: SharedLogPanel(model: model, queue: JobQueue(), selection: .constant(.inspection),
            collapsed: .constant(false), followMode: Binding(get: { state.mode }, set: { state.mode = $0 })))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
        defer { window.close() }
        func entry(_ index: Int) -> LogEvent {
            LogEvent(job: "Test", stage: "Log Follow", level: .tool, message: "Line \(index)")
        }
        model.log = LogTail((1...80).map(entry))
        let scroll = try await logScrollView(in: host)
        func atBottom() -> Bool {
            guard let document = scroll.documentView else { return false }
            return scroll.documentVisibleRect.maxY >= document.bounds.maxY - 2
        }
        func wheel(_ distance: Int32, unit: CGScrollEventUnit = .pixel) throws { try scrollLog(scroll, by: distance, unit: unit) }
        func documentHeight() -> CGFloat { scroll.documentView?.bounds.height ?? 0 }
        try await waitUntil { documentHeight() > scroll.contentSize.height && atBottom() }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentVisibleRect.minY - 180))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitUntil { !atBottom() }
        try await Task.sleep(for: .milliseconds(100))
        try expect(state.mode == .following, "A programmatic position change does not pause Follow")
        let initialHeight = documentHeight()
        let progress = (1...12).map { "Progress \($0)" }.joined(separator: "\n")
        model.append(LogEvent(job: "Test", stage: "Log Follow", level: .tool, message: progress))
        try await waitUntil { documentHeight() > initialHeight + 50 && atBottom() && state.mode == .following }
        try wheel(18, unit: .line)
        try await waitUntil { !atBottom() && state.mode == .pausedByScroll }
        let pausedOffset = scroll.documentVisibleRect.minY
        model.append(entry(82))
        try await Task.sleep(for: .milliseconds(100))
        try expect(abs(scroll.documentVisibleRect.minY - pausedOffset) < 2, "New entries leave the paused viewport in place")
        try wheel(-1000)
        try await waitUntil { atBottom() && state.mode == .following }

        state.mode = .off
        try wheel(180)
        try await waitUntil { !atBottom() }
        try wheel(-1000)
        try await waitUntil { atBottom() }
        try expect(state.mode == .off, "Returning to the end preserves manual Follow off")
        try wheel(180)
        try await waitUntil { !atBottom() }
        state.mode = .following
        try await waitUntil { atBottom() }

        model.configuration.resumeLogFollowAtBottom = false
        try wheel(180)
        try await waitUntil { !atBottom() && state.mode == .pausedByScroll }
        try wheel(-1000)
        try await waitUntil { atBottom() }
        try expect(state.mode == .pausedByScroll, "Resume preference disables automatic reactivation")
        try wheel(180)
        try await waitUntil { !atBottom() }
        model.configuration.pauseLogFollowOnScroll = false
        state.mode = .following
        try await waitUntil { atBottom() }
        try wheel(180)
        try await waitUntil { !atBottom() }
        try expect(state.mode == .following, "Pause preference disables automatic pausing")

        model.configuration.pauseLogFollowOnScroll = true
        model.configuration.resumeLogFollowAtBottom = true
        let limit = LogTail.limit
        model.log = LogTail((1...limit).map(entry))
        try await waitUntil { documentHeight() > 10_000 && atBottom() }
        try wheel(240)
        try await waitUntil { !atBottom() && state.mode == .pausedByScroll }
        let heightBeforeTrim = documentHeight()
        let gapBeforeTrim = heightBeforeTrim - scroll.documentVisibleRect.maxY
        model.append(entry(limit + 1))
        try await waitUntil {
            let gap = documentHeight() - scroll.documentVisibleRect.maxY
            return documentHeight() < heightBeforeTrim - 10_000 && gap > 20
                && gap <= gapBeforeTrim + scroll.contentSize.height && state.mode == .pausedByScroll
        }
        try wheel(-10_000)
        try await waitUntil { atBottom() && state.mode == .following }
        print("PASS: log Follow pauses and resumes on scroll, preserves manual off and keeps the reading position through trimming")
    }

    @MainActor static func checkFollowWhenJobFinishes(_ root: URL, hidesTail: Bool = false) async throws {
        let folder = root.appendingPathComponent(hidesTail ? "log-finish-hidden-tail" : "log-finish")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("log-input.txt"), finish = folder.appendingPathComponent("finish-log-job")
        try Data().write(to: input)
        let queue = JobQueue(), model = RemuxModel(), state = LogFollowCheckState()
        model.configuration.ffmpegLogOutput = .compact
        state.mode = .off
        let tools = try Tools(configuration: model.configuration)
        let count = 3000
        let task = try JobTask(kind: "Log Follow", input: input, sources: [], outputs: [],
                               temp: folder.appendingPathComponent("log-working")) { runner, log in
            for index in 1...count {
                let diagnostic = hidesTail && index > count - 200
                log(LogEvent(job: "Test", stage: "Log Follow", level: .tool,
                             message: diagnostic ? "[debug] Line \(index)" : "Line \(index)", tool: diagnostic ? "ffmpeg" : nil))
            }
            while !FileManager.default.fileExists(atPath: finish.path) {
                try runner.checkCancellation()
                Thread.sleep(forTimeInterval: 0.01)
            }
            return []
        }
        let job = try queue.enqueue([task], tools: tools)[0]
        defer { queue.stopAll() }
        let host = NSHostingView(rootView: SharedLogPanel(model: model, queue: queue, selection: .constant(.job(job.id)),
            collapsed: .constant(false), followMode: Binding(get: { state.mode }, set: { state.mode = $0 })))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
        defer { window.close() }
        let scroll = try await logScrollView(in: host)
        func documentHeight() -> CGFloat { scroll.documentView?.bounds.height ?? 0 }
        func offset() -> CGFloat { scroll.documentVisibleRect.minY }
        func position() -> CGFloat { offset() / documentHeight() }
        try await waitUntil { job.events.count == count + 1 && documentHeight() > 25_000 }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: documentHeight() / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitUntil { offset() > 8_000 && documentHeight() - scroll.documentVisibleRect.maxY > 8_000 }
        try await Task.sleep(for: .milliseconds(150))
        let positionBeforeFinish = position()

        try Data().write(to: finish)
        try await waitUntil { job.status == .done && job.events.count == 200 }
        try await Task.sleep(for: .milliseconds(250))
        try await waitUntil { documentHeight() > 25_000 }
        // LazyVStack can estimate different heights for the same entries after loading the archive.
        try expect(abs(position() - positionBeforeFinish) < 0.2 && state.mode == .off,
                   "Loading the archived log preserves the reading position: expected near \(positionBeforeFinish), got \(position())")
        print("PASS: the archived log keeps the reading position when a job finishes\(hidesTail ? " with its tail hidden" : "")")
    }

    @MainActor private static func logScrollView(in host: NSView) async throws -> NSScrollView {
        func find(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        try await waitUntil { find(in: host)?.documentView != nil }
        guard let scroll = find(in: host) else { throw DoviRemuxerError("Missing log scroll view") }
        return scroll
    }

    @MainActor private static func scrollLog(_ scroll: NSScrollView, by distance: Int32, unit: CGScrollEventUnit) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 1, wheel1: distance, wheel2: 0, wheel3: 0)
                .flatMap(NSEvent.init(cgEvent:)) else { throw DoviRemuxerError("Cannot create scroll wheel event") }
        scroll.scrollWheel(with: event)
    }

    @MainActor private static func checkSharedRulesColumn() async throws {
        let model = RemuxModel(), navigation = CheckNavigation()
        model.configuration.logCollapsed = true
        let host = NSHostingView(rootView: AppView(model: model, queue: JobQueue(),
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 })))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func splitter() -> NSSplitView? {
            host.layoutSubtreeIfNeeded()
            return splitViews(in: host).first { $0.isVertical }
        }
        func width() -> CGFloat { splitter()?.arrangedSubviews.last?.frame.width ?? 0 }
        func show(_ section: AppSection, width expected: CGFloat) async throws {
            navigation.section = section
            try await Task.sleep(for: .milliseconds(50))
            do {
                try await waitUntil { abs(width() - expected) < 1 }
            } catch {
                throw DoviRemuxerError("\(section) rules column: expected \(expected), got \(width()), saved \(model.rulesColumnSize.value)")
            }
        }
        func resize(_ expected: CGFloat) async throws {
            guard let split = splitter() else { throw DoviRemuxerError("Missing workspace splitter") }
            split.setPosition(split.bounds.width - expected - split.dividerThickness, ofDividerAt: 0)
            try await waitUntil { abs(width() - expected) < 1 && abs(model.rulesColumnSize.value - expected) < 1 }
        }
        try await show(.remux, width: 400)
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        model.preparingSubmission = true
        try await waitUntil {
            let add = controlElement(host, title: "Add sources", role: .button)
            let sample = controlElement(host, title: "Sample", role: .checkBox)
            return add.flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false
                && sample.flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == false
        }
        model.preparingSubmission = false
        try await waitUntil {
            controlElement(host, title: "Add sources", role: .button)
                .flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool } == true
        }
        try await resize(360)
        try await show(.export, width: 360)
        try await resize(440)
        navigation.section = .settings
        try await waitUntil { splitter() == nil }
        try await show(.remux, width: 440)
        window.setContentSize(NSSize(width: 1400, height: 900))
        try await Task.sleep(for: .milliseconds(50))
        let resized = width()
        try await show(.export, width: resized)
        try expect(RemuxModel().rulesColumnSize.value == 400, "A new application session starts with the default Remux/Export split")
        print("PASS: Remux/Export share the resized rules column across navigation, Settings and window resizing for this session only")
    }

    @MainActor static func click(_ window: NSWindow, at point: NSPoint, secondary: Bool = false, modifiers: NSEvent.ModifierFlags = [], throughApplication: Bool = false) {
        for type in secondary ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown || type == .rightMouseDown ? 1 : 0)!
            if throughApplication { NSApp.postEvent(event, atStart: false) }
            else { window.sendEvent(event) }
        }
    }
    @MainActor static func select(_ section: AppSection, window: NSWindow, navigation: CheckNavigation) async throws {
        guard navigation.section != section else { return }
        if CommandLine.arguments.contains("--hybrid-only") {
            navigation.section = section
            window.contentView?.layoutSubtreeIfNeeded()
            await Task.yield()
            return
        }
        window.contentView?.layoutSubtreeIfNeeded()
        guard let node = windowControl(window, title: section.title, role: .button) else { throw DoviRemuxerError("Missing navigation: " + section.title) }
        let frame = controlFrame(node)
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY)))
        try await waitUntil { navigation.section == section }
        try await Task.sleep(for: .milliseconds(50))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    @MainActor static func checkWindow(_ window: NSWindow, navigation: CheckNavigation) async throws {
        let view = window.contentView!
        func logSplitter() -> NSSplitView? {
            view.layoutSubtreeIfNeeded()
            return splitViews(in: view).first { !$0.isVertical }
        }
        func logHeight() -> CGFloat { logSplitter()?.arrangedSubviews.last?.frame.height ?? 0 }
        try await waitUntil { (200...300).contains(logHeight()) }
        let initial = logHeight()
        for size in [NSSize(width: 1050, height: 800), NSSize(width: 1200, height: 900)] {
            window.setContentSize(size)
            view.layoutSubtreeIfNeeded()
            try await select(.export, window: window, navigation: navigation)
            try await select(.info, window: window, navigation: navigation)
            try await select(.subtitles, window: window, navigation: navigation)
            try await select(.watcher, window: window, navigation: navigation)
            try await select(.export, window: window, navigation: navigation)
            if size.width == 1200 { try await snapshot(window, name: "ribbon-export") }
            try await select(.queue, window: window, navigation: navigation)
            try await select(.settings, window: window, navigation: navigation)
            try expect(window.sheets.isEmpty && splitViews(in: view).isEmpty, "Settings replace the workspace and log while retaining the footer")
            try await select(.remux, window: window, navigation: navigation)
            try await Task.sleep(for: .milliseconds(50))
            view.layoutSubtreeIfNeeded()
            if size.width == 1050 { try await snapshot(window, name: "ribbon-small") }
        }
        do { try await waitUntil { abs(logHeight() - initial) < 2 } }
        catch { throw DoviRemuxerError("Log height after navigation: expected \(initial), got \(logHeight())") }
        guard let split = logSplitter(), let log = split.arrangedSubviews.last else { throw DoviRemuxerError("Shared log splitter missing") }
        func followValue() -> String? {
            controlElement(view, title: "Follow log").flatMap { controlAttribute($0, "accessibilityValue") as? String }
        }
        try expect(followValue() == "On", "Icon-only Follow starts enabled")
        try await pressControl("Follow log", in: window)
        try await waitUntil { followValue() == "Off" }
        try await pressControl("Follow log", in: window)
        try await waitUntil { followValue() == "On" }
        if let copy = controlElement(view, title: "Copy log"), controlAttribute(copy, "isAccessibilityEnabled") as? Bool == true {
            try await pressControl("Copy log", in: window)
            try expect(NSPasteboard.general.string(forType: .string)?.isEmpty == false, "Icon-only Copy preserves the log text")
        }
        split.setPosition(170, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(50)); view.layoutSubtreeIfNeeded()
        try expect(log.frame.height > initial + 100, "Log can substantially expand")
        split.setPosition(split.bounds.height - 90, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(50)); view.layoutSubtreeIfNeeded()
        try expect(log.frame.height <= 120, "Log can shrink below the former 250 px minimum")
        try await pressControl("Collapse log", in: window)
        try await Task.sleep(for: .milliseconds(100)); view.layoutSubtreeIfNeeded()
        try expect(log.frame.height <= 55, "Log collapses to its header")
        try await pressControl("Expand log", in: window)
        try await Task.sleep(for: .milliseconds(100)); view.layoutSubtreeIfNeeded()
        try expect(log.frame.height >= 72, "Log expands again")
        split.setPosition(split.bounds.height - 250, ofDividerAt: 0)
        try await snapshot(window, name: "queue-remux")
        try await select(.queue, window: window, navigation: navigation)
        try await snapshot(window, name: "queue-empty")
        try await select(.settings, window: window, navigation: navigation)
        try await snapshot(window, name: "queue-settings")
        try await select(.remux, window: window, navigation: navigation)
    }
    @MainActor static func splitViews(in view: NSView) -> [NSSplitView] {
        ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap { splitViews(in: $0) }
    }
    @MainActor static func snapshot(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(50))
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        if ProcessInfo.processInfo.environment["DOVI_REMUXER_SKIP_SNAPSHOTS"] == "1" { view.displayIfNeeded(); return }
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let url = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(name + ".png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
    }
}
