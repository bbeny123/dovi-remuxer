import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRemuxReview(context: RemuxModel, root: URL, source: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        navigation.section = .remux
        try await waitUntil { !context.busy && context.remux.items.count >= 2 }
        context.remux.sampleSeconds = -1
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "Invalid shared Remux Sample belongs to the footer, not individual source plans")
        try await waitUntil { controlElement(window.contentView!, title: "Sample duration must be a positive number of seconds") != nil }
        context.remux.sampleSeconds = nil
        try expect(context.remux.settingsError == nil, "Correcting shared Sample clears its validation error")
        let temporaryPath = context.remux.tempPath
        context.remux.tempPath = source.path
        try expect(context.remux.settingsError != nil && context.remux.previews.isEmpty && !context.canRun,
                   "An unavailable explicit working directory is one global error and blocks Remux")
        context.remux.tempPath = temporaryPath
        try expect(context.remux.settingsError == nil, "Restoring working storage clears its global error")
    }
}
