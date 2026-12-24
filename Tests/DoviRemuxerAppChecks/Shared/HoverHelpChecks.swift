import AppKit
import Observation
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

@MainActor @Observable private final class HoverHelpState {
    var shown = false
    var compact = false
    var actions = 0
    var checked = false
    var text = ""
    var choice = 0
}

private struct HoverHelpFixture: View {
    @Bindable var state: HoverHelpState
    var body: some View {
        VStack(spacing: 20) {
            Button("Test action") { state.actions += 1 }
                .fastHelp(state.compact ? "Detection results\nMatching: 2/3\nDifferent: 1/3" : "Hover help must not consume clicks.",
                          width: state.compact ? nil : 360, presented: $state.shown)
            Toggle("Test checkbox", isOn: $state.checked)
            TextField("Test field", text: $state.text).accessibilityLabel("Test field")
            PopUpPicker(title: "Test picker", selection: $state.choice, labels: { String($0) }, values: [0, 1])
            InfoTip(text: "Click again to close this help.")
            FileLoadButton(title: "Test file loader", file: .constant(nil), required: true,
                           choose: { state.actions += 1 }, saveExample: { state.actions += 10 })
        }.padding(30).frame(width: 440)
    }
}

extension DoviRemuxerAppChecks {
    @MainActor static func checkHoverHelp() async throws {
        let state = HoverHelpState()
        let existingWindows = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let host = NSHostingView(rootView: HoverHelpFixture(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 280), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.acceptsMouseMovedEvents = true
        // Out of the user's way, but fully visible for the real pointer.
        if let screen = NSScreen.screens.first?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: screen.maxX - window.frame.width, y: screen.minY))
        }
        let previousPointer = CGEvent(source: nil)?.location
        defer {
            window.close()
            if let previousPointer { CGWarpMouseCursorPosition(previousPointer) }
        }
        // A pointer left over another button can open a second tooltip during binding-driven checks.
        let neutralPoint = NSPoint(x: window.frame.minX + 8, y: window.frame.minY + 8)
        CGWarpMouseCursorPosition(CGPoint(x: neutralPoint.x, y: CGDisplayBounds(CGMainDisplayID()).height - neutralPoint.y))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await waitUntil { window.isKeyWindow && NSApp.isActive }
        host.layoutSubtreeIfNeeded()

        func tooltipWindow() -> NSWindow? {
            NSApp.windows.first { $0 !== window && $0.isVisible && $0.ignoresMouseEvents && !existingWindows.contains(ObjectIdentifier($0)) }
        }
        @discardableResult func present() async throws -> CGFloat {
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
            try await waitUntil { window.isKeyWindow && NSApp.isActive }
            state.shown = true
            try await waitUntil { tooltipWindow() != nil }
            try await Task.sleep(for: .milliseconds(250))
            try expect(window.isKeyWindow, "Hover help must not take keyboard focus. Active: \(NSApp.isActive); key window: \(NSApp.keyWindow?.className ?? "none").")
            guard let tooltip = tooltipWindow() else {
                throw DoviRemuxerError("Hover help disappeared during the focus check. Active: \(NSApp.isActive).")
            }
            return tooltip.frame.width
        }
        func press(_ title: String?, role: NSAccessibility.Role) throws {
            guard let node = controlElement(host, title: title, role: role) else { throw DoviRemuxerError("Missing hover test control: " + (title ?? role.rawValue)) }
            let frame = controlFrame(node)
            let x = role == .checkBox ? frame.minX + min(frame.width, frame.height) / 2 : frame.midX
            click(window, at: window.convertPoint(fromScreen: NSPoint(x: x, y: frame.midY)), throughApplication: true)
        }
        func movePointer(to point: NSPoint) {
            CGWarpMouseCursorPosition(CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y))
            let move = NSEvent.mouseEvent(with: .mouseMoved, location: window.convertPoint(fromScreen: point), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 0, pressure: 0)!
            NSApp.postEvent(move, atStart: false)
        }

        let regularWidth = try await present()
        state.shown = false
        try await waitUntil { tooltipWindow() == nil }
        state.compact = true
        let compactWidth = try await present()
        try expect(regularWidth >= 360 && compactWidth < 200,
                   "Short detection results use their natural tooltip width; existing help keeps its fixed width")
        try press("Test action", role: .button)
        try await waitUntil { state.actions == 1 }
        try await present()
        try press("Test checkbox", role: .checkBox)
        try await waitUntil { state.checked }
        state.shown = false
        try await waitUntil { tooltipWindow() == nil }
        window.makeFirstResponder(nil)
        try await present()
        try press("Test field", role: .textField)
        try await waitUntil { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        let editor = window.firstResponder
        try await present()
        try expect(window.firstResponder === editor, "Hover help preserves the active text editor")
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                guard let menu = notification.object as? NSMenu, menu.items.map(\.title) == ["0", "1"] else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    for (keyCode, characters) in [(UInt16(125), "\u{F701}"), (36, "\r")] {
                        for type in [NSEvent.EventType.keyDown, .keyUp] {
                            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil, characters: characters,
                                                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
                            NSApp.postEvent(event, atStart: false)
                        }
                    }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try press(nil, role: .popUpButton)
        try await waitUntil { state.choice == 1 }
        guard let hover = controlElement(host, title: "Test file loader", role: .button) else { throw DoviRemuxerError("Missing automatic hover action") }
        let frame = controlFrame(hover)
        movePointer(to: NSPoint(x: frame.midX, y: frame.midY))
        try await waitUntil { tooltipWindow() != nil }
        try press("Test file loader", role: .button)
        try await waitUntil { state.actions == 2 }
        movePointer(to: neutralPoint)
        try await waitUntil { tooltipWindow() == nil }
        guard let info = controlElement(host, title: "Information", role: .button) else { throw DoviRemuxerError("Missing Information icon") }
        let infoFrame = controlFrame(info)
        movePointer(to: NSPoint(x: infoFrame.midX, y: infoFrame.midY))
        try press("Information", role: .button)
        try await waitUntil { tooltipWindow() != nil }
        try press("Information", role: .button)
        // Check after the hover delay in case it tries to reopen the help.
        try await Task.sleep(for: .milliseconds(300))
        try expect(tooltipWindow() == nil, "Clicking the same Information icon twice closes its help")
        try press("Information", role: .button)
        try await waitUntil { tooltipWindow() != nil }
        try press("Test checkbox", role: .checkBox)
        try await waitUntil { !state.checked && tooltipWindow() == nil }
        print("PASS: automatic and click-opened hover help preserve first-click actions, file loaders, checkboxes, native selectors and text-field focus; the Information icon toggles its help")
    }
}
