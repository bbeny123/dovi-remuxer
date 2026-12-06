import Foundation
import DoviRemuxerCore

func checkLongPrivateNames(_ root: URL, video: URL, tools: Tools, runner: ToolRunner) throws {
    let fm = FileManager.default, directory = root.appendingPathComponent("long-private-names")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    var configuration = Configuration(); configuration.rpuLocation = .temp
    configuration.findRPUAtSource = false; configuration.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: directory, configuration: configuration)
    let fixture = try RPUFixtures.file("profile8.bin")
    let rpu = try service.sync(fixture, baseFrames: 20, shift: 0, runner: runner)
    let reference = directory.appendingPathComponent("reference.hevc")
    try service.inject(rpu, into: video, output: reference, source: video, runner: runner)
    let sampleBytes = try Data(contentsOf: service.extract(reference, sampleSeconds: 1, runner: runner))
    let combined = String(repeating: "e" + String(repeating: "\u{301}", count: 10), count: 11)
    for stem in [String(repeating: "L", count: 246), combined] {
        let input = directory.appendingPathComponent(stem + ".hevc")
        try fm.copyItem(at: reference, to: input)
        let frame = try CapturedFrame.keyframe(input, seconds: 0, tools: tools, temp: directory, runner: runner)
        try expect(try frame.detectBars() == ActiveArea(top: 8, bottom: 24, left: 12, right: 20),
                   "Long valid source names support private frame artifacts and source locks")
        let sample = try service.extract(input, sampleSeconds: 1, runner: runner)
        try expect(try Data(contentsOf: sample) == sampleBytes, "Long-name RPU samples preserve the ordinary sample bytes")
        try expect(service.cachedExtraction(input, sampleSeconds: 1) == sample, "Long-name RPU samples are reusable")
        let full = try service.extract(input, runner: runner)
        let fresh = RPUService(tools: tools, temp: directory, configuration: configuration)
        try expect(try fresh.existingOriginal(input, runner: runner) == full && service.summary(full, runner: runner).frames == 20,
                   "Long-name full private RPU is discoverable in a fresh service")
        var watcher = WatcherOptions(); watcher.sample = 0.2
        let result = try Watcher.probe(input, options: watcher, temp: directory, tools: tools, runner: runner)
        try expect(result.summary != nil && result.cm != nil, "Watcher supports long-name RPU sample artifacts")
    }
    let longRPU = directory.appendingPathComponent(String(repeating: "R", count: 247) + ".bin")
    try fm.copyItem(at: fixture, to: longRPU)
    let expected = try service.exportMetadata(fixture, types: RPUExport.allCases, runner: runner)
    let actual = try service.exportMetadata(longRPU, types: RPUExport.allCases, runner: runner)
    for type in RPUExport.allCases {
        try expect(try Data(contentsOf: actual[type]!) == Data(contentsOf: expected[type]!),
                   "Bounded private names preserve exact RPU metadata export contents")
    }
    let stamps = try RPUExport.allCases.map { try FileStamp(actual[$0]!) }
    let reused = try service.exportMetadata(longRPU, types: RPUExport.allCases, runner: runner)
    try expect(try RPUExport.allCases.map { try FileStamp(reused[$0]!) } == stamps, "Long-name metadata export reuses its completed artifacts")
}
