import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAuxiliaryNavigation() throws {
        let sequences: [[AppSection]] = [[.queue, .queue], [.settings, .settings], [.queue, .settings, .settings], [.settings, .queue, .queue]]
        for workspace in AppSection.allCases where workspace != .queue && workspace != .settings {
            for clicks in sequences {
                var history = AuxiliaryNavigation(), section = workspace
                for destination in clicks { section = history.toggle(destination, from: section) }
                try expect(section == workspace, "Queue and Settings return to the last workspace, including after switching between panels")
            }
        }
        var history = AuxiliaryNavigation()
        _ = history.toggle(.queue, from: .hybrid)
        _ = history.toggle(.settings, from: .export)
        try expect(history.toggle(.settings, from: .settings) == .export, "A newly selected workspace replaces the previous return destination")
        print("PASS: Queue/Settings toggles and workspace return destinations")
    }

    @MainActor static func checkQueueCounter(_ queue: JobQueue, context: RemuxModel, source: URL) async throws {
        guard let tools = context.tools else { throw DoviRemuxerError("Missing queue test tools") }
        let success = try JobTask(kind: "Queue check", input: source, sources: [source], outputs: [], temp: source.deletingLastPathComponent()) { _, _ in [] }
        let failure = try JobTask(kind: "Queue check", input: source, sources: [source], outputs: [], temp: source.deletingLastPathComponent()) { _, _ in
            throw DoviRemuxerError("Controlled queue counter failure")
        }
        try queue.enqueue([success, failure], tools: tools)
        try expect(queue.completedCount == 0 && queue.jobs.count == 2, "Active and waiting jobs are not counted as completed")
        try await waitUntil { !queue.hasWork }
        try expect(queue.completedCount == 1 && queue.jobs.count == 2 && queue.jobs.last?.status == .failed,
                   "The Queue badge counts successful jobs against all queued jobs, including failures")
        print("PASS: completed/total Queue counter with real successful and failed tasks")
    }

    @MainActor static func checkNavigationControls(window: NSWindow, navigation: CheckNavigation, queue: JobQueue) async throws {
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        guard NSApp.isActive && window.isKeyWindow else {
            print("SKIP: navigation geometry and button interaction require an active macOS desktop"); return
        }
        func close(_ destination: AppSection, returningTo expected: AppSection) async throws {
            try await pressControl(destination.title, in: window, role: .button)
            do { try await waitUntil { navigation.section == expected } }
            catch { throw DoviRemuxerError("Toggling \(destination.title) left \(navigation.section.title) open. \(error.localizedDescription)") }
            // Settings replaces the footer hierarchy; let SwiftUI commit it before the next click.
            try await Task.sleep(for: .milliseconds(50))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        for width in [1050.0, 1200.0] {
            window.setContentSize(NSSize(width: width, height: 900))
            try await select(.remux, window: window, navigation: navigation)
            window.contentView?.layoutSubtreeIfNeeded()
            guard let queue = controlElement(window.contentView!, title: "Queue", role: .button),
                  let run = controlElement(window.contentView!, title: "Run / resume", role: .button) else {
                throw DoviRemuxerError("Missing footer controls")
            }
            let queueFrame = controlFrame(queue), runFrame = controlFrame(run)
            try expect(queueFrame.width > 0 && queueFrame.minX >= runFrame.maxX && abs(queueFrame.midY - runFrame.midY) <= 2,
                       "Queue stays centered after Run at the right of the footer")
            let sections: [AppSection] = [.remux, .export, .hybrid, .info, .comparison, .subtitles, .watcher]
            let frames = try (sections.map(\.title) + ["Subfolders", "Settings"]).map { name in
                guard let button = windowControl(window, title: name, role: .button) else {
                    throw DoviRemuxerError("Missing title bar button: " + name)
                }
                return controlFrame(button)
            }
            let contentTop = window.convertPoint(toScreen: NSPoint(x: 0, y: window.contentLayoutRect.maxY)).y
            try expect(window.titleVisibility == .hidden && frames.allSatisfy {
                $0.width > 0 && $0.minY >= contentTop - 1 && abs($0.midY - frames[0].midY) <= 2
            }, "All navigation and both actions share one native title bar row")
            try expect(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX }
                       && frames.last!.maxX <= window.frame.maxX && frames[4].minX - frames[3].maxX >= 24,
                       "The tabs and actions fit in order and leave room to drag the window between the groups")
            for destination in sections { try await select(destination, window: window, navigation: navigation) }
            try await select(.remux, window: window, navigation: navigation)
            for destination in [AppSection.queue, .settings] {
                try await select(destination, window: window, navigation: navigation)
                try await close(destination, returningTo: .remux)
            }
            try await select(.queue, window: window, navigation: navigation)
            try await select(.export, window: window, navigation: navigation)
            try await select(.settings, window: window, navigation: navigation)
            try await select(.comparison, window: window, navigation: navigation)
            try await select(.queue, window: window, navigation: navigation)
            try await select(.settings, window: window, navigation: navigation)
            try await close(.settings, returningTo: .comparison)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let countedFrame = controlFrame(controlElement(window.contentView!, title: "Queue", role: .button)!)
        try expect(!queue.jobs.isEmpty, "Counter geometry is checked with completed job history")
        for job in queue.jobs { queue.remove(job) }
        try await Task.sleep(for: .milliseconds(50))
        window.contentView?.layoutSubtreeIfNeeded()
        let emptyFrame = controlFrame(controlElement(window.contentView!, title: "Queue", role: .button)!)
        try expect(countedFrame == emptyFrame, "Showing or hiding the counter must preserve the Queue button's size and position")
        print("PASS: footer geometry, Queue/Settings clicks and direct workspace navigation")
    }
}
