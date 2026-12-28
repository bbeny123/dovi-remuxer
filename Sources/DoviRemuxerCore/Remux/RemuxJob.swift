import Foundation
import Darwin

public final class RemuxJob: Sendable {
    public let runner: ToolRunner
    private let tools: Tools
    private let service: RPUService?
    public init(tools: Tools, runner: ToolRunner = ToolRunner(), service: RPUService? = nil) {
        self.tools = tools; self.runner = runner; self.service = service
    }

    @discardableResult
    public func run(_ original: RemuxRequest, log: @escaping LogSink = { _ in }) throws -> RemuxPlan {
        let recovery = try RemuxRecovery(original.plan())
        return try run(original, recovery: recovery, log: log).plan
    }

    @discardableResult
    func run(_ original: RemuxRequest, recovery: RemuxRecovery, log: @escaping LogSink) throws -> (plan: RemuxPlan, files: [FileStamp]) {
        try recovery.checkInputs()
        let initialPlan = try original.plan()
        if original.options.sampleSeconds == nil {
            for source in recovery.inputs { try RemuxMux.checkContainerLength(source) }
        }
        for copy in initialPlan.subtitles { try copy.checkExistingDestination() }
        let sources = Set(original.assets.map(\.url) + original.chosen.map(\.source))
        let leases = try sources.map { try TemporarySourceLease(input: $0, root: original.options.tempDirectory, createDirectory: $0 == original.asset.url || $0 == original.chaptersSource) }
        defer { withExtendedLifetime(leases) {} }
        var request = original
        // Added HEVC has no timestamps. Start it at the first frame of the replaced video. Hybrid prepares its own timing.
        if let added = original.chosen.video, added.source.pathExtension.lowercased() == "hevc",
           original.options.videoTimestamps == nil, original.options.replacementVideoMetadata == nil,
           let replaced = original.asset.tracks.video, replaced.source != added.source {
            let timeline = try VideoTimeline.read(video: replaced, remainingTracks: original.chosen, output: initialPlan.format,
                                                  sample: original.options.sampleSeconds != nil, clipsSubtitles: initialPlan.clipsMKVSubtitles,
                                                  tools: tools, runner: runner, log: log)
            request.options.sourceOffsets[added.source.resolvingSymlinksInPath().path] = max(0, timeline.videoStart - timeline.muxOrigin)
            request.options.replacementSourceOffset = timeline.sourceOffset
        }
        var rebuildsMKVVideo = initialPlan.rebuildsMKVVideo
        if let video = initialPlan.videoNeedingMKVDVRecord, !original.assets.contains(where: { $0.url == video.source }),
           let index = request.tracks.firstIndex(where: { $0.id == video.id }) {
            // A prepared Hybrid MKV can supply its known profile without a full Track from Inspector.
            let inspected = try Inspector(tools: tools, temp: original.options.tempDirectory).inspect(video.source, runner: runner, log: log)
            if inspected.tracks.contains(where: { $0.index == video.index && $0.hasDVConfiguration }) {
                request.tracks[index].hasDVConfiguration = true
                rebuildsMKVVideo = false
            }
        }
        if initialPlan.fixesRPU || rebuildsMKVVideo {
            return try RemuxRPUJob(request: request, recovery: recovery, tools: tools, service: service, runner: runner, log: log).run()
        }
        func checkMetadata() throws {
            for stamp in Set((original.assets.flatMap(\.tracks) + original.chosen).compactMap(\.sourceStamp)) {
                if try FileStamp(stamp.url) != stamp {
                    throw DoviRemuxerError(localized("File changed since metadata was read. Reopen it: \(stamp.path)"))
                }
            }
        }
        try checkMetadata()
        if request.resolvedFormat == .mp4 {
            let inspector = Inspector(tools: tools, temp: request.options.tempDirectory)
            let outputDirectory = initialPlan.output.deletingLastPathComponent()
            for i in request.tracks.indices where request.tracks[i].selected && request.tracks[i].kind == .video && request.tracks[i].dvUncertain {
                request.tracks[i] = try inspector.confirmProfile(request.tracks[i], outputDirectory: outputDirectory, service: service, runner: runner, log: log)
            }
        }
        try checkMetadata()
        request = try request.identifyForMKV(tools: tools, runner: runner, log: log)
        let chapters = try request.prepareChapters(tools: tools, runner: runner, log: log)
        let plan = try RemuxMux.omitLateSampleAudio(from: request.plan(), tools: tools, runner: runner, log: log)
        request = plan.request
        let execution = try RemuxExecution(plan: plan, tools: tools, runner: runner, log: log)
        let inputs = execution.inputs, key = execution.signature, folder = execution.folder, partial = execution.partial
        try recovery.checkInputs()
        func checkInputs() throws {
            try recovery.checkInputs()
            guard try plan.inputFiles.map(FileStamp.init) == inputs else {
                throw DoviRemuxerError(localized("Input files changed during remux."))
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent("job.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DoviRemuxerError(localized("Cannot create job lock: \(folder.path)")) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DoviRemuxerError(localized("This job is already running.")) }
        defer { flock(fd, LOCK_UN) }
        let checkpointURL = try AppDataStorage.directory(source: request.asset.url, kind: "remux|" + folder.path, recovery: true).appendingPathComponent("state.json")
        let outputFolder = plan.output.deletingLastPathComponent()
        var checkpoint: Checkpoint
        if FileManager.default.fileExists(atPath: checkpointURL.path) {
            checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpointURL))
            guard checkpoint.signature == key else { throw DoviRemuxerError(localized("Checkpoint does not match job parameters.")) }
        } else {
            checkpoint = Checkpoint(signature: key)
            checkpoint.published = recovery.published(plan.output)
            try encoder.encode(checkpoint).write(to: checkpointURL, options: .atomic)
        }
        func save() throws { try encoder.encode(checkpoint).write(to: checkpointURL, options: .atomic) }
        let subtitleDirectory = folder.appendingPathComponent("subtitles-" + UUID().uuidString)
        func prepareSubtitles() throws -> RemuxSubtitles.Prepared {
            try RemuxSubtitles.prepare(for: plan, directory: subtitleDirectory, tools: tools, runner: runner, log: log)
        }
        func emit(_ stage: String, _ level: LogLevel, _ message: String) {
            log(LogEvent(job: plan.output.lastPathComponent, stage: stage, source: plan.output, level: level, message: message))
        }
        var needsTitleTagCleanup = false
        func validateOutput(_ url: URL, mp4WritingApplication: String? = nil) throws {
            needsTitleTagCleanup = try validate(url, plan: plan, omitting: checkpoint.omittedSubtitles ?? [],
                                                mp4WritingApplication: mp4WritingApplication, log: log)
        }
        try runner.checkCancellation()
        for warning in request.warnings { emit(LogStage.plan, .warning, warning) }
        emit(LogStage.plan, .stage, localized("Output: \(plan.output.path)"))
        emit(LogStage.plan, .stage, localized("State and logs: \(folder.path)"))
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: plan.output.path), checkpoint.published != nil || checkpoint.muxed != nil && !FileManager.default.fileExists(atPath: partial.path) {
            checkpoint.published = nil; checkpoint.muxed = nil
            checkpoint.metadataWritten = false; checkpoint.editingMetadata = false
            try save()
        }
        // A final mux is staged beside its destination to publish with a rename, without copying a large video across disks.
        if let published = checkpoint.published {
            guard (try? FileStamp(plan.output)) == published else { throw DoviRemuxerError(localized("Completed output changed or was removed: \(plan.output.path)")) }
            if checkpoint.omittedSubtitles == nil, plan.clipsMKVSubtitles {
                defer { try? FileManager.default.removeItem(at: subtitleDirectory) }
                checkpoint.omittedSubtitles = try prepareSubtitles().omitted
                try save()
            }
            try validateOutput(plan.output)
            emit(LogStage.mux, .reused, localized("Reusing completed remux."))
        } else {
            if let muxed = checkpoint.muxed {
                let current = try? FileStamp(partial)
                let sameEditedFile = checkpoint.editingMetadata && current != nil && current?.identity == muxed.identity
                if sameEditedFile || current == muxed {
                    try validateOutput(partial, mp4WritingApplication: plan.format == .mp4 ? execution.writingApplication : nil)
                    emit(LogStage.mux, .reused, localized("Resuming from the saved partial file."))
                } else if let output = try? FileStamp(plan.output), output.matchesMovedFile(muxed) {
                    // Recover a successful rename followed by interruption before the checkpoint write.
                    try validateOutput(plan.output)
                    checkpoint.published = output
                    try save()
                } else { throw DoviRemuxerError(localized("Valid mux stage output is missing; the checkpoint requires the preserved file.")) }
            } else {
                guard !FileManager.default.fileExists(atPath: plan.output.path) else { throw DoviRemuxerError(localized("File already exists: \(plan.output.path). Change the name or directory.")) }
                if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
                emit(LogStage.mux, .stage, localized("Starting \(plan.format == .mkv ? "mkvmerge" : "ffmpeg")."))
                do {
                    if let preparation = execution.preparation {
                        try prepareVideo(preparation, saved: checkpoint.prepared, job: plan.output, record: {
                            checkpoint.prepared = $0
                            checkpoint.workingFile = try WorkingFileReceipt(key: original.workingFileKey, kind: .muxMKV,
                                inputs: inputs + [execution.mux.executable, preparation.command.executable].map(FileStamp.init), toolPaths: tools.paths)
                            try save()
                        }, checkInputs: checkInputs, log: log)
                    }
                    // Only a new mux consumes these generated inputs; a saved mux can resume without them.
                    defer { try? FileManager.default.removeItem(at: subtitleDirectory) }
                    let subtitles = try prepareSubtitles()
                    let muxInputs = [chapters, execution.preparation == nil ? nil : checkpoint.prepared].compactMap { $0 } + subtitles.inputs
                    func checkMuxInputs() throws {
                        guard try muxInputs.allSatisfy({ try FileStamp($0.url) == $0 }) else {
                            throw DoviRemuxerError(localized("Input files changed during remux."))
                        }
                    }
                    try checkMuxInputs()
                    let mux = try subtitles.plan.command(to: partial, tools: tools,
                        preparedMKV: execution.preparation == nil ? nil : checkpoint.prepared.map(\.url),
                        chapters: chapters.map(\.url), writingApplication: execution.writingApplication,
                        writeColorRecord: execution.writeColorRecord,
                        mkvTimestampScale: try execution.mkvTimestampScale?.forMuxing(subtitles.plan, runner: runner))
                    try RemuxMux.run(mux, tools: tools, runner: runner, job: plan.output, stage: LogStage.mux, source: plan.output, log: log)
                    try runner.checkCancellation()
                    try checkMuxInputs()
                    try checkInputs()
                    if let video = plan.videoNeedingMP4DVRecord {
                        try MP4DolbyVision.restore(in: partial, using: video, directory: folder, tools: tools, runner: runner, log: log)
                        try checkInputs()
                    }
                    if plan.format == .mp4, plan.restoresMP4DV || request.options.replacementVideoMetadata != nil,
                       let compatibility = plan.expectedDVCompatibilityID {
                        try MP4DolbyVision.preserveCompatibility(compatibility, in: partial)
                    }
                    checkpoint.omittedSubtitles = subtitles.omitted
                    try validateOutput(partial, mp4WritingApplication: plan.format == .mp4 ? execution.writingApplication : nil)
                    checkpoint.muxed = try FileStamp(partial)
                    try save()
                } catch {
                    try? FileManager.default.removeItem(at: partial)
                    emit(LogStage.mux, error is CancellationError ? .warning : .error, error is CancellationError ? localized("Cancelled. Incomplete remux removed.") : error.localizedDescription)
                    throw error
                }
            }
            if checkpoint.published == nil {
                if plan.format == .mkv, !checkpoint.metadataWritten {
                    // Preserve the actual muxer, even if tools were upgraded before a retry.
                    let existing = try writingApplication(partial, log: log)
                    let prefix = ApplicationIdentity.writingApplication + " + "
                    let label = existing.hasPrefix(prefix) ? existing : prefix + existing
                    var arguments = [partial.path, "--edit", "info", "--set", "writing-application=" + label]
                    if plan.setsTitleAfterMux { arguments += ["--set", "title=" + plan.request.options.title] }
                    if let duration = execution.mkvDefaultDuration {
                        arguments += ["--edit", "track:v1"] + duration.editArguments
                    }
                    let tagFile = folder.appendingPathComponent("tags-" + UUID().uuidString + ".xml")
                    defer { try? FileManager.default.removeItem(at: tagFile) }
                    if needsTitleTagCleanup {
                        if let extractor = tools.paths["mkvextract"] {
                            if let tags = try RemuxMKVMetadata.titleTags(partial, title: plan.request.options.title,
                                                                        extractor: extractor, runner: runner, log: log) {
                                try tags.write(to: tagFile, options: .atomic)
                                arguments += ["--tags", "all:" + tagFile.path]
                            }
                        } else {
                            emit(localized("Writing application"), .warning, localized("mkvextract is unavailable; an original MKV title tag may still be present."))
                        }
                    }
                    let edit = ToolCommand(tools["mkvpropedit"], arguments, allowedExitCodes: [0, 1])
                    // Persist intent before an in-place edit: cancellation may change the file stamp.
                    // A retry validates and edits this same completed mux instead of remuxing it.
                    checkpoint.editingMetadata = true
                    try save()
                    _ = try runner.run(edit, job: plan.output.lastPathComponent, stage: localized("Writing application"), source: plan.output, log: log)
                    let expectedTitle = plan.setsTitleAfterMux ? plan.request.options.title : nil
                    guard try writingApplication(partial, edited: true, expectedTitle: expectedTitle,
                                                 defaultDuration: execution.mkvDefaultDuration, log: log) == label else {
                        throw DoviRemuxerError(localized("Output did not preserve the writing application."))
                    }
                    checkpoint.muxed = try FileStamp(partial)
                    checkpoint.metadataWritten = true; checkpoint.editingMetadata = false
                    try save()
                }
                try runner.checkCancellation()
                try checkInputs()
                guard let muxed = checkpoint.muxed else { throw DoviRemuxerError(localized("Cannot verify remux output.")) }
                try recovery.record(muxed, destination: plan.output)
                try FileManager.default.moveItem(at: partial, to: plan.output)
                let published = try FileStamp(plan.output)
                guard published.matchesMovedFile(muxed) else {
                    throw DoviRemuxerError(localized("Completed output changed or was removed: \(plan.output.path)"))
                }
                checkpoint.published = published
                try save()
            }
            emit(LogStage.mux, .success, localized("Remux completed and verified."))
        }
        try checkInputs()
        guard let published = checkpoint.published, (try? FileStamp(plan.output)) == published else {
            throw DoviRemuxerError(localized("Completed output changed or was removed: \(plan.output.path)"))
        }
        if let saved = checkpoint.prepared {
            let prepared = saved.url
            if (try? FileStamp(prepared)) == saved { try FileManager.default.removeItem(at: prepared) }
            checkpoint.prepared = nil
            try save()
            emit("HEVC", .success, localized("Intermediate video removed after committing the mux."))
        }
        for copy in plan.subtitles {
            try runner.checkCancellation()
            try checkInputs()
            let path = copy.destination.path
            if let saved = checkpoint.copies[path] {
                if FileManager.default.fileExists(atPath: path) {
                    guard (try? FileStamp(copy.destination)) == saved else { throw DoviRemuxerError(localized("Subtitle copy changed: \(path)")) }
                    emit(LogStage.subtitleCopies, .reused, copy.destination.lastPathComponent)
                    continue
                }
            }
            if FileManager.default.fileExists(atPath: path) {
                guard try copy.data() == Data(contentsOf: copy.destination) else { throw DoviRemuxerError(localized("Subtitle copy would overwrite an existing file: \(path)")) }
            } else {
                let staging = partial.deletingPathExtension().appendingPathExtension("srt")
                defer { try? FileManager.default.removeItem(at: staging) }
                if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
                try copy.data().write(to: staging, options: .atomic)
                try runner.checkCancellation()
                try checkInputs()
                Subtitles.recordRemuxCopy(try FileStamp(staging), for: request.asset.url)
                try FileManager.default.moveItem(at: staging, to: copy.destination)
            }
            checkpoint.copies[path] = try FileStamp(copy.destination)
            try save()
            emit(LogStage.subtitleCopies, .success, localized("Copy: \(copy.destination.lastPathComponent)"))
        }
        emit(localized("Job"), .success, localized("Ready: \(plan.output.path)"))
        try checkInputs()
        let files = [published] + plan.subtitles.compactMap { checkpoint.copies[$0.destination.path] }
        guard try files.allSatisfy({ try FileStamp($0.url) == $0 }) else {
            throw DoviRemuxerError(localized("Completed output changed or was removed: \(plan.output.path)"))
        }
        return (plan, files)
    }

