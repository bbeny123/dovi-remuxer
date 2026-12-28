import Foundation
import Synchronization

public enum OutputFormat: String, CaseIterable, Sendable, Codable { case auto, mkv, mp4 }

public struct RemuxOptions: Hashable, Sendable, Codable {
    public var format: OutputFormat = .auto
    public var title: String
    public var filename: String
    public var outputDirectory: URL
    public var tempDirectory: URL
    public var createSubfolder = false
    public var keepYear = false
    public var keepChapters = true
    public var copyExternalSRT = true
    public var sampleSeconds: Double?
    public var rpu = RemuxRPUOptions()
    public var workingFiles = WorkingFiles()
    public var videoTimestamps: URL?
    public var replacementVideoOffset: Double = 0
    // Keep the remaining tracks on the same timeline after replacing the main video.
    var replacementSourceOffset: Double?
    var replacementVideoMetadata: RemuxVideoMetadata?
    public var sourceOffsets: [String: Double] = [:]
    public var chapterSource: URL?
    // Delta from the chapter source's original timestamps to the output timeline.
    var chapterTimestampOffset: Double?
    public var appliedRPU: RemuxRPUOptions {
        var rules = rpu
        if !rules.enabled || sampleSeconds != nil || rules.offset == 0 { rules.offset = nil }
        if sampleSeconds != nil { rules.lastCut = false }
        return rules
    }
    init(title: String, filename: String, outputDirectory: URL, tempDirectory: URL) {
        self.title = title; self.filename = filename
        self.outputDirectory = outputDirectory; self.tempDirectory = tempDirectory
    }
    /// Output settings that do not affect a Hybrid or Generate working file.
    static let unrelatedToRecipe = RemuxOptions(title: "", filename: "", outputDirectory: URL(fileURLWithPath: "/"), tempDirectory: URL(fileURLWithPath: "/"))
    public init(input: URL, configuration: Configuration) {
        let name = MediaName(input).output(keepYear: configuration.keepYear)
        self.init(title: name.title, filename: name.filename, outputDirectory: input.deletingLastPathComponent(), tempDirectory: configuration.tempURL)
        createSubfolder = configuration.createSubfolder; keepYear = configuration.keepYear
        copyExternalSRT = configuration.copyExternalSRT
        workingFiles = configuration.workingFiles
    }
    /// The output directory, with the title subfolder when enabled.
    func destinationDirectory(for source: URL) throws -> URL {
        guard createSubfolder else { return outputDirectory }
        return outputDirectory.appendingPathComponent(try MediaName(source).subfolder(title: title, keepYear: keepYear), isDirectory: true)
    }
}

