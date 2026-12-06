import AppKit
import SwiftUI
import DoviRemuxerCore

/// Owns the scroll geometry so zooming does not reset a panned image to its original center.
struct L5ZoomScrollView<Content: View>: NSViewRepresentable {
    @Binding var zoom: Double
    let scale: Double
    let imageSize: CGSize
    let range: ClosedRange<Double>
    let modifiers: [L5ZoomModifier]
    var cursorAnchored = true
    var preserveEdges = false
    /// Normalized image coordinates; the preview can restore its center after native view recreation.
    var center: Binding<CGPoint?> = .constant(nil)
    @ViewBuilder let content: (Double) -> Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> PreviewScrollView {
        let view = PreviewScrollView()
        view.hasVerticalScroller = true; view.hasHorizontalScroller = true
        view.autohidesScrollers = true; view.drawsBackground = false
        view.documentView = context.coordinator.host
        view.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(view, selector: #selector(PreviewScrollView.didScroll(_:)),
            name: NSView.boundsDidChangeNotification, object: view.contentView)
        view.scrolled = { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.rememberCenter(view) }
        }
        view.zoomWheel = { [weak coordinator = context.coordinator] event in coordinator?.wheel(event) ?? false }
        view.resized = { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.layout(view) }
        }
        return view
    }
    func updateNSView(_ view: PreviewScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.layout(view)
    }
    final class PreviewScrollView: NSScrollView {
        var zoomWheel: (NSEvent) -> Bool = { _ in false }
        var resized: () -> Void = { }
        var scrolled: () -> Void = { }
        @objc func didScroll(_ notification: Notification) { scrolled() }
        private var viewport = CGSize.zero
        override func scrollWheel(with event: NSEvent) {
            if !zoomWheel(event) { super.scrollWheel(with: event) }
        }
        override func layout() {
            super.layout()
            if contentView.bounds.size != viewport {
                viewport = contentView.bounds.size
                resized()
            }
        }
    }
    struct Document: View {
        let content: Content
        let size: CGSize
        var body: some View { content.frame(width: size.width, height: size.height) }
    }
    @MainActor final class Coordinator {
        var parent: L5ZoomScrollView
        let host: NSHostingView<Document>
        private var factor = 0.0
        private var viewport = CGSize.zero
        private var padding = CGPoint.zero
        private var updating = false

        init(_ parent: L5ZoomScrollView) {
            self.parent = parent
            host = NSHostingView(rootView: Document(content: parent.content(parent.scale * parent.zoom), size: .zero))
            host.sizingOptions = []
        }
        func layout(_ view: NSScrollView, anchor: CGPoint? = nil) {
            guard !updating else { return }
            let size = view.contentView.bounds.size, next = parent.scale * parent.zoom
            guard size.width > 0, size.height > 0, next > 0 else { return }
            updating = true
            defer { updating = false; rememberCenter(view) }
            let old = view.contentView.bounds.origin
            let point = anchor ?? CGPoint(x: viewport.width / 2, y: viewport.height / 2)
            let saved = parent.center.wrappedValue ?? CGPoint(x: 0.5, y: 0.5)
            let imagePoint = factor > 0 ? CGPoint(x: (old.x + point.x - padding.x) / factor,
                                                  y: (old.y + point.y - padding.y) / factor)
                : CGPoint(x: saved.x * parent.imageSize.width, y: saved.y * parent.imageSize.height)
            let oldMaximum = CGPoint(x: max(0, host.frame.width - viewport.width), y: max(0, host.frame.height - viewport.height))
            let image = CGSize(width: parent.imageSize.width * next, height: parent.imageSize.height * next)
            let document = CGSize(width: max(size.width, image.width), height: max(size.height, image.height))
            let inset = CGPoint(x: (document.width - image.width) / 2, y: (document.height - image.height) / 2)
            var origin = CGPoint(x: imagePoint.x * next + inset.x - (anchor?.x ?? size.width / 2),
                                 y: imagePoint.y * next + inset.y - (anchor?.y ?? size.height / 2))
            func offset(_ value: Double, old: Double, oldMaximum: Double, maximum: Double) -> Double {
                if anchor == nil, parent.preserveEdges, oldMaximum > 1 {
                    if old <= 1 { return 0 }
                    if oldMaximum - old <= 1 { return maximum }
                }
                return min(max(0, value), maximum)
            }
            origin.x = offset(origin.x, old: old.x, oldMaximum: oldMaximum.x, maximum: document.width - size.width)
            origin.y = offset(origin.y, old: old.y, oldMaximum: oldMaximum.y, maximum: document.height - size.height)
            let geometryChanged = next != factor || size != viewport || host.frame.size != document
            factor = next; viewport = size; padding = inset
            host.rootView = Document(content: parent.content(next), size: document)
            if geometryChanged {
                host.setFrameSize(document)
                view.contentView.scroll(to: origin)
                view.reflectScrolledClipView(view.contentView)
            }
        }
        func rememberCenter(_ view: NSScrollView) {
            guard !updating, factor > 0, view.window != nil else { return }
            parent.center.wrappedValue = CGPoint(
                x: (view.contentView.bounds.midX - padding.x) / (factor * parent.imageSize.width),
                y: (view.contentView.bounds.midY - padding.y) / (factor * parent.imageSize.height))
        }
        func wheel(_ event: NSEvent) -> Bool {
            let matches = parent.modifiers.contains { modifier in
                let flag: NSEvent.ModifierFlags = switch modifier {
                case .command: .command; case .option: .option; case .control: .control; case .shift: .shift
                }
                return event.modifierFlags.contains(flag)
            }
            guard matches, let view = host.enclosingScrollView else { return false }
            let delta = Double(event.scrollingDeltaY)
            guard delta.isFinite, delta != 0 else { return true }
            let step = min(2, max(-2, delta * (event.hasPreciseScrollingDeltas ? 0.01 : 0.12)))
            let value = min(parent.range.upperBound, max(parent.range.lowerBound,
                parent.zoom * Foundation.exp(step)))
            let point = view.contentView.convert(event.locationInWindow, from: nil)
            let anchor = parent.cursorAnchored ? CGPoint(x: point.x - view.contentView.bounds.minX, y: point.y - view.contentView.bounds.minY) : nil
            parent.zoom = value
            layout(view, anchor: anchor)
            return true
        }
    }
}
