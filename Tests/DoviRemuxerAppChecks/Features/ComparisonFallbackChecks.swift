import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkComparisonFallbackPolicy(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), queue = JobQueue(), fm = FileManager.default
        context.configuration.comparisonAutoShiftFallback = true
        let service = context.rpuServiceFor(context.tools!, temp: context.configuration.tempURL)
        let fixture = try RPUFixtures.file("profile8.bin")
        let repeated = try service.sync(fixture, baseFrames: 12, shift: 0, runner: ToolRunner())
        let a = root.appendingPathComponent("Policy A.bin"), b = root.appendingPathComponent("Policy B.bin")
        for file in [a, b] { try fm.copyItem(at: repeated, to: file) }
        func model(_ context: RemuxModel, _ files: [URL]) -> InfoModel {
            let value = InfoModel(configuration: context.configuration, comparison: true)
            value.setInputs(files, session: context.session)
            value.tab = .information; value.comparisonTrim = 0; value.frameIndex = 0
            return value
        }
        let info = model(context, [a, b])
        func refresh() async throws {
            info.refresh(context: context, queue: queue); try await waitUntil { !info.busy }
            info.refresh(context: context, queue: queue); try await waitUntil { !info.busy }
        }
        try await refresh()
        try expect(info.comparisonItem(b)?.shiftFallback == true && info.frameReports.count == 2, "Ambiguous comparison initially uses the enabled fallback")
        context.configuration.comparisonAutoShiftFallback = false
        try await refresh()
        try expect(info.error != nil && info.previewFiles == nil && info.frameReports.isEmpty && info.comparisonItem(b) == nil,
                   "Disabling fallback removes the obsolete comparison and rejects the ambiguous pair")
        context.configuration.comparisonAutoShiftFallback = true
        try await refresh()
        try expect(info.comparisonItem(b)?.shiftFallback == true && info.frameReports.count == 2, "Reenabling fallback restores the pair")
        info.setComparisonShift("0", source: b)
        try await refresh()
        let manual = try FileStamp(info.comparisonItem(b)!.normalized)
        context.configuration.comparisonAutoShiftFallback = false
        try await refresh()
        try expect(info.error == nil && info.comparisonItem(b)?.shiftFallback == false && FileStamp(info.comparisonItem(b)!.normalized) == manual,
                   "An explicit shift keeps its current processed artifact when fallback is disabled")

        try await concurrently([(false, false), (true, false), (true, true)]) { (queued, storageChange) in
            let directory = root.appendingPathComponent("comparison-policy-\(queued)-\(storageChange)")
            let (gated, gate) = try gatedModel(configured, tool: "dovi_tool", root: directory)
            defer { gate.release() }
            gated.configuration.comparisonAutoShiftFallback = true
            let files = ["A.bin", "B.bin"].map { directory.appendingPathComponent($0) }
            for file in files { try fm.copyItem(at: repeated, to: file) }
            let reading = model(gated, files), jobs = JobQueue()
            if queued { reading.processRPUs(context: gated, queue: jobs) }
            else { reading.perform(.checksums, context: gated, queue: jobs) }
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if storageChange { gated.configuration.findRPUAtSource.toggle() }
            else { gated.configuration.comparisonAutoShiftFallback = false }
            gate.release()
            try await waitUntil { !reading.busy && !jobs.hasWork }
            if queued {
                try expect(jobs.jobs.count == 1 && jobs.jobs[0].status == .done,
                           "Captured comparison work completes even when changed live policy prevents publication")
            }
            try expect(reading.comparisonItem(files[1]) == nil && reading.frameReports.isEmpty,
                       "A completed \(queued ? "queued" : "preview") comparison cannot publish after its RPU search or fallback policy changes")
        }
    }
}
