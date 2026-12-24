// Internal driver for real-tool integration checks; not a supported application CLI.
import Foundation
import Darwin
import DoviRemuxerCore


struct Common {
    var config: String?
    func load() throws -> Configuration {
        let configuration: Configuration
        if let config {
            guard FileManager.default.fileExists(atPath: config) else { throw DoviRemuxerError("Missing configuration: \(config)") }
            configuration = try Configuration.load(from: URL(fileURLWithPath: config))
        } else { configuration = try Configuration.load() }
        try AppDataStorage.configure(configuration.storage.appDataDirectories)
        return configuration
    }
}

struct Inspect {
    var common = Common()
    var input = ""
    mutating func run() throws {
        let config = try common.load(), tools = try Tools(configuration: config)
        let console = ConsoleLog()
        try cancellable { runner in
            let url = try mainInput(input)
            let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(url, runner: runner, log: console.emit)
            let tracks = TrackSelection.apply(to: try asset.tracks + Subtitles.discover(beside: url), audioLanguages: config.remux.audioLanguages, srtLanguages: config.remux.srtLanguages, pgsLanguages: config.remux.pgsLanguages,
                                              audioAllLanguages: config.remux.audioAllLanguages, srtAllLanguages: config.remux.srtAllLanguages, pgsAllLanguages: config.remux.pgsAllLanguages,
                                              skipCommentary: config.skipCommentary)
            print("\(MediaName(url).title)\n\(url.path)")
            for track in tracks {
                print("\(track.selected ? "✓" : "–") \(track.kind.rawValue) #\(track.index) · \(track.codec) · \(track.displayName)\(track.dvProfile.map { " · DV \($0)" } ?? "")\(track.isExternal ? " · " + track.source.lastPathComponent : "")")
            }
        }
    }
}

struct Remux {
    var common = Common()
    var input = ""
    var format = "auto"
    var outputDir: String?
    var tempDir: String?
    var name: String?
    var title: String?
    var hevc: String?
    var audio: String?
    var subtitles: String?
    var externalSubtitles: [String] = []
    var noAutoSubtitles = false
    var subfolder = false
    var noSubfolder = false
    var noChapters = false
    var noAttachments = false
    var preview = false
    var sampleSeconds: String?

    mutating func run() throws {
        guard let chosenFormat = OutputFormat(rawValue: format) else { throw DoviRemuxerError("--format: auto, mkv or mp4") }
        guard !(subfolder && noSubfolder) else { throw DoviRemuxerError("Choose --subfolder or --no-subfolder.") }
        var config = try common.load()
        if let tempDir { config.tempDirectory = (tempDir as NSString).expandingTildeInPath }
        let tools = try Tools(configuration: config), console = ConsoleLog()
        try cancellable { runner in
            let url = try mainInput(input)
            let inspector = Inspector(tools: tools, temp: config.tempURL)
            var asset = try inspector.inspect(url, runner: runner, log: console.emit)
            if noAttachments { asset.attachments = [] }
            var tracks = TrackSelection.apply(to: asset.tracks, audioLanguages: config.remux.audioLanguages, srtLanguages: config.remux.srtLanguages, pgsLanguages: config.remux.pgsLanguages,
                                              audioAllLanguages: config.remux.audioAllLanguages, srtAllLanguages: config.remux.srtAllLanguages, pgsAllLanguages: config.remux.pgsAllLanguages,
                                              skipCommentary: config.skipCommentary)
            if let audio { tracks = try ordered(audio, kind: .audio, tracks: tracks) }
            if let subtitles { tracks = try ordered(subtitles, kind: .subtitles, tracks: tracks) }
            var external = noAutoSubtitles ? [] : try Subtitles.discover(beside: url)
            for path in externalSubtitles {
                let path = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                guard path.pathExtension.lowercased() == "srt" else { throw DoviRemuxerError("Additional subtitles must be SRT: \(path.path)") }
                _ = try FileStamp(path)
                if !external.contains(where: { $0.source == path }) { external.append(Subtitles.track(at: path)) }
            }
            tracks += external
            if let hevc {
                let source = URL(fileURLWithPath: hevc).resolvingSymlinksInPath()
                guard source.pathExtension.lowercased() == "hevc" else { throw DoviRemuxerError("--hevc requires a .hevc file") }
                let replacement = try inspector.inspect(source, runner: runner, log: console.emit)
                guard var video = replacement.tracks.first(where: { $0.kind == .video && $0.codec == "hevc" }) else { throw DoviRemuxerError("No HEVC video found.") }
                for i in tracks.indices where tracks[i].kind == .video { tracks[i].selected = false }
                video.selected = true; tracks.append(video)
            }
            var options = RemuxOptions(input: url, configuration: config)
            options.format = chosenFormat; options.keepChapters = !noChapters
            options.sampleSeconds = try sampleSeconds.map(MediaTime.seconds)
            if subfolder { options.createSubfolder = true }; if noSubfolder { options.createSubfolder = false }
            if let outputDir { options.outputDirectory = URL(fileURLWithPath: outputDir) }
            if let name { options.filename = name }; if let title { options.title = title }
            let plan = try RemuxRequest(asset: asset, tracks: tracks, options: options).plan()
            let request = try plan.request.identifyForMKV(tools: tools, runner: runner, log: console.emit)
            if preview {
                let plan = try request.plan()
                print(plan.output.path)
                for track in request.chosen { print("  \(track.kind.rawValue) #\(track.index): \(track.displayName)") }
                for copy in plan.subtitles { print("  SRT → \(copy.destination.path)") }
                for warning in request.warnings { print("  ⚠ \(warning)") }
                for command in try RemuxExecution(plan: plan, tools: tools, runner: runner).commands { print("  $ " + command.shellDescription) }
            } else { try RemuxJob(tools: tools, runner: runner).run(request, log: console.emit) }
        }
    }
}

