import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSourceControls(context configured: RemuxModel, sources: [URL]) async throws {
        let context = auditContext(configured), info = InfoModel(), queue = JobQueue()
        let session = context.session
        info.tab = .cuts; info.setInputs(sources, session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func show<V: View>(_ view: V, width: CGFloat = 650) async throws {
            window.setContentSize(NSSize(width: width, height: 500))
            window.contentView = NSHostingView(rootView: view.frame(width: width, height: 500))
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        session.recursive = false
        try await show(SubfoldersButton(recursive: Binding(get: { session.recursive }, set: { session.recursive = $0 })))
        func subfoldersValue() -> String? {
            controlElement(window.contentView!, title: "Subfolders", role: .button).flatMap {
                controlAttribute($0, "accessibilityValue") as? String
            }
        }
        try await waitUntil { NSApp.isActive && window.isKeyWindow && subfoldersValue() == "Disabled" }
        try await pressControl("Subfolders", in: window, role: .button)
        try await waitUntil { session.recursive && subfoldersValue() == "Enabled" }
        try await pressControl("Subfolders", in: window, role: .button)
        try await waitUntil { !session.recursive && subfoldersValue() == "Disabled" }
        var browsed = 0
        try await show(SourceAddButton(sources: [], browse: { browsed += 1 }, choose: { _ in }))
        try await pressControl("Add sources", in: window, role: .button)
        try expect(browsed == 1, "Without eligible history, Add opens Browse on its first click")
        var chosen: URL?, titles: [String] = []
        try await show(SourceAddButton(sources: session.history, browse: { browsed += 1 }, choose: { chosen = $0 }))
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                guard let menu = notification.object as? NSMenu else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    titles = menu.items.map(\.title)
                    if let item = menu.items.first(where: { $0.title == sources[2].lastPathComponent }), let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                    }
                    menu.cancelTracking()
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        click(window, at: NSPoint(x: 325, y: 250), throughApplication: true)
        try await waitUntil { chosen != nil }
        try expect(browsed == 1 && chosen == sources[2] && titles.first == "Browse…",
                   "With eligible history, Add opens a Browse-first menu and restores the chosen source")

        let states: [URL: RPUAvailability] = [sources[0]: .missing, sources[1]: .queued, sources[2]: .available]
        try await show(InfoExtractionControls(info: info, context: context, queue: queue, availability: states, aboveList: true))
        try expect(controlElement(window.contentView!, title: "RPU (1)") != nil,
                   "List extraction counts only missing work, excluding queued and ready RPU")
        let ready = Dictionary(uniqueKeysWithValues: sources.map { ($0, RPUAvailability.available) })
        try await show(InfoExtractionControls(info: info, context: context, queue: queue, availability: ready, aboveList: true))
        let disabled = controlElement(window.contentView!, title: "RPUs (0)")
        try expect(disabled != nil && controlAttribute(disabled!, "isAccessibilityEnabled") as? Bool == false,
                   "A completed list keeps its disabled extraction action")
        try await show(InfoExtractionControls(info: info, context: context, queue: queue, availability: ready))
        try expect(controlElement(window.contentView!, role: .button) == nil,
                   "A ready preview hides its redundant extraction action")
        info.clearSources(session); info.setInputs(Array(sources.prefix(2)), session: session)
        let missing = Dictionary(uniqueKeysWithValues: sources.map { ($0, RPUAvailability.missing) })
        try await show(InfoExtractionControls(info: info, context: context, queue: queue, availability: missing))
        try expect(controlElement(window.contentView!, role: .button) == nil,
                   "Preview extraction is hidden when the list covers the same source scope")
        info.setInputs(sources, session: session)
        try await show(InfoExtractionControls(info: info, context: context, queue: queue, availability: missing))
        try expect(controlElement(window.contentView!, title: "RPUs (2)") != nil,
                   "A batch preview keeps its separate two-source extraction action")

        try await show(InfoSourcesView(info: info, context: context, availability: missing, extractAll: {}, extract: { _ in }), width: 315)
        let controls = ["Clear sources", "Add sources", "RPUs (3)"].compactMap { controlElement(window.contentView!, title: $0) }
        try expect(controls.count == 3 && controlElement(window.contentView!, title: "Subfolders") == nil,
                   "The compact source header contains Clear, Add and extraction")
        guard let heading = controlElement(window.contentView!, title: "Sources · 3", role: .staticText) else {
            throw DoviRemuxerError("Missing source heading")
        }
        try expect(controlFrame(heading).height <= 24, "The source heading stays on one line at the minimum width: \(controlFrame(heading))")
        let bounds = window.convertToScreen(window.contentView!.bounds)
        for control in controls {
            let frame = controlFrame(control)
            try expect(frame.minX >= bounds.minX && frame.maxX <= bounds.maxX,
                       "Source header controls remain inside the minimum-width column: \(frame), \(bounds)")
        }
        let centers = controls.map { controlFrame($0).midY }
        try expect(centers.max()! - centers.min()! <= 2, "The source header stays on one vertically centered line")
        let clearSize = NSHostingView(rootView: SourceClearButton(disabled: false) {}.controlSize(.small)).fittingSize
        var images: [Data] = []
        for history in [[], session.history] {
            let host = NSHostingView(rootView: SourceAddButton(sources: history, browse: {}, choose: { _ in }).controlSize(.small))
            try expect(host.fittingSize == clearSize, "Add matches Clear with and without source history: \(host.fittingSize), \(clearSize)")
            window.contentView = host; window.setContentSize(clearSize)
            try await Task.sleep(for: .milliseconds(100))
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw DoviRemuxerError("Cannot render Add") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            images.append(bitmap.tiffRepresentation!)
        }
        try expect(images[0] == images[1], "Add looks the same with and without source history")
        try await show(InfoSourcesView(info: info, context: context, availability: missing, extractAll: {}, extract: { _ in }), width: 315)
        try await pressControl("Clear sources", in: window, role: .button)
        try await waitUntil { info.comparisonSources.isEmpty }
        try expect(session.history.count == sources.count, "Clear removes the current list while keeping source history")

        let workspace = RemuxWorkspace(configuration: context.configuration)
        workspace.rpu.enabled = true; workspace.items = [RemuxSource(url: sources[0])]
        let source = Binding(get: { workspace.items[0] }, set: { workspace.items[0] = $0 })
        try await show(RemuxSourceRPUView(source: source, rules: workspace.rules, detect: {}, chooseJSON: {}, saveExample: {}, inspect: {}))
        func selectorFrames() throws -> [NSRect] {
            try ["L5", "L6"].map { title in
                guard let selector = controlElement(window.contentView!, title: title, role: .popUpButton) else {
                    throw DoviRemuxerError("Missing \(title) selector")
                }
                return controlFrame(selector)
            }
        }
        let initial = try selectorFrames()
        try expect(abs(initial[0].minX - initial[1].minX) <= 1, "L5 and L6 selectors share their leading edge: \(initial)")
        workspace.items[0].customRules.insert(.l5)
        try await Task.sleep(for: .milliseconds(50)); window.contentView?.layoutSubtreeIfNeeded()
        try expect(try selectorFrames() == initial,
                   "Showing only the L5 reset does not move either selector")
        try await pressControl("Use rules: L5 · \(sources[0].lastPathComponent)", in: window, role: .button)
        try await waitUntil { workspace.items[0].customRules.isEmpty }
        try expect(try selectorFrames() == initial,
                   "Resetting L5 hides its action without shifting the selector")
        print("PASS: native Subfolders toggle, Add routing, extraction scopes/counts, compact source header, history-preserving Clear and stable L5/L6 reset alignment")
    }
}
