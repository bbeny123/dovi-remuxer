import Foundation
import DoviRemuxerCore
import Synchronization

/// Media checks that own their fixtures. Each runs in its own process with separate App data, several at a time.
/// The longest come first so that they do not extend the end of the run.
private let checkGroups: [(name: String, needsSample: Bool, run: @Sendable (URL, URL?) throws -> Void)] = [
    ("hevc-exports", true, { try checkHEVCExports($0, source: $1!) }),
    ("remux-rpu-files", false, { try checkRemuxRPUWorkingFiles($0, felMovie: $1) }),
    ("fel", true, { folder, sample in
        try TemporaryStorage.prepare(folder)
        try checkGenerateFEL(folder, source: sample!, service: sampleService(folder))
    }),
    ("hybrid-timelines", false, { folder, _ in try checkHybridTimelines(folder) }),
    ("hybrid-resume", false, { folder, _ in try checkHybridResumption(folder) }),
    ("workspace", false, { folder, _ in
        try checkTemporaryStorage(folder)
        try checkMediaRead(folder)
        try checkCopyToFullVolume(fixtureDirectory(in: folder.path, prefix: "full-volume-"))
        try checkL5Detection(folder)
        try checkWorkspace(folder)
        try checkRPUOperations(fixtureDirectory(in: folder.path, prefix: "rpu-operations-"))
        try checkFrameCapture(fixtureDirectory(in: folder.path, prefix: "frame-capture-"))
        try checkPGS(folder)
        try checkHDR10Sample(folder)
        try checkSDRWatcher(folder)
        try checkTransportAudioRemux(fixtureDirectory(in: folder.path, prefix: "transport-"))
        try checkTrackDescriptions(fixtureDirectory(in: folder.path, prefix: "descriptions-"))
        try checkTransportTrackNames(fixtureDirectory(in: folder.path, prefix: "transport-names-"))
        try checkWorkingFiles(fixtureDirectory(in: folder.path, prefix: "working-files-"))
        try checkSubtitleMedia(fixtureDirectory(in: folder.path, prefix: "subtitle-media-"))
    }),
    ("generate-reuse", false, { folder, _ in
        let runner = ToolRunner(timeout: 45), tools = try Tools(configuration: Configuration())
        let source = try generateSource(folder, tools: tools, runner: runner), cuts = try generateCuts(folder)
        let rpu = try generateRPU(service: RPUService(tools: tools, temp: folder), runner: runner)
        try checkProResLocations(folder, source: source, cuts: cuts, tools: tools)
        try checkProResReuse(folder, source: source, cuts: cuts, tools: tools)
        try checkGenerateCancellation(folder, source: source, tools: tools)
        try checkGenerateChangingMuxInputs(folder, source: source, tools: tools)
        try checkGenerateChangingRenderInputs(folder, source: source, tools: tools)
        try checkGenerateDestinations(folder, source: source, donorRPU: rpu, tools: tools)
        try checkGenerateCutSources(folder, source: source, rpu: rpu, tools: tools)
        try checkGenerateL5Sources(folder, source: source, rpu: rpu, tools: tools)
        try checkGenerateDonorLength(folder, source: source, tools: tools)
        try checkTruncatedVideoInputs(folder, source: source, cuts: cuts, rpu: rpu, tools: tools)
    }),
    ("remux-rpu-timing", false, { folder, _ in try checkRemuxRPUTiming(folder) }),
    ("generate", false, { folder, _ in try checkGenerate(folder) }),
    ("remux", false, { folder, _ in
        try checkRemuxMetadata(folder)
        try checkRemuxSampleAudio(folder)
        try checkRemuxMP4ColorRecord(folder)
        try checkRemuxSubtitleRules(folder)
        try checkRemuxTruncatedSource(folder)
        try checkIncompleteReads(folder)
        try checkRemuxOnHFSPlus(folder)
    }),
    ("open-gop", false, { folder, _ in try checkOpenGOPCut(folder) }),
    ("hybrid-generate", false, { folder, _ in try checkHybridGenerate(fixtureDirectory(in: folder.path, prefix: "hybrid-generate-")) }),
    ("hybrid-results", false, { folder, _ in try checkHybridResults(folder) }),
    ("remux-results", false, { folder, _ in try checkRemuxResults(folder) }),
    ("remux-p7", true, { try checkRemuxP7Conversion($0, movie: $1!) }),
    ("remux-rpu", false, { folder, _ in try checkRemuxRPU(folder) }),
    ("runner", false, { _, _ in
        try checkToolDeadlines()
        try checkLogs()
    }),
    ("generate-timing", false, { folder, _ in
        let runner = ToolRunner(timeout: 45), tools = try Tools(configuration: Configuration())
        let source = try generateSource(folder, tools: tools, runner: runner), cuts = try generateCuts(folder)
        try checkGenerateGeometry(folder, cuts: cuts, tools: tools)
        try checkFPSArguments()
        try checkGeneratedVariableTiming(folder, source: source, cuts: cuts, tools: tools)
    }),
    ("rpu-storage", false, { folder, _ in
        let runner = ToolRunner(timeout: 45), tools = try Tools(configuration: Configuration())
        let source = try generateSource(folder, tools: tools, runner: runner)
        let rpu = try generateRPU(service: RPUService(tools: tools, temp: folder), runner: runner)
        try checkRPUAbsence(folder, source: source, tools: tools)
        try checkOriginalRPUStorage(folder, video: source, referenceRPU: rpu, tools: tools)
        try checkRPUSummaryCache(folder, tools: tools, rpu: rpu)
        try checkLevelComparison(service: RPUService(tools: tools, temp: folder), source: RPUFixtures.file("cmv40_full_rpu.bin"))
        try checkFrameCountReuse(folder, source: source, donor: rpu, tools: tools)
    }),
    ("exports", true, { folder, sample in
        let service = try sampleService(folder), runner = ToolRunner()
        try checkExports(folder, source: sample!, referenceRPU: service.extract(sample!, sampleSeconds: 2, runner: runner), service: service, runner: runner)
    }),
    ("rpu", true, { try checkRPUService($0, source: $1!) })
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
    let groupProcess = "DOVI_REMUXER_CHECK_GROUP"
    try expect(ProcessInfo.processInfo.environment[groupProcess] == nil, "A group process cannot start all groups")
    let groups = checkGroups.filter { sample != nil || !$0.needsSample }.map(\.name)
    let failures = Mutex<[String]>([]), printing = Mutex(())
    let queue = OperationQueue(); queue.maxConcurrentOperationCount = 6
    for name in groups {
        queue.addOperation {
            let start = Date(), process = Process(), output = Pipe()
            process.executableURL = Bundle.main.executableURL
            process.arguments = [path, sample?.path ?? "", name]
            process.environment = ProcessInfo.processInfo.environment.filter { $0.key != "DOVI_REMUXER_CHECK_DATA" }
                .merging([groupProcess: name]) { $1 }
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
