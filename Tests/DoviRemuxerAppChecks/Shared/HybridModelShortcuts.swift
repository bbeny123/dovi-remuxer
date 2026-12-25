import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

/// Plans the current draft for a single check.
extension HybridModel {
    var outputFiles: Result<[URL], Error> { displayPlanning.files }
    var validationError: String? { displayPlanning.validationError }
    var diskAllocations: [DiskAllocation] { displayPlanning.allocations }
    func canRun(context: RemuxModel) -> Bool { canRun(context: context, planning: displayPlanning) }
}
