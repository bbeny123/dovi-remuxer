import AppKit
import DoviRemuxerCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: RemuxModel?
    var queue: JobQueue?
    weak var watcher: WatcherModel?
    private var terminating = false
    private var focusMonitor: Any?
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
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        watcher?.stop()
        let cleanup = model?.configuration.cleanTempOnExit == true
        let removalCleanup = queue?.pendingRemuxCleanup
        guard cleanup || hasActiveWork || removalCleanup != nil else { return .terminateNow }
        guard !terminating else { return .terminateLater }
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
