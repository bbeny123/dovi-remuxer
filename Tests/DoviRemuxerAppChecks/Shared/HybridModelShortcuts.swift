import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

/// Plans the current draft for a single check.
extension HybridModel {
    var outputFiles: Result<[URL], Error> { currentPlanning().files }
    var validationError: String? { currentPlanning().validationError }
    var diskAllocations: [DiskAllocation] { currentPlanning().allocations }
    func canRun(context: RemuxModel) -> Bool { canRun(context: context, planning: currentPlanning()) }
}