public struct RemuxRequest: Hashable, Sendable {
    public var asset: MediaAsset
    public var tracks: [Track]
    public var additionalAssets: [MediaAsset]
    public var assets: [MediaAsset] { [asset] + additionalAssets }
    public var options: RemuxOptions
    var includesEmptySampleSubtitleCopies = false
    public init(asset: MediaAsset, tracks: [Track], options: RemuxOptions, additionalAssets: [MediaAsset] = []) {
        self.asset = asset; self.tracks = tracks; self.options = options; self.additionalAssets = additionalAssets
    }
    public var chosen: [Track] {
        TrackKind.allCases.flatMap { kind in tracks.filter { $0.selected && $0.kind == kind } }
    }
    /// Dolby Vision profile of the output, when known before Run.
    private var outputDVProfile: Int? {
        guard let video = chosen.video else { return nil }
        return options.appliedRPU.converts(video) ? 8 : video.dvProfile
    }
    public var mp4Problems: [String] {
        (outputDVProfile == 7 ? [localized("Dolby Vision Profile 7")] : []) + Self.mp4Problems(tracks: tracks, assets: assets)
    }
    /// Selected tracks and attachments that MP4 cannot hold.
    static func mp4Problems(tracks: [Track], assets: [MediaAsset]) -> [String] {
        let tracks = tracks.filter(\.selected)
        var problems: [String] = []
        if tracks.contains(where: { $0.kind == .audio && $0.lossless }) { problems.append(localized("lossless audio")) }
        if tracks.contains(where: { $0.codec == "aac_latm" }) { problems.append(localized("LATM audio")) }
        if tracks.contains(where: { $0.kind == .subtitles && $0.bitmap }) { problems.append(localized("bitmap subtitles")) }
        if assets.contains(where: { $0.attachments.contains(where: \.selected) }) { problems.append(localized("attachments")) }
        return problems
    }
    public var resolvedFormat: OutputFormat {
        if chosen.contains(where: { $0.dualTrackDV7 != nil }) { return .mkv }
        if options.format != .auto { return options.format }
        let profile = outputDVProfile
        return (profile == 5 || profile == 8) && mp4Problems.isEmpty ? .mp4 : .mkv
    }
    public var warnings: [String] {
        var result: [String] = []
        if hasTitleWarning { result.append(localized("Metadata title is empty.")) }
        if hasAudioOrderWarning {
            result.append(localized("Lossy audio precedes lossless audio."))
        }
        if hasDVWarning {
            result.append(localized("DV is signalled, but its profile is unverified."))
        }
        return result
    }
    public var hasTitleWarning: Bool { options.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var hasAudioOrderWarning: Bool {
        let audio = chosen.filter { $0.kind == .audio }
        guard let lossless = audio.firstIndex(where: \.lossless) else { return false }
        return audio[..<lossless].contains { !$0.lossless }
    }
    public var hasDVWarning: Bool {
        resolvedFormat == .mp4 && chosen.contains { $0.kind == .video && $0.dvUncertain && $0.dvSignalled }
    }
    public func plan() throws -> RemuxPlan {
        let tracks = chosen
        let rpu = options.appliedRPU
        if let video = tracks.first(where: { rpu.applies(to: $0) }) {
            try rpu.validate(width: video.width, height: video.height)
        }
        if let seconds = options.sampleSeconds, !seconds.isFinite || seconds <= 0 || seconds >= 10_000_000_000 {
            throw DoviRemuxerError(localized("Sample duration must be a positive number of seconds."))
        }
        if options.sampleSeconds != nil, tracks.contains(where: { $0.dualTrackDV7 != nil }) {
            throw DoviRemuxerError(DualTrackDV7.sampleMessage)
        }
        let replacementSourceOffset = options.replacementSourceOffset ?? 0
        guard options.sourceOffsets.values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000_000 }),
              replacementSourceOffset.isFinite, abs(replacementSourceOffset) < 1_000_000_000 else {
            throw DoviRemuxerError(localized("Invalid source time offset."))
        }
        guard tracks.filter({ $0.kind == .video }).count == 1 else { throw DoviRemuxerError(localized("Select exactly one video track.")) }
        if asset.dualTrackDV7 != nil, options.videoTimestamps == nil, !tracks.contains(where: { $0.dualTrackDV7 != nil }) {
            throw DoviRemuxerError(DualTrackDV7.replacementMessage)
        }
        guard Set(tracks.map(\.id)).count == tracks.count else { throw DoviRemuxerError(localized("The same track was added more than once.")) }
        for track in tracks {
            guard let language = track.muxLanguage else { continue }
            guard (2...3).contains(language.count), language.utf8.allSatisfy({ (97...122).contains($0) }) else {
                throw DoviRemuxerError(localized("Invalid language code: \(language)"))
            }
        }
        if resolvedFormat == .mp4, !mp4Problems.isEmpty { throw DoviRemuxerError(localized("MP4 unavailable: \(mp4Problems.joined(separator: ", "))")) }
        let filename = try MediaName.safeComponent(options.filename) + (options.sampleSeconds == nil ? "" : ".sample")
        // Keep the planned path stable before and after the output directory exists.
        let directory = try options.destinationDirectory(for: asset.url).standardized
        let output = directory.appendingPathComponent(filename + "." + resolvedFormat.rawValue)
        let inputs = Set((assets.map(\.url) + tracks.map(\.source)).map { $0.resolvingSymlinksInPath() })
        guard !inputs.contains(output.resolvingSymlinksInPath()) else { throw RemuxConflict(destination: output) }
        var copies: [SubtitleCopy] = []
        var used = Set<String>()
        for track in tracks where options.copyExternalSRT && track.isExternal && track.copyAlongside && track.kind == .subtitles {
            let suffix = track.filenameLanguage + track.filenameFlags
            var name = "\(filename).\(suffix).srt", number = 2
            while used.contains(name) { name = "\(filename).\(suffix).\(number).srt"; number += 1 }
            let copy = SubtitleCopy(source: track.source, destination: directory.appendingPathComponent(name),
                                    offset: options.sourceOffsets[track.source.resolvingSymlinksInPath().path] ?? 0,
                                    sampleSeconds: options.sampleSeconds)
            if options.sampleSeconds != nil, !includesEmptySampleSubtitleCopies, try copy.data().isEmpty { continue }
            used.insert(name)
            copies.append(copy)
        }
        return RemuxPlan(request: self, output: output, subtitles: copies)
    }
}

