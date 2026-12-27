import Foundation

extension Track {
    var canRestoreMKVDVRecord: Bool {
        codec == "hevc" && !hasDVConfiguration && ["mkv", "mp4"].contains(source.pathExtension.lowercased())
    }

    static func overridesFullColorRange(_ video: [String: Any]) -> Bool {
        video["colour_range"] as? String == "Limited" && video["colour_range_Original"] as? String == "Full"
    }

    func writesMP4ColorRecord(tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Bool {
        if needsMP4ColorRecord == true { return true }
        guard let index = limitedRangeVideoIndex else { return false }
        // ffprobe's limited range can be the decoder default. Only write it alone when it overrides the bitstream.
        let data: Data
        do {
            data = try tools.metadata.read(source, query: .mediaInfo, tools: tools, runner: runner, log: log)
        } catch {
            try runner.checkCancellation()
            return false
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tracks = (json?["media"] as? [String: Any])?["track"] as? [[String: Any]] ?? []
        let videos = tracks.filter { $0["@type"] as? String == "Video" }
        guard videos.indices.contains(index) else { return false }
        return Self.overridesFullColorRange(videos[index])
    }
}

/// Video properties supplied by the source container can disappear when HEVC is read as a raw stream.
struct RemuxVideoMetadata: Hashable, Codable, Sendable {
    private let properties: [String: String]
    let mkvLanguageTag: String?
    let mkvDefaultDuration: RemuxMKVMetadata.DefaultDuration?
    let sourceClock: RemuxMKVMetadata.SourceClock?

    func arguments(id: Int) -> [String] {
        properties.sorted(by: { $0.key < $1.key }).flatMap { option, value in ["--" + option, "\(id):" + value] }
    }

    static func hdrFilter(for video: Track, matching expected: DolbyVisionHDR? = nil,
                          tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> String? {
        let declared = video.dvProfile == 8 ? video.dvBLCompatibilityID.flatMap(DolbyVisionHDR.init(rawValue:)) : nil
        guard let hdr = expected ?? declared else { return nil }
        // mkvmerge derives the DV record from raw HEVC. The container's color tags do not enter that decision.
        let extract = ToolCommand(tools["ffmpeg"], ["-v", "error", "-nostdin", "-i", video.source.path, "-map", "0:\(video.index)",
                                                   "-c:v", "copy", "-frames:v", "1", "-f", "hevc", "pipe:1"])
        let probe = ToolCommand(tools["ffprobe"], ["-v", "error", "-f", "hevc", "-show_entries",
            "stream=width,color_primaries,color_transfer,color_space", "-of", "json", "pipe:0"])
        let data = try runner.pipeline([extract, probe], job: video.source.lastPathComponent, stage: "HEVC", source: video.source, capture: true, log: log)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let stream = (json?["streams"] as? [[String: Any]])?.first, let width = stream["width"] as? Int, width > 0 else {
            throw DoviRemuxerError(localized("Cannot read the selected video properties."))
        }
        guard DolbyVisionHDR(stream: stream) != hdr else { return nil }
        return "hevc_mp4toannexb,hevc_metadata=colour_primaries=9:transfer_characteristics=\(hdr.hevcTransfer):matrix_coefficients=9"
    }

    static func read(_ video: Track, tools: Tools, runner: ToolRunner, log: @escaping LogSink) throws -> Self? {
        let suffix = video.source.pathExtension.lowercased()
        guard suffix != "hevc" else { return nil }
        let probe = try tools.metadata.read(video.source, query: .probe, tools: tools, runner: runner, log: log)
        let streams = (try JSONSerialization.jsonObject(with: probe) as? [String: Any])?["streams"] as? [[String: Any]] ?? []
        let videos = streams.filter {
            $0["codec_type"] as? String == "video" && ($0["disposition"] as? [String: Int])?["attached_pic"] != 1
        }
        guard let index = videos.firstIndex(where: { $0["index"] as? Int == video.index }) else {
            throw DoviRemuxerError(localized("Cannot read the selected video properties."))
        }
        let stream = videos[index]
        var properties: [String: String] = [:]
        var mkvLanguageTag: String?
        var mkvDefaultDuration: RemuxMKVMetadata.DefaultDuration?
        if ["mkv", "mp4"].contains(suffix) {
            let identified = try RemuxMKVMetadata.videoTracks(RemuxMKVMetadata.identify(video.source, tools: tools, runner: runner, log: log))
            if identified.count == videos.count, let original = identified[index]["properties"] as? [String: Any] {
                mkvLanguageTag = original["language_ietf"] as? String
                if suffix == "mkv" {
                    mkvDefaultDuration = .init(nanoseconds: original["default_duration"] as? Int64)
                }
                for key in ["cropping", "field_order", "stereo_mode", "color_matrix_coefficients", "color_bits_per_channel",
                            "chroma_subsample", "cb_subsample", "chroma_siting", "color_range", "color_transfer_characteristics",
                            "color_primaries", "max_content_light", "max_frame_light", "chromaticity_coordinates",
                            "white_color_coordinates", "max_luminance", "min_luminance", "projection_type", "projection_private",
                            "projection_pose_yaw", "projection_pose_pitch", "projection_pose_roll"] {
                    if let value = original[key] as? String ?? (original[key] as? NSNumber)?.stringValue {
                        properties[key.replacingOccurrences(of: "_", with: "-")] = value
                    }
                }
                if original["display_unit"] as? Int == 0, let dimensions = original["display_dimensions"] as? String {
                    properties["display-dimensions"] = dimensions
                }
            }
        }

        // A nominal rate avoids a duration averaged from rounded timestamps.
        if suffix != "mkv", let nominal = rational(stream["r_frame_rate"] as? String, separator: "/"),
           let average = rational(stream["avg_frame_rate"] as? String, separator: "/") {
            let rate = Double(nominal.0) / Double(nominal.1)
            if abs(Double(average.0) / Double(average.1) / rate - 1) < 0.001 {
                mkvDefaultDuration = .init(nanoseconds: Int64((1_000_000_000 / rate).rounded()))
            }
        }

        let sideData = stream["side_data_list"] as? [[String: Any]] ?? []
        let crop = sideData.first { $0["crop_left"] != nil }
        let edges = ["crop_left", "crop_top", "crop_right", "crop_bottom"].map { crop?[$0] as? Int ?? 0 }
        if edges.contains(where: { $0 > 0 }), properties["cropping"] == nil {
            properties["cropping"] = edges.map(String.init).joined(separator: ",")
        }
        if properties["display-dimensions"] == nil, let aspect = stream["sample_aspect_ratio"] as? String,
           let width = stream["width"] as? Int, let height = stream["height"] as? Int {
            // Matroska's display dimensions describe the picture after container cropping.
            properties["display-dimensions"] = displayDimensions(aspect: aspect, width: width - edges[0] - edges[2],
                                                                  height: height - edges[1] - edges[3])
        }
        if let range = stream["color_range"] as? String, properties["color-range"] == nil {
            properties["color-range"] = ["tv": "1", "pc": "2"][range]
        }
        if let light = sideData.first(where: { $0["max_content"] != nil }) {
            for (key, option) in [("max_content", "max-content-light"), ("max_average", "max-frame-light")] where properties[option] == nil {
                properties[option] = (light[key] as? NSNumber)?.stringValue
            }
        }
        if let mastering = sideData.first(where: { $0["red_x"] != nil || $0["max_luminance"] != nil }) {
            for (option, keys) in [("max-luminance", ["max_luminance"]), ("min-luminance", ["min_luminance"]),
                                   ("white-color-coordinates", ["white_point_x", "white_point_y"]),
                                   ("chromaticity-coordinates", ["red_x", "red_y", "green_x", "green_y", "blue_x", "blue_y"])]
            where properties[option] == nil {
                let values = keys.compactMap { rational(mastering[$0] as? String, separator: "/") }
                if values.count == keys.count { properties[option] = values.map { String(Double($0.0) / Double($0.1)) }.joined(separator: ",") }
            }
        }
        let clock = RemuxMKVMetadata.SourceClock(timeBase: stream["time_base"] as? String, isMatroska: suffix == "mkv")
        return Self(properties: properties, mkvLanguageTag: mkvLanguageTag, mkvDefaultDuration: mkvDefaultDuration, sourceClock: clock)
    }

    private static func rational(_ value: String?, separator: Character) -> (Int, Int)? {
        guard let parts = value?.split(separator: separator), parts.count == 2,
              let numerator = Int(parts[0]), let denominator = Int(parts[1]), numerator >= 0, denominator > 0 else { return nil }
        return (numerator, denominator)
    }

    private static func displayDimensions(aspect: String, width: Int, height: Int) -> String? {
        guard let (numerator, denominator) = rational(aspect, separator: ":"), numerator > 0, width > 0, height > 0 else { return nil }
        let (displayWidth, widthOverflow) = numerator.multipliedReportingOverflow(by: width)
        let (displayHeight, heightOverflow) = denominator.multipliedReportingOverflow(by: height)
        guard !widthOverflow, !heightOverflow else { return nil }
        let divisor = RemuxMKVMetadata.gcd(displayWidth, displayHeight)
        return "\(displayWidth / divisor)x\(displayHeight / divisor)"
    }
}
