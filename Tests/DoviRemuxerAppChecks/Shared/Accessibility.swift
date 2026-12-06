import AppKit
import DoviRemuxerCore

extension DoviRemuxerAppChecks {
    // SwiftUI accessibility nodes expose AppKit selectors without declaring NSAccessibilityProtocol.
    @MainActor static func controlAttribute(_ node: NSObject, _ key: String) -> Any? {
        node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil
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
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        do {
            try await waitUntil {
                guard NSApp.isActive, window.isKeyWindow else { return false }
                window.contentView?.layoutSubtreeIfNeeded()
                guard let node = windowControl(window, title: title, role: role) else { return false }
                return controlAttribute(node, "isAccessibilityEnabled") as? Bool == true && controlFrame(node).width > 0
            }
        } catch {
            let node = windowControl(window, title: title, role: role)
            throw DoviRemuxerError("Control unavailable: \(title ?? role?.rawValue ?? "unknown"). Active: \(NSApp.isActive), key: \(window.isKeyWindow), found: \(node != nil), frame: \(node.map(controlFrame) ?? .zero). \(error.localizedDescription)")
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

    @MainActor static func windowControl(_ window: NSWindow, title: String? = nil, role: NSAccessibility.Role? = nil) -> NSObject? {
        if let title, let control = window.titlebarAccessoryViewControllers.lazy.compactMap({
            controlElement($0.view, title: title, role: role)
        }).first { return control }
        if let content = window.contentView, let control = controlElement(content, title: title, role: role) { return control }
        return nil
    }
}