public struct SubtitleCopy: Equatable, Sendable {
    private struct Sample: Hashable { let source: FileStamp; let offset: Double; let seconds: Double? }
    // Reuse tiny transformed copies across planning, validation and publication.
    private static let preparedContents = Mutex(LRUCache<Sample, Data>(capacity: 256))
    public let source: URL
    public let destination: URL
    public var offset: Double = 0
    public var sampleSeconds: Double? = nil
    func checkExistingDestination() throws {
        if FileManager.default.fileExists(atPath: destination.path), try data() != Data(contentsOf: destination) {
            throw RemuxConflict(destination: destination)
        }
    }
    public func data() throws -> Data {
        guard offset.isFinite, abs(offset) < 1_000_000_000 else { throw DoviRemuxerError(localized("Invalid subtitle time offset.")) }
        guard offset != 0 || sampleSeconds != nil else { return try Data(contentsOf: source) }
        let stamp = try FileStamp(source)
        let sample = Sample(source: stamp, offset: offset, seconds: sampleSeconds)
        if let cached = Self.preparedContents.withLock({ $0[sample] }) { return cached }
        let data = try Data(contentsOf: source)
        let prepared = try RemuxSubtitles.adjust(SubtitleEncoding.decode(data).text, offset: offset, until: sampleSeconds)
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("File changed while reading metadata: \(source.path)")) }
        if prepared.count <= 32 * 1024 { Self.preparedContents.withLock { $0[sample] = prepared } }
        return prepared
    }
}

public struct RemuxPlan: Equatable, Sendable {
    public let request: RemuxRequest
    public let output: URL
    public let subtitles: [SubtitleCopy]
    public var format: OutputFormat { request.resolvedFormat }
    package func updatingPreviewTitle(_ title: String) -> Self? {
        if request.options.createSubfolder {
            guard let folder = try? MediaName(request.asset.url).subfolder(title: title, keepYear: request.options.keepYear),
                  folder == output.deletingLastPathComponent().lastPathComponent else { return nil }
        }
        var updated = request
        updated.options.title = title
        return Self(request: updated, output: output, subtitles: subtitles)
    }
    package var joinsDV7: Bool { request.chosen.contains { $0.dualTrackDV7 != nil } }
    package var rebuildsMKVVideo: Bool { joinsDV7 || restoresMKVDV }
    var preparesVideo: Bool { fixesRPU || rebuildsMKVVideo }
    public var fixesRPU: Bool {
        let rules = request.options.appliedRPU
        return request.chosen.contains { rules.applies(to: $0) }
    }
    public var convertsP7: Bool {
        let rules = request.options.appliedRPU
        return request.chosen.contains { rules.converts($0) }
    }
    var fixesOnlyStartingConsecutiveCuts: Bool? {
        request.options.sampleSeconds != nil && request.options.rpu.edgeCuts && fixesRPU ? true : nil
    }
    package var clipsMKVSubtitles: Bool {
        format == .mkv && request.options.sampleSeconds != nil
            && request.chosen.contains(where: RemuxSubtitles.clipsInMKVSample)
    }
    var expectedDVCompatibilityID: Int? {
        guard let video = request.chosen.first else { return nil }
        if format == .mp4 {
            if let id = video.dvBLCompatibilityID { return id }
            if video.dvProfile == 8, restoresMP4DV { return video.dolbyVisionHDR?.rawValue }
        } else if request.options.replacementVideoMetadata != nil, video.dvProfile == 8,
                  let id = video.dvBLCompatibilityID, DolbyVisionHDR(rawValue: id) != nil {
            return id
        }
        return nil
    }
    public var restoresMKVDV: Bool { videoNeedingMKVDVRecord != nil }
    public var restoresMP4DV: Bool { videoNeedingMP4DVRecord != nil }
    var videoNeedingMKVDVRecord: Track? {
        guard format == .mkv, !joinsDV7 else { return nil }
        return request.chosen.first { $0.kind == .video && $0.dvProfile != nil && $0.canRestoreMKVDVRecord }
    }
    var videoNeedingMP4DVRecord: Track? {
        guard format == .mp4, let video = videoWithoutDVRecord, video.dvProfile == 5 || video.dvProfile == 8,
              ["mkv", "mp4", "ts", "m2ts"].contains(video.source.pathExtension.lowercased()) else { return nil }
        return video
    }
    private var videoWithoutDVRecord: Track? {
        guard let video = request.chosen.video,
              video.codec == "hevc", video.dvProfile != nil, !video.hasDVConfiguration else { return nil }
        return video
    }
    var rawVideoForMP4: Track? {
        guard format == .mp4, let video = request.chosen.video,
              video.source.pathExtension.lowercased() == "hevc" else { return nil }
        return video
    }

