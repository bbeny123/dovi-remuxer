import Foundation

// Resolves paths and initial commands for preview and execution, without creating any files.
public struct RemuxExecution: Sendable {
    public let inputs: [FileStamp]
    public let signature: String
    public let folder: URL
    public let partial: URL
    public struct Preparation: Sendable {
        let video: Track
        public let output: URL
        public let staging: URL
        let command: ToolCommand
    }

    public let preparation: Preparation?
    public let mux: ToolCommand
    public let writingApplication: String?
    let writeColorRecord: Bool
    let mkvDefaultDuration: RemuxMKVMetadata.DefaultDuration?
    let mkvTimestampScale: RemuxMKVMetadata.TimestampScale?
    /// The commands as the user sees them: with final paths and without application tagging.
    public let commands: [ToolCommand]

    public init(plan: RemuxPlan, tools: Tools, runner: ToolRunner = ToolRunner(timeout: 10), log: @escaping LogSink = { _ in }) throws {
        let inputs = try plan.inputFiles.map(FileStamp.init)
        let video = plan.rawVideoForMP4
        let label = try plan.format == .mp4 ? tools.writingApplications.label(tools["ffmpeg"], runner: runner) : nil
        let selectedVideo = plan.request.chosen.first
        let writeColorRecord = try plan.format == .mp4 && selectedVideo?.writesMP4ColorRecord(tools: tools, runner: runner, log: log) == true
        let mkvDefaultDuration = try RemuxMKVMetadata.outputDefaultDuration(plan, video: selectedVideo, tools: tools, runner: runner, log: log)
        let mkvTimestampScale = try RemuxMKVMetadata.timestampScale(plan, tools: tools, runner: runner, log: log)
        let command = try plan.command(to: URL(fileURLWithPath: "/REMUX_OUTPUT"), tools: tools, writingApplication: label,
                                       writeColorRecord: writeColorRecord, mkvTimestampScale: mkvTimestampScale?.value)
        struct Signature: Encodable {
            let version = 6
            let application = ApplicationIdentity.writingApplication
            let inputs: [FileStamp]
            let executable: String
            let arguments: [String]
            let output: String
            let copies: [String]
            let restoresMP4DV: Bool
            let clipsTextSample: Bool?
            let dvBLCompatibilityID: Int?
            let mkvDefaultDuration: Int64?
            let clearsMKVDefaultDuration: Bool?
            let mkvSampleTimestampGrid: Int?
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = Signature(inputs: inputs, executable: command.executable.path, arguments: command.arguments,
                             output: plan.output.path, copies: plan.subtitles.map { $0.destination.path },
                             restoresMP4DV: plan.restoresMP4DV,
                             clipsTextSample: plan.clipsMKVSubtitles ? true : nil,
                             dvBLCompatibilityID: plan.expectedDVCompatibilityID,
                             mkvDefaultDuration: mkvDefaultDuration?.nanoseconds,
                             clearsMKVDefaultDuration: mkvDefaultDuration.map { $0.nanoseconds == nil } == true ? true : nil,
                             mkvSampleTimestampGrid: mkvTimestampScale?.sampleGrid)
        let signature = FileStamp.hash(String(decoding: try encoder.encode(data), as: UTF8.self))
        let shortKey = String(signature.prefix(16))
        let folder = try TemporaryStorage.operationDirectory(plan.request.asset.url, kind: "remux-" + shortKey, root: plan.request.options.tempDirectory)
        let partial = plan.output.deletingLastPathComponent().appendingPathComponent(".dovi_remuxer-\(shortKey).partial.\(plan.format.rawValue)")
        if let video {
            let store = try WorkingFileStore(source: video.source, output: plan.output.deletingLastPathComponent(), temp: plan.request.options.tempDirectory, options: plan.request.options.workingFiles)
            let output = try store.path(.muxMKV, recipe: signature)
            let staging = output.deletingLastPathComponent().appendingPathComponent(".dovi_remuxer-" + shortKey + ".partial.mkv")
            let rate = try plan.rawFrameRate(video)
            var args = ["-o", staging.path, "--default-duration", "0:\(rate)fps"]
            if let seconds = plan.request.options.sampleSeconds { args += ["--split", "parts:00:00:00-" + (try MediaTime.timestamp(seconds))] }
            args.append("=" + video.source.path)
            preparation = Preparation(video: video, output: output, staging: staging, command: RemuxMux.matroska(tools, args))
        } else { preparation = nil }
        mux = try plan.command(to: partial, tools: tools, preparedMKV: preparation?.output, writingApplication: label,
                               writeColorRecord: writeColorRecord, mkvTimestampScale: mkvTimestampScale?.value)
        writingApplication = label
        self.writeColorRecord = writeColorRecord
        self.mkvDefaultDuration = mkvDefaultDuration
        self.mkvTimestampScale = mkvTimestampScale
        let finalPaths = [partial.path: plan.output.path, preparation?.staging.path ?? "": preparation?.output.path ?? ""]
        commands = [preparation?.command, mux].compactMap { $0 }.map { command in
            ToolCommand(command.executable, command.arguments.map { finalPaths[$0] ?? $0 })
        }
        self.inputs = inputs; self.signature = signature; self.folder = folder; self.partial = partial
    }
}
