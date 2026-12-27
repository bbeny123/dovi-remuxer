import Foundation

enum VideoTimestamps {
    static func validateDualTrackMP4(_ source: URL, baseIndex: Int, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws {
        guard source.pathExtension.lowercased() == "mp4" else { return }
        try validateMP4Preroll(source, videoIndex: baseIndex, tools: tools, runner: runner, log: log)

        let data = try tools.metadata.read(source, query: .probe, tools: tools, runner: runner, log: log)
        let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let streams = report?["streams"] as? [[String: Any]] ?? []
        let base = streams.first { $0["index"] as? Int == baseIndex }
        if let id = VideoDetails.trackID(base?["id"]), try MP4DolbyVision.hasShortenedMediaEdit(in: source, trackID: id) {
            throw DoviRemuxerError(localized("Base MP4 has hidden frames after the cut. Use the untrimmed source."))
        }
    }

    static func validateMP4Preroll(_ source: URL, videoIndex: Int? = nil, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws {
        guard source.pathExtension.lowercased() == "mp4" else { return }
        let data = try tools.metadata.read(source, query: .videoPacketPrefix(videoIndex), tools: tools, runner: runner, log: log)
        let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let packets = report?["packets"] as? [[String: Any]] ?? []
        if packets.contains(where: { ($0["pts"] as? Int64 ?? 0) < 0 && ($0["flags"] as? String)?.contains("D") == true }) {
            throw DoviRemuxerError(localized("Base MP4 has hidden frames before the cut. Use the untrimmed source."))
        }
    }

    static func frameCRCArguments(_ output: URL) -> [String] {
        ["-map", "0:V:0", "-c:v", "copy", "-f", "framecrc", output.path]
    }
    // framecrc reports actual presentation timestamps. Sorting puts B-frames in presentation order.
    static func convertFrameCRC(_ file: URL, to output: URL? = nil, rawFPS: Double? = nil, expectedFrames: Int? = nil, offset: Double = 0) throws {
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline)
        let timebase = lines.first { $0.hasPrefix("#tb 0: ") }?.dropFirst(7).split(separator: "/") ?? []
        guard timebase.count == 2, let numerator = Double(timebase[0]), let denominator = Double(timebase[1]),
              numerator > 0, denominator > 0 else { throw DoviRemuxerError(localized("Invalid video timestamp timebase.")) }
        let times = try lines.filter { !$0.hasPrefix("#") }.enumerated().map { index, line -> Double in
            if let rawFPS { return Double(index) * 1000 / rawFPS }
            let columns = line.split(separator: ",")
            guard columns.count >= 6, let pts = Int64(columns[2].trimmingCharacters(in: .whitespaces)), pts != Int64.min else {
                throw DoviRemuxerError(localized("Video has missing presentation timestamps."))
            }
            return (Double(pts) * numerator / denominator + offset) * 1000
        }.sorted()
        guard !times.isEmpty, times.allSatisfy(\.isFinite), expectedFrames == nil || times.count == expectedFrames else {
            throw DoviRemuxerError(localized("Video timestamps and RPU frame counts differ."))
        }
        try ("# timestamp format v2\n" + times.map { String($0) }.joined(separator: "\n") + "\n")
            .write(to: output ?? file, atomically: true, encoding: .utf8)
    }

    static func first(in file: URL, shiftedBy seconds: Double = 0) throws -> Double {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        // The fixed header and first value fit without opening the whole per-frame list.
        let text = String(decoding: try handle.read(upToCount: 128) ?? Data(), as: UTF8.self)
        let milliseconds = text.split(whereSeparator: \.isNewline).first(where: { !$0.hasPrefix("#") }).flatMap { Double($0) } ?? 0
        return (milliseconds + seconds * 1000) / 1000
    }

    static func shift(_ input: URL, by seconds: Double, to output: URL) throws {
        let text = try String(contentsOf: input, encoding: .utf8)
        let duration = seconds * 1000
        let lines = try text.split(whereSeparator: \.isNewline).map { line in
            if line.hasPrefix("#") { return String(line) }
            guard let time = Double(line), time.isFinite else { throw DoviRemuxerError(localized("Invalid video timestamps.")) }
            return String(time + duration)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: output, atomically: true, encoding: .utf8)
    }
}

/// Maps a replacement elementary video to the origin used by the final container.
struct VideoTimeline {
    var copyTimestamps = false
    var extractionOrigin: Double = 0
    var videoStart: Double = 0
    /// Presentation time of RPU frame zero. In a video cut at an open GOP it precedes the first keyframe.
    var firstFrame: Double = 0
    var muxOrigin: Double = 0
    var sourceOffset: Double = 0

