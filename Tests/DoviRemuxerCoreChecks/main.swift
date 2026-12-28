import Foundation
import DoviRemuxerCore
import Synchronization

if CommandLine.arguments.dropFirst().first == "--application-identity" {
    print(ApplicationIdentity.name); print(ApplicationIdentity.executable); print(ApplicationIdentity.writingApplication)
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "--localization-probe" {
    let frames = 1234, filename = "Zażółć.mkv"
    print(localized("Ready"))
    print(localized("Frames: \(frames)"))
    print(ArtifactLocation.source.title)
    print(ArtifactLocation.source.rawValue)
    print(localized("Missing input: \(filename)"))
    print(localized("50% complete"))
    exit(0)
}

let inheritedCheckData = ProcessInfo.processInfo.environment["DOVI_REMUXER_CHECK_DATA"]
let checkDataPath = inheritedCheckData ?? FileManager.default.temporaryDirectory.appendingPathComponent("dovi-remuxer-check-data-" + UUID().uuidString).path
if inheritedCheckData == nil {
    atexit { try? FileManager.default.removeItem(atPath: checkDataPath) }
}
try AppDataStorage.configure([checkDataPath])
setenv("DOVI_REMUXER_CHECK_DATA", checkDataPath, 1)

func expect(_ value: @autoclosure () throws -> Bool, _ message: String, file: String = #fileID, line: Int = #line) throws {
    guard try value() else { throw DoviRemuxerError("Check failed (\(file):\(line)): \(message)") }
}

/// An error thrown at top level would crash, leaving a crash report and temporary files.
func exitOnFailure(_ run: () throws -> Void) {
    do { try run() }
    catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
}

/// Prints every event of a job when DOVI_REMUXER_VERBOSE_CHECKS=1.
let verboseLog: LogSink = { event in
    if ProcessInfo.processInfo.environment["DOVI_REMUXER_VERBOSE_CHECKS"] == "1" { FileHandle.standardError.write(Data((event.text + "\n").utf8)) }
}

// Usage: DoviRemuxerCoreChecks [root [sample [group]]]
if CommandLine.arguments.count == 4, !CommandLine.arguments[1].hasPrefix("--") {
    let sample = CommandLine.arguments[2]
    exitOnFailure { try runCheckGroup(CommandLine.arguments[3], path: CommandLine.arguments[1], sample: sample.isEmpty ? nil : URL(fileURLWithPath: sample)) }
    exit(0)
}

func fixtureDirectory(in path: String, prefix: String) throws -> URL {
    let parent = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    let directory = parent.appendingPathComponent(prefix + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

if try runHelperCommand(CommandLine.arguments) { exit(0) }
// Taken as a root path, an unknown option would make every group process start all groups again.
if let option = CommandLine.arguments.dropFirst().first, option.hasPrefix("-") {
    FileHandle.standardError.write(Data("Unknown option \(option). Usage: DoviRemuxerCoreChecks [root [sample [group]]]\n".utf8))
    exit(2)
}

try checkAppDataStorage(FileManager.default.temporaryDirectory)
try checkCaches()
try checkAnalysis()
try checkSubtitleWorkshop()
try checkMediaRules()
try checkRemuxDefaults()
try checkExportDefaults()
do {
    let folder = try fixtureDirectory(in: FileManager.default.temporaryDirectory.path, prefix: "core-checks-")
    defer { try? FileManager.default.removeItem(at: folder) }
    try checkDerivedNames(folder)
    try checkConfigurationFile(folder.appendingPathComponent("config.json"))
    try checkBatchScan(folder)
}
try checkSubtitleFilenameTags()
try checkCommentaryRules()
try checkToolCommands()
try checkAudioNames()
try checkTrackSelection()
try checkMovieNames()
try checkSubtitleNames()
try checkRemuxContainer()
try checkBatchRules()
print("✓ Audio, subtitles, naming, containers, sidecars and batch rules passed.")
if let path = CommandLine.arguments.dropFirst().first {
    let sample = CommandLine.arguments.dropFirst(2).first.map { URL(fileURLWithPath: $0) }
    exitOnFailure { try runCheckGroups(path: path, sample: sample) }
}
