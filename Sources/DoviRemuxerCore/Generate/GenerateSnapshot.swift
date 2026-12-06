import Foundation

/// Keep prepared cuts/JSON and registered working files bound to the same inputs.
struct GenerateSnapshot {
    private(set) var inputs: [FileStamp]
    private(set) var recipe: String
    private let originalRPUs: [FileStamp]
    private let configuration: Configuration

    init(_ plan: GeneratePlan, configuration: Configuration) throws {
        self.configuration = configuration
        originalRPUs = try plan.originalRPUInputs(configuration: configuration)
        inputs = try plan.inputFiles().map(FileStamp.init) + originalRPUs
        recipe = try plan.workingRecipe(originalRPUs: originalRPUs)
        // Both readers discover source_rpu through editor JSON; verify membership too.
        try check(plan)
    }

    func check(_ plan: GeneratePlan) throws {
        guard try plan.inputFiles().map(FileStamp.init) + plan.originalRPUInputs(configuration: configuration) == inputs else {
            throw DoviRemuxerError(localized("Input file changed since the job started."))
        }
    }

    mutating func acceptRepair(_ plan: GeneratePlan) throws {
        let current = try FileStamp(plan.source)
        if let index = inputs.firstIndex(where: { $0.path == current.path }), inputs[index] != current {
            guard MOVMasteringMinimum.wasRepaired(inputs[index], current) else {
                throw DoviRemuxerError(localized("Input file changed since the job started."))
            }
            inputs[index] = current
            try check(plan)
            recipe = try plan.workingRecipe(originalRPUs: originalRPUs)
        }
        try check(plan)
    }
}
