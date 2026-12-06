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
        Split(leading: AnyView(leading.environment(\.self, context.environment)),
              trailing: AnyView(trailing.environment(\.self, context.environment)),
              size: size, limits: limits, otherMinimum: otherMinimum, trailingPane: trailingPane)
    }
    func updateNSView(_ split: Split, context: Context) {
        split.leading.rootView = AnyView(leading.environment(\.self, context.environment))
        split.trailing.rootView = AnyView(trailing.environment(\.self, context.environment))
    }

    final class Split: NSSplitView, NSSplitViewDelegate {
        let leading: NSHostingView<AnyView>
        let trailing: NSHostingView<AnyView>
        let size: SplitPaneSize
        let limits: ClosedRange<CGFloat>
        let otherMinimum: CGFloat
        let trailingPane: Bool
        private var layingOut = false

        init(leading: AnyView, trailing: AnyView, size: SplitPaneSize, limits: ClosedRange<CGFloat>, otherMinimum: CGFloat, trailingPane: Bool) {
            self.leading = NSHostingView(rootView: leading); self.trailing = NSHostingView(rootView: trailing)
            self.size = size; self.limits = limits; self.otherMinimum = otherMinimum; self.trailingPane = trailingPane
            super.init(frame: .zero)
            isVertical = true; dividerStyle = .thin; delegate = self
            addArrangedSubview(self.leading); addArrangedSubview(self.trailing)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            let available = bounds.width - dividerThickness
            guard available >= limits.lowerBound + otherMinimum else { return }
            layingOut = true
            let remembered = min(max(size.value, limits.lowerBound), limits.upperBound, available - otherMinimum)
            let first = trailingPane ? available - remembered : remembered
            leading.frame = NSRect(x: 0, y: 0, width: first, height: bounds.height)
            trailing.frame = NSRect(x: first + dividerThickness, y: 0, width: available - first, height: bounds.height)
            layingOut = false
            size.value = remembered
        }
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard !layingOut, bounds.width - dividerThickness >= limits.lowerBound + otherMinimum else { return }
            let value = (trailingPane ? trailing : leading).frame.width
            if limits.contains(value) { size.value = value }
        }
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            trailingPane ? max(otherMinimum, bounds.width - dividerThickness - limits.upperBound) : limits.lowerBound
        }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            trailingPane ? bounds.width - dividerThickness - limits.lowerBound : min(limits.upperBound, bounds.width - dividerThickness - otherMinimum)
        }
    }
}
