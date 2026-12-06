import Foundation

public struct DirectorySharing: Codable, Equatable, Sendable {
    public var output = true
    public var working = true
    public var outputDirectory = ""
    public var workingDirectory = ""
    public init() {}
    enum CodingKeys: String, CodingKey { case output, working, outputDirectory = "output_directory", workingDirectory = "working_directory" }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        output = try c.decodeIfPresent(Bool.self, forKey: .output) ?? output
        working = try c.decodeIfPresent(Bool.self, forKey: .working) ?? working
        outputDirectory = try c.decodeIfPresent(String.self, forKey: .outputDirectory) ?? outputDirectory
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? workingDirectory
    }
}
public struct StoragePreferences: Codable, Equatable, Sendable {
    public var outputDirectory = ""
    public var remux = DirectorySharing()
    public var export = DirectorySharing()
    public var hybrid = DirectorySharing()
    public var info = DirectorySharing()
    public var appDataDirectories = [AppDataStorage.defaultDirectory.path]
    public var cleanAppDataOnStartup = true
    public var includeRecoveryRecords = true
    public init() {}
    enum CodingKeys: String, CodingKey {
        case outputDirectory = "output_directory", remux, export, hybrid, info
        case appDataDirectories = "app_data_directories", cleanAppDataOnStartup = "clean_app_data_on_startup"
        case includeRecoveryRecords = "include_recovery_records"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outputDirectory = try c.decodeIfPresent(String.self, forKey: .outputDirectory) ?? outputDirectory
        remux = try c.decodeIfPresent(DirectorySharing.self, forKey: .remux) ?? remux
        export = try c.decodeIfPresent(DirectorySharing.self, forKey: .export) ?? export
        hybrid = try c.decodeIfPresent(DirectorySharing.self, forKey: .hybrid) ?? hybrid
        info = try c.decodeIfPresent(DirectorySharing.self, forKey: .info) ?? info
        appDataDirectories = try c.decodeIfPresent([String].self, forKey: .appDataDirectories) ?? appDataDirectories
        cleanAppDataOnStartup = try c.decodeIfPresent(Bool.self, forKey: .cleanAppDataOnStartup) ?? cleanAppDataOnStartup
        includeRecoveryRecords = try c.decodeIfPresent(Bool.self, forKey: .includeRecoveryRecords) ?? includeRecoveryRecords
    }
    public func validate() throws {
        guard !appDataDirectories.isEmpty, appDataDirectories.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw DoviRemuxerError(localized("App data directory list must not be empty."))
        }
    }
}
