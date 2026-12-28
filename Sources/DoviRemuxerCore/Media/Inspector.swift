import Foundation
import CryptoKit

public struct FileStamp: Codable, Hashable, Sendable {
    public let path: String
    public let size: Int
    public let modified: Date
    public let identity: String?
    public init(_ url: URL) throws {
        let url = url.resolvingSymlinksInPath()
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard values[.type] as? FileAttributeType == .typeRegular,
              let size = values[.size] as? NSNumber, let date = values[.modificationDate] as? Date else {
            throw DoviRemuxerError(localized("Cannot read regular file: \(url.path)"))
        }
        path = url.path; self.size = size.intValue; modified = date
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        identity = (values[.systemFileNumber] as? NSNumber).map { "\(volume ?? "unknown"):\($0)" }
    }
    package var url: URL { URL(fileURLWithPath: path) }
    package var isCurrent: Bool { (try? FileStamp(url)) == self }
    func matchesMovedFile(_ original: FileStamp) -> Bool {
        // exFAT gives an empty file a new number when it is renamed.
        (identity == original.identity || size == 0) && size == original.size && modified == original.modified
    }
    public var key: String { Self.hash("\(path)|\(size)|\(modified.timeIntervalSince1970)|\(identity ?? "")") }
    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public final class Inspector: Sendable {
    static let dvProfileSampleSeconds = 2
    public let tools: Tools
    public let temp: URL
    public init(tools: Tools, temp: URL) { self.tools = tools; self.temp = temp }

    public func cached(_ url: URL) -> MediaAsset? {
        guard let stamp = try? FileStamp(url) else { return nil }
        return tools.metadata.asset(stamp)?.asset
    }

    public func fullText(_ url: URL, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> String {
        try MediaReport.fullText(url, tools: tools, runner: runner, log: log)
    }

    /// Starts the MediaInfo read that `inspect` needs after ffprobe, so both tools run together.
    package func readMediaInfo(_ url: URL, runner: ToolRunner, log: @escaping LogSink) {
        _ = try? tools.metadata.read(url.standardizedFileURL.resolvingSymlinksInPath(), query: .mediaInfo, tools: tools, runner: runner, log: log)
    }

    public func inspect(_ url: URL, sampleDV: Bool = false, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> MediaAsset {
        try runner.checkCancellation()
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        let stamp = try FileStamp(url)
        let cached = tools.metadata.asset(stamp)
        if let cached, !sampleDV || cached.sampledDV { return cached.asset }
        var asset = try cached?.asset ?? readMetadata(url, stamp: stamp, runner: runner, log: log)
        // Passive inspection never samples RPU; explicit confirmation may enrich metadata later.
        for i in asset.tracks.indices where asset.tracks[i].kind == .video && asset.tracks[i].codec == "hevc" && asset.tracks[i].dvProfile == nil {
            if sampleDV { asset.tracks[i].dvProfile = try sampleProfile(url, index: asset.tracks[i].index, stamp: stamp, runner: runner, log: log) }
            asset.tracks[i].dvUncertain = asset.tracks[i].dvProfile == nil
        }
        guard try FileStamp(url) == stamp else { throw DoviRemuxerError(localized("File changed while reading metadata: \(url.path)")) }
        tools.metadata.remember(asset, stamp: stamp, sampledDV: sampleDV)
        return asset
    }

    private func readMetadata(_ url: URL, stamp: FileStamp, runner: ToolRunner, log: @escaping LogSink) throws -> MediaAsset {
        let data = try tools.metadata.read(url, query: .probe, tools: tools, runner: runner, log: log)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let streams = json["streams"] as? [[String: Any]] else {
            throw DoviRemuxerError(localized("Invalid ffprobe metadata: \(url.path)"))
        }
        var tracks: [Track] = []
        var videoCount = 0
        let genericHandlers: Set<String> = ["VideoHandler", "SoundHandler", "SubtitleHandler", "TextHandler", "DataHandler"]
        for stream in streams {
            let disposition = stream["disposition"] as? [String: Int] ?? [:]
            guard disposition["attached_pic"] != 1, let type = stream["codec_type"] as? String,
                  let kind = TrackKind(rawValue: type == "subtitle" ? "subtitles" : type),
                  let index = stream["index"] as? Int, let codec = stream["codec_name"] as? String else { continue }
            let tags = stream["tags"] as? [String: String] ?? [:]
            var track = Track(source: url, index: index, kind: kind, codec: codec)
            track.sourceStamp = stamp
            track.language = Language.canonical(tags["language"] ?? "und")
            let handler = tags["handler_name"] ?? ""
            track.title = tags["title"] ?? tags["TITLE"] ?? tags["name"] ?? (genericHandlers.contains(handler) ? "" : handler)
            track.sourceTitle = track.title
            track.profile = stream["profile"] as? String; track.channels = stream["channels"] as? Int
            track.isDefault = disposition["default"] == 1; track.forced = disposition["forced"] == 1
            track.hearingImpaired = disposition["hearing_impaired"] == 1
            if kind == .subtitles, disposition["original"] == 1 { track.isOriginal = true }
            if kind != .video, disposition["comment"] == 1 { track.isCommentary = true }
            track.frameRate = stream["r_frame_rate"] as? String
            track.width = stream["width"] as? Int; track.height = stream["height"] as? Int
            let sideData = stream["side_data_list"] as? [[String: Any]] ?? []
            let dolbyVision = sideData.first { $0["dv_profile"] is Int }
            track.dvProfile = dolbyVision?["dv_profile"] as? Int
            track.hasDVConfiguration = track.dvProfile != nil
            track.dvSignalled = track.hasDVConfiguration
            if kind == .video {
                track.dvBLCompatibilityID = (dolbyVision?["dv_bl_signal_compatibility_id"] as? Int).flatMap {
                    (0...15).contains($0) ? $0 : nil
                }
                if codec == "hevc", !track.hasDVConfiguration { track.dolbyVisionHDR = DolbyVisionHDR(stream: stream) }
                let colorFields = ["color_primaries", "color_transfer", "color_space"].compactMap { stream[$0] as? String }
                    .filter { $0 != "unknown" && $0 != "unspecified" }
                let range = stream["color_range"] as? String
                if colorFields.count < 3, !colorFields.isEmpty || range == "pc" {
                    track.needsMP4ColorRecord = true
                } else if colorFields.isEmpty, range == "tv", ["mkv", "mp4"].contains(url.pathExtension.lowercased()) {
                    track.limitedRangeVideoIndex = videoCount
                }
                videoCount += 1
            }
            if codec == "hevc", ["hev1", "dvhe"].contains(stream["codec_tag_string"] as? String ?? "") {
                track.inBandHEVCParameters = true
            }
            tracks.append(track)
        }
        // The order of TS tracks differs between ffprobe and MediaInfo, and TrueHD shares its ID with an AC-3 core that MediaInfo omits.
        let isTransport = ["ts", "m2ts"].contains(url.pathExtension.lowercased())
        let trackIDs = isTransport ? Dictionary(uniqueKeysWithValues: streams.compactMap { stream in
            (stream["index"] as? Int).flatMap { index in VideoDetails.trackID(stream["id"]).map { (index, $0) } }
        }) : [:]
        try refineMetadata(&tracks, trackIDs: trackIDs, input: url, runner: runner, log: log)
        if let pair = DualTrackDV7.read(json, source: url), let index = tracks.firstIndex(where: { $0.index == pair.base }) {
            var base = tracks.remove(at: index)
            base.dualTrackDV7 = pair
            base.dvProfile = 7
            base.dvSignalled = true
            base.dolbyVisionHDR = nil
            tracks.removeAll { $0.index == pair.enhancement }
            tracks.insert(base, at: 0)
        }
        let attachments = streams.compactMap { stream -> Attachment? in
            let disposition = stream["disposition"] as? [String: Int] ?? [:]
            guard stream["codec_type"] as? String == "attachment" || disposition["attached_pic"] == 1,
                  let index = stream["index"] as? Int else { return nil }
            let tags = stream["tags"] as? [String: String] ?? [:]
            return Attachment(id: index, name: tags["filename"] ?? tags["title"] ?? "Attachment \(index)")
        }
        let format = json["format"] as? [String: Any] ?? [:]
        let duration = (format["duration"] as? String).flatMap(Double.init)
        let tags = format["tags"] as? [String: String] ?? [:]
        var asset = MediaAsset(url: url, tracks: tracks, duration: duration, chapterCount: (json["chapters"] as? [Any])?.count ?? 0, attachments: attachments, title: tags["title"] ?? tags["TITLE"])
        if let pair = asset.dualTrackDV7 {
            for stream in streams {
                guard let index = stream["index"] as? Int, index == pair.base || index == pair.enhancement,
                      let rate = (stream["bit_rate"] as? String).flatMap(Double.init),
                      let seconds = (stream["duration"] as? String).flatMap(Double.init) ?? duration else { continue }
                let bytes = rate * seconds / 8
                if bytes.isFinite, bytes > 0 { asset.dualTrackLayerSizes[index] = bytes }
            }
        }
        return asset
    }

    private func refineMetadata(_ tracks: inout [Track], trackIDs: [Int: Int], input: URL, runner: ToolRunner, log: @escaping LogSink) throws {
        let indices = tracks.indices.filter { tracks[$0].kind == .audio }
        let formats: [String: String] = ["dts": "DTS", "truehd": "MLP FBA", "mlp": "MLP FBA", "eac3": "E-AC-3", "ac3": "AC-3"]
        let supportsContainerColor = ["mkv", "mp4"].contains(input.pathExtension.lowercased())
        let needsVideoMetadata = tracks.contains { track in
            track.kind == .video && track.codec == "hevc"
                && (track.dvProfile == nil || track.dvProfile == 7 || supportsContainerColor)
        }
        guard needsVideoMetadata || indices.contains(where: { formats[tracks[$0].codec] != nil }) else { return }
        let data = try tools.metadata.read(input, query: .mediaInfo, tools: tools, runner: runner, log: log)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = json["media"] as? [String: Any], let items = media["track"] as? [[String: Any]] else {
            throw DoviRemuxerError(localized("Invalid MediaInfo metadata."))
        }
        /// Nil when the tracks cannot be paired.
        func pairs(_ type: String, _ indices: [Int], in tracks: [Track]) -> [(Int, [String: Any])]? {
            let items = items.filter { $0["@type"] as? String == type }
            guard !trackIDs.isEmpty else { return items.count == indices.count ? Array(zip(indices, items)) : nil }
            return indices.compactMap { index in
                guard let id = trackIDs[tracks[index].index] else { return nil }
                return items.first { VideoDetails.trackID($0["ID"]) == id }.map { (index, $0) }
            }
        }
        if let videos = pairs("Video", tracks.indices.filter { tracks[$0].kind == .video }, in: tracks) {
            for (index, item) in videos {
                if tracks[index].limitedRangeVideoIndex != nil {
                    if Track.overridesFullColorRange(item) { tracks[index].needsMP4ColorRecord = true }
                    tracks[index].limitedRangeVideoIndex = nil
                }
                let hdr = item["HDR_Format"] as? String ?? ""
                tracks[index].dvSignalled = tracks[index].dvSignalled || hdr.localizedCaseInsensitiveContains("Dolby Vision")
                if tracks[index].dvProfile == nil, tracks[index].dvSignalled,
                   let profile = item["HDR_Format_Profile"] as? String,
                   let match = profile.firstMatch(of: #/(?:dvhe|dvav)\.([0-9]{2})(?:\.|\b)/#) {
                    tracks[index].dvProfile = Int(match.1)
                }
                if tracks[index].dvProfile == 7, let layers = item["HDR_Format_Settings"] as? String {
                    tracks[index].enhancementLayer = ["FEL", "MEL"].first { layers.contains($0) }
                }
                if supportsContainerColor, tracks[index].codec == "hevc", tracks[index].dvProfile != 7 {
                    tracks[index].exportHEVCColorFilter = Self.exportHEVCColorFilter(item)
                }
            }
        }
        guard let audio = pairs("Audio", indices, in: tracks) else {
            log(LogEvent(job: input.lastPathComponent, stage: LogStage.metadata, source: input, level: .warning, message: localized("MediaInfo and ffprobe report different audio counts. Original track names were preserved.")))
            return
        }
        for (index, item) in audio {
            guard let expected = formats[tracks[index].codec] else { continue }
            // A format name would hide what the commentary is.
            if tracks[index].isCommentaryTrack, !tracks[index].title.isEmpty { continue }
            // MediaInfo reports E-AC-3 with an AC-3 core as AC-3.
            let format = (item["Format"] as? String).map { tracks[index].codec == "eac3" && $0 == "AC-3" ? expected : $0 }
            guard let format, format.hasPrefix(expected) || (tracks[index].codec == "truehd" && format.hasPrefix("TrueHD")) else {
                log(LogEvent(job: input.lastPathComponent, stage: LogStage.metadata, source: input, level: .warning, message: localized("Cannot confirm audio format #\(tracks[index].index) in MediaInfo. Original name preserved.")))
                continue
            }
            let features = item["Format_AdditionalFeatures"] as? String ?? ""
            let channels = (item["Channels"] as? Int) ?? (item["Channels"] as? String).flatMap(Int.init)
            if let title = AudioTrackName.make(format: format + " " + features, channels: channels, layout: item["ChannelLayout"] as? String ?? "", mode: item["Format_Settings_Mode"] as? String) {
                tracks[index].title = title
                tracks[index].automaticTitle = title
            }
        }
    }

    private static func exportHEVCColorFilter(_ video: [String: Any]) -> String? {
        // MediaInfo identifies values which would disappear when the container is removed.
        let fields: [(String, [String: Int])] = [
            ("colour_primaries", ["BT.709": 1, "BT.601 PAL": 5, "BT.601 NTSC": 6, "BT.2020": 9, "Display P3": 12]),
            ("transfer_characteristics", ["BT.709": 1, "BT.470 System M": 4, "BT.470 System B/G": 5, "BT.601": 6, "sRGB/sYCC": 13,
                                          "BT.2020 (10-bit)": 14, "BT.2020 (12-bit)": 15, "PQ": 16, "HLG": 18]),
            ("matrix_coefficients", ["BT.709": 1, "BT.470 System B/G": 5, "BT.601": 6, "BT.2020 non-constant": 9, "BT.2020 constant": 10])
        ]
        var options = fields.compactMap { key, values -> String? in
            guard video[key + "_Source"] as? String == "Container", let label = video[key] as? String, let value = values[label] else { return nil }
            return "\(key)=\(value)"
        }
        if video["colour_range_Source"] as? String == "Container", let range = video["colour_range"] as? String,
           let flag = ["Limited": 0, "Full": 1][range] {
            options.append("video_full_range_flag=\(flag)")
        }
        guard !options.isEmpty else { return nil }
        return "hevc_mp4toannexb,hevc_metadata=" + options.joined(separator: ":")
    }

    private struct SampleResult: Codable { let profile: Int? }
    public func confirmProfile(_ track: Track, outputDirectory: URL? = nil, service: RPUService? = nil, runner: ToolRunner, log: @escaping LogSink) throws -> Track {
        var result = track
        result.dvUncertain = false
        let stamp = try FileStamp(track.source)
        // Full extraction is an explicit operation. MP4 confirmation stays bounded to 2 s.
        let service = service ?? RPUService(tools: tools, temp: temp)
        // Stream indices include audio and subtitles; the first video need not be stream zero.
        let primaryVideo = try track.index == 0 || inspect(track.source, runner: runner, log: log).tracks.video?.index == track.index
        if primaryVideo, let existing = try service.existingOriginal(track.source, outputDirectory: outputDirectory, runner: runner, log: log) {
            result.dvProfile = try service.summary(existing, runner: runner, log: log).profile
        } else if primaryVideo, service.hasNoRPU(track.source) {
            result.dvProfile = nil
        } else {
            result.dvProfile = try sampleProfile(track.source, index: track.index, stamp: stamp, runner: runner, log: log)
            result.dvUncertain = result.dvProfile == nil && track.dvSignalled
        }
        guard try FileStamp(track.source) == stamp else { throw DoviRemuxerError(localized("File changed during DV analysis: \(track.source.path)")) }
        return result
    }
    private func sampleProfile(_ input: URL, index: Int, stamp: FileStamp, runner: ToolRunner, log: @escaping LogSink) throws -> Int? {
        let lease = try TemporarySourceLease(input: input, root: temp)
        defer { withExtendedLifetime(lease) {} }
        let folder = try TemporaryStorage.operationDirectory(input, kind: "profile-\(index)-sample", root: temp)
        let marker = try AppDataStorage.directory(source: input, kind: "profile-\(index)-\(stamp.key)").appendingPathComponent("profile.json")
        if let data = try? Data(contentsOf: marker), let cached = try? JSONDecoder().decode(SampleResult.self, from: data) { return cached.profile }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rpu = folder.appendingPathComponent("sample-" + UUID().uuidString + ".partial.bin")
        defer { try? FileManager.default.removeItem(at: rpu) }
        let diagnostic = NoRPUResult(), doviTool = tools["dovi_tool"]
        let forward: LogSink = { event in
            if !diagnostic.observe(event, tool: doviTool.lastPathComponent) { log(event) }
        }
        log(LogEvent(job: input.lastPathComponent, stage: "DV sample", source: input, level: .stage, message: localized("Detecting profile from a 2 s sample.")))
        var extract = ["-v", "error", "-i", input.path, "-map", "0:\(index)", "-t", String(Self.dvProfileSampleSeconds)]
        extract += ["-c:v", "copy", "-f", "hevc", "pipe:1"]
        do {
            _ = try runner.pipeline([
                ToolCommand(tools["ffmpeg"], extract),
                ToolCommand(tools["dovi_tool"], ["extract-rpu", "-o", rpu.path, "-"], allowedExitCodes: [0, 1])
            ], job: input.lastPathComponent, stage: "DV sample", source: input, log: forward)
        } catch let failure as ToolFailure where diagnostic.explains(failure, tools: tools) {
            // dovi_tool can rule out an RPU and close the pipe before FFmpeg finishes the sample.
        }
        var profile: Int?
        if !diagnostic.absent {
            let summary = try runner.run(ToolCommand(tools["dovi_tool"], ["info", "-s", rpu.path]), job: input.lastPathComponent, stage: "DV sample", source: input, capture: true, log: log)
            profile = try RPUSummary(text: String(decoding: summary, as: UTF8.self)).profile
        }
        try JSONEncoder().encode(SampleResult(profile: profile)).write(to: marker, options: .atomic)
        return profile
    }
}

final class NoRPUResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var absent: Bool { lock.withLock { value } }

    @discardableResult func observe(_ event: LogEvent, tool: String) -> Bool {
        guard event.level == .tool, event.tool == tool, event.message.hasPrefix("Error: No RPU was found") else { return false }
        lock.withLock { value = true }
        return true
    }

    func explains(_ failure: ToolFailure, tools: Tools) -> Bool {
        // FFmpeg returns AVERROR(EPIPE); only the low byte is available as its process status.
        absent && (failure.command.executable == tools["dovi_tool"] && failure.exitCode == 1
                   || failure.command.executable == tools["ffmpeg"] && failure.exitCode == 256 - EPIPE)
    }
}
