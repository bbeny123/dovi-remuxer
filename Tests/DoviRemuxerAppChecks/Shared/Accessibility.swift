import AppKit
import DoviRemuxerCore

extension DoviRemuxerAppChecks {
    // SwiftUI accessibility nodes expose AppKit selectors without declaring NSAccessibilityProtocol.
    @MainActor static func controlAttribute(_ node: NSObject, _ key: String) -> Any? {
        node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
    }
    @MainActor static func isEnabled(_ node: NSObject?) -> Bool? {
        node.flatMap { controlAttribute($0, "isAccessibilityEnabled") as? Bool }
    }
    @MainActor static func controlFrame(_ node: NSObject) -> NSRect {
        (controlAttribute(node, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
    }
    @MainActor static func controlElement(_ node: Any, title: String? = nil, role: NSAccessibility.Role? = nil) -> NSObject? {
        guard let node = node as? NSObject else { return nil }
        if (role == nil || controlAttribute(node, "accessibilityRole") as? String == role?.rawValue),
           (title == nil || ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].contains(where: {
               let value = controlAttribute(node, $0)
               return (value as? String ?? (value as? NSAttributedString)?.string) == title
           })) { return node }
        for child in controlAttribute(node, "accessibilityChildren") as? [Any] ?? [] {
            if let found = controlElement(child, title: title, role: role) { return found }
        }
        return nil
    }
    @MainActor static func pressControl(_ title: String? = nil, in window: NSWindow, role: NSAccessibility.Role? = nil,
                                        throughApplication: Bool = false) async throws {
        window.makeKeyAndOrderFront(nil)
        // A click misses a control that still moves, for example after an error above it disappears.
        var last = NSRect.zero
        do {
            try await waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                guard let node = windowControl(window, title: title, role: role) else { return false }
                let frame = controlFrame(node)
                defer { last = frame }
                return isEnabled(node) == true && frame.width > 0 && frame == last
            }
        } catch {
            let node = windowControl(window, title: title, role: role)
            throw DoviRemuxerError("Control unavailable: \(title ?? role?.rawValue ?? "unknown"). Key: \(window.isKeyWindow), found: \(node != nil), frame: \(node.map(controlFrame) ?? .zero). \(error.localizedDescription)")
        }
        guard let node = windowControl(window, title: title, role: role) else { throw DoviRemuxerError("Missing control: " + (title ?? role?.rawValue ?? "unknown")) }
        let frame = controlFrame(node)
        // With short checkbox labels, the frame's midpoint falls in the gap beside the box.
        let checkbox = controlAttribute(node, "accessibilityRole") as? String == NSAccessibility.Role.checkBox.rawValue
        let x = checkbox ? frame.minX + min(frame.width, frame.height) / 2 : frame.midX
        // Native menus need the application event queue for their tracking loop.
        let nativeMenu = controlAttribute(node, "accessibilityRole") as? String == NSAccessibility.Role.menuButton.rawValue
        click(window, at: window.convertPoint(fromScreen: NSPoint(x: x, y: frame.midY)),
              throughApplication: throughApplication || nativeMenu)
    }

    /// Opens a native menu, optionally runs one of its enabled items, and returns every item once tracking ends.
    @MainActor @discardableResult
    static func useMenu(choosing title: String? = nil, open: () async throws -> Void) async throws -> [(title: String, enabled: Bool)] {
        // macOS tracks one menu at a time. A menu from another suite would interrupt this one and leave the window ignoring clicks.
        let turn = Darwin.open(NSTemporaryDirectory() + "DoviRemuxerAppChecks.menu", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        defer { close(turn) }
        try await waitUntil { flock(turn, LOCK_EX | LOCK_NB) == 0 }
        var items: [(title: String, enabled: Bool)] = [], trackingEnded = false
        let endObserver = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { trackingEnded = true }
        }
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                guard let menu = notification.object as? NSMenu else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    items = menu.items.map { ($0.title, $0.isEnabled) }
                    if let title, let item = menu.items.first(where: { $0.title == title && $0.isEnabled }), let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                    }
                    menu.cancelTracking()
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer); NotificationCenter.default.removeObserver(endObserver) }
        try await open()
        try await waitUntil { !items.isEmpty && trackingEnded }
        if let title { try expect(items.contains { $0.title == title && $0.enabled }, "The menu offers the enabled action \(title): \(items)") }
        return items
    }

    @MainActor static func windowControl(_ window: NSWindow, title: String? = nil, role: NSAccessibility.Role? = nil) -> NSObject? {
        if let title, let control = window.titlebarAccessoryViewControllers.lazy.compactMap({
            controlElement($0.view, title: title, role: role)
        }).first { return control }
        if let content = window.contentView, let control = controlElement(content, title: title, role: role) { return control }
        return nil
    }

    @MainActor static func placeholderAction(_ node: Any) -> NSObject? {
        guard let node = node as? NSObject else { return nil }
        if controlAttribute(node, "accessibilityIdentifier") as? String == "analysis-placeholder-action" { return node }
        for child in controlAttribute(node, "accessibilityChildren") as? [Any] ?? [] {
            if let found = placeholderAction(child) { return found }
        }
        return nil
    }
    @MainActor static func scrollWheel(by distance: Int32, unit: CGScrollEventUnit = .pixel) throws -> NSEvent {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 1, wheel1: distance, wheel2: 0, wheel3: 0)
                .flatMap(NSEvent.init(cgEvent:)) else { throw DoviRemuxerError("Cannot create scroll wheel event") }
        return event
    }
}
