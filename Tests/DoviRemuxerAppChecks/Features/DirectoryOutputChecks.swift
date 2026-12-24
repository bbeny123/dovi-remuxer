import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkBlankOutputDirectories(context configured: RemuxModel, root: URL) throws {
        let context = auditContext(configured), directories = context.directories
        let export = ExportModel(configuration: context.configuration, directories: directories.export)
        let hybrid = HybridModel(configuration: context.configuration, directories: directories.hybrid)
        let source = root.appendingPathComponent("replacement2.hevc")
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        hybrid.setOperation(.base); hybrid.options.output = .rpu; hybrid.options.fps = "24"
        let named = root.appendingPathComponent(" Output folder ").path
        for path in ["", " \t\n", named] {
            context.remux.outputPath = path
            let expected = path == named ? URL(fileURLWithPath: named, isDirectory: true) : nil
            let beside = expected ?? source.deletingLastPathComponent()
            let exportOptions = try export.resolvedOptions()
            try expect(directories.info.outputDirectory == expected && context.remux.rules.outputDirectory == expected
                       && exportOptions.outputDirectory == expected,
                       "Shared blank Output paths consistently mean beside each source; valid spaces are preserved")
            try expect(try hybrid.plan.get().options.remux.outputDirectory.path == beside.path
                       && hybrid.generatePlan.get().options.remux.outputDirectory.path == beside.path,
                       "Hybrid and Generate use the same shared Output path policy")
        }
    }
}
