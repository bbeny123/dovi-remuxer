import Foundation

/// An immutable queue entry. The operation owns its checkpoints; the queue owns scheduling and cancellation.
public struct JobTask: Sendable {
    package let duration: Double?
    public let kind: String
    public let input: URL
    public let sources: [URL]
    public let outputs: [URL]
    public let temp: URL
    public let commands: [String]
    public let remux: RemuxPlan?
    package let remuxDraft: RemuxRequest?
    package let export: ExportPlan?
    public let error: String?
    public let run: @Sendable (ToolRunner, @escaping LogSink) throws -> [URL]

    public init(kind: String, input: URL, sources: [URL], outputs: [URL], temp: URL,
                duration: Double? = nil, commands: [String] = [], export: ExportPlan? = nil,
                acceptingChanges: @escaping @Sendable (FileStamp, FileStamp) -> Bool = { _, _ in false },
                operation: @escaping @Sendable (ToolRunner, @escaping LogSink) throws -> [URL]) throws {
        let stamps = try Array(Set(sources + [input])).map(FileStamp.init)
        self.duration = duration ?? export?.asset?.duration
        self.kind = kind; self.input = input; self.sources = sources; self.outputs = outputs
        self.temp = temp; self.commands = commands; self.export = export; remux = nil; remuxDraft = nil; error = nil
        run = { runner, log in
            let leases = try stamps.map { try TemporarySourceLease(input: URL(fileURLWithPath: $0.path), root: temp, createDirectory: false) }
            defer { withExtendedLifetime(leases) {} }
            try Self.validate(stamps, acceptingChanges: acceptingChanges)
            return try operation(runner, log)
        }
    }
    public init(input: URL, plan: Result<RemuxPlan, Error>, tools: Tools, temp: URL, service: RPUService? = nil, draft: RemuxRequest? = nil) {
        kind = "Remux"; self.input = input; export = nil
        remuxDraft = draft ?? (try? plan.get().request)
        duration = remuxDraft?.asset.duration
        let resolved = plan.flatMap { value in Result {
            let needsIDs = value.format == .mkv && (value.request.chosen.contains { $0.mkvID == nil }
                || value.request.asset.attachments.contains { $0.selected && $0.mkvID == nil })
            // Some commands depend on metadata or files prepared by the running job.
            let needsMP4Metadata = value.format == .mp4 && (tools.writingApplications.cached(tools["ffmpeg"]) == nil
                || value.request.chosen.first?.limitedRangeVideoIndex != nil)
            let needsPreparation = needsIDs || needsMP4Metadata || value.fixesRPU || value.restoresMKVDV || value.clipsMKVSubtitles
            let commands = try needsPreparation ? [] : RemuxExecution(plan: value, tools: tools).commands.map(\.shellDescription)
            return (value, try value.inputFiles.map(FileStamp.init), commands)
        } }
        switch resolved {
        case .success(let (value, inputs, preview)):
            sources = value.inputFiles; outputs = value.outputFiles
            self.temp = value.request.options.tempDirectory
            commands = preview
            remux = value; error = nil
            run = { runner, log in
                try Self.validate(inputs)
                let result = try RemuxJob(tools: tools, runner: runner, service: service).run(value.request, log: log)
                return result.outputFiles
            }
        case .failure(let failure):
            let message = failure.localizedDescription
            sources = [input]; outputs = []; self.temp = temp; commands = []; remux = nil; error = message
            run = { _, _ in throw DoviRemuxerError(message) }
        }
    }
    private static func validate(_ stamps: [FileStamp], acceptingChanges: (FileStamp, FileStamp) -> Bool = { _, _ in false }) throws {
        guard try stamps.allSatisfy({ stamp in
            let current = try FileStamp(URL(fileURLWithPath: stamp.path))
            return current == stamp || acceptingChanges(stamp, current)
        }) else {
            throw DoviRemuxerError(localized("Input files changed since the job was added. Reload them and add a new job."))
        }
    }
}
