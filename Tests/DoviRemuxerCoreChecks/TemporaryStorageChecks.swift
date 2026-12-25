import Foundation
import Darwin
import DoviRemuxerCore
import Synchronization

func checkTemporaryStorage(_ root: URL) throws {
    let manager = FileManager.default
    let base = root.appendingPathComponent("storage-checks"), active = base.appendingPathComponent("temp/nested")
    let missing = URL(fileURLWithPath: "/Volumes/Remuxer-offline-" + UUID().uuidString + "/temp")
    let selected = try TemporaryStorage.select([missing.path, active.path], create: true)
    try expect(selected.path == active.path && !manager.fileExists(atPath: missing.deletingLastPathComponent().path), "missing volumes are skipped, never created on the system disk; nested fallback directories are created")
    let alias = base.appendingPathComponent("alias"), future = alias.appendingPathComponent("new/nested")
    try manager.createSymbolicLink(at: alias, withDestinationURL: active)
    let beforeCreation = try TemporaryStorage.select([future.path])
    try manager.createDirectory(at: future, withIntermediateDirectories: true)
    try expect(try TemporaryStorage.select([future.path]) == beforeCreation,
               "A new working directory keeps the same URL after creation, including through a symlink")
    let input = base.appendingPathComponent("Film.2024.txt"), foreign = active.appendingPathComponent("unrelated.txt")
    try Data("input".utf8).write(to: input); try Data("foreign".utf8).write(to: foreign)
    try expect(try TemporaryStorage.select([input.path, active.path]).path == active.path, "a regular file cannot become a temp root")
    try expect(try TemporaryStorage.resolve("", defaults: [missing.path, active.path]).path == active.path, "an empty override uses the first available configured directory")
    try expect((try? TemporaryStorage.resolve(missing.path, defaults: [missing.path, active.path])) == nil,
               "An unavailable explicit override never silently selects another volume")
    do {
        _ = try TemporaryStorage.resolve("", defaults: [])
        throw NSError(domain: "Missing working directory accepted", code: 1)
    } catch let error as DoviRemuxerError {
        try expect(error.message.contains("Settings"), "No configured working directory points to the application settings")
    }
    let outside = base.appendingPathComponent("kept.ProRes.mov")
    try Data("expensive checkpoint".utf8).write(to: outside)
    let binary = URL(fileURLWithPath: CommandLine.arguments[0]), runner = ToolRunner(timeout: 20)
    func probe() throws -> String {
        String(decoding: try runner.run(ToolCommand(binary, ["--storage-probe", input.path, active.path]), job: "storage", stage: "restart", capture: true), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let first = try probe(), checkpoint = URL(fileURLWithPath: first).appendingPathComponent("once.bin")
    let stamp = try FileStamp(checkpoint)
    try expect(try probe() == first && FileStamp(checkpoint) == stamp, "a fresh process reuses the same source identity and completed checkpoint without rewriting it")
    let owner = try TemporaryStorage.sourceDirectory(input, root: active)
    let variantA = owner.appendingPathComponent("variant-a.bin"), variantB = owner.appendingPathComponent("variant-b.bin")
    try Data("A".utf8).write(to: variantA); try Data("B".utf8).write(to: variantB)
    try expect(try TemporaryStorage.sourceDirectory(variantA, root: active).path == owner.path, "derived artifacts stay in their original source folder")
    try expect(try TemporaryStorage.operationDirectory(variantA, kind: "cuts", root: active) != TemporaryStorage.operationDirectory(variantB, kind: "cuts", root: active), "different derived RPU variants cannot overwrite fixed stage filenames")
    try expect(try TemporaryStorage.clean(active, protecting: [input]).skipped == 1 && manager.fileExists(atPath: checkpoint.path), "queued sources retain their checkpoints")
    var lease: TemporarySourceLease? = try TemporarySourceLease(input: input, root: active)
    try expect(try TemporaryStorage.clean(active).skipped == 1 && manager.fileExists(atPath: checkpoint.path), "source leases protect work between stages")
    withExtendedLifetime(lease) {}; lease = nil
    do {
        let reader = try TemporarySourceLease(input: variantA, root: base.appendingPathComponent("independent"), createDirectory: false)
        defer { withExtendedLifetime(reader) {} }
        try expect(try TemporaryStorage.clean(active).skipped == 1 && manager.fileExists(atPath: variantA.path),
                   "Reading an artifact in another working directory protects its original owner")
    }
    do {
        let marker = owner.appendingPathComponent("source.json"), bytes = try Data(contentsOf: marker)
        let lock = TemporaryStorage.namespace(active).appendingPathComponent(".locks/\(owner.lastPathComponent).lock")
        let fd = open(lock.path, O_RDWR)
        try expect(fd >= 0, "The registered working owner has a lock")
        defer { close(fd) }
        try expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "A cleaner can take the released owner lock")
        // Model the moment when cleanup has removed the marker but has yet to reach the input.
        try manager.removeItem(at: marker)
        let admitted = Result { try WorkingSourceLock.protecting(variantA) }
        try bytes.write(to: marker)
        if case .success = admitted { throw DoviRemuxerError("A working input was admitted while its owner was being cleaned") }
    }
    let releasedLock = TemporaryStorage.namespace(active).appendingPathComponent(".locks/\(owner.lastPathComponent).lock")
    try expect(manager.fileExists(atPath: releasedLock.path), "Active owner lock survives cleanup")
    let blocked = owner.appendingPathComponent("blocked")
    try manager.createDirectory(at: blocked, withIntermediateDirectories: true)
    try Data().write(to: blocked.appendingPathComponent("file"))
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
    // Directory order is not defined, so owners on both sides of the blocked one must go.
    let others = try (0..<4).map { index in
        let other = base.appendingPathComponent("Other \(index).txt")
        try Data("other \(index)".utf8).write(to: other)
        return try TemporarySourceLease(input: other, root: active).folder
    }
    let interrupted = Result { try TemporaryStorage.clean(active) }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
    if case .success = interrupted { throw DoviRemuxerError("Cleanup ignored a file it could not remove") }
    try expect(!others.contains { manager.fileExists(atPath: $0.path) }, "A file that cannot be removed does not keep other sources")
    try expect(manager.fileExists(atPath: owner.appendingPathComponent("source.json").path), "An interrupted cleanup leaves a directory that can be cleaned again")
    try expect(try TemporaryStorage.clean(active).removed == 1 && !manager.fileExists(atPath: owner.path), "unleased source storage can be cleaned")
    try expect(!manager.fileExists(atPath: releasedLock.path), "Manual cleanup removes an unused working lock")
    try expect(manager.fileExists(atPath: foreign.path) && manager.fileExists(atPath: outside.path), "cleanup preserves foreign files and external expensive checkpoints")
    try Data("replacement".utf8).write(to: input, options: .atomic)
    try expect(try TemporaryStorage.sourceDirectory(input, root: active).path != owner.path, "changed input receives a separate source folder")
    let occupied = base.appendingPathComponent("occupied")
    try manager.createDirectory(at: occupied.appendingPathComponent("dovi_remuxer-temp"), withIntermediateDirectories: true)
    do { _ = try TemporaryStorage.clean(occupied); throw DoviRemuxerError("Foreign namespace accepted") }
    catch let error as DoviRemuxerError { try expect(error.message.contains("unrelated"), "an unowned namespace is never cleaned") }
    var config = Configuration(); config.tempDirectories = [missing.path, active.path]
    config.cleanTempOnExit = true; config.rpuLocation = .source; config.findRPUInOutput = false
    config.workingFiles.prores.location = .output
    let configURL = base.appendingPathComponent("settings.json")
    try config.save(to: configURL)
    let loaded = try Configuration.load(from: configURL)
    try expect(loaded.tempDirectories == config.tempDirectories && loaded.tempURL.path == active.path && loaded.cleanTempOnExit && loaded.rpuLocation == .source && !loaded.findRPUInOutput && loaded.findRPUAtSource && loaded.workingFiles.prores.location == .output, "ordered roots and artifact policies survive JSON round trip")
    print("✓ Persistent source storage, restart reuse, root fallback, leases, safe cleanup and settings passed.")
}

func checkOriginalRPUStorage(_ root: URL, video: URL, referenceRPU: URL, tools: Tools) throws {
    let manager = FileManager.default, runner = ToolRunner(timeout: 30)
    let base = root.appendingPathComponent("original-checks"), temp = base.appendingPathComponent("temp"), output = base.appendingPathComponent("output")
    try manager.createDirectory(at: output, withIntermediateDirectories: true)
    let input = base.appendingPathComponent("Film.2024.hevc")
    _ = try runner.run(ToolCommand(tools["dovi_tool"], ["inject-rpu", "-i", video.path, "--rpu-in", referenceRPU.path, "-o", input.path]), job: "storage", stage: "fixture")
    var config = Configuration(); config.tempDirectory = temp.path; config.rpuLocation = .temp
    func service(_ configuration: Configuration) -> RPUService { RPUService(tools: tools, temp: configuration.tempURL, configuration: configuration) }
    let original = try service(config).extract(input, outputDirectory: output, runner: runner)
    try expect(original.lastPathComponent == "Film.2024.hevc.Original.bin" && original.path.hasPrefix(temp.path + "/"), "full intermediate RPU retains the complete input filename under its source")
    let stamp = try FileStamp(original)
    try expect(try service(config).extract(input, outputDirectory: output, runner: runner) == original && FileStamp(original) == stamp, "a fresh RPU service reuses a validated full extraction")
    let atOutput = output.appendingPathComponent("Film.2024.hevc.Original.BIN"), atSource = base.appendingPathComponent("Film.2024.hevc.Original.bin")
    try manager.copyItem(at: referenceRPU, to: atOutput); try manager.copyItem(at: referenceRPU, to: atSource)
    try expect(try service(config).extract(input, outputDirectory: output, runner: runner) == atOutput, "output sidecar wins over source and temp, including uppercase extension")
    let availability = service(config), inBatch = base.appendingPathComponent("Other.2024.hevc")
    try Data().write(to: inBatch)
    let batch = Set([input, inBatch])
    try expect(availability.cachedExtractions(batch, outputDirectory: output) == [input: atOutput],
               "Batch lookup uses the same sidecar priority and reports only available sources")
    let newSidecar = base.appendingPathComponent("Other.2024.hevc.Original.BiN")
    try manager.copyItem(at: referenceRPU, to: newSidecar)
    try expect(availability.cachedExtractions(batch, outputDirectory: output) == [input: atOutput, inBatch: newSidecar],
               "The next batch lookup detects an externally added sidecar")
    config.findRPUInOutput = false
    try expect(try service(config).extract(input, outputDirectory: output, runner: runner) == atSource, "source lookup can be independently selected")
    config.findRPUAtSource = false
    try expect(try service(config).extract(input, outputDirectory: output, runner: runner) == original, "active temp is searched even when both optional locations are disabled")
    config.findRPUInOutput = true; config.findRPUAtSource = true
    try Data("invalid RPU".utf8).write(to: atOutput)
    try expect(try service(config).extract(input, outputDirectory: output, runner: runner) == atSource, "invalid external sidecars do not prevent using the next valid candidate")
    try checkRejectedOriginalRPU(base, video: input, referenceRPU: referenceRPU, tools: tools)
    config.rpuLocation = .source
    let second = base.appendingPathComponent("Next.2024.hevc")
    try manager.copyItem(at: input, to: second)
    let kept = try service(config).extract(second, outputDirectory: output, runner: runner)
    try expect(kept == base.appendingPathComponent("Next.2024.hevc.Original.bin"), "source policy writes full intermediate beside the input")
    let sample = try service(config).extract(second, sampleSeconds: 0.2, runner: runner)
    try expect(sample.path.hasPrefix(temp.path + "/") && sample != kept, "sample RPU always stays in temp")
    config.rpuLocation = .output
    let third = base.appendingPathComponent("Output.2024.hevc")
    try manager.copyItem(at: input, to: third)
    try expect(try service(config).extract(third, outputDirectory: output, runner: runner) == output.appendingPathComponent("Output.2024.hevc.Original.bin"), "output policy writes full intermediate in the real output directory")
    let longInput = base.appendingPathComponent(String(repeating: "L", count: 246) + ".hevc")
    try manager.copyItem(at: input, to: longInput)
    let longRPU = try service(config).extract(longInput, outputDirectory: output, runner: runner)
    try expect(longRPU.lastPathComponent.utf8.count <= 255 && longRPU.deletingLastPathComponent().path == output.path
               && (try service(config).existingOriginal(longInput, outputDirectory: output, runner: runner)) == longRPU,
               "An Original RPU for a long source name fits in Output and remains discoverable")
    let explicitInput = base.appendingPathComponent("Export.2024.hevc")
    try manager.copyItem(at: input, to: explicitInput)
    var options = ExportOptions(configuration: config); options.kinds = [.rpu]; options.outputDirectory = output
    options.createSubfolder = false
    let track = Track(source: explicitInput, index: 0, kind: .video, codec: "hevc")
    let plan = try ExportPlan(input: explicitInput, asset: MediaAsset(url: explicitInput, tracks: [track]), options: options)
    let exported = try plan.task(tools: tools, service: service(config)).run(runner, { _ in })
    try expect(exported == [output.appendingPathComponent("Export.2024.hevc.Original.bin")], "explicit Original export publishes once, without colliding with intermediate output policy")
    let incremental = base.appendingPathComponent("Incremental.2024.hevc")
    try manager.copyItem(at: input, to: incremental)
    var jointTrack = Track(source: incremental, index: 0, kind: .video, codec: "hevc"); jointTrack.dvProfile = 8
    let jointAsset = MediaAsset(url: incremental, tracks: [jointTrack])
    options.kinds = [.hevc]
    _ = try ExportPlan(input: incremental, asset: jointAsset, options: options).task(tools: tools, service: service(config)).run(runner, { _ in })
    options.kinds = [.hevc, .rpu]
    let expanded = try ExportPlan(input: incremental, asset: jointAsset, options: options).task(tools: tools, service: service(config)).run(runner, { _ in })
    try expect(expanded.count == 2 && manager.fileExists(atPath: output.appendingPathComponent("Incremental.2024.hevc.Original.bin").path), "adding RPU to a completed HEVC export publishes once under output policy")
    for location in [ArtifactLocation.temp, .output] {
        let joint = base.appendingPathComponent("Joint \(location == .temp ? "temp" : "output").2024.hevc")
        try manager.copyItem(at: input, to: joint)
        config.rpuLocation = location; options.kinds = [.hevc, .cuts]
        var track = Track(source: joint, index: 0, kind: .video, codec: "hevc"); track.dvProfile = 8
        let asset = MediaAsset(url: joint, tracks: [track])
        _ = try ExportPlan(input: joint, asset: asset, options: options).task(tools: tools, service: service(config)).run(runner, { _ in })
        let cached = try service(config).existingOriginal(joint, outputDirectory: output, runner: runner)
        try expect(cached != nil && cached!.lastPathComponent == (try TemporaryStorage.originalName(joint)), "joint stream export makes its intermediate Original RPU reusable in \(location.rawValue)")
    }
    let pair = [RPUComparisonInput(referenceRPU), RPUComparisonInput(kept, shift: 0, inject: true)]
    let first = try service(config).compare(pair, trimStart: 1, trimEnd: 1, runner: runner)
    let normalizedStamp = try FileStamp(first[1].normalized)
    let repeated = try service(config).compare(pair, trimStart: 1, trimEnd: 1, runner: runner)
    try expect(first.map(\.normalized) == repeated.map(\.normalized) && first.map(\.checksum) == repeated.map(\.checksum) && (try FileStamp(repeated[1].normalized)) == normalizedStamp, "multi-input normalization and inject reuse deterministic intermediates across services")
    _ = try TemporaryStorage.clean(temp)
    try expect(manager.fileExists(atPath: kept.path) && manager.fileExists(atPath: exported[0].path), "cleanup leaves original RPU beside sources and explicit exports untouched")
    print("✓ Original RPU naming, search priority, validation, sample isolation, export and deterministic comparison passed.")
}

private func checkRejectedOriginalRPU(_ root: URL, video: URL, referenceRPU: URL, tools: Tools) throws {
    let manager = FileManager.default, runner = ToolRunner(timeout: 30)
    let base = root.appendingPathComponent("rejected-original"), output = base.appendingPathComponent("output")
    try manager.createDirectory(at: output, withIntermediateDirectories: true)
    let source = base.appendingPathComponent("Movie.hevc")
    try manager.copyItem(at: video, to: source)
    let name = try TemporaryStorage.originalName(source)
    let rejected = output.appendingPathComponent(name), fallback = base.appendingPathComponent(name)
    let invalid = Data("invalid RPU".utf8)
    try invalid.write(to: rejected); try manager.copyItem(at: referenceRPU, to: fallback)
    var config = Configuration(); config.rpuLocation = .temp
    let service = RPUService(tools: tools, temp: base.appendingPathComponent("temp"), configuration: config)
    try expect(try service.existingOriginal(source, outputDirectory: output, runner: runner) == fallback
               && service.cachedExtraction(source, outputDirectory: output) == fallback,
               "Availability skips a rejected Original and uses the next valid candidate")
    try manager.removeItem(at: fallback)
    try expect(service.cachedExtraction(source, outputDirectory: output) == nil,
               "A rejected Original cannot keep extraction marked available")
    let cancelled = ToolRunner(); cancelled.cancel()
    do {
        _ = try service.existingOriginal(source, outputDirectory: output, runner: cancelled)
        throw DoviRemuxerError("Cancelled Original lookup accepted")
    } catch is CancellationError { }
    do {
        _ = try service.extract(source, outputDirectory: output, allowExtraction: false, runner: runner)
        throw DoviRemuxerError("Rejected Original unexpectedly reused")
    } catch is RPUExtractionRequired { }
    let extracted = try service.extract(source, outputDirectory: output, runner: runner)
    try expect(try Data(contentsOf: extracted) == Data(contentsOf: referenceRPU)
               && Data(contentsOf: rejected) == invalid,
               "A rejected borrowed Original permits a fresh extraction without changing the borrowed file")
    try Data(contentsOf: referenceRPU).write(to: rejected, options: .atomic)
    try expect(service.cachedExtraction(source, outputDirectory: output) == rejected
               && (try service.existingOriginal(source, outputDirectory: output, runner: runner)) == rejected,
               "Replacing a rejected Original invalidates its failed-validation entry")
    try invalid.write(to: fallback)
    let exportService = RPUService(tools: tools, temp: base.appendingPathComponent("temp"))
    let asset = try Inspector(tools: tools, temp: base.appendingPathComponent("temp")).inspect(source, runner: runner)
    var options = ExportOptions(configuration: Configuration())
    options.kinds = [.rpu]; options.tempDirectory = base.appendingPathComponent("temp")
    options.outputDirectory = base.appendingPathComponent("export")
    let events = Mutex<[LogEvent]>([])
    let exported = try ExportPlan(input: source, asset: asset, options: options).task(tools: tools, service: exportService).run(runner) { event in events.withLock { $0.append(event) } }
    try expect(try exported.count == 1 && Data(contentsOf: exported[0]) == Data(contentsOf: extracted)
               && Data(contentsOf: fallback) == invalid,
               "Explicit RPU export skips a corrupt borrowed Original and copies the valid cached full RPU")
    try expect(events.withLock { !$0.contains { $0.level == .command && $0.tool == "ffmpeg" } },
               "Original fallback does not reread the source video")
}
