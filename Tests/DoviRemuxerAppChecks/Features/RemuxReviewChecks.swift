import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxReview(context: RemuxModel, root: URL, sources: [URL], window: NSWindow, navigation: CheckNavigation) async throws {
        navigation.section = .remux
        try await waitUntil { !context.busy && context.remux.items.count >= 2 }
        context.remux.sampleSeconds = -1
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "Invalid shared Remux Sample belongs to the footer, not individual source plans")
        try await waitUntil { controlElement(window.contentView!, title: "Sample duration must be a positive number of seconds") != nil }
        context.remux.sampleSeconds = nil
        try expect(context.remux.settingsError == nil, "Correcting shared Sample clears its validation error")
        let temporaryPath = context.remux.tempPath
        context.remux.tempPath = sources[0].path
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "An unavailable explicit working directory is one global error and blocks Remux")
        context.remux.tempPath = temporaryPath
        try expect(context.remux.settingsError == nil, "Restoring working storage clears its global error")
        let remuxUnread = root.appendingPathComponent("UnreadRemux.2025.mkv")
        try FileManager.default.copyItem(at: sources[0], to: remuxUnread)
        context.session.add([remuxUnread])
        context.remux.outputPath = root.appendingPathComponent("remux-run-analysis").path
        navigation.section = .remux
        try await waitUntil { !context.busy && context.remux.items.contains { $0.url == remuxUnread && $0.status == .ready } }
        for item in context.remux.items { item.selected = item.url == remuxUnread }
        await context.remux.refreshPreviews()
        try await waitUntil { context.remux.currentPlanning != nil }
        try expect(context.canRun, "Remux can prepare an unread selected movie at Run")
        let prepared = try await context.prepareSubmissions()
        try expect(prepared.count == 1
                   && context.remux.items.first { $0.url == remuxUnread }?.status == .ready,
                   "Remux Run prepares a valid plan after reading missing metadata")
    }
}
