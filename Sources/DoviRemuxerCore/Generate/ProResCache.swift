import Foundation

/// Kept inside MOV, so clearing temp does not erase the identity of a costly render.
struct ProResProvenance: Codable, Equatable, Sendable {
    let version: Int
    let source: String
    let encoder: ProResEncoder
    let profile: Int
    let fps: Double
    let fel: Bool
    static let tag = "dovi_remuxer.provenance"
    init(plan: GeneratePlan, prepared: GeneratePrepared) throws {
        version = 1; source = try FileStamp(plan.source).key
        encoder = plan.options.encoder; profile = plan.options.profile ?? encoder.defaultProfile
        fps = prepared.fps; fel = prepared.fel && plan.options.reconstructFEL
    }
    init(plan: GeneratePlan, video: VideoDetails, fel: Bool, profile: Int? = nil) throws {
        version = 1; source = try FileStamp(plan.source).key
        encoder = plan.options.encoder; self.profile = profile ?? plan.options.profile ?? encoder.defaultProfile
        fps = try plan.options.fps.isEmpty ? video.fps : MediaTime.fps(plan.options.fps); self.fel = fel
    }
    func json() throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

public struct ProResMovie: Sendable, Identifiable {
    public let stamp: FileStamp
    public let frames: Int
    public let fps: Double
    public var id: FileStamp { stamp }
    public var url: URL { URL(fileURLWithPath: stamp.path) }
    public var encoder: ProResEncoder? { provenance?.encoder }
    public var profile: Int? { provenance?.profile }
    public var reconstructedFEL: Bool? { needsReview ? nil : provenance?.fel }
    var provenance: ProResProvenance?
    public private(set) var needsReview = false
    let declaresPQ: Bool
    private let codec: String
    private let codecTag: String
    private let width: Int
    private let height: Int
    var bitstreamProfile: Int? { ["apco", "apcs", "apcn", "apch", "ap4h", "ap4x"].firstIndex(of: codecTag) }

