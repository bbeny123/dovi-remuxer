import AppKit
import SwiftUI

private struct HoverHelp<Help: View>: ViewModifier {
    let text: String
    var width: CGFloat? = 360
    var presentation: Binding<Bool>?
    var triggerTogglesHelp = false
    let help: Help
    @State private var hovered = false
    @State private var presented = false
    private var shown: Binding<Bool> { presentation ?? $presented }

    func body(content: Content) -> some View {
        content
            .onHover {
                hovered = $0
                if !$0 { shown.wrappedValue = false }
            }
            .task(id: hovered) {
                guard hovered, !text.isEmpty else { return }
                try? await Task.sleep(for: .milliseconds(200))
                guard hovered, !Task.isCancelled else { return }
                shown.wrappedValue = true
            }
            .onChange(of: shown.wrappedValue) { _, visible in
                if triggerTogglesHelp && visible { hovered = false }
            }
            .background(HoverHelpPopover(shown: shown.wrappedValue && !text.isEmpty, triggerTogglesHelp: triggerTogglesHelp,
                dismiss: { shown.wrappedValue = false }, help: help.font(.callout).foregroundStyle(Color.primary)
                .padding(14).frame(width: width, alignment: .leading)
                .fixedSize(horizontal: width == nil, vertical: false)))
            .onDisappear { shown.wrappedValue = false }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                shown.wrappedValue = false
            }
            .accessibilityHint(text)
    }
}

private struct HoverHelpPopover<Help: View>: NSViewRepresentable {
    let shown: Bool
    let triggerTogglesHelp: Bool
    let dismiss: () -> Void
    let help: Help

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        let coordinator = context.coordinator
        coordinator.dismiss = dismiss
        guard shown, view.window != nil else { coordinator.close(); return }
        let host = coordinator.host ?? NSHostingController(rootView: help)
        let popover = coordinator.popover ?? NSPopover()
        if coordinator.host == nil {
            // Hover help must let the original click reach its control.
            popover.behavior = .applicationDefined; popover.animates = false
            popover.contentViewController = host
            coordinator.host = host; coordinator.popover = popover
        }
        host.rootView = help
        popover.appearance = view.effectiveAppearance
        popover.contentSize = host.view.fittingSize
        if !popover.isShown {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            host.view.window?.ignoresMouseEvents = true
            coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak coordinator, weak view, triggerTogglesHelp] event in
                MainActor.assumeIsolated {
                    // This button owns the toggle. Dismissing on mouse-down would reopen it on click.
                    if triggerTogglesHelp, event.type == .leftMouseDown, let view, event.window === view.window,
                       view.bounds.contains(view.convert(event.locationInWindow, from: nil)) { return }
                    coordinator?.dismiss()
                    coordinator?.close()
                }
                return event
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }
    static func dismantleNSView(_ view: Anchor, coordinator: Coordinator) { coordinator.close() }

    final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    @MainActor final class Coordinator {
        var popover: NSPopover?
        var host: NSHostingController<Help>?
        var dismiss: () -> Void
        var monitor: Any?

        init(dismiss: @escaping () -> Void) { self.dismiss = dismiss }
        func close() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            popover?.close()
            popover?.contentViewController = nil
            popover = nil; host = nil
        }
    }
}

extension View {
    func fastHelp(_ text: String, width: CGFloat? = 360, presented: Binding<Bool>? = nil, triggerTogglesHelp: Bool = false) -> some View {
        modifier(HoverHelp(text: text, width: width, presentation: presented, triggerTogglesHelp: triggerTogglesHelp, help: Text(text)))
    }
    func fastHelp<Help: View>(_ text: String, @ViewBuilder content: () -> Help) -> some View {
        modifier(HoverHelp(text: text, help: content()))
    }
}