    public var rpuOutput: URL? {
        guard fixesRPU, request.options.rpu.saveRPU, let video = request.chosen.video else { return nil }
        return output.deletingLastPathComponent().appendingPathComponent(video.source.lastPathComponent + (request.options.sampleSeconds == nil ? ".Fixed.bin" : ".Fixed.sample.bin"))
    }
    public var outputFiles: [URL] { [output] + subtitles.map(\.destination) + [rpuOutput].compactMap { $0 } }
    public var sources: [URL] {
        var sources = [request.asset.url]
        for track in request.chosen where !sources.contains(track.source) { sources.append(track.source) }
        for asset in request.additionalAssets where asset.attachments.contains(where: \.selected) || request.chaptersSource == asset.url {
            if !sources.contains(asset.url) { sources.append(asset.url) }
        }
        return sources
    }
    /// mkvmerge reads any argument that starts with @ as an options file.
    var setsTitleAfterMux: Bool { format == .mkv && request.options.title.hasPrefix("@") }
    public var inputFiles: [URL] {
        sources + (fixesRPU && request.options.rpu.l5 == .file ? [request.options.rpu.l5File].compactMap { $0 } : [])
            + [request.options.videoTimestamps].compactMap { $0 }
    }
    public func command(to output: URL, tools: Tools, preparedMKV: URL? = nil, chapters: URL? = nil, writingApplication: String?,
                        writeColorRecord: Bool = false, mkvTimestampScale: Int? = nil) throws -> ToolCommand {
        let tracks = request.chosen
        let chapterFile = try chapters ?? request.shiftedChaptersFile()
        let sources = self.sources
        if format == .mkv {
            var args = ["-o", output.path, "--title", setsTitleAfterMux ? "" : request.options.title]
            if let scale = mkvTimestampScale, scale != 1_000_000 {
                args += ["--timestamp-scale", String(scale)]
            }
            if let seconds = request.options.sampleSeconds {
                // A short primary video can run out before mkvmerge finds the next split keyframe.
                args += ["--split", "parts:00:00:00-" + (try MediaTime.timestamp(seconds)), "--stop-after-video-ends"]
            }
            if let chapterFile { args += ["--chapters", chapterFile.path] }
            let order = try tracks.map { track -> String in
                guard let id = track.mkvID, let file = sources.firstIndex(of: track.source) else {
                    throw DoviRemuxerError(localized("Unknown mkvmerge ID: \(track.displayName)"))
                }
                return "\(file):\(id)"
            }
            args += ["--track-order", order.joined(separator: ",")]
            for source in sources {
                let selected = tracks.filter { $0.source == source }
                for (kind, include, exclude) in [(TrackKind.video, "--video-tracks", "--no-video"), (.audio, "--audio-tracks", "--no-audio"), (.subtitles, "--subtitle-tracks", "--no-subtitles")] {
                    let ids = selected.filter { $0.kind == kind }.compactMap(\.mkvID)
                    args += ids.isEmpty ? [exclude] : [include, ids.map(String.init).joined(separator: ",")]
                }
                let media = request.assets.first { $0.url == source }
                let attachments = try (media?.attachments ?? []).filter(\.selected).map { attachment in
                    guard let id = attachment.mkvID else { throw DoviRemuxerError(localized("Unknown mkvmerge attachment ID: \(attachment.name)")) }
                    return String(id)
                }
                args += attachments.isEmpty ? ["--no-attachments"] : ["--attachments", attachments.joined(separator: ",")]
                if source != request.chaptersSource || chapterFile != nil { args += ["--no-chapters"] }
                else {
                    let shift = Int64((request.chapterShift(for: source) * 1000).rounded())
                    if shift != 0 { args += ["--chapter-sync", String(shift)] }
                }
                if source != request.asset.url { args += ["--no-global-tags"] }
                let charset = try subtitleCharset(for: source, tracks: selected)
                for track in selected {
                    let id = track.mkvID!
                    if let charset, track.isExternal, track.kind == .subtitles { args += ["--sub-charset", "\(id):\(charset)"] }
                    let offset = mkvSyncOffset(for: source)
                    if offset != 0 { args += ["--sync", "\(id):\(offset)"] }
                    let originalLanguage = track.isExternal && track.languageOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? track.mkvLanguageTag : nil
                    if let language = originalLanguage ?? track.muxLanguage { args += ["--language", "\(id):\(language)"] }
                    args += ["--track-name", "\(id):\(track.title)",
                             "--default-track-flag", "\(id):\(track.isDefault ? 1 : 0)", "--forced-display-flag", "\(id):\(track.forced ? 1 : 0)"]
                    // mkvmerge keeps these flags only from MKV. A clipped subtitle is rebuilt from SRT, which has none.
                    if source.pathExtension.lowercased() != "mkv" || track.kind == .subtitles && request.options.sampleSeconds != nil {
                        if track.hearingImpaired { args += ["--hearing-impaired-flag", "\(id):1"] }
                        if track.isOriginal == true { args += ["--original-flag", "\(id):1"] }
                        if track.isCommentary == true { args += ["--commentary-flag", "\(id):1"] }
                    }
                    if source.pathExtension.lowercased() == "hevc" {
                        let rate = try rawFrameRate(track)
                        args += ["--default-duration", "\(id):\(rate)fps"]
                    }
                    if let metadata = request.options.replacementVideoMetadata, track.kind == .video {
                        args += metadata.arguments(id: id)
                    }
                    if track.kind == .video, let timestamps = request.options.videoTimestamps { args += ["--timestamps", "\(id):\(timestamps.path)"] }
                }
                args.append("=" + source.path)
            }
            return RemuxMux.matroska(tools, args)
        }
        let videoSource = tracks.video?.source
        let preparedSource = preparedMKV == nil ? nil : videoSource
        var args = ["-hide_banner", "-nostdin", "-n", "-stats", "-loglevel", "error", "-xerror"]
        for source in sources {
            let offset = ffmpegInputOffset(for: source, videoSource: videoSource)
            if offset != 0 { args += ["-itsoffset", String(offset)] }
            if source == preparedSource, let preparedMKV {
                args += ["-i", preparedMKV.path]
                continue
            }
            if source.pathExtension.lowercased() == "hevc", let video = tracks.first(where: { $0.source == source && $0.kind == .video }) {
                let rate = try rawFrameRate(video)
                args += ["-r", rate]
            }
            if let charset = try subtitleCharset(for: source, tracks: tracks) { args += ["-sub_charenc", charset] }
            args += ["-i", source.path]
        }
        if let chapterFile { args += ["-f", "ffmetadata", "-i", chapterFile.path] }
        for track in tracks {
            let index = track.source == preparedSource && track.kind == .video ? 0 : track.index
            args += ["-map", "\(sources.firstIndex(of: track.source)!):\(index)"]
        }
        args += ["-map_metadata", "0", "-map_chapters", chapterFile != nil ? String(sources.count) : request.chaptersSource.flatMap { sources.firstIndex(of: $0) }.map(String.init) ?? "-1",
                 "-c:v", "copy", "-bsf:v", VideoTimestamps.increasingDTS, "-c:a", "copy", "-strict", "-2", "-metadata", "title=" + request.options.title]
        if let writingApplication { args += ["-metadata", "encoding_tool=" + writingApplication] }
        if writeColorRecord || tracks.first?.needsMP4ColorRecord == true { args += ["-movflags", "+write_colr"] }
        if let video = tracks.first, video.codec == "hevc" { args += ["-tag:v", video.mp4HEVCSampleEntry] }
        for (i, track) in tracks.enumerated() {
            if track.kind == .subtitles { args += ["-c:\(i)", track.codec == "mov_text" ? "copy" : "mov_text"] }
            if let language = track.muxLanguage {
                args += ["-metadata:s:\(i)", "language=" + language]
            }
            // Relative changes retain commentary and accessibility flags from the input. External SRT has none.
            var flags = (track.isDefault ? "+default" : "-default") + (track.forced ? "+forced" : "-forced")
            if track.isExternal {
                flags += (track.hearingImpaired ? "+hearing_impaired" : "") + (track.isCommentary == true ? "+comment" : "")
            }
            args += ["-metadata:s:\(i)", "handler_name=" + track.title, "-metadata:s:\(i)", "title=" + track.title,
                     "-disposition:\(i)", flags]
        }
        let subtitles = tracks.filter { $0.kind == .subtitles }
        var subtitleFilters: [String] = []
        // A cue before zero adds an edit list that readers ignore for subtitles, so every later cue would shift. mkvmerge drops such cues too.
        if subtitles.contains(where: { ffmpegInputOffset(for: $0.source, videoSource: videoSource) < 0 }) { subtitleFilters.append("noise=drop='lt(pts,0)'") }
        if let seconds = request.options.sampleSeconds, !subtitles.isEmpty {
            subtitleFilters.append("setts=duration='max(0,min(DURATION,\(seconds)/TB-PTS))'")
        }
        if !subtitleFilters.isEmpty { args += ["-bsf:s", subtitleFilters.joined(separator: ",")] }
        if let seconds = request.options.sampleSeconds { args += ["-t", String(seconds)] }
        args += ["-f", "mp4", output.path]
        return ToolCommand(tools["ffmpeg"], args)
    }

