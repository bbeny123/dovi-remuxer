import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

/// Plans the current draft synchronously, without waiting for the preview.
extension ExportModel {
    private var currentResult: ExportPlanningResult? { try? planningInput.read(estimates: false) }
    var needsDetection: Bool { selected.contains(where: \.needsAnalysis) }
    var noOutputs: Bool { noOutputs(planning: currentResult) }
    var settingsError: Error? { currentResult?.settingsError }
    var previews: [URL: Result<ExportPlan, Error>] { currentResult?.previews ?? [:] }
    var plans: [(URL, Result<ExportPlan, Error>)] { plans(from: previews) }
    func resolvedOptions() throws -> ExportOptions { try planningInput.resolvedOptions() }
    func canRun(tools: Tools?) -> Bool { canRun(tools: tools, planning: currentResult) }
    func analyzeSelected(context: RemuxModel) { analyze(selected.map(\.url), context: context) }
}
