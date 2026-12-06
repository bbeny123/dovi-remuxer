import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridChapterSelection(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        let directory = root.appendingPathComponent("hybrid-chapter-selection")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = directory.appendingPathComponent("Base.mkv"), donor = directory.appendingPathComponent("Donor.mkv")
        let noChapters = directory.appendingPathComponent("No chapters.hevc"), chapters = directory.appendingPathComponent("chapters.txt")
        try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: noChapters)
        try "CHAPTER01=00:00:00.000\nCHAPTER01NAME=Chapter\n".write(to: chapters, atomically: true, encoding: .utf8)
        let tools = context.tools!
        try await Task.detached {
            _ = try ToolRunner(timeout: 20).run(ToolCommand(tools["mkvmerge"], ["--quiet", "-o", base.path, "--chapters", chapters.path, noChapters.path]),
                                              job: "Hybrid chapters", stage: "Fixture")
        }.value
        try fm.copyItem(at: base, to: donor)
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: base, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.setOperation(.base); hybrid.options.output = .mkv; hybrid.options.fix.l5Mode = .keep
        hybrid.chapterOverride = .donor
        try expect(hybrid.validationError == nil && hybrid.effectiveChapters == .donor,
                   "Available Donor chapters remain an explicit valid choice")

        hybrid.generationOptions.cuts = .donor
        hybrid.setDonor(nil, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.effectiveChapters == .donor && hybrid.resolvedOutput == .mkv && hybrid.validationError?.contains("chapter source is unavailable") == true,
                   "Removing Donor keeps the visible chapter choice invalid instead of falling back to Base")
        try expect(hybrid.generationOptions.cuts == .donor, "Removing Donor preserves the selected cuts source for correction")
        hybrid.options.output = .rpu
        try expect(hybrid.validationError == nil, "An irrelevant chapter selection does not block standalone RPU")
        hybrid.options.output = .mkv; hybrid.chapterOverride = .base
        try expect(hybrid.validationError == nil, "Choosing available Base chapters resolves the invalid selection")

        hybrid.setDonor(noChapters, context: context)
        try await waitUntil { !hybrid.busy }
        hybrid.chapterOverride = .donor
        try expect(hybrid.validationError?.contains("chapter source is unavailable") == true && !hybrid.donorTimingNeeded,
                   "Donor without chapters is invalid without requesting unnecessary timing in Base mode")
        hybrid.setOperation(.generateInject)
        try expect(hybrid.donorTimingNeeded && hybrid.donorRPUTimingNeeded, "Donor cuts keep the shift with RPU settings")
        hybrid.setOperation(.base)
        hybrid.setDonor(donor, context: context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.effectiveChapters == .donor && hybrid.validationError == nil && hybrid.donorTimingNeeded,
                   "Restoring a chapter-bearing Donor restores the explicit choice and its timing requirement")
        try expect(!hybrid.donorRPUTimingNeeded, "Chapter-only timing belongs above Tracks, outside the RPU settings")
        hybrid.setOperation(.transfer)
        try expect(hybrid.donorRPUTimingNeeded, "RPU transfer keeps a single shift in the RPU column even when Donor chapters are selected")
        print("✓ Hybrid preserves unavailable chapter/cuts choices without silent Base fallback or unused Donor timing.")
    }
}
