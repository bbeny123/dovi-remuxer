import Foundation
import DoviRemuxerCore

func runFocusedChecks(_ arguments: [String]) throws -> Bool {
    func withFixture(_ prefix: String, keep: Bool = false, _ check: (URL) throws -> Void) throws {
        let root = try fixtureDirectory(in: arguments[2], prefix: prefix)
        defer { if !keep { try? FileManager.default.removeItem(at: root) } }
        try check(root)
    }
    let keep = ProcessInfo.processInfo.environment["DOVI_REMUXER_KEEP_CHECKS"] == "1"
    switch arguments.dropFirst().first {
    case "--watcher-sdr":
        try withFixture("watcher-sdr-") { root in
            let source = URL(fileURLWithPath: arguments[3])
            let result = try Watcher.probe(source, options: WatcherOptions(), temp: root,
                                           tools: Tools(configuration: Configuration()), runner: ToolRunner(timeout: 5))
            try expect(result.complete && result.summary == nil && result.videoFrames == 0, "SDR should finish as No DV without a video sample")
            print("PASS: SDR — No DV")
        }
    case "--hevc-export-checks":
        try withFixture("hevc-export-check-", keep: keep) { root in
            let source = URL(fileURLWithPath: arguments[3]), runner = ToolRunner()
            let tools = try Tools(configuration: Configuration()), service = RPUService(tools: tools, temp: root)
            let asset = try Inspector(tools: tools, temp: root).inspect(source, sampleDV: true, runner: runner)
            let full = root.appendingPathComponent("sample.hevc")
            _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-i", source.path, "-map", "0:v:0", "-t", "0.5",
                "-c:v", "copy", "-f", "hevc", full.path]), job: "HEVC fixture", stage: "Sample")
            let rpu = try service.extract(full, runner: runner)
            try checkHEVCExports(root, source: source, asset: asset, full: full, referenceRPU: rpu, tools: tools, runner: runner)
        }
    case "--interrupt-dual-track-export":
        try interruptDualTrackExport(root: URL(fileURLWithPath: arguments[2]), input: URL(fileURLWithPath: arguments[3]))
    case "--app-data-checks":
        try checkAppDataStorage(URL(fileURLWithPath: arguments[2]))
    case "--working-file-checks":
        try withFixture("working-file-checks-", checkWorkingFiles)
    case "--hybrid-generate-checks":
        try withFixture("hybrid-generate-", keep: keep, checkHybridGenerate)
    case "--log-checks":
        try checkLogs()
    case "--remux-rpu-checks":
        try withFixture("remux-rpu-checks-", keep: keep) { root in
            try checkRemuxRPU(root, felMovie: arguments.count > 3 ? URL(fileURLWithPath: arguments[3]) : nil)
        }
    case "--l5-checks":
        try withFixture("l5-checks-") { root in
            try checkL5Detection(root)
            if arguments.count > 3 {
                try checkFrameCapture(root, source: URL(fileURLWithPath: arguments[3]), tools: Tools(configuration: Configuration()))
            }
        }
    case "--subtitle-checks":
        try checkSubtitleWorkshop()
    case "--subtitle-media-checks":
        try withFixture("subtitle-media-", checkSubtitleMedia)
    case "--watcher-checks":
        try withFixture("watcher-checks-") { root in
            let source = URL(fileURLWithPath: arguments[3]), runner = ToolRunner()
            let service = RPUService(tools: try Tools(configuration: Configuration()), temp: root)
            let rpu = try service.extract(source, sampleSeconds: 2, runner: runner)
            try checkWatcher(root, source: source, rpu: rpu, service: service, runner: runner)
        }
    case "--media-checks":
        try withFixture("media-checks-") { root in
            try checkMediaRules()
            try checkMediaRead(root)
        }
    case "--metadata-cache-checks":
        try withFixture("metadata-cache-") { root in
            let tools = try Tools(configuration: Configuration()), source = root.appendingPathComponent("Cache.mkv")
            _ = try ToolRunner(timeout: 20).run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "color=size=64x48:rate=2:duration=1",
                "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
                "-x265-params", "pools=none:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1200,400", source.path]), job: "Metadata cache", stage: "fixture")
            try checkMetadataCache(root, source: source, expectedPeakNits: 1200)
        }
    case "--storage-checks":
        try withFixture("storage-check-", checkTemporaryStorage)
    case "--storage-probe":
        let input = URL(fileURLWithPath: arguments[2]), root = URL(fileURLWithPath: arguments[3])
        let workspace = try TaskWorkspace(input: input, kind: "restart-check", root: root, runner: ToolRunner(), log: { _ in })
        try workspace.stage("once", inputs: [input], outputs: [workspace.folder.appendingPathComponent("once.bin")]) { files in
            try FileManager.default.copyItem(at: input, to: files[0])
        }
        print(workspace.folder.path)
    case "--rpu-summary-probe":
        let input = URL(fileURLWithPath: arguments[2]), root = URL(fileURLWithPath: arguments[3])
        let tools = try Tools(configuration: Configuration())
        let value = try RPUService(tools: tools, temp: root).summary(input, runner: ToolRunner()) { event in
            if event.level == .command { print(event.message) }
        }
        print("Frames: \(value.frames)")
    case "--rpu-cache-checks":
        try withFixture("rpu-cache-check-") { root in
            let tools = try Tools(configuration: Configuration())
            let fixture = try RPUFixtures.file("cmv40_full_rpu.bin")
            try checkRPUSummaryCache(root, tools: tools, rpu: fixture)
            try checkLevelComparison(service: RPUService(tools: tools, temp: root), source: fixture)
        }
    case "--generate-checks":
        try withFixture("generate-check-") { root in
            try checkGenerate(root)
            if arguments.count > 3 {
                let tools = try Tools(configuration: Configuration())
                try checkGenerateFEL(root, source: URL(fileURLWithPath: arguments[3]), service: RPUService(tools: tools, temp: root))
            }
        }
    case "--runner-checks":
        try checkToolDeadlines()
    default:
        return false
    }
    return true
}