struct BatchCommand {
    var common = Common()
    var inputs: [String] = []
    var recursive = false
    var format = "auto"
    var outputDir: String?
    var tempDir: String?
    var audioLanguages: String?
    var srtLanguages: String?
    var pgsLanguages: String?
    var noAutoSubtitles = false
    var subfolder = false
    var noSubfolder = false
    var noChapters = false
    var noAttachments = false
    var preview = false
    var sampleSeconds: String?

    mutating func run() throws {
        guard let chosenFormat = OutputFormat(rawValue: format) else { throw DoviRemuxerError("--format: auto, mkv or mp4") }
        guard !(subfolder && noSubfolder) else { throw DoviRemuxerError("Choose --subfolder or --no-subfolder.") }
        var config = try common.load()
        if let tempDir { config.tempDirectory = (tempDir as NSString).expandingTildeInPath }
        guard !config.tempDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DoviRemuxerError("Temp directory must not be empty.") }
        if let audioLanguages { config.remux.audioLanguages = audioLanguages.split(separator: ",").map(String.init) }
        if let srtLanguages { config.remux.srtLanguages = srtLanguages.split(separator: ",").map(String.init) }
        if let pgsLanguages { config.remux.pgsLanguages = pgsLanguages.split(separator: ",").map(String.init) }
        var rules = BatchRules(configuration: config)
        rules.format = chosenFormat; rules.autoSubtitles = !noAutoSubtitles
        rules.sampleSeconds = try sampleSeconds.map(MediaTime.seconds)
        rules.keepChapters = !noChapters; rules.keepAttachments = !noAttachments
        if subfolder { rules.createSubfolder = true }; if noSubfolder { rules.createSubfolder = false }
        if let outputDir { rules.outputDirectory = URL(fileURLWithPath: (outputDir as NSString).expandingTildeInPath) }
        let tools = try Tools(configuration: config), console = ConsoleLog()
        try cancellable { runner in
            let urls = try Batch.inputs(inputs.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }, recursive: recursive, checkCancellation: runner.checkCancellation)
            guard !urls.isEmpty else { throw DoviRemuxerError("No supported videos found.") }
            let inspector = Inspector(tools: tools, temp: rules.tempDirectory)
            var plans: [URL: Result<RemuxPlan, Error>] = [:]
            for url in urls {
                try runner.checkCancellation()
                do {
                    let asset = try inspector.inspect(url, runner: runner, log: console.emit)
                    let subtitles = rules.autoSubtitles ? try Subtitles.discover(beside: url) : []
                    plans[url] = .success(try rules.request(for: asset, subtitles: subtitles).plan())
                } catch is CancellationError { throw CancellationError() }
                catch { plans[url] = .failure(error) }
            }
            for (url, problem) in Batch.conflicts(in: plans.values.compactMap { try? $0.get() }) { plans[url] = .failure(problem) }
            var succeeded = 0, failed = 0
            for (index, url) in urls.enumerated() {
                try runner.checkCancellation()
                do {
                    let plan = try plans[url]!.get()
                    if preview {
                        print("\(index + 1)/\(urls.count) · \(url.lastPathComponent) → \(plan.output.path)")
                        for copy in plan.subtitles { print("  SRT → \(copy.destination.path)") }
                        let identified = try plan.request.identifyForMKV(tools: tools, runner: runner, log: console.emit).plan()
                        for command in try RemuxExecution(plan: identified, tools: tools, runner: runner).commands { print("  $ " + command.shellDescription) }
                    } else { _ = try RemuxJob(tools: tools, runner: runner).run(plan.request, log: console.emit) }
                    succeeded += 1
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed += 1
                    console.emit(LogEvent(job: url.lastPathComponent, stage: "batch", level: .error, message: error.localizedDescription))
                }
            }
            print("Batch: \(succeeded) OK, \(failed) failed.")
            if failed > 0 { throw DriverExit.failure }
        }
    }
}

