import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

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
        print("PASS: native log height survives Settings navigation without foreground interaction")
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
