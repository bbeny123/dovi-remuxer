import Foundation
import Synchronization
import DoviRemuxerCore

func checkProfileConfirmation(_ root: URL, plain: URL, dolby: URL, tools: Tools, runner: ToolRunner) throws {
    let commands = Mutex<[String]>([])
    let capture: LogSink = { event in if event.level == .command { commands.withLock { $0.append(event.message) } } }
    func confirm(_ input: URL) throws -> Track {
        let inspector = Inspector(tools: tools, temp: root)
        return try inspector.confirmProfile(Track(source: input, index: 0, kind: .video, codec: "hevc"), runner: runner, log: capture)
    }
    let positive = try confirm(dolby)
    let probes = commands.withLock { $0.filter { $0.contains("ffmpeg") } }
    try expect(positive.dvProfile == 8 && !positive.dvUncertain && probes.count == 1 && probes[0].contains(" -t 2 "),
               "Confirmed DV uses a bounded sample without scanning the full video")
    commands.withLock { $0.removeAll() }
    _ = try confirm(dolby)
    try expect(commands.withLock { $0.isEmpty }, "Positive profile confirmation survives Inspector recreation")

    commands.withLock { $0.removeAll() }
    let negative = try confirm(plain)
    try expect(negative.dvProfile == nil && !negative.dvUncertain && commands.withLock { $0.filter { $0.contains("ffmpeg") }.count == 1 },
               "An empty sample does not trigger a full video scan before MP4")
    commands.withLock { $0.removeAll() }
    _ = try confirm(plain)
    try expect(commands.withLock { $0.isEmpty }, "Negative profile confirmation survives Inspector recreation")
    var signalled = Track(source: plain, index: 0, kind: .video, codec: "hevc")
    signalled.dvSignalled = true; signalled.dvUncertain = true
    let unresolved = try Inspector(tools: tools, temp: root).confirmProfile(signalled, runner: runner, log: capture)
    try expect(unresolved.dvProfile == nil && unresolved.dvUncertain && commands.withLock { $0.isEmpty },
               "An empty prefix keeps signalled DV uncertain without another sample or full-source read")

    let temp = root.appendingPathComponent("ready-rpu-profile")
    var config = Configuration(); config.findRPUAtSource = false; config.findRPUInOutput = false
    let service = RPUService(tools: tools, temp: temp, configuration: config)
    let ready = try service.extract(dolby, runner: runner)
    commands.withLock { $0.removeAll() }
    var generateOptions = GenerateOptions(input: dolby, configuration: config)
    generateOptions.remux.outputDirectory = root.appendingPathComponent("validation")
    let validation = try GeneratePlan(source: dolby, options: generateOptions).extractRPU(service: service, allowExtraction: false, runner: runner, log: capture)
    try expect(validation == ready && !commands.withLock { $0.contains { $0.contains("ffmpeg") || $0.contains(" editor ") } },
               "Generate validation reuses full RPU even when a shorter profile sample already exists")
    let inspector = Inspector(tools: tools, temp: temp)
    let reused = try inspector.confirmProfile(Track(source: dolby, index: 0, kind: .video, codec: "hevc"), service: service, runner: runner, log: capture)
    try expect(reused.dvProfile == 8 && !commands.withLock { $0.contains { $0.contains("ffmpeg") } },
               "ready full RPU establishes the profile without another video sample")
    let audio = root.appendingPathComponent("profile-audio.wav"), audioFirst = root.appendingPathComponent("profile-audio-first.mkv")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-f", "lavfi", "-i", "anullsrc", "-t", "0.1", audio.path]), job: "profile", stage: "fixture")
    _ = try runner.run(ToolCommand(tools["mkvmerge"], ["-o", audioFirst.path, "--track-order", "1:0,0:0", dolby.path, audio.path], allowedExitCodes: [0, 1]), job: "profile", stage: "fixture")
    let reordered = try inspector.inspect(audioFirst, runner: runner)
    guard let video = reordered.tracks.first(where: { $0.kind == .video }) else { throw DoviRemuxerError("Missing reordered video") }
    try expect(video.index != 0, "profile fixture has audio before its primary video")
    _ = try service.extract(audioFirst, runner: runner)
    commands.withLock { $0.removeAll() }
    let reorderedProfile = try Inspector(tools: tools, temp: temp).confirmProfile(video, service: service, runner: runner, log: capture)
    try expect(reorderedProfile.dvProfile == 8 && !commands.withLock { $0.contains { $0.contains("ffmpeg") } },
               "ready full RPU also avoids a video read when audio precedes the primary video")
    let unrelated = plain.deletingLastPathComponent().appendingPathComponent(try TemporaryStorage.originalName(plain))
    try FileManager.default.copyItem(at: ready, to: unrelated)
    defer { try? FileManager.default.removeItem(at: unrelated) }
    commands.withLock { $0.removeAll() }
    let independent = try inspector.confirmProfile(Track(source: plain, index: 0, kind: .video, codec: "hevc"), service: service, runner: runner, log: capture)
    try expect(independent.dvProfile == nil && commands.withLock { $0.isEmpty },
               "profile cache is shared across Working directories and honors disabled sidecar lookup")
    do { _ = try service.extract(plain, runner: runner); throw DoviRemuxerError("Expected no RPU") }
    catch is NoRPUMetadata { }
    commands.withLock { $0.removeAll() }
    let restored = RPUService(tools: tools, temp: temp, configuration: config)
    let noRPU = try inspector.confirmProfile(Track(source: plain, index: 0, kind: .video, codec: "hevc"), service: restored, runner: runner, log: capture)
    try expect(noRPU.dvProfile == nil && commands.withLock { $0.isEmpty },
               "a full negative extraction survives service recreation and avoids another profile sample")
    let conclusive = try inspector.confirmProfile(signalled, service: restored, runner: runner, log: capture)
    try expect(conclusive.dvProfile == nil && !conclusive.dvUncertain && commands.withLock { $0.isEmpty },
               "Full negative extraction conclusively resolves signalled DV without another source read")

    print("✓ Profile confirmation: bounded samples, ready RPU, lookup policy and restart reuse passed.")
}