    private func prepareVideo(_ preparation: RemuxExecution.Preparation, saved: FileStamp?, job: URL,
                              record: (FileStamp) throws -> Void, checkInputs: () throws -> Void, log: @escaping LogSink) throws {
        let manager = FileManager.default, destination = preparation.output, staging = preparation.staging
        let destinationPath = destination.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(destination.lastPathComponent).path
        let stagingPath = staging.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(staging.lastPathComponent).path
        let current = try? FileStamp(destination)
        let destinationExists = (try? manager.attributesOfItem(atPath: destination.path)) != nil
        let stagingExists = (try? manager.attributesOfItem(atPath: staging.path)) != nil
        func reused() { log(LogEvent(job: job.lastPathComponent, stage: "HEVC", source: job, level: .reused, message: localized("Video with timestamps and DV configuration preserved."))) }
        func conflict(_ url: URL) -> DoviRemuxerError { DoviRemuxerError(localized("Working file exists without a matching checkpoint: ") + url.path) }
        if let saved, current == saved { reused(); return }
        // A staging stamp is a durable publication receipt, written before the rename.
        let pending = saved?.path == stagingPath ? saved : nil
        if let pending, let current, !stagingExists, current.path == destinationPath,
           pending.identity != nil, current.matchesMovedFile(pending) {
            try runner.checkCancellation(); try checkInputs()
            try record(current); reused(); return
        }
        if destinationExists {
            // App data cleanup removes the checkpoint but keeps this file, which can be made again.
            guard saved == nil, TemporaryStorage.workingOwner(containing: destination) != nil else { throw conflict(destination) }
            try manager.removeItem(at: destination)
        }
        let resuming = pending != nil && stagingExists
        let staged: FileStamp
        if let pending, stagingExists {
            guard (try? FileStamp(staging)) == pending else { throw conflict(staging) }
            staged = pending
        } else {
            var recorded = false
            var produced: FileStamp?
            defer {
                if !recorded, produced == nil || produced?.path == stagingPath && (try? FileStamp(staging)) == produced {
                    try? manager.removeItem(at: staging)
                }
            }
            if stagingExists { try manager.removeItem(at: staging) }
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            log(LogEvent(job: job.lastPathComponent, stage: "HEVC", source: job, level: .stage,
                         message: localized("Preparing HEVC in MKV with timestamps and DV configuration.")))
            try RemuxMux.run(preparation.command, tools: tools, runner: runner, job: job, stage: "HEVC", source: job, log: log)
            staged = try FileStamp(staging)
            produced = staged
            guard staged.path == stagingPath else { throw conflict(staging) }
            try validatePreparedVideo(staging, expected: preparation.video, job: job, log: log)
            try runner.checkCancellation(); try checkInputs()
            guard try FileStamp(staging) == staged else { throw conflict(staging) }
            try record(staged); recorded = true
        }
        try runner.checkCancellation(); try checkInputs()
        guard try FileStamp(staging) == staged else { throw conflict(staging) }
        try manager.moveItem(at: staging, to: destination)
        let published = try FileStamp(destination)
        guard published.path == destinationPath, published.matchesMovedFile(staged) else { throw conflict(destination) }
        try record(published)
        if resuming { reused() }
    }

