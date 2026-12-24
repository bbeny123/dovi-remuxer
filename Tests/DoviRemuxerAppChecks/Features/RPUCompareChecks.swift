import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkRPUCompare(context: RemuxModel, root: URL) async throws {
        let local = RemuxModel(), queue = JobQueue()
        local.configuration = context.configuration; local.tools = context.tools
        let original = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        let a = root.appendingPathComponent("compare-a.bin"), b = root.appendingPathComponent("compare-b.bin")
        try FileManager.default.copyItem(at: original, to: a)
        try FileManager.default.copyItem(at: original, to: b)
        let invalid = root.appendingPathComponent("compare-unused.bin")
        try Data("invalid".utf8).write(to: invalid)
        let movie = root.appendingPathComponent("A.2024.mkv")
        local.session.add([movie])
        let model = InfoModel(configuration: local.configuration, comparison: true)
        model.setInputs([a, b, invalid], session: local.session)
        model.comparisonTrim = 1; model.frameIndex = 5
        model.setComparisonShift("2", source: b)
        let service = local.rpuServiceFor(local.tools!, temp: local.configuration.tempURL)
        let count = try service.summary(a, runner: ToolRunner()).frames
        func refresh() async throws {
            model.refresh(context: local, queue: queue)
            try await waitUntil { !model.busy }
            model.refresh(context: local, queue: queue)
            try await waitUntil { !model.busy }
            try expect(model.error == nil, "Comparison preview succeeds: \(model.error ?? model.status)")
        }
        try expect(model.tab == .levels && model.showingFrame && local.session.inputs == [movie],
                   "RPU Compare opens on Levels with an isolated list")
        model.tab = .information
        try await refresh()
        try expect(model.comparison.count == 2 && model.comparison.allSatisfy { $0.frames == count - 2 }
                   && model.comparison[1].shift == 2 && queue.jobs.isEmpty,
                   "Automatic preparation processes only the selected pair, with exactly one physical trim and no heavy queue work")
        let processed = model.comparison.map(\.normalized)
        let prepared = model.comparison
        model.comparison = Array(prepared.dropFirst())
        try expect(model.comparisonReference == a && model.comparisonItem(a) == nil && model.comparisonItem(b) != nil,
                   "A missing selected reference does not fall back to another prepared result")
        model.comparison = prepared
        let expected = try processed.map { try service.frame($0, index: 5, runner: ToolRunner()) }
        try expect(model.frameReports == expected, "Frame previews use each processed RPU at the same index, without applying shift again")
        do {
            // Return to a cached checksum request with the same reference, selected source and frame.
            model.comparisonTrim += 1
            model.comparisonTrim -= 1
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 550), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RPUComparisonView(info: model, context: local, queue: queue))
            window.orderBack(nil)
            defer { window.close() }
            try await waitUntil { model.frameReports == expected && !model.busy && !model.automaticReadPending(context: local) }
        }
        model.showingFrame = false; try await refresh()
        try expect(model.reports.count == 2 && model.reports.allSatisfy { !$0.contains("MediaInfo") && $0.contains("Dolby Vision RPU") },
                   "Comparison reports contain RPU data and exclude MediaInfo")
        model.tab = .cuts; try await refresh()
        let expectedCuts = try processed.map { try service.cuts($0, runner: ToolRunner()) }
        try expect(model.cutResults.map(\.cuts) == expectedCuts && model.cutResults.map(\.fps) == [MediaTime.defaultFPS, MediaTime.defaultFPS],
                   "Cuts use processed RPUs and the fallback frame rate for standalone RPU")
        for result in model.cutResults {
            try expect(SceneCuts(edl: result.edl()).frames.last == count - 2,
                       "Comparison EDL ends with the last processed scene at the trimmed frame count")
        }
        let unavailable = root.appendingPathComponent("temporarily-unavailable.bin")
        try FileManager.default.moveItem(at: b, to: unavailable)
        model.refresh(context: local, queue: queue)
        try expect(model.cutResults.isEmpty && model.frameReports.isEmpty && model.plots.isEmpty,
                   "A missing selected source clears stale preview data and its exportable cuts")
        try FileManager.default.moveItem(at: unavailable, to: b)
        try await refresh()
        try expect(model.cutResults.map(\.cuts) == expectedCuts, "Restoring the source restores the valid comparison preview")
        model.tab = .plots; try await refresh()
        try expect(model.plots.count == 2 && model.plots.allSatisfy { $0 != nil }
                   && model.plotCaption.contains("0–\(count - 3)"), "Plots cover all prepared frames without a second trim")
        model.originals = true; model.tab = .information; model.showingFrame = true
        try await refresh()
        try expect(model.comparison.map(\.normalized) == [a, b] && model.comparison.allSatisfy { $0.frames == count && $0.shift == 0 }
                   && model.comparison[0].checksum == model.comparison[1].checksum,
                   "Original mode switches paths, lengths, shifts and card checksums to the untouched RPUs")
        let rawFrame = try service.frame(a, index: 5, runner: ToolRunner())
        try expect(model.frameReports == [rawFrame, rawFrame] && model.comparisonShifts[b] == "2",
                   "Original frame N is original frame N, while processed settings remain remembered")
        model.originals = false; try await refresh()
        try expect(model.comparison.map(\.normalized) == processed && model.frameReports == expected,
                   "Returning to processed mode restores the prepared pair")
        model.comparedSource = a; try await refresh()
        try expect(model.frameReports.count == 1, "Selecting the reference previews one processed source")
        model.originals = true; try await refresh()
        try expect(model.frameReports == [rawFrame], "Selecting the reference also previews one original source")
        let rawOnly = InfoModel(comparison: true)
        rawOnly.tab = .information; rawOnly.originals = true; rawOnly.comparisonTrim = -1
        rawOnly.setInputs([a, b], session: local.session); rawOnly.setComparisonShift("invalid", source: b)
        rawOnly.frameIndex = 0
        rawOnly.refresh(context: local, queue: queue); try await waitUntil { !rawOnly.busy }
        rawOnly.refresh(context: local, queue: queue); try await waitUntil { !rawOnly.busy }
        try expect(rawOnly.error == nil && rawOnly.frameReports.count == 2,
                   "Raw inspection works without processing and ignores invalid inactive trim and shift settings")
        let saved = model.comparison.first { $0.source == a }!
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: a.path)
        try expect(!saved.isCurrent && model.comparisonItem(a) == nil && model.previewFiles == nil,
                   "Changing an original source invalidates its prepared checksum and preview")
        let derived = prepared.first { $0.source == b }!
        try expect(!derived.isCurrent && model.comparisonItem(b) != nil,
                   "Changing Base invalidates a processed Donor while its original remains usable")
        let refreshedBase = try service.compare([RPUComparisonInput(a)], trimStart: 1, trimEnd: 1, runner: ToolRunner())
        model.originals = false
        model.comparison = refreshedBase + [derived]
        try expect(model.comparisonItem(a) != nil && model.comparisonItem(b) == nil,
                   "Recomputing Base alone does not make an older dependent Donor result current")
        try expect(local.session.inputs == [movie] && local.session.shift(a, b) == nil,
                   "Comparison preparation never changes the main source list or main alignment cache")
        print("PASS: independent RPU Compare; processed/original reports, frames, cuts, plots, checksums and source invalidation")
    }
}
