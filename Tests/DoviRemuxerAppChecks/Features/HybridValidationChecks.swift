import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridValidation(context: RemuxModel, root: URL) throws {
        let directory = root.appendingPathComponent("hybrid-validation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Source.hevc"), editor = directory.appendingPathComponent("editor.json")
        let cuts = directory.appendingPathComponent("cuts.txt")
        try Data().write(to: source)
        try "0\n".write(to: cuts, atomically: true, encoding: .utf8)
        let hybrid = HybridModel(configuration: context.configuration)
        hybrid.base = source; hybrid.baseRPUState = .present
        hybrid.options.output = .rpu; hybrid.outputPath = directory.path; hybrid.tempPath = directory.path
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.area = ActiveArea()
        hybrid.options.fix.editorFile = editor
        hybrid.generationOptions.cuts = .file(cuts)
        for operation in [HybridOperation.base, .generateInject] {
            hybrid.operation = operation
            for json in ["{", "[]", "{}"] {
                try json.write(to: editor, atomically: true, encoding: .utf8)
                if json == "{}" {
                    try expect(hybrid.validationError == nil, "A valid editor object clears the previous validation error for \(operation)")
                } else {
                    try expect(hybrid.validationError?.contains("Invalid editor JSON") == true && !hybrid.canRun(context: context),
                               "Malformed or non-object editor JSON blocks \(operation) before Run")
                }
            }
        }
        try FileManager.default.removeItem(at: editor)
        try expect(hybrid.validationError?.contains("Invalid editor JSON") == true, "A deleted editor file blocks Run")
        hybrid.options.fix.editorFile = nil
        hybrid.generationOptions.cuts = .base; hybrid.baseRPUState = .unknown
        try expect(hybrid.generationOptions.cuts == .base, "Pending metadata keeps the Base cuts default")
        hybrid.baseRPUState = .absent
        try expect(hybrid.generationOptions.cuts == .file(nil)
                   && hybrid.validationError?.contains("Choose a cuts file") == true && !hybrid.canRun(context: context),
                   "Confirmed HDR10 switches to TXT / EDL and requires an explicit file before Run")
        hybrid.createSubfolder = true; hybrid.options.remux.title = "Movie title"
        let draftFolder = hybrid.rpuOutputDirectory
        hybrid.generationOptions.cuts = .file(cuts)
        try expect(hybrid.validationError == nil, "HDR10 can use an explicit cuts file")
        try expect(try draftFolder?.lastPathComponent == "Movie title" && draftFolder?.path == hybrid.outputFiles.get()[0].deletingLastPathComponent().path,
                   "Extraction from an incomplete draft uses the same title subfolder as the finished plan")
        hybrid.generationOptions.cuts = .donor
        try expect(hybrid.validationError?.contains("Donor has no RPU cuts") == true, "Missing Donor cannot supply cuts")
        try checkRPUSourceValidation(configuration: context.configuration, source: source, context: context)
        try checkRequiredHybridTools(context: context, source: source)
        try checkAutomaticCuts(configuration: context.configuration, source: source, cuts: cuts)
        hybrid.options.fps = "25"
        try expect(hybrid.cutsFPS == "25", "Cuts file validation uses the entered FPS")
        try checkSourceButtons(source)
        print("✓ Hybrid editor JSON preflight, HDR10 cuts, footer punctuation and input button heights passed.")
    }
    @MainActor private static func checkSourceButtons(_ source: URL) throws {
        try expect("Invalid value.".withoutFinalPeriod == "Invalid value" && "Analyzing...".withoutFinalPeriod == "Analyzing...",
                   "Footer messages omit their final period and preserve progress ellipses")
        let retry = NSHostingView(rootView: SourceAnalysisBadge(source: source, action: {}, compact: false))
        let rpu = NSHostingView(rootView: RPUAvailabilityBadge(state: .missing, extract: {}, compact: false))
        try expect(abs(retry.fittingSize.height - rpu.fittingSize.height) < 0.5,
                   "Input Retry and RPU buttons have matching heights: \(retry.fittingSize.height) / \(rpu.fittingSize.height)")
    }
    @MainActor private static func checkRequiredHybridTools(context configured: RemuxModel, source: URL) throws {
        let context = modelCopy(configured), hybrid = HybridModel(configuration: context.configuration)
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        hybrid.baseRPUState = .present
        hybrid.options.output = .rpu
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.area = ActiveArea()
        hybrid.outputPath = source.deletingLastPathComponent().path; hybrid.tempPath = hybrid.outputPath
        hybrid.setRPUSource(.base)
        let validTools = context.tools
        try expect(hybrid.canRun(context: context), "A valid Base RPU job can run with configured tools")
        context.tools = nil
        try expect(!hybrid.canRun(context: context), "Losing required tools disables Run even with a valid Hybrid plan")
        context.tools = validTools
        try expect(hybrid.canRun(context: context), "Restoring required tools preserves the runnable Hybrid job")
    }
    @MainActor private static func checkRPUSourceValidation(configuration: Configuration, source: URL, context: RemuxModel) throws {
        let hybrid = HybridModel(configuration: configuration)
        let donor = source.deletingLastPathComponent().appendingPathComponent("Donor.hevc")
        try Data().write(to: donor)
        hybrid.base = source; hybrid.donor = donor
        hybrid.options.output = .rpu
        hybrid.outputPath = source.deletingLastPathComponent().path; hybrid.tempPath = hybrid.outputPath
        hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.area = ActiveArea()
        hybrid.options.fix.editorFile = nil
        for state in [SourceRPUState.unknown, .present, .absent] {
            hybrid.baseRPUState = state; hybrid.donorRPUState = state
            for mode in [L5Mode.base, .donor] {
                hybrid.options.fix.l5Mode = mode; hybrid.options.fix.fixL6 = false
                try expect(state == .absent ? hybrid.validationError?.contains("L5 source has no prepared RPU") == true && !hybrid.canRun(context: context) : hybrid.validationError == nil,
                           "L5 \(mode) blocks confirmed absence, without treating pending metadata as absent")
            }
            hybrid.options.fix.l5Mode = .manual; hybrid.options.fix.fixL6 = true
            for mode in [L6Mode.base, .donor] {
                hybrid.options.fix.l6Mode = mode
                try expect(state == .absent ? hybrid.validationError?.contains("L6 source has no prepared RPU") == true && !hybrid.canRun(context: context) : hybrid.validationError == nil,
                           "L6 \(mode) requires source RPU once metadata is known")
            }
            hybrid.options.fix.l6Mode = .auto
            try expect(hybrid.validationError == nil, "Auto L6 remains available for HDR metadata and L1 fallback")
        }
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        hybrid.load(base: source, donor: donor, context: context, detect: false)
        try expect(hybrid.donorRPUState == .unknown && hybrid.donorRPUAvailable,
                   "A replacement Donor does not inherit the previous source's absent RPU state")
    }
    @MainActor private static func checkAutomaticCuts(configuration: Configuration, source: URL, cuts: URL) throws {
        let context = RemuxModel(), hybrid = HybridModel(configuration: configuration)
        let second = source.deletingLastPathComponent().appendingPathComponent("Second.hevc")
        try Data().write(to: second)
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        hybrid.baseRPUState = .absent
        hybrid.load(base: second, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .base, "A new Base restores an automatically replaced cuts default")
        hybrid.baseRPUState = .absent
        hybrid.selectCuts(.file(nil))
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .file(nil), "Explicit TXT / EDL stays selected even before a file is loaded")
        hybrid.selectCuts(.file(cuts))
        hybrid.load(base: second, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .file(cuts), "A manually chosen cuts file survives a Base change")
        hybrid.selectCuts(.donor); hybrid.baseRPUState = .absent
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .donor, "Automatic cuts defaults never replace the manual Donor selection")
        hybrid.selectCuts(.base)
        let movie = source.deletingPathExtension().appendingPathExtension("mov")
        try Data().write(to: movie)
        hybrid.load(base: movie, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .file(nil), "A ProRes Base automatically requires external cuts")
        hybrid.load(base: second, donor: nil, context: context, detect: false)
        try expect(hybrid.generationOptions.cuts == .base, "Leaving ProRes restores the automatic Base cuts default")
    }
}
