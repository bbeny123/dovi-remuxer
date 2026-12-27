import Foundation

public enum RPUSample: Equatable, Sendable {
    case duration(Double, fps: Double = MediaTime.defaultFPS, videoRate: String? = nil)
    case firstFrames(Int)

    package init?(seconds: Double?, fps: Double = MediaTime.defaultFPS, videoRate: String? = nil) {
        guard let seconds else { return nil }
        self = .duration(seconds, fps: fps, videoRate: videoRate)
    }

    package var seconds: Double? {
        if case .duration(let seconds, _, _) = self { return seconds }
        return nil
    }
    package var frames: Int? {
        if case .firstFrames(let count) = self { return count }
        return nil
    }
}

public struct NoRPUMetadata: LocalizedError {
    public init() {}
    public var errorDescription: String? { localized("No Dolby Vision RPU metadata found.") }
}

public struct RPUExtractionRequired: LocalizedError {
    public let source: URL
    public init(_ source: URL) { self.source = source }
    public var errorDescription: String? { localized("No RPU available — select Extract RPU: \(source.lastPathComponent)") }
}

public struct VideoScanRequired: LocalizedError {
    public init() {}
    public var errorDescription: String? { localized("No frame count in the header or RPU extraction cache.") }
}

public struct RPUSummary: Codable, Sendable {
    public let frames: Int
    public let profile: Int
    public let enhancementLayer: String?
    public let text: String
    public init(text: String) throws {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        func field(_ name: String) -> String? { lines.first { $0.hasPrefix(name + ":") }.map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) } }
        guard let frames = field("Frames").flatMap(Int.init), frames > 0,
              let value = field("Profile"), let profile = value.split(separator: " ").first.flatMap({ Int($0) }) else {
            throw DoviRemuxerError(localized("Invalid dovi_tool info summary."))
        }
        self.frames = frames; self.profile = profile
        enhancementLayer = value.contains("(FEL)") ? "FEL" : value.contains("(MEL)") ? "MEL" : nil
        self.text = lines.filter { !$0.isEmpty && $0 != "Parsing RPU file..." && $0 != "Summary:" }.joined(separator: "\n")
    }
    public var profileName: String { "DV \(profile)" + (enhancementLayer.map { " " + $0 } ?? "") }
    public func plotTargets(_ plot: RPUPlot) -> [Int] {
        guard plot != .l1 else { return [] }
        let prefix = plot == .l2 ? "L2 trims:" : "L8 trims:"
        let targets = text.components(separatedBy: .newlines).filter { $0.hasPrefix(prefix) }.flatMap { line in
            line.dropFirst(prefix.count).split(separator: ",").compactMap { $0.split(separator: " ").first.flatMap { Int($0) } }
        }
        return RPUPlot.targetNits.filter { targets.contains($0) }
    }
    public var hasL5: Bool {
        guard let line = text.components(separatedBy: .newlines).first(where: { $0.hasPrefix("L5 offsets:") }) else { return false }
        return !line.contains("top=N/A")
    }
}

