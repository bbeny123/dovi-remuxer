import Foundation

public struct WatcherOptions: Codable, Equatable, Sendable {
    public var interval = 5.0
    public var sample = 2.0
    public var timeout = 5.0
    public var minutes = 5.0
    public var cm40Threshold = 2
    public var alwaysIncludeSubfolders = true
    public init() {}
    enum CodingKeys: String, CodingKey {
        case interval, sample, timeout, minutes
        case cm40Threshold = "cm40_threshold"
        case alwaysIncludeSubfolders = "always_include_subfolders"
    }
    public init(from decoder: Decoder) throws {
        self.init(); let c = try decoder.container(keyedBy: CodingKeys.self)
        interval = try c.decodeIfPresent(Double.self, forKey: .interval) ?? interval
        sample = try c.decodeIfPresent(Double.self, forKey: .sample) ?? sample
        timeout = try c.decodeIfPresent(Double.self, forKey: .timeout) ?? timeout
        minutes = try c.decodeIfPresent(Double.self, forKey: .minutes) ?? minutes
        cm40Threshold = try c.decodeIfPresent(Int.self, forKey: .cm40Threshold) ?? cm40Threshold
        alwaysIncludeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .alwaysIncludeSubfolders) ?? alwaysIncludeSubfolders
    }
    public func validate() throws {
        guard interval.isFinite, (0.05...3600).contains(interval), sample.isFinite, (0.01...30).contains(sample),
              timeout.isFinite, (0.05...300).contains(timeout), minutes.isFinite, (0.001...1440).contains(minutes) else {
            throw DoviRemuxerError(localized("Invalid Watcher timing: interval 0.05–3600 s, sample 0.01–30 s, timeout 0.05–300 s, limit 0.001–1440 min."))
        }
        guard cm40Threshold >= 0 else { throw DoviRemuxerError(localized("CM 4.0 threshold must be zero or greater")) }
    }
}

public struct CMStatistics: Sendable, Equatable {
    public let cm29: Int
    public let cm40: Int
    public init(summary: RPUSummary) throws {
        let lines = summary.text.components(separatedBy: .newlines)
        let version = lines.first { $0.hasPrefix("DM version:") } ?? ""
        if let line = lines.first(where: { $0.hasPrefix("v4.0 count:") }) {
            guard let count = Int(line.dropFirst("v4.0 count:".count).trimmingCharacters(in: .whitespaces)),
                  (0...summary.frames).contains(count) else { throw DoviRemuxerError(localized("Invalid CM counts in the RPU summary")) }
            cm40 = count
        } else if version.contains("(CM v4.0)") { cm40 = summary.frames }
        else if version.contains("(CM v2.9)") { cm40 = 0 }
        else { throw DoviRemuxerError(localized("Missing CM counts in the RPU summary")) }
        // The summary's v2.9 count also includes CM4 frames with compatibility metadata.
        cm29 = summary.frames - cm40
    }
    public var frames: Int { cm29 + cm40 }
    public func label(threshold: Int) -> String {
        if cm40 == 0 { return "CM 2.9" }
        if cm29 == 0 { return "CM 4.0" }
        if cm40 <= threshold { return "CM 2.9" }
        return localized("Mixed")
    }
    public var details: String { "CM 2.9: \(cm29) · CM 4.0: \(cm40)" }
}

public struct WatcherResult: Sendable {
    public let stamp: FileStamp
    public let summary: RPUSummary?
    public let cm: CMStatistics?
    public let videoFrames: Int
    public let sampleLengthReached: Bool
    public var complete: Bool { sampleLengthReached && (cm.map { $0.frames >= videoFrames } ?? true) }
}

