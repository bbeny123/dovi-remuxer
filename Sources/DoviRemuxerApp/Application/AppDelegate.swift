import AppKit
import DoviRemuxerCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: RemuxModel?
    var queue: JobQueue?
    weak var watcher: WatcherModel?
    weak var subtitles: SubtitleModel?
    private var closeGuard: WindowCloseGuard?
    private var terminating = false
    private var focusMonitor: Any?
    func applicationWillFinishLaunching(_ notification: Notification) {
        // The app has one window. A tab would open a second workspace on the same queue.
        NSWindow.allowsAutomaticWindowTabbing = false
        NotificationCenter.default.addObserver(self, selector: #selector(guardMainWindow), name: NSWindow.didBecomeMainNotification, object: nil)
    }
    @objc private func guardMainWindow(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, !(window is NSPanel), !(window.delegate is WindowCloseGuard) else { return }
        let closeGuard = WindowCloseGuard(wrapping: window.delegate)
        self.closeGuard = closeGuard
        window.delegate = closeGuard
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        focusMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated {
                guard let window = event.window, let editor = window.firstResponder as? NSTextView,
                      editor.isFieldEditor, let content = window.contentView else { return }
                let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                var target = content.hitTest(point)
                while let view = target {
                    // Native editing and selection handle clicks within fields themselves.
                    if view === editor || (view as? NSTextField)?.isEditable == true || (view as? NSTextView)?.isEditable == true { return }
                    target = view.superview
                }
                window.makeFirstResponder(nil)
            }
            return event
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let focusMonitor { NSEvent.removeMonitor(focusMonitor) }
        focusMonitor = nil
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    private var hasActiveWork: Bool {
        model?.cleaningTemp == true || model?.cleaningAppData == true || model?.busy == true ||
            model?.lightRunners.isEmpty == false || queue?.hasWork == true
    }
    private func confirmsStoppingJobs() -> Bool {
        let alert = NSAlert()
        alert.messageText = localized("Stop jobs and quit?")
        alert.informativeText = model?.configuration.cleanTempOnExit == true
            ? localized("The queue will be cleared. Working files, including completed stages, will be removed.")
            : localized("The queue will be cleared. Completed stages stay in working files.")
        alert.addButton(withTitle: localized("Stop and quit")).hasDestructiveAction = true
        alert.addButton(withTitle: localized("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    private func confirmsDiscardingEdits() -> Bool {
        let alert = NSAlert()
        alert.messageText = localized("Discard unsaved subtitle edits and quit?")
        alert.informativeText = localized("Edits made since the last SRT export will be lost.")
        alert.addButton(withTitle: localized("Discard and quit")).hasDestructiveAction = true
        alert.addButton(withTitle: localized("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        guard subtitles?.hasUnsavedEdits != true || confirmsDiscardingEdits() else { return .terminateCancel }
        guard queue?.hasWork != true || confirmsStoppingJobs() else { return .terminateCancel }
        watcher?.stop()
        let cleanup = model?.configuration.cleanTempOnExit == true
        let removalCleanup = queue?.pendingRemuxCleanup
        guard cleanup || hasActiveWork || removalCleanup != nil else { return .terminateNow }
        terminating = true
        model?.beginShutdown(); queue?.stopAll()
        Task {
            while hasActiveWork { try? await Task.sleep(for: .milliseconds(50)) }
            await removalCleanup?.value
            if cleanup, let model, let root = try? model.directories.workingDirectory {
                let result = await Task.detached { Result { try TemporaryStorage.clean(root, removeLocks: false) } }.value
                if case .failure(let error) = result { FileHandle.standardError.write(Data(localized("Temp cleanup: \(error.localizedDescription)\n").utf8)) }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Closing the only window quits the app, so ask before the window and its unsaved state disappear.
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    // AppKit calls the delegate only on the main thread.
    private nonisolated(unsafe) weak var original: (any NSWindowDelegate)?

    init(wrapping original: (any NSWindowDelegate)?) { self.original = original }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }
    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { original }
}