    static func read(video: Track, remainingTracks: [Track], output: OutputFormat, sample: Bool, clipsSubtitles: Bool,
                     tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> VideoTimeline {
        guard video.source.pathExtension.lowercased() != "hevc" else { return VideoTimeline() }
        let data = try tools.metadata.read(video.source, query: .probe, tools: tools, runner: runner, log: log)
        guard let probe = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let format = probe["format"] as? [String: Any], let streams = probe["streams"] as? [[String: Any]] else {
            throw DoviRemuxerError(localized("Invalid ffprobe metadata: \(video.source.path)"))
        }
        // ffprobe rounds start_time. Match the exact frame times, or the first frame can land just below zero.
        func start(of stream: [String: Any]) -> Double? {
            guard let pts = stream["start_pts"] as? Int64, let base = (stream["time_base"] as? String)?.split(separator: "/"), base.count == 2,
                  let numerator = Double(base[0]), let denominator = Double(base[1]), denominator > 0 else { return MediaTime.start(of: stream) }
            return Double(pts) * numerator / denominator
        }
        let reportedStart = MediaTime.start(of: format) ?? 0
        let formatStart = streams.compactMap(start).first { abs($0 - reportedStart) < 0.000_001 } ?? reportedStart
        let videoStart = streams.first { ($0["index"] as? Int) == video.index }.flatMap(start) ?? formatStart
        let prefix = try JSONSerialization.jsonObject(with: tools.metadata.read(video.source, query: .videoPacketPrefix(video.index), tools: tools, runner: runner, log: log))
        let packets = (prefix as? [String: Any])?["packets"] as? [[String: Any]] ?? []
        let timeBase = streams.first { ($0["index"] as? Int) == video.index }?["time_base"] ?? ""
        let firstFrame = packets.filter { ($0["flags"] as? String)?.contains("D") != true }
            .compactMap { $0["pts"].flatMap { start(of: ["start_pts": $0, "time_base": timeBase]) } }.min() ?? videoStart
        let formatName = format["format_name"] as? String ?? ""
        let isTransport = formatName == "mpegts"
        // Keep FFmpeg's correction of TS discontinuities, which also rebases a video-only read to its start.
        let extractionOrigin = isTransport ? videoStart : (sample ? formatStart : 0)
        var timeline = VideoTimeline(copyTimestamps: !isTransport, extractionOrigin: extractionOrigin, videoStart: videoStart, firstFrame: min(firstFrame, videoStart))
        // MKV keeps Matroska timestamps. For TS it subtracts the transport origin.
        // FFmpeg with TS and mkvmerge with MP4 instead use the first selected track.
        let usesSelectedTracks = output == .mp4 ? isTransport : formatName.split(separator: ",").contains("mp4")
        if usesSelectedTracks {
            let remaining = remainingTracks.filter { $0.source == video.source && $0.kind != .video }
            func earliest(_ tracks: [Track]) -> Double? {
                streams.filter { stream in tracks.contains { $0.index == stream["index"] as? Int } }.compactMap(start).min()
            }
            let remainingStart = earliest(remaining) ?? videoStart
            // mkvmerge no longer reads subtitles already clipped for a sample.
            let clips = clipsSubtitles && output == .mkv
            let readStart = clips ? earliest(remaining.filter { !RemuxSubtitles.clipsInMKVSample($0) }) ?? remainingStart : remainingStart
            timeline.muxOrigin = min(videoStart, remainingStart)
            timeline.sourceOffset = readStart - timeline.muxOrigin
        } else {
            timeline.muxOrigin = output == .mp4 || isTransport ? formatStart : 0
        }
        return timeline
    }
}
