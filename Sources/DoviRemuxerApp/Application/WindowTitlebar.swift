import SwiftUI

struct WindowTitlebar: NSViewRepresentable {
    let leading: AnyView
    let trailing: AnyView

    func makeNSView(context: Context) -> Attachment {
        Attachment(leading: leading, trailing: trailing)
    }

    func updateNSView(_ view: Attachment, context: Context) {
        view.update(leading: leading, trailing: trailing)
    }

    final class Attachment: NSView {
        private let leadingHost: NSHostingView<AnyView>
        private let trailingHost: NSHostingView<AnyView>
        private let accessories: [NSTitlebarAccessoryViewController]
        private weak var attachedWindow: NSWindow?

        init(leading: AnyView, trailing: AnyView) {
            leadingHost = NSHostingView(rootView: leading)
            trailingHost = NSHostingView(rootView: trailing)
            accessories = [Self.accessory(leadingHost, at: .left), Self.accessory(trailingHost, at: .right)]
            super.init(frame: .zero)
        }

        private static func accessory(_ host: NSHostingView<AnyView>, at edge: NSLayoutConstraint.Attribute) -> NSTitlebarAccessoryViewController {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = edge
            accessory.view = host
            host.frame.size = host.fittingSize
            return accessory
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            guard attachedWindow !== window else { return }
            if let attachedWindow {
                for accessory in accessories {
                    if let index = attachedWindow.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                        attachedWindow.removeTitlebarAccessoryViewController(at: index)
                    }
                }
            }
            attachedWindow = window
            guard let window else { return }
            window.titleVisibility = .hidden
            // macOS focuses the first text field of a new window.
            Task { window.makeFirstResponder(nil) }
            // Closing the only window quits the app. Ask first, while the window can still stay open. Command-W clicks this button too.
            if let close = window.standardWindowButton(.closeButton) {
                close.target = NSApp; close.action = #selector(NSApplication.terminate(_:))
            }
            for accessory in accessories { window.addTitlebarAccessoryViewController(accessory) }
        }

        func update(leading: AnyView, trailing: AnyView) {
            for (host, actions) in [(leadingHost, leading), (trailingHost, trailing)] {
                host.rootView = actions
                let width = host.fittingSize.width
                if width != host.frame.width { host.frame.size.width = width }
            }
        }
    }
}
