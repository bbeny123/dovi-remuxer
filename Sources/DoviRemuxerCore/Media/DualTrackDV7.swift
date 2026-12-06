import Foundation

package struct DualTrackDV7: Codable, Hashable, Sendable {
    let base: Int
    let enhancement: Int

    static func canBeSignalled(in source: URL) -> Bool {
        ["mp4", "ts", "m2ts"].contains(source.pathExtension.lowercased())
    }

    static let probeEntries = "stream_group=type:stream_group_components:stream_group_stream=index:stream_group_stream_side_data=dv_profile"
    static let mp4SideDataEntries = "stream_side_data=dv_profile,el_present_flag,rpu_present_flag,bl_present_flag"

    static func read(_ report: [String: Any], source: URL) -> Self? {
        guard canBeSignalled(in: source) else { return nil }
        let isMP4 = source.pathExtension.lowercased() == "mp4"
        let groups = report["stream_groups"] as? [[String: Any]] ?? []
        for group in groups where (group["type"] as? String)?.hasPrefix("Dolby Vision") == true {
            guard let streams = group["streams"] as? [[String: Any]], streams.count == 2,
                  let components = group["components"] as? [[String: Any]],
                  let el = components.first?["el_index"] as? Int, streams.indices.contains(el),
                  let base = streams[1 - el]["index"] as? Int, let enhancement = streams[el]["index"] as? Int else { continue }
            let profile = dolbyVision(in: streams[el])?["dv_profile"] as? Int
            // FFmpeg groups UHD Blu-ray layers by PID without a Dolby Vision configuration record.
            guard profile == 7 || (!isMP4 && profile == nil) else { continue }
            return Self(base: base, enhancement: enhancement)
        }
        guard isMP4, let streams = report["streams"] as? [[String: Any]] else { return nil }
        let video = streams.filter {
            $0["codec_type"] as? String == "video" && ($0["disposition"] as? [String: Int])?["attached_pic"] != 1
        }
        // MP4 muxers can tag the EL as hev1, which prevents FFmpeg from grouping it via vdep.
        guard video.count == 2, video.allSatisfy({ $0["codec_name"] as? String == "hevc" }),
              let base = video.first(where: { dolbyVision(in: $0) == nil })?["index"] as? Int,
              let enhancement = video.first(where: {
                  guard let config = dolbyVision(in: $0) else { return false }
                  return config["dv_profile"] as? Int == 7 && config["el_present_flag"] as? Int == 1
                      && config["rpu_present_flag"] as? Int == 1 && config["bl_present_flag"] as? Int == 0
              })?["index"] as? Int else { return nil }
        return Self(base: base, enhancement: enhancement)
    }

    private static func dolbyVision(in stream: [String: Any]) -> [String: Any]? {
        (stream["side_data_list"] as? [[String: Any]])?.first { $0["dv_profile"] is Int }
    }

    package static var sampleMessage: String { localized("Sample is unavailable for dual-track Dolby Vision") }
    package static var hybridMessage: String { localized("Remux dual-track Dolby Vision to MKV first") }
    package static var replacementMessage: String { localized("Replacing video is unavailable for dual-track Dolby Vision") }
    package static var fixMessage: String { localized("Fix RPU is available after remuxing to MKV") }

    static func requireSingleTrack(_ source: URL, asset: MediaAsset?, service: RPUService, runner: ToolRunner, log: @escaping LogSink) throws {
        if asset == nil, canBeSignalled(in: source),
           try service.videoDetails(source, runner: runner, log: log).dualTrackDV7 != nil {
            throw DoviRemuxerError(hybridMessage)
        }
    }

    static func muxCommand(base: URL, enhancement: URL, output: URL, tools: Tools) -> ToolCommand {
        ToolCommand(tools["dovi_tool"], ["mux", "--bl", base.path, "--el", enhancement.path, "-o", output.path])
    }
}