    private func validate(_ url: URL, plan: RemuxPlan, omitting omitted: [String], mp4WritingApplication: String?, log: @escaping LogSink) throws -> Bool {
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path]), job: plan.output.lastPathComponent, stage: localized("Validation"), source: plan.output, capture: true, log: log)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let streams = json["streams"] as? [[String: Any]] else { throw DoviRemuxerError(localized("Cannot verify remux output.")) }
        let relevant = streams.filter { stream in
            let disposition = stream["disposition"] as? [String: Int]
            return disposition?["attached_pic"] != 1 && ["video", "audio", "subtitle"].contains(stream["codec_type"] as? String ?? "")
        }
        let expectedTracks = plan.request.chosen.filter { !omitted.contains($0.id) }
        guard relevant.count == expectedTracks.count else { throw DoviRemuxerError(localized("Output track count differs from the selection.")) }
        for (stream, expected) in zip(relevant, expectedTracks) {
            let kind = expected.kind == .subtitles ? "subtitle" : expected.kind.rawValue
            var codec = expected.codec
            if expected.kind == .subtitles {
                if plan.format == .mp4 { codec = "mov_text" }
                else if codec == "mov_text" || codec == "dvb_teletext" { codec = "subrip" }
            }
            let actual = stream["codec_name"] as? String
            // mkvmerge unwraps Blu-ray PCM and broadcast AAC without changing the audio.
            if plan.format == .mkv, codec == "pcm_bluray" && actual?.hasPrefix("pcm_s") == true || codec == "aac_latm" && actual == "aac" { codec = actual! }
            guard stream["codec_type"] as? String == kind, actual == codec else { throw DoviRemuxerError(localized("Invalid output track type, codec or order.")) }
            if let profile = expected.dvProfile {
                let sides = stream["side_data_list"] as? [[String: Any]] ?? []
                guard let record = sides.first(where: { $0["dv_profile"] as? Int == profile }) else {
                    throw DoviRemuxerError(localized("Output did not preserve Dolby Vision profile \(profile)."))
                }
                if let compatibility = plan.expectedDVCompatibilityID,
                   record["dv_bl_signal_compatibility_id"] as? Int != compatibility {
                    throw DoviRemuxerError(localized("Output did not preserve Dolby Vision base layer compatibility."))
                }
            }
        }
        let format = json["format"] as? [String: Any] ?? [:], tags = format["tags"] as? [String: String] ?? [:]
        if let mp4WritingApplication, tags["encoder"] != mp4WritingApplication {
            throw DoviRemuxerError(localized("Output did not preserve the writing application."))
        }
        let mkvTitle = try plan.format == .mkv ? RemuxMKVMetadata.properties(url, tools: tools, runner: runner, log: log)["title"] as? String : nil
        let title = plan.format == .mkv ? mkvTitle : tags["title"]
        guard (title ?? "") == plan.request.options.title || plan.setsTitleAfterMux && title == nil else { throw DoviRemuxerError(localized("Output did not preserve the title.")) }
        guard try FileStamp(url).size > 0 else { throw DoviRemuxerError(localized("Empty remux output.")) }
        guard plan.format == .mkv else { return false }
        let staleGlobalTitle = tags.contains { key, value in
            key.split(separator: "-").first?.uppercased() == "TITLE" && value != plan.request.options.title
        }
        return staleGlobalTitle || zip(relevant, expectedTracks).contains { stream, track in
            let tags = stream["tags"] as? [String: String] ?? [:]
            // ffprobe exposes TrackName as lowercase title and the Matroska tag in its own case.
            return tags.contains { key, value in key.uppercased() == "TITLE" && (key != "title" || value != track.title) }
        }
    }
    private func writingApplication(_ url: URL, edited: Bool = false, expectedTitle: String? = nil,
                                    defaultDuration: RemuxMKVMetadata.DefaultDuration? = nil, log: @escaping LogSink) throws -> String {
        let document = try RemuxMKVMetadata.identify(url, edited: edited, tools: tools, runner: runner, log: log)
        if let defaultDuration {
            guard let video = RemuxMKVMetadata.videoTracks(document).first?["properties"] as? [String: Any],
                  (video["default_duration"] as? Int64) == defaultDuration.nanoseconds else {
                throw DoviRemuxerError(localized("Output did not preserve the Matroska default frame duration."))
            }
        }
        let properties = try RemuxMKVMetadata.properties(document)
        if let expectedTitle, properties["title"] as? String != expectedTitle {
            throw DoviRemuxerError(localized("Output did not preserve the title."))
        }
        guard let value = properties["writing_application"] as? String, !value.isEmpty else {
            throw DoviRemuxerError(localized("Cannot read the writing application."))
        }
        return value
    }
    private func validatePreparedVideo(_ url: URL, expected: Track, job: URL, log: @escaping LogSink) throws {
        let data = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-show_streams", "-of", "json", url.path]), job: job.lastPathComponent, stage: "HEVC", source: job, capture: true, log: log)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]], streams.count == 1,
              streams[0]["codec_type"] as? String == "video", streams[0]["codec_name"] as? String == expected.codec else {
            throw DoviRemuxerError(localized("Invalid prepared MKV track type, codec or order."))
        }
        if let profile = expected.dvProfile {
            let sides = streams[0]["side_data_list"] as? [[String: Any]] ?? []
            guard sides.contains(where: { $0["dv_profile"] as? Int == profile }) else {
                throw DoviRemuxerError(localized("Prepared HEVC did not preserve DV configuration \(profile)."))
            }
        }
    }
}

extension RemuxJob {
    static func cachedWorkingFile(source: URL, folder: URL, key: String, tools: Tools) -> FileStamp? {
        guard let directory = try? AppDataStorage.directory(source: source, kind: "remux|" + folder.path, recovery: true, create: false),
              let data = try? Data(contentsOf: directory.appendingPathComponent("state.json")),
              let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data),
              let file = checkpoint.prepared, let receipt = checkpoint.workingFile,
              receipt.matches(key, files: [file], toolPaths: tools.paths) else { return nil }
        return file
    }
}

private struct Checkpoint: Codable {
    let signature: String
    var muxed: FileStamp?
    var editingMetadata = false
    var metadataWritten = false
    var published: FileStamp?
    var prepared: FileStamp?
    var workingFile: WorkingFileReceipt?
    var omittedSubtitles: [String]?
    var copies: [String: FileStamp] = [:]
}
