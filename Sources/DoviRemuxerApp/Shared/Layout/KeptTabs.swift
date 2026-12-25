import SwiftUI

/// Native controls of the visited tabs. Creating a tab's fields and menus takes most of the time needed to open it.
@MainActor final class KeptTabViews<Tab: Hashable> {
    fileprivate var hosts: [Tab: NSHostingView<AnyView>] = [:]
    func removeAll() { hosts.removeAll() }
}

/// Shows one tab and keeps the others outside the window, where they neither update nor run their tasks.
/// A returning tab appears again, so `onAppear` and `task` work as if it were new.
struct KeptTabs<Tab: Hashable, Content: View>: NSViewRepresentable {
    let views: KeptTabViews<Tab>
    let selection: Tab
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ container: NSView, context: Context) {
        let root = AnyView.hosted(content, context.environment)
        let host: NSHostingView<AnyView>
        if let kept = views.hosts[selection] { host = kept; host.rootView = root }
        else {
            host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            views.hosts[selection] = host
        }
        guard host.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        host.frame = container.bounds
        container.addSubview(host)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

extension AnyView {
    /// Content for a nested hosting view, which does not inherit the environment.
    /// Passing the whole environment hides the content from accessibility and breaks the disabled state of its controls.
    @MainActor static func hosted(_ content: some View, _ environment: EnvironmentValues) -> AnyView {
        AnyView(content.disabled(!environment.isEnabled).buttonStyle(.hoverBordered))
    }
}
