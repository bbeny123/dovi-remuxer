import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkCheckPresentation(context: RemuxModel, root: URL) async throws {
        let ok = CheckFinding(.cm, .ok, "CM 4.0")
        let skipped = CheckFinding(.cm, .skipped, "Disabled in settings")
        let info = CheckFinding(.dv, .info, "DV 7")
        let warning = CheckFinding(.l6, .warning, "No L6")
        let error = CheckFinding(.firstCut, .error, "First frame is not a scene cut")
        let review = CheckFinding(.containerTitle, .review, "Review title")
        try expect(CheckAssessment([ok, info, skipped]).status == .ok, "Informational and inapplicable findings do not prevent a completed OK result")
        try expect(CheckAssessment([info, skipped]).status == .skipped && CheckAssessment([]).status == .skipped,
                   "Information alone or no assessments cannot imply success")
        try expect(CheckAssessment([ok], rpuUnchecked: true).status == nil && CheckAssessment([skipped], rpuUnchecked: true).status == nil,
                   "Pending RPU checks cannot display a completed green result")
        try expect(CheckAssessment([ok, error, warning, review], rpuUnchecked: true).status == .error
                   && CheckAssessment([ok, warning, review]).status == .warning && CheckAssessment([ok, review]).status == .review,
                   "The most severe actual finding determines the source stripe, including partial reports")

        let summary = NSHostingView(rootView: CheckSummary(assessment: CheckAssessment([error, error, review], rpuUnchecked: true), allIssues: true))
        summary.layoutSubtreeIfNeeded()
        let size = summary.fittingSize
        try expect(size.width > 0 && size.width <= 288 && size.height > 0 && size.height <= 20,
                   "All three counters, including inactive categories, fit one line in the narrowest card")

        let widerCounts = NSHostingView(rootView: CheckSummary(assessment: CheckAssessment(Array(repeating: error, count: 12) + [review]), allIssues: true))
        widerCounts.layoutSubtreeIfNeeded()
        try expect(widerCounts.fittingSize.width > size.width,
                   "Status counts use their natural width without reserving space for extra digits")
        let pendingSummary = NSHostingView(rootView: CheckSummary(assessment: CheckAssessment([ok], rpuUnchecked: true)))
        try expect(pendingSummary.fittingSize.width == 0, "An incomplete clean source has no misleading OK or redundant unchecked summary")
        try await checkCheckLifecycle(context: context, root: root)

        let (gated, gate) = try gatedAuditContext(context, tool: "dovi_tool", root: root.appendingPathComponent("check-progress"))
        defer { gate.release() }
        let fixture = try RPUFixtures.file("cmv2_9_xml_with_l5_rpu.bin")
        let inputs = ["Active.bin", "Waiting.bin"].map { gate.wrapper.deletingLastPathComponent().appendingPathComponent($0) }
        for file in inputs { try FileManager.default.copyItem(at: fixture, to: file) }
        let checking = CheckModel()
        checking.perform(inputs, context: gated)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        try expect(checking.checkingRPU(inputs[0]) && checking.queuedRPUCheck(inputs[1]), "Active and queued RPU checks have distinct observable states")
        checking.perform([inputs[0]], context: gated)
        try expect(!checking.queuedRPUCheck(inputs[0]), "An active full check cannot be queued again")
        gate.release()
        try await waitUntil { !checking.busy && checking.outcomes.count == 2 }
        try expect(inputs.allSatisfy { !checking.checkingRPU($0) && !checking.queuedRPUCheck($0) && !checking.needsRPUCheck($0) },
                   "Completing checks clears progress and leaves no pending repeat action")
        print("PASS: Check assessment semantics, complete narrow-card counters and deduplicated RPU progress")
    }
}
