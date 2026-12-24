import SwiftUI

@MainActor final class SplitPaneSize {
    var value: CGFloat
    init(_ value: CGFloat) { self.value = value }
}

// SwiftUI's ideal size neither restores a native divider nor survives removing a split view.
struct RememberSplitPaneSize: NSViewRepresentable {
    let size: SplitPaneSize
    var isVertical = true
    var trailing = false
    var minimum: CGFloat = 1
    var collapsed = false
    func makeNSView(context: Context) -> NSView { TrackingView(size: size, isVertical: isVertical, trailing: trailing, minimum: minimum) }
    func updateNSView(_ view: NSView, context: Context) { (view as? TrackingView)?.collapsed = collapsed }

    private final class TrackingView: NSView {
        let size: SplitPaneSize
        let isVertical: Bool
        let trailing: Bool
        let minimum: CGFloat
        weak var split: NSSplitView?
        private var restoring = false
        var collapsed = false {
            didSet { if oldValue && !collapsed { restore() } }
        }

        init(size: SplitPaneSize, isVertical: Bool, trailing: Bool, minimum: CGFloat) {
            self.size = size; self.isVertical = isVertical; self.trailing = trailing; self.minimum = minimum
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self, name: NSSplitView.didResizeSubviewsNotification, object: split)
            split = nil
            guard window != nil else { return }
            restoring = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                var ancestor = self.superview
                while let view = ancestor {
                    if let split = view as? NSSplitView, split.isVertical == self.isVertical {
                        self.split = split
                        self.applySize()
                        NotificationCenter.default.addObserver(self, selector: #selector(self.resized), name: NSSplitView.didResizeSubviewsNotification, object: split)
                        return
                    }
                    ancestor = view.superview
                }
            }
        }
        // Expanding gives the pane its minimum size first; ignore that and return to the remembered one.
        private func restore() {
            restoring = true
            DispatchQueue.main.async { [weak self] in self?.applySize() }
        }
        private func applySize() {
            restoring = false
            guard let split else { return }
            let target = size.value
            split.layoutSubtreeIfNeeded()
            let extent = isVertical ? split.bounds.width : split.bounds.height
            split.setPosition(trailing ? extent - target - split.dividerThickness : target, ofDividerAt: 0)
            resized()
        }
        @objc private func resized() {
            guard !collapsed, !restoring, let split, split.arrangedSubviews.count == 2 else { return }
            let frame = split.arrangedSubviews[trailing ? 1 : 0].frame
            let value = isVertical ? frame.width : frame.height
            if value >= minimum { size.value = value }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