    func muxOffset(for source: URL) -> Double {
        let offset = request.options.sourceOffsets[source.resolvingSymlinksInPath().path] ?? 0
        return source == request.asset.url ? offset + (request.options.replacementSourceOffset ?? 0) : offset
    }

    func mkvSyncOffset(for source: URL) -> Int64 {
        Int64((muxOffset(for: source) * 1000).rounded())
    }

    func ffmpegInputOffset(for source: URL, videoSource: URL?) -> Double {
        muxOffset(for: source) + (source == videoSource ? request.options.replacementVideoOffset : 0)
    }

    private func subtitleCharset(for source: URL, tracks: [Track]) throws -> String? {
        guard tracks.contains(where: { $0.source == source && $0.isExternal && $0.kind == .subtitles }) else { return nil }
        let data = try Data(contentsOf: source)
        // The text demuxers handle Unicode BOMs before applying these legacy charset options.
        switch try? SubtitleEncoding.decode(data).encoding {
        case .windows1250: return "WINDOWS-1250"
        case .windows1251: return "WINDOWS-1251"
        case .windows1252: return "WINDOWS-1252"
        case .latin2: return "ISO-8859-2"
        case .macRoman: return "MACINTOSH"
        default: return nil
        }
    }

    func rawFrameRate(_ track: Track) throws -> String {
        // A raw stream has no timestamps; retain the main source's playback rate.
        let sourceRate = request.asset.tracks.video?.frameRate
        let rate = request.options.videoTimestamps == nil ? sourceRate ?? track.frameRate : track.frameRate ?? sourceRate
        guard let rate, rate != "0/0", rate != "0", !rate.isEmpty else {
            throw DoviRemuxerError(localized("Cannot determine frame rate for replacement HEVC."))
        }
        return rate
    }
}
