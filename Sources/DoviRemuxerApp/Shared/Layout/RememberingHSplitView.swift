import SwiftUI

// Own the native panes so SwiftUI content changes cannot reset the divider.
struct RememberingHSplitView<Leading: View, Trailing: View>: NSViewRepresentable {
    let size: SplitPaneSize
    let limits: ClosedRange<CGFloat>
    let otherMinimum: CGFloat
    let trailingPane: Bool
    let leading: Leading
    let trailing: Trailing

    init(size: SplitPaneSize, limits: ClosedRange<CGFloat>, otherMinimum: CGFloat, trailingPane: Bool = false,
         @ViewBuilder content: () -> Leading, @ViewBuilder detail: () -> Trailing) {
        self.size = size; self.limits = limits; self.otherMinimum = otherMinimum; self.trailingPane = trailingPane
        leading = content(); trailing = detail()
    }

    func makeNSView(context: Context) -> Split {
        Split(leading: pane(leading, context),
              trailing: pane(trailing, context),
              size: size, limits: limits, otherMinimum: otherMinimum, trailingPane: trailingPane)
    }
    func updateNSView(_ split: Split, context: Context) {
        split.leading.rootView = pane(leading, context)
        split.trailing.rootView = pane(trailing, context)
    }

    private func pane(_ content: some View, _ context: Context) -> AnyView { .hosted(content, context.environment) }

    final class Split: NSSplitView {
        let leading: NSHostingView<AnyView>
        let trailing: NSHostingView<AnyView>
        private let panes: PaneSizing

        init(leading: AnyView, trailing: AnyView, size: SplitPaneSize, limits: ClosedRange<CGFloat>, otherMinimum: CGFloat, trailingPane: Bool) {
            self.leading = NSHostingView(rootView: leading); self.trailing = NSHostingView(rootView: trailing)
            panes = PaneSizing(size: size, limits: limits, otherMinimum: otherMinimum, trailingPane: trailingPane)
            super.init(frame: .zero)
            isVertical = true; dividerStyle = .thin; delegate = panes
            addArrangedSubview(self.leading); addArrangedSubview(self.trailing)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Another tab that shares this width may have changed it meanwhile.
            if window != nil { resizeSubviews(withOldSize: bounds.size) }
        }
    }
}

// Must stay separate from the split view: NSSplitView asks its delegate whether it responds to toggleSidebar:,
// so a split view that is its own delegate recurses until the stack overflows.
@MainActor private final class PaneSizing: NSObject, NSSplitViewDelegate {
    let size: SplitPaneSize
    let limits: ClosedRange<CGFloat>
    let otherMinimum: CGFloat
    let trailingPane: Bool
    private var layingOut = false

    init(size: SplitPaneSize, limits: ClosedRange<CGFloat>, otherMinimum: CGFloat, trailingPane: Bool) {
        self.size = size; self.limits = limits; self.otherMinimum = otherMinimum; self.trailingPane = trailingPane
    }

    func splitView(_ split: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let available = split.bounds.width - split.dividerThickness
        guard available >= limits.lowerBound + otherMinimum else { return }
        layingOut = true
        let remembered = min(max(size.value, limits.lowerBound), limits.upperBound, available - otherMinimum)
        let first = trailingPane ? available - remembered : remembered
        split.arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: first, height: split.bounds.height)
        split.arrangedSubviews[1].frame = NSRect(x: first + split.dividerThickness, y: 0, width: available - first, height: split.bounds.height)
        layingOut = false
        size.value = remembered
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !layingOut, let split = notification.object as? NSSplitView, split.arrangedSubviews.count == 2,
              split.bounds.width - split.dividerThickness >= limits.lowerBound + otherMinimum else { return }
        let value = split.arrangedSubviews[trailingPane ? 1 : 0].frame.width
        if limits.contains(value) { size.value = value }
    }
    func splitView(_ split: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        trailingPane ? max(otherMinimum, split.bounds.width - split.dividerThickness - limits.upperBound) : limits.lowerBound
    }
    func splitView(_ split: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        trailingPane ? split.bounds.width - split.dividerThickness - limits.lowerBound
            : min(limits.upperBound, split.bounds.width - split.dividerThickness - otherMinimum)
    }
}
