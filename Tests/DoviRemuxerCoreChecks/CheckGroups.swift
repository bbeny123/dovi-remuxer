import Foundation
import DoviRemuxerCore
import Synchronization

/// Media checks that own their fixtures. Each runs in its own process with separate App data, several at a time.
/// The longest come first so that they do not extend the end of the run.
private let checkGroups: [(name: String, needsSample: Bool, run: @Sendable (URL, URL?) throws -> Void)] = [
    ("remux-rpu", false, { try checkRemuxRPU(fixtureDirectory(in: $0.path, prefix: "remux-rpu-"), felMovie: $1) }),
    ("hybrid-generate", false, { folder, _ in try checkHybridGenerate(fixtureDirectory(in: folder.path, prefix: "hybrid-generate-")) }),
    ("generate", false, { folder, _ in try checkGenerate(folder) }),
    ("fel", true, { folder, sample in
        try TemporaryStorage.prepare(folder)
        try checkGenerateFEL(folder, source: sample!, service: sampleService(folder))
    }),
    ("exports", true, { folder, sample in
        let service = try sampleService(folder), runner = ToolRunner()
        try checkExports(folder, source: sample!, referenceRPU: service.extract(sample!, sampleSeconds: 2, runner: runner), service: service, runner: runner)
    }),
    ("rpu", true, { try checkRPUService($0, source: $1!) }),
    ("remux", false, { folder, _ in
        try checkRemuxMetadata(folder)
        try checkRemuxSampleAudio(folder)
        try checkRemuxMP4ColorRecord(folder)
        try checkRemuxSubtitleRules(folder)
        try checkRemuxTruncatedSource(folder)
    }),
    ("runner", false, { _, _ in
        try checkToolDeadlines()
        try checkLogs()
    }),
    ("workspace", false, { folder, _ in
        try checkTemporaryStorage(folder)
        try checkMediaRead(folder)
        try checkL5Detection(folder)
        try checkWorkspace(folder)
        try checkRPUOperations(fixtureDirectory(in: folder.path, prefix: "rpu-operations-"))
        try checkFrameCapture(fixtureDirectory(in: folder.path, prefix: "frame-capture-"))
        try checkPGS(folder)
        try checkHDR10Sample(folder)
        try checkSDRWatcher(folder)
        try checkTransportAudioRemux(fixtureDirectory(in: folder.path, prefix: "transport-"))
        try checkTrackDescriptions(fixtureDirectory(in: folder.path, prefix: "descriptions-"))
        try checkWorkingFiles(fixtureDirectory(in: folder.path, prefix: "working-files-"))
        try checkSubtitleMedia(fixtureDirectory(in: folder.path, prefix: "subtitle-media-"))
    })
]

private func sampleService(_ folder: URL) throws -> RPUService {
    var configuration = Configuration(); configuration.tempDirectory = folder.path
    return RPUService(tools: try Tools(configuration: configuration), temp: folder)
}

func runCheckGroup(_ name: String, path: String, sample: URL?) throws {
    guard let group = checkGroups.first(where: { $0.name == name }) else {
        throw DoviRemuxerError("Unknown check group \(name). Available: \(checkGroups.map(\.name).joined(separator: ", "))")
    }
    guard sample != nil || !group.needsSample else { throw DoviRemuxerError("Check group \(name) needs a sample") }
    let folder = try fixtureDirectory(in: path, prefix: "core-\(name)-")
    defer { try? FileManager.default.removeItem(at: folder) }
    try group.run(folder, sample)
}

func runCheckGroups(path: String, sample: URL?) throws {
    let groups = checkGroups.filter { sample != nil || !$0.needsSample }.map(\.name)
    let failures = Mutex<[String]>([]), printing = Mutex(())
    let queue = OperationQueue(); queue.maxConcurrentOperationCount = 4
    for name in groups {
        queue.addOperation {
            let start = Date(), process = Process(), output = Pipe()
            process.executableURL = Bundle.main.executableURL
            process.arguments = [path, sample?.path ?? "", name]
            process.environment = ProcessInfo.processInfo.environment.filter { $0.key != "DOVI_REMUXER_CHECK_DATA" }
            process.standardOutput = output; process.standardError = output
            var text = ""
            do {
                try process.run()
                text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
            } catch { text = error.localizedDescription }
            let passed = process.processIdentifier != 0 && process.terminationStatus == 0
            if !passed { failures.withLock { $0.append(name) } }
            printing.withLock { _ in
                print(text + "\(passed ? "✓" : "✗") Core group \(name) (\(Int(Date().timeIntervalSince(start))) s)")
                fflush(stdout)
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    try expect(failures.withLock { $0.isEmpty }, "Core groups failed: \(failures.withLock { $0.joined(separator: ", ") })")
}
