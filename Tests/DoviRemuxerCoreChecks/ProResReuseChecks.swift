import Foundation
import DoviRemuxerCore
import Synchronization

func checkProResReuse(_ root: URL, source: URL, cuts: URL, tools: Tools) throws {
    let manager = FileManager.default, runner = ToolRunner(timeout: 45)
    let base = root.appendingPathComponent("prores-reuse"), temp = base.appendingPathComponent("temp")
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    let input = base.appendingPathComponent("Film.2024.Release.hevc")
    try manager.copyItem(at: source, to: input)
    var config = Configuration(); config.tempDirectory = temp.path
    config.workingFiles.prores.location = .output
    var options = GenerateOptions(input: input, configuration: config)
    options.encoder = .software; options.profile = 0
    options.mastering = .p3_1000; options.cuts = .file(cuts); options.fix.l5Mode = .manual; options.fix.fixL6 = false
    options.remux.outputDirectory = base.appendingPathComponent("output"); options.remux.createSubfolder = false
    let events = Mutex<[LogEvent]>([])
    let capture: LogSink = { event in events.withLock { $0.append(event) } }
    let initialPlan = try GeneratePlan(source: input, options: options)
    let service = RPUService(tools: tools, temp: temp, configuration: config)
    try expect(try initialPlan.availableProRes(service: service, runner: runner, log: capture).isEmpty,
               "A new source has no reusable ProRes")
    try expect(!events.withLock { $0.contains { $0.level == .command } }
               && (try? AppDataStorage.directory(source: input, kind: "prores-index", recovery: true, create: false)) == nil,
               "An empty ProRes lookup does not run header tools or create recovery files")
    func run(_ value: GenerateOptions) throws -> URL {
        let service = RPUService(tools: tools, temp: temp, configuration: config)
        return try GeneratePlan(source: input, options: value).task(tools: tools, service: service, configuration: config).run(runner, capture)[0]
    }
    func renders() -> Int {
        events.withLock { $0.filter { $0.level == .command && $0.tool == "ffmpeg" && $0.message.contains("prores_ks") }.count }
    }
    func render(_ value: GenerateOptions) throws -> URL {
        _ = try run(value)
        let plan = try GeneratePlan(source: input, options: value)
        let movies = try plan.availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner)
        guard let movie = movies.first(where: { $0.profile == (value.profile ?? value.encoder.defaultProfile) }) else {
            throw DoviRemuxerError("Generate did not retain the requested ProRes render")
        }
        return movie.url
    }
    let movie = try render(options), movieStamp = try FileStamp(movie)
    let index = try AppDataStorage.directory(source: input, kind: "prores-index", recovery: true, create: false)
    let lastUsed = index.deletingLastPathComponent().appendingPathComponent(".last-used")
    try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -8 * 86400)], ofItemAtPath: lastUsed.path)
    let previousUse = try FileStamp(lastUsed)
    events.withLock { $0.removeAll() }
    for _ in 0..<2 {
        let cached = try GeneratePlan(source: input, options: options).availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner, log: capture)
        try expect(cached.contains { $0.stamp == movieStamp && $0.frames == 12 }, "header cache retains the complete reusable ProRes identity and frame count")
    }
    try expect(!events.withLock { $0.contains { $0.level == .command && $0.tool == "ffprobe" } }, "repeated ProRes discovery reuses cached headers across services")
    try expect(try FileStamp(lastUsed) == previousUse, "Previewing an existing ProRes keeps its recovery retention age")
    let invalidOriginal = base.appendingPathComponent(try TemporaryStorage.originalName(input))
    try Data("invalid borrowed RPU".utf8).write(to: invalidOriginal)
    let invalidStamp = try FileStamp(invalidOriginal)
    let recovered = try GeneratePlan(source: input, options: options).availableProRes(
        service: RPUService(tools: tools, temp: temp), runner: runner)
    try expect(try recovered.contains { $0.stamp == movieStamp } && FileStamp(invalidOriginal) == invalidStamp,
               "An invalid borrowed Original cannot hide a valid ProRes movie or be deleted during discovery")
    try manager.removeItem(at: invalidOriginal)
    let unreadable = base.appendingPathComponent(input.lastPathComponent + ".ProRes-broken.mov")
    try Data("not a movie".utf8).write(to: unreadable)
    let unreadableStamp = try FileStamp(unreadable)
    let usable = try GeneratePlan(source: input, options: options).availableProRes(
        service: RPUService(tools: tools, temp: temp), runner: runner, log: capture)
    try expect(usable.contains { $0.stamp == movieStamp } && usable.allSatisfy { $0.stamp != unreadableStamp },
               "an unreadable automatic MOV candidate does not hide a valid checkpoint")
    var selectedUnreadable = options; selectedUnreadable.prores = unreadableStamp
    var rejectedSelection = false
    do {
        _ = try GeneratePlan(source: input, options: selectedUnreadable).availableProRes(
            service: RPUService(tools: tools, temp: temp), runner: runner)
    } catch { rejectedSelection = true }
    try expect(try FileStamp(unreadable) == unreadableStamp && rejectedSelection,
               "an explicitly selected unreadable MOV fails without replacing or deleting it")
    try manager.removeItem(at: unreadable)
    let info = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_entries", "format_tags:stream=nb_frames", "-of", "json", movie.path]), job: "check", stage: "check", capture: true)
    let object = try JSONSerialization.jsonObject(with: info) as! [String: Any]
    let tags = (object["format"] as! [String: Any])["tags"] as! [String: String]
    let provenance = try JSONSerialization.jsonObject(with: Data(tags["dovi_remuxer.provenance"]!.utf8)) as! [String: Any]
    try expect(provenance["source"] as? String == FileStamp(input).key && provenance["encoder"] as? String == "prores_ks"
               && provenance["profile"] as? Int == 0 && provenance["fel"] as? Bool == false,
               "MOV contains its source stamp, encoder, profile and FEL provenance")
    try expect(movie.lastPathComponent.hasPrefix(input.lastPathComponent + ".ProRes-") && movie.pathExtension == "mov",
               "ProRes checkpoint preserves the complete input filename")
    try manager.removeItem(at: GeneratePlan(source: input, options: options).outputURL())
    _ = try TemporaryStorage.clean(temp)
    options.remux.workingFiles.prores.location = .temp; options.remux.workingFiles.prores.customDirectory = ""
    events.withLock { $0.removeAll() }
    let generated = try run(options)
    try expect(try renders() == 0 && FileStamp(movie) == movieStamp,
               "Generate recovers a default-location MOV after temp cleanup without encoding or copying it")
    try expect(events.withLock { !$0.contains { $0.level == .command && $0.message.contains("-count_packets") } },
               "HDR10 Generate reads the MOV frame count without a separate input packet scan")
    try expect(try RPUService(tools: tools, temp: temp).summary(generated, runner: runner).frames == 12,
               "frame count from the recovered MOV drives complete RPU generation")

    let plain = base.appendingPathComponent("Without provenance.mov")
    _ = try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", movie.path, "-map", "0:v:0", "-c:v", "copy", "-map_metadata", "-1", plain.path]), job: "check", stage: "check")
    func pictures(_ file: URL) throws -> Data {
        try runner.run(ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", file.path, "-map", "0:v:0", "-c:v", "copy", "-f", "data", "pipe:1"]), job: "check", stage: "check", capture: true)
    }
    try expect(try pictures(movie) == pictures(plain), "provenance metadata leaves the encoded ProRes pictures unchanged")
    let overhead = try movieStamp.size - FileStamp(plain).size
    try expect(overhead >= 0 && overhead < 4096, "provenance overhead is below 4 KiB: \(overhead) bytes")
    let unknown = base.appendingPathComponent("Unknown profile.hevc")
    try manager.copyItem(at: source, to: unknown)
    let unknownMovie = base.appendingPathComponent(unknown.lastPathComponent + ".ProRes.mov")
    try manager.copyItem(at: plain, to: unknownMovie)
    let unknownStamp = try FileStamp(unknownMovie)
    let unknownService = RPUService(tools: tools, temp: base.appendingPathComponent("unknown-temp"), configuration: config)
    var unknownOptions = options
    unknownOptions.remux.outputDirectory = base.appendingPathComponent("unknown-output")
    let unknownPlan = try GeneratePlan(source: unknown, options: unknownOptions)
    events.withLock { $0.removeAll() }
    let provisional = try unknownPlan.availableProRes(service: unknownService, runner: runner, log: capture)
    try expect(provisional.contains { $0.stamp == unknownStamp && $0.needsReview }
               && events.withLock { !$0.contains { $0.level == .command && $0.tool == "ffmpeg" } },
               "unknown-profile discovery offers an unverified MOV without extracting RPU or assuming FEL")
    let unknownPrepared = try unknownPlan.prepare(service: unknownService, runner: runner)
    try expect(try unknownPrepared.prores?.stamp == unknownStamp && !unknownPrepared.fel && FileStamp(unknownMovie) == unknownStamp,
               "confirmed HDR10 automatically reuses the provisional MOV without modifying it")
    unknownOptions.prores = unknownStamp
    let reusedUnknown = try GeneratePlan(source: unknown, options: unknownOptions)
        .task(tools: tools, service: unknownService, configuration: config).run(runner, capture)
    let acceptedUnknown = try unknownPlan.availableProRes(service: unknownService, runner: runner)
    try expect(try unknownService.summary(reusedUnknown[0], runner: runner).frames == 12 && FileStamp(unknownMovie) == unknownStamp
               && acceptedUnknown.contains { $0.stamp == unknownStamp && !$0.needsReview },
               "Generate records resolved HDR10 provenance without modifying the borrowed MOV")
    var plainOptions = options; plainOptions.remux.outputDirectory = base.appendingPathComponent("plain-rpu")
    let plainRPU = try GeneratePlan(source: plain, options: plainOptions)
        .task(tools: tools, service: RPUService(tools: tools, temp: temp), configuration: config).run(runner, capture)[0]
    try expect(try FileChecksum.sha256(generated) == FileChecksum.sha256(plainRPU),
               "the MOV provenance tag does not change cm_analyze's final generated RPU")

    let badCuts = base.appendingPathComponent("outside-movie.txt")
    try "0\n13\n".write(to: badCuts, atomically: true, encoding: .utf8)
    var invalid = options; invalid.cuts = .file(badCuts); invalid.remux.outputDirectory = base.appendingPathComponent("invalid-cuts")
    events.withLock { $0.removeAll() }
    var invalidRejected = false
    do { _ = try run(invalid) } catch { invalidRejected = error.localizedDescription.contains("exceed the video length") }
    try expect(invalidRejected && renders() == 0
               && events.withLock { !$0.contains { $0.level == .command && $0.tool == "cm_analyze" } },
               "deferred HDR10 cuts validation uses the recovered MOV length before starting analysis")

    var custom = options; custom.profile = 1; custom.remux.workingFiles.prores.location = .custom; custom.newProResID = UUID()
    custom.remux.outputDirectory = base.appendingPathComponent("custom-result")
    custom.remux.workingFiles.prores.customDirectory = base.appendingPathComponent("one-off-movies").path
    let customMovie = try render(custom), customStamp = try FileStamp(customMovie)
    var indexed = options; indexed.profile = 1; indexed.remux.outputDirectory = base.appendingPathComponent("indexed-output")
    events.withLock { $0.removeAll() }
    _ = try run(indexed)
    try expect(try renders() == 0 && FileStamp(customMovie) == customStamp,
               "a fresh service finds a one-off custom MOV through the active temp index")
    var otherProfile = options; otherProfile.profile = 2; otherProfile.remux.outputDirectory = base.appendingPathComponent("other-profile")
    events.withLock { $0.removeAll() }
    _ = try run(otherProfile)
    try expect(try renders() == 0 && FileStamp(movie) == movieStamp && FileStamp(customMovie) == customStamp,
               "different requested encoding settings reuse an existing MOV without encoding or copying")
    otherProfile.newProResID = UUID(); otherProfile.remux.outputDirectory = base.appendingPathComponent("forced-render")
    events.withLock { $0.removeAll() }
    _ = try run(otherProfile)
    try expect(try renders() == 1 && FileStamp(movie) == movieStamp && FileStamp(customMovie) == customStamp,
               "explicit render override creates a separate ProRes and preserves both existing movies")
    _ = try run(otherProfile)
    try expect(renders() == 1, "resuming the same forced render does not encode again")
    var retry = options; retry.newProResID = UUID(); retry.cuts = .file(badCuts)
    retry.remux.outputDirectory = base.appendingPathComponent("retry-after-analysis-error")
    events.withLock { $0.removeAll() }
    var failedAfterRender = false
    do { _ = try run(retry) } catch { failedAfterRender = error.localizedDescription.contains("exceed the video length") }
    try expect(failedAfterRender && renders() == 1, "a forced render is completed before invalid deferred cuts reject analysis")
    retry.cuts = .file(cuts)
    _ = try run(retry)
    try expect(renders() == 1, "fixing cuts after an analysis failure resumes the same forced ProRes without encoding again")
    let discovery = try GeneratePlan(source: input, options: options)
    let available = try discovery.availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner)
    try expect(available.count == 4 && available.contains { $0.encoder == .software && $0.profile == 2 }, "all compatible renders are available with their actual encoder and profile")
    var pinned = options; pinned.prores = customStamp
    pinned.remux.outputDirectory = base.appendingPathComponent("pinned-output")
    let reuse = try GeneratePlan(source: input, options: pinned)
    events.withLock { $0.removeAll() }
    let pinnedRPU = try run(pinned)
    try expect(try reuse.inputFiles().contains(customMovie) && FileStamp(customMovie) == customStamp && renders() == 0
               && RPUService(tools: tools, temp: temp).summary(pinnedRPU, runner: runner).frames == 12,
               "Selecting an existing MOV generates complete RPU without changing or re-encoding the checkpoint")

    try checkProResPins(base, source: input, movie: plain, options: options, tools: tools, configuration: config)

    try manager.setAttributes([.modificationDate: movieStamp.modified.addingTimeInterval(10)], ofItemAtPath: movie.path)
    var changed = options; changed.remux.outputDirectory = base.appendingPathComponent("changed-movie")
    let afterChange = try GeneratePlan(source: input, options: changed).availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner)
    try expect(!afterChange.contains { $0.url == movie }, "an external modification excludes the remembered MOV instead of silently reusing it")
    let matching = changed.remux.outputDirectory.appendingPathComponent(input.lastPathComponent + ".ProRes.mov")
    try manager.createDirectory(at: matching.deletingLastPathComponent(), withIntermediateDirectories: true)
    try manager.copyItem(at: plain, to: matching)
    let borrowedStamp = try FileStamp(matching)
    let review = try GeneratePlan(source: input, options: changed).availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner)
    try expect(review.contains { $0.url == matching && $0.needsReview }, "matching ProRes without provenance is offered for Run acceptance")
    var accepted = changed; accepted.prores = borrowedStamp; accepted.tuning = 4
    events.withLock { $0.removeAll() }
    _ = try run(accepted)
    let remembered = try GeneratePlan(source: input, options: accepted).availableProRes(service: RPUService(tools: tools, temp: temp), runner: runner)
    try expect(try renders() == 0 && FileStamp(matching) == borrowedStamp && remembered.contains { $0.url == matching && !$0.needsReview },
               "Run records accepted ProRes provenance in Temp without copying or modifying the borrowed MOV")
    print("✓ ProRes provenance adds \(overhead) bytes, preserves RPU bytes and supports temp-free discovery/custom-path reuse.")
}
