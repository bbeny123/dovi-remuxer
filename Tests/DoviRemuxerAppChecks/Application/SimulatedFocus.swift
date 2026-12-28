import AppKit

/// Makes the checks' app and key window behave as active without taking focus from the user's current app.
/// Events are sent straight to windows, so only AppKit's view of the active state has to be replaced.
@MainActor enum SimulatedFocus {
    private static var active = true
    private static weak var key: NSWindow?
    // Copy and paste checks must neither replace the user's clipboard nor meet in suites running in parallel.
    private nonisolated(unsafe) static let pasteboard = NSPasteboard.withUniqueName()
    // An alert appears in the middle of the screen, so checks answer it without showing it.
    static var alertAnswer = NSApplication.ModalResponse.alertSecondButtonReturn
    private(set) static var alertsShown = 0
    private static var keyWindow: NSWindow? { active ? key : nil }

    static func install() {
        replace(NSApplication.self, #selector(getter: NSApplication.isActive),
                { _ in MainActor.assumeIsolated { active } } as @convention(block) (NSApplication) -> Bool)
        replace(NSApplication.self, NSSelectorFromString("activateIgnoringOtherApps:"),
                { _, _ in MainActor.assumeIsolated { setActive(true) } } as @convention(block) (NSApplication, Bool) -> Void)
        replace(NSApplication.self, #selector(getter: NSApplication.keyWindow),
                { _ in MainActor.assumeIsolated { keyWindow } } as @convention(block) (NSApplication) -> NSWindow?)
        replace(NSWindow.self, #selector(getter: NSWindow.isKeyWindow),
                { window in MainActor.assumeIsolated { keyWindow === window } } as @convention(block) (NSWindow) -> Bool)
        replace(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)),
                { window, _ in MainActor.assumeIsolated { makeKey(window) } } as @convention(block) (NSWindow, Any?) -> Void)
        replace(NSAlert.self, #selector(NSAlert.runModal), { _ in MainActor.assumeIsolated {
            alertsShown += 1
            return alertAnswer.rawValue
        } } as @convention(block) (NSAlert) -> Int)
        routeKeyEvents()
        parkWindows()
        // A window passes the key state to its sheet and takes it back when the sheet closes.
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { notification in
            MainActor.assumeIsolated {
                let parent = notification.object as? NSWindow
                DispatchQueue.main.async { if key === parent, let sheet = parent?.attachedSheet { makeKey(sheet) } }
            }
        }
        center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: nil) { notification in
            MainActor.assumeIsolated { if let parent = notification.object as? NSWindow { makeKey(parent) } }
        }
        method_setImplementation(class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general))!, imp_implementationWithBlock(
            { _ in pasteboard } as @convention(block) (AnyObject) -> NSPasteboard))
    }

    /// On the rightmost screen, since the next one would show a window past the edge in full.
    static func parkedOrigin(height: CGFloat) -> NSPoint? {
        NSScreen.screens.max { $0.frame.maxX < $1.frame.maxX }.map { NSPoint(x: $0.frame.maxX - 2, y: $0.frame.minY + 42 - height) }
    }

    /// Keeps windows out of the user's way in the bottom right corner, almost entirely past the screen's edge.
    /// Fully off screen, AppKit neither delivers scroll events to them nor captures their contents.
    private static func parkWindows() {
        replace(NSWindow.self, #selector(NSWindow.constrainFrameRect(_:to:)),
                { _, frame, _ in frame } as @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect)
        func parked(_ window: NSWindow, _ size: NSSize) -> NSPoint? {
            window.sheetParent == nil && !(window is NSPanel) && window.level == .normal ? parkedOrigin(height: size.height) : nil
        }
        typealias SetFrame = @convention(c) (NSWindow, Selector, NSRect, Bool) -> Void
        typealias SetOrigin = @convention(c) (NSWindow, Selector, NSPoint) -> Void
        typealias Order = @convention(c) (NSWindow, Selector, AnyObject?) -> Void
        typealias OrderRegardless = @convention(c) (NSWindow, Selector) -> Void
        func implementation<T>(_ selector: Selector, as type: T.Type) -> T {
            unsafeBitCast(class_getMethodImplementation(NSWindow.self, selector)!, to: type)
        }
        // AppKit moves a window back onto the screen to make room for its sheet.
        let frame = #selector(NSWindow.setFrame(_:display:)), setFrame = implementation(frame, as: SetFrame.self)
        replace(NSWindow.self, frame, { window, value, display in MainActor.assumeIsolated {
            setFrame(window, frame, NSRect(origin: parked(window, value.size) ?? value.origin, size: value.size), display)
        } } as @convention(block) (NSWindow, NSRect, Bool) -> Void)
        let origin = #selector(NSWindow.setFrameOrigin(_:)), setOrigin = implementation(origin, as: SetOrigin.self)
        replace(NSWindow.self, origin, { window, value in MainActor.assumeIsolated {
            setOrigin(window, origin, parked(window, window.frame.size) ?? value)
        } } as @convention(block) (NSWindow, NSPoint) -> Void)
        for selector in [#selector(NSWindow.orderBack(_:)), #selector(NSWindow.orderFront(_:))] {
            let order = implementation(selector, as: Order.self)
            replace(NSWindow.self, selector, { window, sender in MainActor.assumeIsolated {
                window.setFrameOrigin(window.frame.origin); order(window, selector, sender)
            } } as @convention(block) (NSWindow, AnyObject?) -> Void)
        }
        let regardless = #selector(NSWindow.orderFrontRegardless), orderRegardless = implementation(regardless, as: OrderRegardless.self)
        replace(NSWindow.self, regardless, { window in MainActor.assumeIsolated {
            window.setFrameOrigin(window.frame.origin); orderRegardless(window, regardless)
        } } as @convention(block) (NSWindow) -> Void)
    }

    /// AppKit sends key events to its own record of the key window, which stays empty here.
    private static func routeKeyEvents() {
        typealias SendEvent = @convention(c) (NSApplication, Selector, NSEvent) -> Void
        let selector = #selector(NSApplication.sendEvent(_:))
        let original = unsafeBitCast(class_getMethodImplementation(NSApplication.self, selector)!, to: SendEvent.self)
        replace(NSApplication.self, selector, { app, event in MainActor.assumeIsolated {
            guard event.type == .keyDown || event.type == .keyUp, let window = keyWindow else { return original(app, selector, event) }
            if event.type == .keyDown, event.modifierFlags.contains(.command), window.performKeyEquivalent(with: event) { return }
            window.sendEvent(event)
        } } as @convention(block) (NSApplication, NSEvent) -> Void)
    }

    /// Switching to another app and back, as the app itself observes it.
    static func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        if value { key?.becomeKey() } else { key?.resignKey() }
        NotificationCenter.default.post(name: value ? NSApplication.didBecomeActiveNotification : NSApplication.didResignActiveNotification,
                                        object: NSApp)
    }

    private static func makeKey(_ window: NSWindow) {
        let window = window.attachedSheet ?? window
        guard key !== window else { return }
        key?.resignKey()
        key = window
        window.orderFrontRegardless()
        window.becomeKey()
    }

    private static func replace(_ type: AnyClass, _ selector: Selector, _ block: Any) {
        method_setImplementation(class_getInstanceMethod(type, selector)!, imp_implementationWithBlock(block))
    }
}
