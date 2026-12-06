import Foundation
import DoviRemuxerCore

func checkWorkingRecipes(source: URL, root: URL) throws {
    let json = root.appendingPathComponent("remembered-l5.json")
    func writeL5(_ area: ActiveArea) throws {
        try L5Configuration(area: area).data().write(to: json, options: .atomic)
    }
    func hybridRecipe(_ options: HybridOptions) throws -> String {
        try HybridPlan(base: source, options: options).workingRecipe()
    }
    func generateRecipe(_ options: GenerateOptions) throws -> String {
        try GeneratePlan(source: source, options: options).workingRecipe()
    }

    var hybrid = HybridOptions(input: source, configuration: Configuration())
    hybrid.output = .rpu; hybrid.useDonorRPU = false; hybrid.fix.l5Mode = .keep
    var generate = GenerateOptions(input: source, configuration: Configuration())
    generate.fix.l5Mode = .keep
    let originalHybrid = try hybridRecipe(hybrid), originalGenerate = try generateRecipe(generate)

    try writeL5(ActiveArea())
    hybrid.fix.l5File = json; generate.fix.l5File = json
    generate.analysisL5.l5Mode = .file; generate.analysisL5.l5File = json
    try expect(try hybridRecipe(hybrid) == originalHybrid && generateRecipe(generate) == originalGenerate,
               "Remembered inactive L5 and separate-analysis settings do not invalidate working files")
    try FileManager.default.removeItem(at: json)
    try expect(try hybridRecipe(hybrid) == originalHybrid && generateRecipe(generate) == originalGenerate,
               "Deleting inactive L5 JSON does not block working-file recovery")
    try expect(hybrid.fix.l5File == json && generate.analysisL5.l5File == json,
               "Recipe normalization preserves the remembered session choices")

    generate.separateAnalysisL5 = true; generate.analysisL5.l5Mode = .manual
    let analysisConstant = try generateRecipe(generate)
    generate.analysisL5.l5File = nil
    try expect(try generateRecipe(generate) == analysisConstant,
               "Constant analysis L5 ignores a previously selected JSON file")

    try writeL5(ActiveArea())
    hybrid.fix.l5Mode = .file; generate.fix.l5Mode = .file
    let fileHybrid = try hybridRecipe(hybrid), fileGenerate = try generateRecipe(generate)
    try writeL5(ActiveArea(top: 12))
    try expect(try hybridRecipe(hybrid) != fileHybrid && generateRecipe(generate) != fileGenerate,
               "Active output L5 JSON changes still invalidate Hybrid and Generate working files")

    generate.fix.l5Mode = .keep
    generate.analysisL5.l5Mode = .file; generate.analysisL5.l5File = json
    let analysisJSON = try generateRecipe(generate)
    try writeL5(ActiveArea(bottom: 120))
    try expect(try generateRecipe(generate) != analysisJSON,
               "Active separate analysis JSON remains a working-file dependency")
    try FileManager.default.removeItem(at: json)
    try expect((try? hybridRecipe(hybrid)) == nil && (try? generateRecipe(generate)) == nil,
               "Missing active output or analysis L5 JSON still prevents checkpoint reuse")

    var remux = RemuxRPUOptions()
    remux.enabled = true; remux.l5 = .file; remux.l5File = json
    try writeL5(ActiveArea(top: 260, bottom: 260))
    try remux.validate(width: 1920, height: 1080)
    try expect((try? remux.validate(width: 720, height: 480)) == nil,
               "Remux validates shared L5 against each source's dimensions")
    try Data("invalid JSON".utf8).write(to: json, options: .atomic)
    try expect((try? remux.validate(width: 1920, height: 1080)) == nil,
               "Replacing a previously valid L5 JSON invalidates its validation")
    try writeL5(ActiveArea())
    try remux.validate(width: 720, height: 480)
}
