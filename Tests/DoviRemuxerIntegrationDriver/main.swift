// Internal driver for real-tool integration checks; not a supported application CLI.
import Foundation
import DoviRemuxerCore

private struct Arguments {
    let operation: String, input: URL
    private var values: [String: String] = [:]

    init(_ arguments: [String]) throws {
        guard arguments.count > 1 else { throw DoviRemuxerError("Missing test operation or input") }
        operation = arguments[0]; input = try mainInput(arguments[1])
        let flags: Set<String> = ["preview", "no-auto-subtitles", "subfolder", "no-chapters", "no-attachments"]
        var rest = arguments.dropFirst(2)
        while let argument = rest.popFirst() {
            let key = String(argument.dropFirst(2))
            guard argument.hasPrefix("--"), let value = flags.contains(key) ? "true" : rest.popFirst() else {
                throw DoviRemuxerError("Invalid test option: \(argument)")
            }
            values[key] = value
        }
    }
    subscript(_ key: String) -> String? { values[key] }
    func has(_ flag: String) -> Bool { values[flag] != nil }
}

private func mainInput(_ path: String) throws -> URL {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard ["mkv", "mp4", "m2ts", "ts"].contains(url.pathExtension.lowercased()) else { throw DoviRemuxerError("Supported inputs: mkv, mp4, m2ts, ts.") }
    _ = try FileStamp(url)
    return url
}

private func configuration(_ arguments: Arguments) throws -> Configuration {
    guard let path = arguments["config"], FileManager.default.fileExists(atPath: path) else { throw DoviRemuxerError("Missing test configuration") }
    let configuration = try Configuration.load(from: URL(fileURLWithPath: path))
    try AppDataStorage.configure(configuration.storage.appDataDirectories)
    return configuration
}

private func selected(_ tracks: [Track], _ config: Configuration) -> [Track] {
    let remux = config.remux
    return TrackSelection.apply(to: tracks, audioLanguages: remux.audioLanguages, srtLanguages: remux.srtLanguages, pgsLanguages: remux.pgsLanguages,
                                audioAllLanguages: remux.audioAllLanguages, srtAllLanguages: remux.srtAllLanguages, pgsAllLanguages: remux.pgsAllLanguages,
                                skipCommentary: config.skipCommentary)
}

private func ordered(_ text: String, kind: TrackKind, tracks: [Track]) throws -> [Track] {
    let indexes = text == "none" ? [] : text.split(separator: ",").compactMap { Int($0) }
    var candidates = tracks.filter { $0.kind == kind }
    for i in candidates.indices { candidates[i].selected = indexes.contains(candidates[i].index) }
    let chosen = indexes.compactMap { index in candidates.first { $0.index == index } }
    guard chosen.count == indexes.count else { throw DoviRemuxerError("Missing \(kind.rawValue) track: \(text)") }
    return tracks.filter { $0.kind != kind } + chosen + candidates.filter { !$0.selected }
}

private let log: LogSink = { FileHandle.standardError.write(Data(($0.text + "\n").utf8)) }

private func inspect(_ arguments: Arguments, runner: ToolRunner) throws {
    let config = try configuration(arguments), tools = try Tools(configuration: config)
    let asset = try Inspector(tools: tools, temp: config.tempURL).inspect(arguments.input, runner: runner, log: log)
    for track in asset.tracks {
        print("\(track.kind.rawValue) #\(track.index) · \(track.displayName)\(track.dvProfile.map { " · DV \($0)" } ?? "")")
    }
}

private func remux(_ arguments: Arguments, runner: ToolRunner) throws {
    let config = try configuration(arguments), tools = try Tools(configuration: config)
    let inspector = Inspector(tools: tools, temp: config.tempURL)
    var asset = try inspector.inspect(arguments.input, runner: runner, log: log)
    if arguments.has("no-attachments") { asset.attachments = [] }
    var tracks = selected(asset.tracks, config)
    if let audio = arguments["audio"] { tracks = try ordered(audio, kind: .audio, tracks: tracks) }
    if let subtitles = arguments["subtitles"] { tracks = try ordered(subtitles, kind: .subtitles, tracks: tracks) }
    if !arguments.has("no-auto-subtitles") { tracks += try Subtitles.discover(beside: arguments.input) }
    if let hevc = arguments["hevc"] {
        let replacement = try inspector.inspect(URL(fileURLWithPath: hevc).resolvingSymlinksInPath(), runner: runner, log: log)
        guard var video = replacement.tracks.first(where: { $0.kind == .video && $0.codec == "hevc" }) else { throw DoviRemuxerError("No HEVC video found.") }
        for i in tracks.indices where tracks[i].kind == .video { tracks[i].selected = false }
        video.selected = true; tracks.append(video)
    }
    var options = RemuxOptions(input: arguments.input, configuration: config)
    guard let format = OutputFormat(rawValue: arguments["format"] ?? "auto") else { throw DoviRemuxerError("--format: auto, mkv or mp4") }
    options.format = format; options.keepChapters = !arguments.has("no-chapters")
    options.sampleSeconds = try arguments["sample-seconds"].map(MediaTime.seconds)
    if arguments.has("subfolder") { options.createSubfolder = true }
    if let folder = arguments["output-dir"] { options.outputDirectory = URL(fileURLWithPath: folder) }
    if let name = arguments["name"] { options.filename = name }
    if let title = arguments["title"] { options.title = title }
    let request = try RemuxRequest(asset: asset, tracks: tracks, options: options).plan().request.identifyForMKV(tools: tools, runner: runner, log: log)
    guard arguments.has("preview") else { try RemuxJob(tools: tools, runner: runner).run(request, log: log); return }
    let plan = try request.plan()
    print(plan.output.path)
    for command in try RemuxExecution(plan: plan, tools: tools, runner: runner).commands { print("  $ " + command.shellDescription) }
}

private let runner = ToolRunner()
private let interruption = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
signal(SIGINT, SIG_IGN)
interruption.setEventHandler { @Sendable [runner] in runner.cancel() }
interruption.resume()
do {
    let arguments = try Arguments(Array(CommandLine.arguments.dropFirst()))
    switch arguments.operation {
    case "inspect": try inspect(arguments, runner: runner)
    case "remux": try remux(arguments, runner: runner)
    default: throw DoviRemuxerError("Unknown test operation")
    }
} catch is CancellationError { exit(130) }
catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