public final class RPUService: @unchecked Sendable {
    // The HEVC decoded picture buffer holds no more than 16 pictures.
    static let hevcReorderLookahead = 16
    private struct SummaryEntry {
        let value: RPUSummary
        let persisted: Bool
    }
    private struct SavedSummary: Codable {
        let key: String
        let text: String
    }
    private struct SavedFrameCount: Codable { let source: FileStamp; let frames: Int }
    private struct FrameKey: Hashable {
        let checksum: String
        let index: Int
    }
    private struct RejectedOriginal: Hashable {
        let source: FileStamp?
        let candidate: FileStamp
    }
    private let lock = NSLock()
    static let exportLock = NSLock()
    static let editLock = NSLock()
    private var summaries: [String: SummaryEntry] = [:]
    private var extractions: [String: FileStamp] = [:]
    private var missing: Set<String> = []
    private var frameCounts: [String: Int] = [:]
    private var videoMetadata = LRUCache<String, VideoDetails>(capacity: 256)
    private var mediaReports = LRUCache<FileStamp, MediaReport>(capacity: 256)
    private var checksums = LRUCache<FileStamp, String>(capacity: 1000)
    private var frameInfo = LRUCache<FrameKey, String>(capacity: 1000)
    private var parsedExports = LRUCache<FileStamp, any Sendable>(capacity: 128)
    private var rejectedOriginals = LRUCache<RejectedOriginal, Bool>(capacity: 1000)
    public let tools: Tools
    public let temp: URL
    public let configuration: Configuration
    private let availabilityChanged: @Sendable () -> Void
    public init(tools: Tools, temp: URL, configuration: Configuration = Configuration(), availabilityChanged: @escaping @Sendable () -> Void = {}) {
        self.tools = tools; self.temp = temp; self.configuration = configuration; self.availabilityChanged = availabilityChanged
    }
    private static func sidecars(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "bin" }
    }

    private static func originalSidecars(_ source: URL, outputDirectory: URL?, configuration: Configuration,
                                         sidecars: ((URL, String) -> [URL])? = nil) -> [FileStamp] {
        guard let name = try? TemporaryStorage.originalName(source) else { return [] }
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        var directories: [URL] = []
        if configuration.findRPUInOutput, let outputDirectory { directories.append(outputDirectory) }
        if configuration.findRPUAtSource { directories.append(source.deletingLastPathComponent()) }
        var result: [FileStamp] = [], seen: Set<String> = []
        for directory in directories where seen.insert(directory.standardizedFileURL.path).inserted {
            let files = sidecars?(directory, stem) ?? Self.sidecars(in: directory).filter { $0.deletingPathExtension().lastPathComponent == stem }
            result += files.sorted { $0.path < $1.path }.compactMap { try? FileStamp($0) }
        }
        return result
    }

    private func originalCandidates(_ source: URL, outputDirectory: URL?, embeddedOnly: Bool = false,
                                    sidecars: ((URL, String) -> [URL])? = nil) -> [FileStamp] {
        var result = embeddedOnly ? [] : Self.originalSidecars(source, outputDirectory: outputDirectory, configuration: configuration, sidecars: sidecars)
        result += Self.fullExtractions(from: source, temp: temp)
        guard let folder = try? TemporaryStorage.operationDirectory(source, kind: "export", root: temp) else { return result }
        let internalExport = (try? TemporaryStorage.originalName(source)).map {
            folder.appendingPathComponent($0).resolvingSymlinksInPath().path
        }
        result += TaskWorkspace.cachedRPUExports(from: source, in: folder).compactMap { stamp, embedded in
            embedded || !embeddedOnly && stamp.path == internalExport ? stamp : nil
        }.sorted { $0.path < $1.path }
        return result
    }

    // Outside the extraction workspace, only a matching receipt ties a sidecar to the video.
    static func originalRPUInputs(_ sources: [URL], outputDirectory: URL?, temp: URL, configuration: Configuration,
                                  excluding: Set<FileStamp> = []) -> [FileStamp] {
        let files = sources.flatMap { source -> [FileStamp] in
            guard ["mkv", "mp4", "ts", "m2ts", "hevc"].contains(source.pathExtension.lowercased()) else { return [] }
            let candidates = originalSidecars(source, outputDirectory: outputDirectory, configuration: configuration)
                .filter { !excluding.contains($0) }
            guard !candidates.isEmpty else { return [] }
            let extracted = Set(fullExtractions(from: source, temp: temp))
                .union(publishedRPUExports(from: source, temp: temp).compactMap { $0.value ? $0.key : nil })
            return Array(candidates.prefix { !extracted.contains($0) })
        }
        return Set(files).sorted { $0.path < $1.path }
    }
    public func mediaReport(_ source: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> MediaReport {
        try runner.checkCancellation()
        let stamp = try FileStamp(source)
        if let value = lock.withLock({ mediaReports[stamp] }) { return value }
        let value = try MediaReport.read(source, tools: tools, runner: runner, log: log)
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("File changed while reading MediaInfo.")) }
        lock.withLock { mediaReports[stamp] = value }
        return value
    }
    public func videoDetails(_ source: URL, frameMetadata: Bool = false, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> VideoDetails {
        try runner.checkCancellation()
        let stamp = try FileStamp(source), key = stamp.key + (frameMetadata ? "|hdr" : "|header")
        if let value = lock.withLock({ videoMetadata[key] ?? (!frameMetadata ? videoMetadata[stamp.key + "|hdr"] : nil) }) { return value }
        let value = try VideoDetails.read(source, frameMetadata: frameMetadata, tools: tools, runner: runner, log: log)
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Video changed while reading metadata.")) }
        lock.withLock { videoMetadata[key] = value }
        return value
    }
    func cachedExport<Value: Sendable>(stamp: FileStamp) -> Value? { lock.withLock { parsedExports[stamp].flatMap { $0 as? Value } } }
    func rememberExport<Value: Sendable>(_ value: Value, stamp: FileStamp) { lock.withLock { parsedExports[stamp] = value } }

    /// Validation needs only a prefix, but an existing full RPU is always preferable.
    public func validationRPU(_ source: URL, outputDirectory: URL? = nil, allowExtraction: Bool = true,
                              runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        try runner.checkCancellation()
        if source.isRPU { return source }
        if let full = try existingOriginal(source, outputDirectory: outputDirectory, runner: runner, log: log) { return full }
        return try extract(source, sampleSeconds: 2, outputDirectory: outputDirectory, allowExtraction: allowExtraction, runner: runner, log: log)
    }
    public func videoFrameCount(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS, sampleVideoRate: String? = nil,
                                runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> Int {
        try videoFrameCount(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate), runner: runner, log: log)
    }

    func videoFrameCount(_ source: URL, sample: RPUSample?, runner: ToolRunner, log: @escaping LogSink) throws -> Int {
        try runner.checkCancellation()
        let target: Int?
        if case .duration(let seconds, let fps, _) = sample {
            guard seconds.isFinite, seconds > 0, fps.isFinite, fps > 0, seconds * fps < Double(Int.max) else {
                throw DoviRemuxerError(localized("Invalid sample range or FPS."))
            }
            target = Int(ceil(seconds * fps))
        } else { target = sample?.frames }
        let dataLease = try AppDataStorage.lease(source)
        defer { withExtendedLifetime(dataLease) {} }
        let stamp = try FileStamp(source)
        let scope = Self.extractionScope(source, sample: sample)
        if let count = lock.withLock({ frameCounts[stamp.key + scope] }) { return count }
        let folder = try AppDataStorage.directory(source: source, kind: "frame-count-" + scope)
        if let data = try? Data(contentsOf: folder.appendingPathComponent("frame-count.json")),
           let saved = try? JSONDecoder().decode(SavedFrameCount.self, from: data), saved.source == stamp, saved.frames > 0 {
            lock.withLock { frameCounts[stamp.key + scope] = saved.frames }; return saved.frames
        }
        if let target { return min(try videoFrameCount(source, sample: nil, runner: runner, log: log), target) }
        let data = try tools.metadata.read(source, query: .video, tools: tools, runner: runner, log: log)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let dualTrack = DualTrackDV7.read(object, source: source)
        guard let stream = VideoDetails.primaryStream(in: object["streams"] as? [[String: Any]] ?? [], dualTrack: dualTrack),
              let value = stream["nb_frames"] as? String,
              let count = Int(value), count > 0 else { throw VideoScanRequired() }
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Video changed while reading frame count.")) }
        lock.withLock { frameCounts[stamp.key + scope] = count }; return count
    }
    /// Reads the whole video. Use only when neither the header nor an RPU provides the count.
    func countVideoFrames(_ source: URL, runner: ToolRunner, log: @escaping LogSink) throws -> Int {
        let command = ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin"] + FFmpegProgress.arguments
            + ["-i", source.path, "-map", "0:V:0", "-c:v", "copy", "-f", "null", "-"])
        let counted = try runCountingFrames(command, source: source, stage: localized("Frame count"), sample: false, runner: runner, log: log)
        guard let frames = counted.frames else { throw VideoScanRequired() }
        try rememberFrameCount(source, stamp: counted.stamp, seconds: nil, frames: frames)
        return frames
    }
    func runCountingFrames(_ command: ToolCommand, source: URL, stage: String, sample: Bool,
                           runner: ToolRunner, log: @escaping LogSink) throws -> (frames: Int?, stamp: FileStamp) {
        let stamp = try FileStamp(source), counter = FFmpegProgress()
        try RemuxMux.requiringCompleteInputs(sample: sample, log: log) {
            _ = try runner.run(command, job: source.lastPathComponent, stage: stage, source: source,
                               log: counter.sink(tool: tools["ffmpeg"].lastPathComponent, log: $0))
        }
        return (counter.frames, stamp)
    }
    func rememberFrameCount(_ source: URL, stamp: FileStamp, seconds: Double?, fps: Double = MediaTime.defaultFPS, frames: Int?) throws {
        try rememberFrameCount(source, stamp: stamp, scope: Self.extractionScope(source, sample: RPUSample(seconds: seconds, fps: fps)), frames: frames)
    }

    private func rememberFrameCount(_ source: URL, stamp: FileStamp, scope: String, frames: Int?) throws {
        guard let frames, frames > 0 else { return }
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while extracting RPU.")) }
        let lease = try TemporarySourceLease(input: source, root: temp, createDirectory: false)
        defer { withExtendedLifetime(lease) {} }
        let folder = try AppDataStorage.directory(source: source, kind: "frame-count-" + scope)
        try JSONEncoder().encode(SavedFrameCount(source: stamp, frames: frames)).write(to: folder.appendingPathComponent("frame-count.json"), options: .atomic)
        lock.withLock { frameCounts[stamp.key + scope] = frames }
    }
    package static func extractionScope(_ source: URL, sample: RPUSample?) -> String {
        switch sample {
        case nil: return "full"
        case .firstFrames(let count): return "first-\(count)-frames"
        case .duration(let seconds, let fps, let videoRate):
            let ext = source.pathExtension.lowercased()
            if source.isRPU { return "sample-\(seconds)-\(fps)" }
            if ext == "hevc", let videoRate { return "sample-\(seconds)|rate=\(videoRate)" }
            return "sample-\(seconds)"
        }
    }

    public func cachedExtraction(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS, sampleVideoRate: String? = nil,
                                 outputDirectory: URL? = nil) -> URL? {
        cachedExtraction(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate), outputDirectory: outputDirectory)
    }
    package func cachedExtraction(_ source: URL, sample: RPUSample?, outputDirectory: URL?) -> URL? {
        cachedExtractionFile(source, sample: sample, outputDirectory: outputDirectory).map { URL(fileURLWithPath: $0.path) }
    }

    /// Directory entries are shared for this lookup only, so newly added sidecars are visible on the next pass.
    package func cachedExtractions(_ sources: Set<URL>, sample: RPUSample? = nil, outputDirectory: URL? = nil) -> [URL: URL] {
        var index: [String: [String: [URL]]] = [:]
        var results: [URL: URL] = [:]
        for source in sources {
            let file = cachedExtractionFile(source, sample: sample, outputDirectory: outputDirectory) { directory, stem in
                let path = directory.standardizedFileURL.path
                if index[path] == nil {
                    index[path] = Dictionary(grouping: Self.sidecars(in: directory)) { $0.deletingPathExtension().lastPathComponent }
                }
                return index[path]?[stem] ?? []
            }
            if let file { results[source] = URL(fileURLWithPath: file.path) }
        }
        return results
    }

    func cachedExtractionFile(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS,
                              sampleVideoRate: String? = nil, outputDirectory: URL? = nil, expectedProfile: Int? = nil) -> FileStamp? {
        cachedExtractionFile(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate),
                             outputDirectory: outputDirectory, expectedProfile: expectedProfile)
    }
    private static func fullExtractions(from source: URL, temp: URL) -> [FileStamp] {
        guard let folder = try? TemporaryStorage.operationDirectory(source, kind: "rpu-full", root: temp) else { return [] }
        let besideSource = source.resolvingSymlinksInPath().deletingLastPathComponent()
        return TaskWorkspace.cachedFiles("RPU", inputs: [source], settings: "full", folder: folder, movedTo: besideSource)
    }
    static func publishedRPUExports(from source: URL, temp: URL) -> [FileStamp: Bool] {
        guard let folder = try? TemporaryStorage.operationDirectory(source, kind: "export", root: temp) else { return [:] }
        return TaskWorkspace.cachedRPUExports(from: source, in: folder)
    }

    func isFullExtraction(_ rpu: FileStamp, from source: URL) -> Bool {
        Self.fullExtractions(from: source, temp: temp).contains(rpu)
            || Self.publishedRPUExports(from: source, temp: temp)[rpu] == true
    }

    private func cachedExtractionFile(_ source: URL, sample: RPUSample?, outputDirectory: URL?,
                                      expectedProfile: Int? = nil,
                                      sidecars: ((URL, String) -> [URL])? = nil) -> FileStamp? {
        guard let stamp = try? FileStamp(source) else { return nil }
        if source.isRPU, sample == nil { return stamp }
        if sample == nil {
            return originalCandidates(source, outputDirectory: outputDirectory, sidecars: sidecars).first { candidate in
                let file = URL(fileURLWithPath: candidate.path)
                guard (try? FileStamp(file)) == candidate, !isRejectedOriginal(candidate, for: stamp) else { return false }
                if expectedProfile != nil || tools.metadata.asset(stamp)?.asset.tracks.video?.enhancementLayer != nil,
                   let summary = cachedSummary(file),
                   originalMismatch(summary, candidate: candidate, source: stamp, expectedProfile: expectedProfile, videoLayer: {
                       tools.metadata.asset(stamp)?.asset.tracks.video?.enhancementLayer
                   }) != nil {
                    rejectOriginal(candidate, for: stamp)
                    return false
                }
                return true
            }
        }
        let scope = Self.extractionScope(source, sample: sample)
        return cachedSampleExtraction(source, stamp: stamp, scope: scope)
    }

    private func cachedSampleExtraction(_ source: URL, stamp: FileStamp, scope: String) -> FileStamp? {
        if let output = lock.withLock({ extractions[stamp.key + scope] }),
           (try? FileStamp(URL(fileURLWithPath: output.path))) == output { return output }
        guard let folder = try? TemporaryStorage.operationDirectory(source, kind: "rpu-" + FileStamp.hash(scope).prefix(12), root: temp) else { return nil }
        let output = folder.appendingPathComponent(TemporaryStorage.internalName(source.lastPathComponent + ".sample.bin"))
        return TaskWorkspace.cachedFiles("RPU", inputs: [source], settings: scope, folder: folder).first { $0.path == output.resolvingSymlinksInPath().path }
    }

    public func hasNoRPU(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS, sampleVideoRate: String? = nil) -> Bool {
        hasNoRPU(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate))
    }
    package func hasNoRPU(_ source: URL, sample: RPUSample?) -> Bool {
        guard let stamp = try? FileStamp(source) else { return false }
        return hasNoRPU(source, stamp: stamp, scope: Self.extractionScope(source, sample: sample))
    }

    private func hasNoRPU(_ source: URL, stamp: FileStamp, scope: String) -> Bool {
        if lock.withLock({ missing.contains(stamp.key + scope) || missing.contains(stamp.key + "full") }) { return true }
        guard let folder = try? AppDataStorage.directory(source: source, kind: "no-rpu-v2", create: false),
              let data = try? Data(contentsOf: folder.appendingPathComponent("no-rpu.json")),
              let saved = try? JSONDecoder().decode(FileStamp.self, from: data), saved == stamp else { return false }
        lock.withLock { _ = missing.insert(stamp.key + "full") }
        return true
    }

    func rememberNoRPU(_ source: URL, stamp: FileStamp, scope: String) throws {
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while extracting RPU.")) }
        // A sample's absence cannot establish that the rest of the film has no RPU.
        if scope == "full" {
            let lease = try TemporarySourceLease(input: source, root: temp, createDirectory: false)
            defer { withExtendedLifetime(lease) {} }
            let folder = try AppDataStorage.directory(source: source, kind: "no-rpu-v2")
            try JSONEncoder().encode(stamp).write(to: folder.appendingPathComponent("no-rpu.json"), options: .atomic)
        }
        lock.withLock { _ = missing.insert(stamp.key + scope) }
        availabilityChanged()
    }

    public func existingOriginal(_ source: URL, outputDirectory: URL? = nil, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL? {
        try existingOriginalFile(source, outputDirectory: outputDirectory, runner: runner, log: log).map { URL(fileURLWithPath: $0.path) }
    }
    private func isRejectedOriginal(_ candidate: FileStamp, for source: FileStamp) -> Bool {
        lock.withLock {
            rejectedOriginals[RejectedOriginal(source: nil, candidate: candidate)] == true
                || rejectedOriginals[RejectedOriginal(source: source, candidate: candidate)] == true
        }
    }
    private func rejectOriginal(_ candidate: FileStamp, for source: FileStamp? = nil) {
        let key = RejectedOriginal(source: source, candidate: candidate)
        let changed = lock.withLock {
            guard rejectedOriginals[key] != true else { return false }
            rejectedOriginals[key] = true
            return true
        }
        if changed { availabilityChanged() }
    }
    private func originalMismatch(_ summary: RPUSummary, candidate: FileStamp, source: FileStamp, expectedProfile: Int?,
                                  videoLayer: () -> String?) -> String? {
        if let expectedProfile, summary.profile != expectedProfile {
            return localized("Skipping Original RPU at \(candidate.path). It has DV profile \(summary.profile) and the video uses profile \(expectedProfile).")
        }
        guard summary.profile == 7, let layer = summary.enhancementLayer,
              !isFullExtraction(candidate, from: URL(fileURLWithPath: source.path)),
              let videoLayer = videoLayer(), layer != videoLayer else { return nil }
        return localized("Skipping Original RPU at \(candidate.path). It uses \(layer) and the video uses \(videoLayer).")
    }

    func existingOriginalFile(_ source: URL, outputDirectory: URL? = nil, expectedProfile: Int? = nil, excluding: Set<FileStamp> = [],
                              embeddedOnly: Bool = false,
                              runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> FileStamp? {
        try runner.checkCancellation()
        let input = try FileStamp(source)
        if source.isRPU {
            _ = try summary(source, runner: runner, log: log)
            guard try FileStamp(source) == input else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
            return input
        }
        var videoProfile = expectedProfile
        var needsProfile = expectedProfile == nil && Batch.inputExtensions.contains(source.pathExtension.lowercased())
        for stamp in originalCandidates(source, outputDirectory: outputDirectory, embeddedOnly: embeddedOnly) where !excluding.contains(stamp) {
            let candidate = URL(fileURLWithPath: stamp.path)
            guard !isRejectedOriginal(stamp, for: input) else { continue }
            guard (try? FileStamp(candidate)) == stamp else { continue }
            do {
                let info = try summary(candidate, runner: runner, log: log)
                if needsProfile {
                    needsProfile = false
                    videoProfile = try? videoDetails(source, runner: runner, log: log).dvProfile
                    try runner.checkCancellation()
                }
                // Inspection reuses known metadata and reads the headers again only after the session cache dropped them.
                let warning = originalMismatch(info, candidate: stamp, source: input, expectedProfile: videoProfile) {
                    try? Inspector(tools: tools, temp: temp).inspect(source, runner: runner, log: log).tracks.video?.enhancementLayer
                }
                try runner.checkCancellation()
                if let warning {
                    rejectOriginal(stamp, for: input)
                    log(LogEvent(job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, level: .warning, message: warning))
                    continue
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                try runner.checkCancellation()
                if error is ToolFailure, (try? FileStamp(candidate)) == stamp {
                    rejectOriginal(stamp)
                }
                log(LogEvent(job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, level: .warning, message: localized("Invalid Original RPU: \(candidate.path) · \(error.localizedDescription)")))
                continue
            }
            log(LogEvent(job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, level: .reused, message: localized("Full Original RPU: ") + candidate.path))
            guard try FileStamp(source) == input, try FileStamp(candidate) == stamp else { throw DoviRemuxerError(localized("Working file changed before reuse.")) }
            return stamp
        }
        return nil
    }

    public func extract(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS, sampleVideoRate: String? = nil,
                        outputDirectory: URL? = nil, persistIntermediate: Bool = true, allowExtraction: Bool = true,
                        runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        try extract(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate), outputDirectory: outputDirectory,
                    persistIntermediate: persistIntermediate, allowExtraction: allowExtraction, runner: runner, log: log)
    }
    package func extract(_ source: URL, sample: RPUSample?, outputDirectory: URL? = nil, persistIntermediate: Bool = true,
                         allowExtraction: Bool = true, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> URL {
        let file = try extractedFile(source, sample: sample, outputDirectory: outputDirectory,
                                     persistIntermediate: persistIntermediate, allowExtraction: allowExtraction, runner: runner, log: log)
        return URL(fileURLWithPath: file.path)
    }
    func extractedFile(_ source: URL, sampleSeconds: Double? = nil, fps: Double = MediaTime.defaultFPS, sampleVideoRate: String? = nil,
                       outputDirectory: URL? = nil, persistIntermediate: Bool = true, allowExtraction: Bool = true,
                       expectedProfile: Int? = nil, excludingOriginals: Set<FileStamp> = [], directInput: FileStamp? = nil, embeddedOnly: Bool = false,
                       runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> FileStamp {
        try extractedFile(source, sample: RPUSample(seconds: sampleSeconds, fps: fps, videoRate: sampleVideoRate), outputDirectory: outputDirectory,
                          persistIntermediate: persistIntermediate, allowExtraction: allowExtraction, expectedProfile: expectedProfile,
                          excludingOriginals: excludingOriginals, directInput: directInput, embeddedOnly: embeddedOnly, runner: runner, log: log)
    }
    static func extractionCommand(input: String, output: URL, tools: Tools) -> ToolCommand {
        ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", output.path, input])
    }

    func extractOriginalWhileCopyingVideo(_ source: URL, outputDirectory: URL, ffmpegCopy: [String],
                                          expectedProfile: Int? = nil, embeddedOnly: Bool = false,
                                          runner: ToolRunner, log: @escaping LogSink) throws -> FileStamp {
        try extractedFile(source, sample: nil, outputDirectory: outputDirectory, persistIntermediate: true,
                          allowExtraction: true, expectedProfile: expectedProfile, ffmpegCopy: ffmpegCopy, embeddedOnly: embeddedOnly,
                          runner: runner, log: log)
    }

    private func extractedFile(_ source: URL, sample: RPUSample?, outputDirectory: URL?, persistIntermediate: Bool, allowExtraction: Bool,
                               expectedProfile: Int? = nil, excludingOriginals: Set<FileStamp> = [], directInput: FileStamp? = nil, ffmpegCopy: [String]? = nil,
                               embeddedOnly: Bool = false, runner: ToolRunner, log: @escaping LogSink) throws -> FileStamp {
        try runner.checkCancellation()
        if let seconds = sample?.seconds, !seconds.isFinite || seconds <= 0 || seconds >= 10_000_000_000 { throw DoviRemuxerError(localized("Invalid sample length.")) }
        let reorderLookahead = Self.hevcReorderLookahead
        if let frames = sample?.frames, frames <= 0 || frames > Int.max - reorderLookahead {
            throw DoviRemuxerError(localized("Invalid sample length."))
        }
        let ext = source.pathExtension.lowercased()
        let rawRPU = source.isRPU
        let sourceStamp = try FileStamp(source)
        let scope = Self.extractionScope(source, sample: sample)
        if sample == nil, !rawRPU {
            if let existing = try existingOriginalFile(source, outputDirectory: outputDirectory, expectedProfile: expectedProfile,
                                                       excluding: excludingOriginals, embeddedOnly: embeddedOnly, runner: runner, log: log) { return existing }
        } else if sample != nil, let cached = cachedSampleExtraction(source, stamp: sourceStamp, scope: scope) { return cached }
        if rawRPU && sample == nil { return sourceStamp }
        if hasNoRPU(source, stamp: sourceStamp, scope: scope) { throw NoRPUMetadata() }
        let filterEnhancementLayer: Bool
        var videoMap = "0:V:0"
        var extractionInput = directInput
        var duration: Double?
        if !rawRPU, directInput == nil, ext != "hevc" {
            let video = try videoDetails(source, runner: runner, log: log)
            guard video.codec == "hevc" else {
                try rememberNoRPU(source, stamp: sourceStamp, scope: scope)
                throw NoRPUMetadata()
            }
            duration = video.duration
            // A short DV7 sample can precede the first EL packet.
            filterEnhancementLayer = sample == nil && ext == "mkv" && video.dvProfile == 7
            if let pair = video.dualTrackDV7 { videoMap = "0:\(pair.enhancement)" }
            if allowExtraction, sample == nil, ffmpegCopy == nil, ext == "mkv" {
                let tracks = tools.metadata.asset(sourceStamp)?.asset.tracks
                if filterEnhancementLayer {
                    // Export EL contains the original RPU in the same picture order.
                    let colorFilter = tracks?.video?.exportHEVCColorFilter
                    extractionInput = ExportPlan.publishedFullHEVC(.enhancement, from: source, temp: temp, colorFilter: colorFilter)
                } else if video.dvProfile == 8, URL(fileURLWithPath: sourceStamp.path).pathExtension == "mkv",
                          tracks?.filter({ $0.kind == .video }).count == 1, tools.readsMatroskaRPU(source) {
                    // The single video ensures the native reader selects the same stream.
                    extractionInput = sourceStamp
                }
            }
        } else {
            filterEnhancementLayer = false
        }
        guard allowExtraction else { throw RPUExtractionRequired(source) }
        let workspace = try TaskWorkspace(input: source, kind: sample == nil ? "rpu-full" : "rpu-" + FileStamp.hash(scope).prefix(12), root: temp, runner: runner, log: log)
        let name = sample == nil ? try TemporaryStorage.originalName(source) : source.lastPathComponent + ".sample.bin"
        var output = workspace.folder.appendingPathComponent(TemporaryStorage.internalName(name))
        if persistIntermediate, sample == nil, configuration.rpuLocation != .temp,
           configuration.rpuLocation != .output || outputDirectory != nil {
            let directory = try configuration.rpuLocation.directory(source: source, output: outputDirectory, temp: temp)
            let destination = directory.appendingPathComponent(name)
            // A rejected external sidecar can occupy the configured destination.
            if !FileManager.default.fileExists(atPath: destination.path) { output = destination }
        }
        let produced: FileStamp
        var extracted = false
        func trimPrefix(_ input: URL, count: Double, output: URL, moving: Bool = false) throws {
            let frames = try summary(input, runner: runner, log: log).frames
            if count >= Double(frames) {
                if moving { try FileManager.default.moveItem(at: input, to: output) }
                else { try FileManager.default.copyItem(at: input, to: output) }
                return
            }
            let config = workspace.artifact("trim", settings: scope, extension: "json")
            try writeJSON(["remove": ["\(Int(count))-\(frames - 1)"]], to: config)
            _ = try runner.run(ToolCommand(tools["dovi_tool"], ["editor", "-i", input.path, "-j", config.path, "-o", output.path]),
                               job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, log: log)
        }
        do { produced = try workspace.stage("RPU", logStage: LogStage.rpuExtraction, inputs: [source], settings: scope, outputs: [output]) { files in
            extracted = true
            if rawRPU, let sample {
                switch sample {
                case .duration(let seconds, let fps, _):
                    guard fps.isFinite, fps > 0 else { throw DoviRemuxerError(localized("Invalid FPS.")) }
                    try trimPrefix(source, count: ceil(seconds * fps), output: files[0])
                case .firstFrames(let count):
                    try trimPrefix(source, count: Double(count), output: files[0])
                }
            } else {
                let absent = NoRPUResult()
                let counter = FFmpegProgress()
                let doviTool = tools["dovi_tool"]
                let sink = counter.sink(tool: tools["ffmpeg"].lastPathComponent) { event in
                    absent.observe(event, tool: doviTool.lastPathComponent)
                    log(event)
                }
                let frames = sample?.frames
                let intermediate = frames.map { _ in files[0].appendingPathExtension("lookahead") }
                defer { if let intermediate { try? FileManager.default.removeItem(at: intermediate) } }
                func rememberSampleFrameCount() throws {
                    let count = counter.frames.map { min($0, frames ?? $0) }
                    try rememberFrameCount(source, stamp: sourceStamp, scope: scope, frames: count)
                }
                let extract = Self.extractionCommand(input: extractionInput?.path ?? "-", output: intermediate ?? files[0], tools: tools)
                do {
                    if let extractionInput {
                        try workspace.withInputs([extractionInput]) {
                            try runner.run(extract, job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, log: sink)
                        }
                    } else {
                        var args = ["-v", "error", "-nostdin"] + FFmpegProgress.arguments
                        if let ffmpegCopy { args += ffmpegCopy }
                        else {
                            if case .duration(_, _, let rate?) = sample, ext == "hevc" { args += ["-r", rate] }
                            args += ["-i", source.path]
                        }
                        args += ["-map", videoMap]
                        if let seconds = sample?.seconds { args += ["-t", String(seconds)] }
                        if let frames { args += ["-frames:v", String(frames + reorderLookahead)] }
                        args += ["-c:v", "copy"]
                        if filterEnhancementLayer { args += ["-bsf:v", "dovi_split=mode=el_rpu"] }
                        args += ["-f", "hevc", "pipe:1"]
                        try RemuxMux.requiringCompleteInputs(sample: sample != nil, log: sink) { sink in
                            _ = try runner.pipeline([ToolCommand(tools["ffmpeg"], args, progressFrames: frames, progressDuration: duration), extract], job: source.lastPathComponent, stage: LogStage.rpuExtraction, source: source, log: sink)
                        }
                    }
                } catch let error as ToolFailure where absent.explains(error, tools: tools) {
                    if error.command.executable == doviTool { try rememberSampleFrameCount() }
                    throw NoRPUMetadata()
                }
                try rememberSampleFrameCount()
                if absent.absent { throw NoRPUMetadata() }
                if let frames, let intermediate { try trimPrefix(intermediate, count: Double(frames), output: files[0], moving: true) }
            }
            _ = try self.summary(files[0], runner: runner, log: log)
        }[0] } catch is NoRPUMetadata {
            try rememberNoRPU(source, stamp: sourceStamp, scope: scope)
            throw NoRPUMetadata()
        }
        guard try FileStamp(source) == sourceStamp else { throw DoviRemuxerError(localized("Input changed while extracting RPU.")) }
        let result = URL(fileURLWithPath: produced.path)
        try workspace.withInputs([produced]) {
            if extracted { _ = try summary(result, runner: runner, log: log) }
            lock.withLock { extractions[sourceStamp.key + scope] = produced }
            if extracted { availabilityChanged() }
        }
        return produced
    }
    /// Publishing a staged file only renames it; avoid parsing the same RPU again after that rename.
    private static func summaryKey(_ stamp: FileStamp) -> String {
        stamp.identity.map { "\($0)|\(stamp.size)|\(stamp.modified.timeIntervalSince1970)" } ?? stamp.key
    }
    /// Reads only an existing, stamp-matched summary. Navigation must never start dovi_tool.
    public func cachedSummary(_ rpu: URL) -> RPUSummary? {
        guard let stamp = try? FileStamp(rpu) else { return nil }
        let key = Self.summaryKey(stamp)
        if let memory = lock.withLock({ summaries[key] }) { return memory.value }
        guard let folder = try? AppDataStorage.directory(source: rpu, kind: "rpu-info", create: false),
              let data = try? Data(contentsOf: folder.appendingPathComponent("\(FileStamp.hash(key)).json")),
              let saved = try? JSONDecoder().decode(SavedSummary.self, from: data), saved.key == key,
              let value = try? RPUSummary(text: saved.text), (try? FileStamp(rpu)) == stamp else { return nil }
        lock.withLock { summaries[key] = SummaryEntry(value: value, persisted: true) }
        return value
    }
    public func summary(_ rpu: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> RPUSummary {
        try runner.checkCancellation()
        return try summary(rpu, stamp: FileStamp(rpu), runner: runner, log: log)
    }
    func persistSummary(_ value: RPUSummary, for stamp: FileStamp, runner: ToolRunner) throws {
        try runner.checkCancellation()
        let rpu = URL(fileURLWithPath: stamp.path)
        guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed during analysis.")) }
        _ = try summary(rpu, stamp: stamp, validated: value, runner: runner, log: { _ in })
    }
    private func summary(_ rpu: URL, stamp: FileStamp, validated: RPUSummary? = nil, runner: ToolRunner, log: @escaping LogSink) throws -> RPUSummary {
        let key = Self.summaryKey(stamp)
        let memory = lock.withLock { summaries[key] }
        let staging = rpu.lastPathComponent.hasPrefix(".dovi_remuxer-")
        if let memory, memory.persisted || staging { return memory.value }
        // Staging paths are transient, especially when publishing outside temp. Persist after publishing.
        let lease = staging || validated != nil ? nil : try TemporarySourceLease(input: rpu, root: temp, createDirectory: false)
        defer { withExtendedLifetime(lease) {} }
        let dataLease = staging ? nil : try AppDataStorage.lease(rpu)
        defer { withExtendedLifetime(dataLease) {} }
        let cache = staging ? nil : try AppDataStorage.directory(source: rpu, kind: "rpu-info").appendingPathComponent("\(FileStamp.hash(key)).json")
        let result: RPUSummary
        let saved = cache.flatMap { try? JSONDecoder().decode(SavedSummary.self, from: Data(contentsOf: $0)) }
        let stored = saved.flatMap { $0.key == key ? try? RPUSummary(text: $0.text) : nil }
        if let memory { result = memory.value }
        else if let stored { result = stored }
        else if let validated { result = validated }
        else {
            let data = try tools.metadata.read(rpu, query: .rpuSummary, tools: tools, runner: runner, log: log)
            result = try RPUSummary(text: String(decoding: data, as: UTF8.self))
        }
        guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed during analysis.")) }
        if let cache, stored == nil {
            try JSONEncoder().encode(SavedSummary(key: key, text: result.text)).write(to: cache, options: .atomic)
        }
        lock.withLock { summaries[key] = SummaryEntry(value: result, persisted: cache != nil) }
        return result
    }
    public func frame(_ rpu: URL, index: Int, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> String {
        guard index >= 0 else { throw DoviRemuxerError(localized("Negative RPU frame number.")) }
        let stamp = try FileStamp(rpu)
        let key = FrameKey(checksum: try checksum(rpu, runner: runner), index: index)
        if let text = lock.withLock({ frameInfo[key] }) {
            guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed while reading a frame.")) }
            return text
        }
        let data = try tools.metadata.read(rpu, query: .rpuFrame(index), tools: tools, runner: runner, log: log)
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.firstIndex(of: "{"), let json = text[start...].data(using: .utf8) else { throw DoviRemuxerError(localized("Invalid RPU frame data.")) }
        let object = try JSONSerialization.jsonObject(with: json)
        let result = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed while reading a frame.")) }
        lock.withLock { frameInfo[key] = result }
        return result
    }
    func checksum(_ rpu: URL, runner: ToolRunner) throws -> String {
        try runner.checkCancellation()
        let stamp = try FileStamp(rpu)
        if let checksum = lock.withLock({ checksums[stamp] }) { return checksum }
        let checksum = try FileChecksum.sha256(rpu, checkCancellation: runner.checkCancellation)
        guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed while computing checksum.")) }
        lock.withLock { checksums[stamp] = checksum }
        return checksum
    }
    func writeJSON(_ value: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }

    static func withOperationLock<Value>(_ lock: NSLock, runner: ToolRunner, _ operation: () throws -> Value) throws -> Value {
        // These locks cover tool execution, so waiting requests must still observe Stop and deadlines.
        while true {
            try runner.checkCancellation()
            if lock.lock(before: Date(timeIntervalSinceNow: 0.05)) { break }
        }
        defer { lock.unlock() }
        try runner.checkCancellation()
        return try operation()
    }
}
