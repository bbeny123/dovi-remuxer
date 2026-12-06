import Foundation
import DoviRemuxerCore

enum RPUFixtures {
    private static let location = Result {
        if let configured = ProcessInfo.processInfo.environment["DOVI_REMUXER_RPU_FIXTURES"] {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        let tools = try Tools(configuration: Configuration())
        return tools["dovi_tool"].resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("share/dovi_tool/assets/tests", isDirectory: true)
    }

    static func file(_ name: String) throws -> URL {
        let url = try location.get().appendingPathComponent(name)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw DoviRemuxerError("Missing dovi_tool test fixture \(url.path). Set DOVI_REMUXER_RPU_FIXTURES to the dovi_tool assets/tests directory.")
        }
        return url
    }
}