public enum Watcher {
    public static let extensions = Batch.inputExtensions.union(["hevc"])
    public static func scan(_ folder: URL, runner: ToolRunner, maxLevels: Int = 3, log: @escaping LogSink = { _ in }) throws -> [FileStamp] {
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw DoviRemuxerError(localized("Watcher requires a folder.")) }
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
            log(LogEvent(job: url.lastPathComponent, stage: localized("Watcher scan"), source: url, level: .warning, message: error.localizedDescription)); return true
        }) else { throw DoviRemuxerError(localized("Cannot scan Watcher folder.")) }
        var result: [String: FileStamp] = [:]
        while let file = files.nextObject() as? URL {
            if files.level >= max(1, maxLevels) { files.skipDescendants() }
            try runner.checkCancellation()
            guard extensions.contains(file.pathExtension.lowercased()), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            do { let stamp = try FileStamp(file); result[stamp.path] = stamp }
            catch { log(LogEvent(job: file.lastPathComponent, stage: localized("Watcher scan"), source: file, level: .warning, message: error.localizedDescription)) }
        }
        return result.values.sorted { $0.path < $1.path }
    }
    // A validated prefix remains useful while the same download grows. Replacement/shrink invalidates it.
    public static func retains(_ previous: FileStamp, after current: FileStamp) -> Bool {
        previous.path == current.path && previous.identity != nil && previous.identity == current.identity && current.size >= previous.size
    }
    package static func mediaInfo(for sample: FileStamp, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> String {
        try runner.checkCancellation()
        let source = URL(fileURLWithPath: sample.path)
        let lease = try WorkingSourceLock.protecting(source)
        defer { withExtendedLifetime(lease) {} }
        let before = try FileStamp(source)
        guard retains(sample, after: before) else { throw DoviRemuxerError(localized("Source was replaced during analysis.")) }
        let query = MediaMetadataCache.Query.mediaInfoText
        let data = try tools.metadata.cached(before, query: query) ?? query.run(source, tools: tools, runner: runner, log: log)
        let after = try FileStamp(source)
        guard retains(before, after: after) else { throw DoviRemuxerError(localized("Source was replaced during analysis.")) }
        try runner.checkCancellation()
        if before == after { tools.metadata.remember(data, stamp: before, query: query) }
        return String(decoding: data, as: UTF8.self)
    }
    public static func probe(_ source: URL, options: WatcherOptions, temp: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> WatcherResult {
        try options.validate()
        let before = try FileStamp(source), manager = FileManager.default
        let lease = try TemporarySourceLease(input: source, root: temp)
        defer { withExtendedLifetime(lease) {} }
        let folder = lease.folder.appendingPathComponent("watcher-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let readsLayers = DualTrackDV7.canBeSignalled(in: source)
        let sideData = ":" + DualTrackDV7.mp4SideDataEntries
        let entries = "stream=index,codec_type,codec_name,avg_frame_rate,r_frame_rate,color_transfer,color_primaries" + sideData
            + (readsLayers ? ":" + DualTrackDV7.probeEntries : "")
        let metadata = try runner.run(ToolCommand(tools["ffprobe"], ["-v", "error", "-analyzeduration", "2000000", "-select_streams", readsLayers ? "V" : "V:0", "-show_entries", entries, "-of", "json", source.path]), job: source.lastPathComponent, stage: localized("Watcher metadata"), source: source, capture: true, log: log)
        let report = try JSONSerialization.jsonObject(with: metadata) as? [String: Any] ?? [:]
        let streams = report["streams"] as? [[String: Any]] ?? []
        let layers = DualTrackDV7.read(report, source: source)
        let base = layers.flatMap { pair in streams.first { $0["index"] as? Int == pair.base } }
        guard let video = base ?? streams.first else { throw DoviRemuxerError(localized("No video track available; file may be incomplete.")) }
        guard let codec = video["codec_name"] as? String, !codec.isEmpty else { throw DoviRemuxerError(localized("Incomplete video track metadata.")) }
        // An SDR stream can make extract-rpu close its pipe before ffmpeg finishes the sample.
        let signalsDV = (video["side_data_list"] as? [[String: Any]])?.contains {
            $0["dv_profile"] != nil || $0["rpu_present_flag"] as? Int == 1
        } == true
        let sdr = layers == nil && !signalsDV && video["color_transfer"] as? String == "bt709"
            && video["color_primaries"] as? String == "bt709"
        guard codec == "hevc", !sdr else {
            let after = try FileStamp(source)
            guard retains(before, after: after) else { throw DoviRemuxerError(localized("Source was replaced during analysis.")) }
            return WatcherResult(stamp: after, summary: nil, cm: nil, videoFrames: 0, sampleLengthReached: true)
        }
        let fps = VideoDetails.frameRate(in: video, source: source) ?? MediaTime.defaultFPS
        guard fps <= 1000 else { throw DoviRemuxerError(localized("Invalid Watcher sample FPS.")) }
        let rpu = folder.appendingPathComponent(TemporaryStorage.internalName(source.lastPathComponent + ".sample.bin"))
        let counter = FFmpegProgress(), absent = NoRPUResult()
        let sink = counter.sink(tool: tools["ffmpeg"].lastPathComponent) { event in
            if event.level == .tool, event.tool == tools["dovi_tool"].lastPathComponent, event.message.contains("No RPU was found") { absent.markAbsent() }
            else { log(event) }
        }
        var stoppedEarly = false
        do {
            _ = try runner.pipeline([
                ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + FFmpegProgress.arguments + ["-i", source.path, "-map", layers.map { "0:\($0.enhancement)" } ?? "0:V:0", "-t", String(options.sample), "-c:v", "copy", "-f", "hevc", "pipe:1"]),
                ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", rpu.path, "-"])
            ], job: source.lastPathComponent, stage: localized("Watcher sample"), source: source, log: sink)
        } catch let failure as ToolFailure where absent.explains(failure, tools: tools) {
            // dovi_tool can rule out an RPU and close the pipe before FFmpeg finishes the sample.
            stoppedEarly = failure.command.executable == tools["ffmpeg"]
        }
        let videoFrames = max(counter.frames ?? 0, stoppedEarly ? 1 : 0)
        // Timestamped VFR video can cover the whole interval at a lower rate than the stream reports.
        // Raw HEVC has no timestamps, so use its nominal frame count for the interval.
        let sampleLengthReached = stoppedEarly || videoFrames > 0 && (counter.outputSeconds.map { $0 + 1 / fps >= options.sample }
            ?? (videoFrames >= Int(ceil(options.sample * fps))))
        let summary: RPUSummary?, cm: CMStatistics?
        if absent.absent {
            guard sampleLengthReached else { throw DoviRemuxerError(localized("Incomplete video sample.")) }
            summary = nil; cm = nil
        } else {
            let data = try runner.run(ToolCommand(tools["dovi_tool"], ["info", "-s", rpu.path]), job: source.lastPathComponent, stage: "Watcher DV", source: source, capture: true, log: log)
            let parsed = try RPUSummary(text: String(decoding: data, as: UTF8.self))
            summary = parsed; cm = try CMStatistics(summary: parsed)
        }
        let after = try FileStamp(source)
        guard retains(before, after: after) else { throw DoviRemuxerError(localized("Source was replaced during sample analysis.")) }
        try runner.checkCancellation()
        return WatcherResult(stamp: after, summary: summary, cm: cm, videoFrames: videoFrames, sampleLengthReached: sampleLengthReached)
    }
}
