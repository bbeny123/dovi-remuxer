import Foundation

public enum GenerateDependencies {
    package typealias FELTool = (name: String, filename: String, executable: Bool)
    static let vspipe: FELTool = ("vspipe", "vspipe", true)
    static let ffms2: FELTool = ("ffms2", "libffms2.dylib", false)
    static let felbaker: FELTool = ("felbaker", "libfelbaker.dylib", false)
    package static let felRequirements = [vspipe, ffms2, felbaker]

    public static func requireAnalysis(tools: Tools) throws {
        guard let tool = tools.paths["cm_analyze"], FileManager.default.isExecutableFile(atPath: tool.path) else {
            throw DoviRemuxerError(localized("Generate requires cm_analyze. Configure its path in Settings → Tools."))
        }
    }
    public static func dependency(_ name: String, filename: String, executable: Bool, configuration: Configuration) -> URL? {
        Tools.locate(filename, executable: executable, configuredPath: configuration.tools[name])
    }
    static func dependency(_ tool: FELTool, configuration: Configuration) -> URL? {
        dependency(tool.name, filename: tool.filename, executable: tool.executable, configuration: configuration)
    }
    public static func requireFEL(prepared: GeneratePrepared, reconstruct: Bool, configuration: Configuration) throws {
        guard prepared.fel, reconstruct, prepared.prores == nil else { return }
        let missing = felRequirements.filter { dependency($0, configuration: configuration) == nil }.map(\.name)
        guard missing.isEmpty else { throw DoviRemuxerError(localized("FEL reconstruction needs \(missing.joined(separator: ", ")). Configure these tools in Settings → Tools or select BL only.")) }
    }
}
