import Foundation

public enum ApplicationIdentity {
    public static let name = "Dovi Remuxer"
    public static let executable = "dovi_remuxer"
    public static let release: Int = {
        guard let url = applicationResources.url(forResource: "Release", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0 else {
            fatalError("Missing or invalid application release resource")
        }
        return value
    }()
    public static var writingApplication: String { "\(executable) v\(release)" }
}
