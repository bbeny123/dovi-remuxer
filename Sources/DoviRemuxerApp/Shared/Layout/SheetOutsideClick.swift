import AppKit
import SwiftUI
import DoviRemuxerCore

extension View {
    func sheetDismissal(_ dismiss: @escaping () -> Void) -> some View {
        background(SheetOutsideClick(dismiss: dismiss))
            .background {
                Button(localized("Quit Dovi Remuxer")) {
                    Task { @MainActor in
                        if let parent = NSApp.keyWindow?.sheetParent {
                            // AppKit ignores Quit until the sheet has closed.
                            let closed = NotificationCenter.default.notifications(named: NSWindow.didEndSheetNotification, object: parent)
                            dismiss()
                            for await _ in closed { break }
                        }
                        NSApp.terminate(nil)
                    }
                }.keyboardShortcut("q").hidden()
            }
            .onExitCommand(perform: dismiss)
    }
}

private struct SheetOutsideClick: NSViewRepresentable {
    let dismiss: () -> Void

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak view] event in
            let dismissed = MainActor.assumeIsolated {
                guard let view, let sheet = view.window, let parent = sheet.sheetParent,
                      NSApp.isActive, sheet.isKeyWindow, event.window === parent else { return false }
                let point = parent.convertPoint(toScreen: event.locationInWindow)
                // Window switchers can send activation clicks without a real location.
                guard point.x.isFinite, point.y.isFinite, !sheet.frame.contains(point) else { return false }
                view.dismiss()
                return true
            }
            return dismissed ? nil : event // Do not activate the control underneath.
        }
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) { view.dismiss = dismiss }

    static func dismantleNSView(_ view: Anchor, coordinator: Void) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor); view.monitor = nil }
    }

    final class Anchor: NSView {
        var dismiss: () -> Void = {}
        var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
