import AppKit

extension DoviRemuxerAppChecks {
    /// A window that ARC releases; the caller decides when to show and close it.
    @MainActor static func testWindow(_ width: CGFloat, _ height: CGFloat, styleMask: NSWindow.StyleMask = [.titled], content: NSView? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: SimulatedFocus.parkedOrigin(height: height) ?? .zero, size: NSSize(width: width, height: height)), styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        if let content { window.contentView = content }
        return window
    }
    /// Every view of the given type, parents before their children.
    @MainActor static func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    @MainActor static func firstView<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
        if let view = view as? T, matches(view) { return view }
        for child in view.subviews {
            if let found = firstView(type, in: child, where: matches) { return found }
        }
        return nil
    }
}