    static func read(_ url: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Self {
        let stamp = try FileStamp(url)
        let data = try tools.metadata.read(url, query: .prores, tools: tools, runner: runner, log: log)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let streams = object?["streams"] as? [[String: Any]] ?? []
        guard let stream = VideoDetails.primaryStream(in: streams),
              let text = stream["nb_frames"] as? String, let frames = Int(text), frames > 0 else {
            throw DoviRemuxerError(localized("MOV header does not report a positive frame count: \(url.lastPathComponent)"))
        }
        try GeneratePlan.validateAnalysisColor(transfer: stream["color_transfer"] as? String)
        let tags = (object?["format"] as? [String: Any])?["tags"] as? [String: String]
        let provenance = tags?[ProResProvenance.tag].flatMap { try? JSONDecoder().decode(ProResProvenance.self, from: Data($0.utf8)) }
        guard try FileStamp(url) == stamp else { throw DoviRemuxerError(localized("ProRes changed while reading metadata.")) }
        return Self(stamp: stamp, frames: frames,
                    fps: (stream["avg_frame_rate"] as? String).flatMap { try? MediaTime.fps($0) } ?? 0,
                    provenance: provenance, declaresPQ: stream["color_transfer"] as? String == "smpte2084", codec: stream["codec_name"] as? String ?? "", codecTag: stream["codec_tag_string"] as? String ?? "",
                    width: stream["width"] as? Int ?? 0, height: stream["height"] as? Int ?? 0)
    }
    func accepting(_ expected: ProResProvenance?, review: Bool) -> Self {
        var result = self; result.provenance = expected; result.needsReview = review; return result
    }
    func matches(_ expected: ProResProvenance, video: VideoDetails) -> Bool {
        provenance == expected && codec == "prores" && width == video.width && height == video.height
            && bitstreamProfile == expected.profile
            && abs(fps - expected.fps) < 0.0001
    }
    func matches(plan: GeneratePlan, video: VideoDetails) throws -> Bool {
        let source = try FileStamp(plan.source)
        guard let provenance, provenance.version == 1, provenance.source == source.key else { return false }
        let rate = try plan.options.fps.isEmpty ? video.fps : MediaTime.fps(plan.options.fps)
        return abs(provenance.fps - rate) < 0.0001 && matches(provenance, video: video)
    }
}

extension GeneratePlan {
    func resolveProRes(_ movie: ProResMovie?, video: VideoDetails, summary: RPUSummary?, decodedFrames: Int?,
                       service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws -> ProResMovie? {
        guard options.newProResID == nil else { return nil }
        let felReconstruction = summary?.enhancementLayer == "FEL" && options.reconstructFEL
        var movie = movie
        if let selected = options.prores {
            if movie?.stamp != selected {
                movie = try availableProRes(service: service, runner: runner, log: log).first { $0.stamp == selected }
                guard movie != nil else {
                    throw DoviRemuxerError(localized("Selected ProRes has a mismatched source, FPS, format or FEL reconstruction."))
                }
            }
        } else if movie == nil, decodedFrames == nil, source.pathExtension.lowercased() != "mov" {
            let candidates = try availableProRes(service: service, runner: runner, log: log)
                .filter { $0.needsReview || $0.provenance?.fel == felReconstruction }
            movie = candidates.first { !options.validateRPUFrames || summary == nil || $0.frames == summary?.frames } ?? candidates.first
        }

        if let candidate = movie, candidate.needsReview {
            movie = candidate.accepting(try ProResProvenance(plan: self, video: video,
                fel: felReconstruction, profile: candidate.profile ?? (options.prores == candidate.stamp ? candidate.bitstreamProfile : nil)), review: true)
        }
        if let movie {
            guard try FileStamp(movie.url) == movie.stamp, try movie.matches(plan: self, video: video), movie.provenance?.fel == felReconstruction else {
                throw DoviRemuxerError(localized("Selected ProRes has a mismatched source, FPS, format or FEL reconstruction."))
            }
        }
        return movie
    }

    package func proResFiles(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter {
            $0.pathExtension.lowercased() == "mov" && ($0.lastPathComponent == source.lastPathComponent + ".ProRes.mov"
                || $0.lastPathComponent.hasPrefix(source.lastPathComponent + ".ProRes-"))
        }.sorted { $0.path < $1.path }
    }

    /// Header-only discovery; does not extract RPU or acquire the job's exclusive workspace lock.
    public func availableProRes(service: RPUService, runner: ToolRunner,
                                log: @escaping LogSink = { _ in }) throws -> [ProResMovie] {
        guard source.pathExtension.lowercased() != "mov" else { return [] }
        try runner.checkCancellation()
        let folder = try TemporaryStorage.operationDirectory(source, kind: "generate", root: options.remux.tempDirectory)
        let recordsFolder = try? AppDataStorage.directory(source: source, kind: "prores-index", recovery: true, create: false)
        var candidates: [URL] = [], invalid: Set<String> = []
        var records: [String: ProResRecord] = [:]
        let files = recordsFolder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        for index in files where index.pathExtension == "json" {
            guard let data = try? Data(contentsOf: index), let record = try? JSONDecoder().decode(ProResRecord.self, from: data) else { continue }
            guard (try? FileStamp(URL(fileURLWithPath: record.stamp.path))) == record.stamp
                || MOVMasteringMinimum.repaired(record.stamp) != nil else { invalid.insert(record.stamp.path); continue }
            records[record.stamp.path] = record
            candidates.append(URL(fileURLWithPath: record.stamp.path))
        }
        if let selected = options.prores, options.newProResID == nil {
            let url = URL(fileURLWithPath: selected.path)
            guard try FileStamp(url) == selected else { throw DoviRemuxerError(localized("Selected ProRes changed. Reload it.")) }
            candidates.insert(url, at: 0)
        }
        let resultDirectory = try outputURL().deletingLastPathComponent()
        let store = try WorkingFileStore(source: source, output: resultDirectory, temp: options.remux.tempDirectory, options: options.remux.workingFiles)
        var directories = [folder, try store.directory(.prores), source.deletingLastPathComponent(), resultDirectory]
        let custom = options.remux.workingFiles.prores.customDirectory
        if !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            directories.append(URL(fileURLWithPath: (custom as NSString).expandingTildeInPath))
        }
        var seenDirectories: Set<String> = []
        for directory in directories where seenDirectories.insert(directory.resolvingSymlinksInPath().path).inserted {
            candidates += proResFiles(in: directory)
        }
        guard !candidates.isEmpty else { return [] }
        let video = try service.videoDetails(source, runner: runner, log: log)
        let knownFEL: Bool?
        if let rpu = try service.existingOriginal(source, outputDirectory: resultDirectory, runner: runner, log: log) {
            knownFEL = try service.summary(rpu, runner: runner, log: log).enhancementLayer == "FEL"
        } else if let profile = video.dvProfile, profile != 7 { knownFEL = false }
        else { knownFEL = nil }
        let expectedFEL = options.reconstructFEL ? knownFEL : false
        var seenFiles: Set<String> = [], movies: [ProResMovie] = []
        for candidate in candidates where seenFiles.insert(candidate.resolvingSymlinksInPath().path).inserted {
            try runner.checkCancellation()
            guard FileManager.default.fileExists(atPath: candidate.path), !invalid.contains(candidate.resolvingSymlinksInPath().path) else { continue }
            var movie: ProResMovie
            do { movie = try ProResMovie.read(candidate, tools: service.tools, runner: runner, log: log) }
            catch {
                if error is CancellationError { throw error }
                try runner.checkCancellation()
                if options.newProResID == nil, options.prores?.path == candidate.resolvingSymlinksInPath().path { throw error }
                log(LogEvent(job: source.lastPathComponent, stage: "ProRes", source: candidate, level: .warning,
                             message: localized("Ignoring an unreadable working file: ") + candidate.path))
                continue
            }
            // Our own render without PQ tags came from a source tagged only in its container, so cm_analyze would read it as SDR.
            if movie.provenance != nil, !movie.declaresPQ { continue }
            if movie.provenance == nil {
                let expected = try records[movie.stamp.path]?.provenance ?? ProResProvenance(plan: self, video: video, fel: expectedFEL ?? false,
                    profile: options.prores == movie.stamp ? movie.bitstreamProfile : nil)
                movie = movie.accepting(expected, review: records[movie.stamp.path] == nil)
            }
            if try movie.matches(plan: self, video: video), expectedFEL == nil || movie.provenance?.fel == expectedFEL {
                // A filename match cannot establish FEL reconstruction before source RPU is available.
                if movie.needsReview, expectedFEL == nil { movie = movie.accepting(nil, review: true) }
                movies.append(movie)
            }
        }
        return movies.sorted { left, right in
            if left.stamp == options.prores { return right.stamp != options.prores }
            if right.stamp == options.prores { return false }
            let profile = options.profile ?? options.encoder.defaultProfile
            let a = left.encoder == options.encoder && left.profile == profile
            let b = right.encoder == options.encoder && right.profile == profile
            return a != b ? a : left.url.path < right.url.path
        }
    }
}

private struct ProResRecord: Codable {
    let stamp: FileStamp
    let provenance: ProResProvenance
}

extension GenerateJob {
    func rememberProRes(at url: URL, workspace: TaskWorkspace, provenance: ProResProvenance? = nil) throws {
        let movie = try ProResMovie.read(url, tools: tools, runner: runner, log: log)
        guard let value = movie.provenance ?? provenance else { throw DoviRemuxerError(localized("ProRes contains no provenance information.")) }
        let record = ProResRecord(stamp: movie.stamp, provenance: value)
        let directory = try AppDataStorage.directory(source: plan.source, kind: "prores-index", recovery: true)
        let name = workspace.sourceName + ".ProRes index-" + FileStamp.hash(movie.stamp.path).prefix(16) + ".json"
        try workspace.checkInputs()
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(TemporaryStorage.internalName(name)), options: .atomic)
        if movie.provenance == nil { workspace.emit("ProRes", .warning, localized("Run accepted a matching ProRes without provenance; its identity is recorded in App data. The MOV is unchanged.")) }
    }
}
