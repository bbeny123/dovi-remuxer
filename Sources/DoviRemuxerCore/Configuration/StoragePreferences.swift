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
        try c.read(&output, .output)
        try c.read(&working, .working)
        try c.read(&outputDirectory, .outputDirectory)
        try c.read(&workingDirectory, .workingDirectory)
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
        try c.read(&outputDirectory, .outputDirectory)
        try c.read(&remux, .remux)
        try c.read(&export, .export)
        try c.read(&hybrid, .hybrid)
        try c.read(&info, .info)
        try c.read(&appDataDirectories, .appDataDirectories)
        try c.read(&cleanAppDataOnStartup, .cleanAppDataOnStartup)
        try c.read(&includeRecoveryRecords, .includeRecoveryRecords)
    }
    public func validate() throws {
        guard !appDataDirectories.isEmpty, appDataDirectories.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw DoviRemuxerError(localized("App data directory list must not be empty."))
        }
    }
}
