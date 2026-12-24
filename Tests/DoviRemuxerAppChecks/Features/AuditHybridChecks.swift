import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkAuditHybridSources(context configured: RemuxModel, root: URL) async throws {
        let context = auditContext(configured), fm = FileManager.default
        let source = root.appendingPathComponent("Hybrid L5 source.mkv"), donor = root.appendingPathComponent("Hybrid donor.mkv")
        try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: donor)
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: source, donor: donor, context: context)
        try await waitUntil { !hybrid.busy }
        for analysis in [false, true] {
            hybrid.detectL5(analysis: analysis, context: context)
            try await waitUntil { !hybrid.analyzing }
        }
        try expect(hybrid.options.fix.detectionArea != nil && hybrid.generationOptions.analysisL5.detectionArea != nil,
                   "Both output and analysis L5 have real detected values")
        try fm.removeItem(at: source)
        try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
        try expect(hybrid.needsDetection, "Same-path Base replacement requires fresh metadata")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.l5Detection == nil && hybrid.options.fix.detectionArea == nil
                   && hybrid.generationOptions.analysisL5.detectionArea == nil,
                   "Reanalyzing a replaced Base clears both stale L5 detections")
        try fm.removeItem(at: donor)
        try fm.copyItem(at: root.appendingPathComponent("B.2023.mp4"), to: donor)
        try expect(hybrid.needsDetection, "Same-path Donor replacement requires fresh metadata")
        hybrid.detect(context)
        try await waitUntil { !hybrid.busy }
        try expect(!hybrid.needsDetection && hybrid.donorAsset?.tracks.first?.sourceStamp == (try? FileStamp(donor)),
                   "Donor refresh installs metadata for the replacement")

        try await checkAuditLateL5(context: configured, root: root)
        try await checkAuditAnalysisDrop(context: configured, root: root)
        try await checkAuditDeferredExtraction(context: configured, root: root)
        try await checkAuditHybridOutputs(context: configured, root: root)
        try await checkLostGenerateCandidate(context: configured, root: root)
        try await checkHybridPreviewInputs(context: configured, root: root)
        print("✓ Hybrid source freshness, late L5, analysis replacement and deferred extraction passed.")
    }
    @MainActor private static func checkAuditLateL5(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        for analysis in [false, true] {
            // Both kinds share the freshness check and differ only in the settings they write.
            for change in analysis ? ["manual"] : ["source", "manual", "tools", "count"] {
                let directory = root.appendingPathComponent("late-l5-\(analysis)-\(change)")
                let (context, gate) = try gatedAuditContext(configured, tool: "ffmpeg", root: directory)
                defer { gate.release() }
                let source = directory.appendingPathComponent("Movie.mkv")
                try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
                let hybrid = HybridModel(configuration: context.configuration)
                hybrid.load(base: source, donor: nil, context: context)
                try await waitUntil { !hybrid.busy }
                hybrid.detectL5(analysis: analysis, context: context)
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                let manual = ActiveArea(top: 1, bottom: 1)
                switch change {
                case "source":
                    try fm.removeItem(at: source)
                    try fm.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source)
                case "manual": hybrid.setL5(manual, analysis: analysis)
                case "tools": context.tools = try Tools(configuration: context.configuration)
                default: context.configuration.l5SampleCount = context.configuration.l5SampleCount == 2 ? 3 : 2
                }
                gate.release()
                try await waitUntil { !hybrid.analyzing }
                let fix = analysis ? hybrid.generationOptions.analysisL5 : hybrid.options.fix
                try expect(hybrid.l5Detection == nil && fix.detectionArea == nil,
                           "A late L5 result from an obsolete source or choice is not applied")
                if change == "manual" {
                    try expect(fix.l5Mode == .manual && fix.area == manual, "Late L5 detection preserves the newer manual area")
                }
            }
        }
    }
    @MainActor private static func checkAuditAnalysisDrop(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        for empty in [false, true] {
            let directory = root.appendingPathComponent("analysis-drop-\(empty)")
            let (context, gate) = try gatedAuditContext(configured, tool: "ffmpeg", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.mkv"), blank = directory.appendingPathComponent("empty")
            try fm.copyItem(at: root.appendingPathComponent("l5-bars.mkv"), to: source)
            try fm.createDirectory(at: blank, withIntermediateDirectories: true)
            let hybrid = HybridModel(configuration: context.configuration)
            hybrid.load(base: source, donor: nil, context: context)
            try await waitUntil { !hybrid.busy }
            hybrid.detectL5(analysis: false, context: context)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            try expect(hybrid.drop([empty ? blank : directory], context: context, detect: false), "Folder drop can replace analysis")
            gate.release()
            try await waitUntil { !hybrid.busy && context.lightRunners.isEmpty }
            try expect(!hybrid.analyzing && hybrid.runner == nil && hybrid.base == source,
                       "Empty or same-source folder discovery clears the retired analysis state")
            hybrid.detectL5(analysis: false, context: context)
            try await waitUntil { !hybrid.analyzing }
            try expect(hybrid.l5Detection != nil, "L5 detection can run again after folder discovery")
        }
    }
    @MainActor private static func checkAuditDeferredExtraction(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default
        for changingDonor in [false, true] {
            let directory = root.appendingPathComponent("deferred-extract-\(changingDonor)")
            let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let source = directory.appendingPathComponent("Movie.hevc")
            try fm.copyItem(at: root.appendingPathComponent("replacement2.hevc"), to: source)
            let hybrid = HybridModel(configuration: context.configuration), queue = JobQueue()
            hybrid.load(base: source, donor: nil, context: context, detect: false)
            hybrid.extractRPU(context: context, queue: queue)
            try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
            if changingDonor { context.session.setDonor(root.appendingPathComponent("A.2024.mkv")) }
            else { context.session.remove([source]) }
            hybrid.synchronizeSources(context)
            gate.release()
            try await waitUntil { !hybrid.busy && context.lightRunners.isEmpty }
            try expect(queue.jobs.isEmpty && hybrid.donor == context.session.donor && (changingDonor || hybrid.base == nil),
                       "A deferred extraction reconciles shared selections and does not enqueue its obsolete request")
        }
    }
}