private func ordered(_ text: String, kind: TrackKind, tracks: [Track]) throws -> [Track] {
    let tokens = text == "none" ? [] : text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    let indexes = tokens.compactMap(Int.init)
    let candidates = tracks.filter { $0.kind == kind }
    guard indexes.count == tokens.count, Set(indexes).count == indexes.count,
          indexes.allSatisfy({ index in candidates.contains { $0.index == index } }) else { throw DoviRemuxerError("Invalid or duplicate indexes \(kind.rawValue): \(text)") }
    let selected = indexes.compactMap { index in candidates.first { $0.index == index } }.map { original in var t = original; t.selected = true; return t }
    let remaining = candidates.filter { !indexes.contains($0.index) }.map { original in var t = original; t.selected = false; return t }
    return tracks.filter { $0.kind != kind } + selected + remaining
}

private func mainInput(_ path: String) throws -> URL {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard ["mkv", "mp4", "m2ts", "ts"].contains(url.pathExtension.lowercased()) else { throw DoviRemuxerError("Supported inputs: mkv, mp4, m2ts, ts.") }
    _ = try FileStamp(url)
    return url
}

private func cancellable<T>(_ work: (ToolRunner) throws -> T) throws -> T {
    let runner = ToolRunner()
    let sources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { runner.cancel() }; source.resume(); return source
    }
    defer { for source in sources { source.cancel() } }
    do { return try work(runner) }
    catch is CancellationError { throw DriverExit(code: 130) }
}

private final class ConsoleLog: @unchecked Sendable {
    private let lock = NSLock()
    private let color = isatty(STDERR_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    func emit(_ event: LogEvent) {
        let code: String
        switch event.level {
        case .stage, .command: code = "36"; case .success: code = "32"; case .warning: code = "33"
        case .error: code = "31"; case .reused: code = "35"; case .tool: code = "90"
        }
        let line = (color ? "\u{001B}[\(code)m" : "") + event.text + (color ? "\u{001B}[0m" : "") + "\n"
        lock.withLock { FileHandle.standardError.write(Data(line.utf8)) }
    }
}


private struct DriverExit: Error {
    let code: Int32
    static let failure = DriverExit(code: 1)
}

private func runDriver() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard let operation = arguments.first else { throw DoviRemuxerError("Missing test operation") }
    let flags: Set<String> = ["preview", "recursive", "no-auto-subtitles", "subfolder", "no-subfolder", "no-chapters", "no-attachments"]
    var values: [String: [String]] = [:], inputs: [String] = [], index = 1
    while index < arguments.count {
        let argument = arguments[index]
        if argument.hasPrefix("--") {
            let key = String(argument.dropFirst(2))
            if flags.contains(key) { values[key] = ["true"] }
            else {
                index += 1
                guard index < arguments.count else { throw DoviRemuxerError("Missing test option: \(key)") }
                values[key, default: []].append(arguments[index])
            }
        } else { inputs.append(argument) }
        index += 1
    }
    var common = Common(); common.config = values["config"]?.last
    if operation == "inspect" {
        guard let input = inputs.first else { throw DoviRemuxerError("Missing input") }
        var command = Inspect(); command.common = common; command.input = input
        try command.run(); return
    }
    if operation == "remux" {
        guard let input = inputs.first else { throw DoviRemuxerError("Missing input") }
        var command = Remux(); command.common = common; command.input = input
        if let value = values["format"]?.last { command.format = value }
        if let value = values["output-dir"]?.last { command.outputDir = value }
        if let value = values["temp-dir"]?.last { command.tempDir = value }
        if let value = values["name"]?.last { command.name = value }
        if let value = values["title"]?.last { command.title = value }
        if let value = values["hevc"]?.last { command.hevc = value }
        if let value = values["audio"]?.last { command.audio = value }
        if let value = values["subtitles"]?.last { command.subtitles = value }
        command.externalSubtitles = values["subtitle"] ?? []
        command.noAutoSubtitles = values["no-auto-subtitles"] != nil
        command.subfolder = values["subfolder"] != nil
        command.noSubfolder = values["no-subfolder"] != nil
        command.noChapters = values["no-chapters"] != nil
        command.noAttachments = values["no-attachments"] != nil
        command.preview = values["preview"] != nil
        command.sampleSeconds = values["sample-seconds"]?.last
        try command.run(); return
    }
    if operation == "batch" {
        var command = BatchCommand(); command.common = common; command.inputs = inputs
        if let value = values["format"]?.last { command.format = value }
        if let value = values["output-dir"]?.last { command.outputDir = value }
        if let value = values["temp-dir"]?.last { command.tempDir = value }
        if let value = values["audio-languages"]?.last { command.audioLanguages = value }
        if let value = values["srt-languages"]?.last { command.srtLanguages = value }
        if let value = values["pgs-languages"]?.last { command.pgsLanguages = value }
        command.recursive = values["recursive"] != nil
        command.noAutoSubtitles = values["no-auto-subtitles"] != nil
        command.subfolder = values["subfolder"] != nil
        command.noSubfolder = values["no-subfolder"] != nil
        command.noChapters = values["no-chapters"] != nil
        command.noAttachments = values["no-attachments"] != nil
        command.preview = values["preview"] != nil
        command.sampleSeconds = values["sample-seconds"]?.last
        try command.run(); return
    }
    throw DoviRemuxerError("Unknown test operation")
}

do { try runDriver() }
catch let error as DriverExit { exit(error.code) }
catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
