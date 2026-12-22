import Foundation

/// Structured Bash fields for metadata analysis; Info displays the unfiltered fullText report.
public struct MediaReport: Sendable {
    public let hdr: String
    public let width: Int?
    public let height: Int?
    public let fps: String
    public let primaries: String
    public let luminance: String
    public let maxCLL: String
    public let maxFALL: String
    public let losslessAudio: [String]
    public static func fullText(_ source: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> String {
        let stamp = try FileStamp(source)
        let data = try tools.metadata.read(source, query: .mediaInfoText, tools: tools, runner: runner, log: log)
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while reading MediaInfo.")) }
        return String(decoding: data, as: UTF8.self)
    }
    public static func read(_ source: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> MediaReport {
        let stamp = try FileStamp(source)
        let data = try tools.metadata.read(source, query: .mediaInfo, tools: tools, runner: runner, log: log)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = object["media"] as? [String: Any], let tracks = media["track"] as? [[String: Any]],
              let video = tracks.first(where: { $0["@type"] as? String == "Video" }) else {
            throw DoviRemuxerError(localized("MediaInfo returned no video track."))
        }
        func text(_ track: [String: Any], _ field: String) -> String {
            track[field] as? String ?? (track[field] as? NSNumber)?.stringValue ?? ""
        }
        let audio = tracks.compactMap { track -> String? in
            guard track["@type"] as? String == "Audio", text(track, "Compression_Mode").contains("Lossless") else { return nil }
            let format = text(track, "Format") + " " + text(track, "Format_AdditionalFeatures")
            let name = AudioTrackName.make(format: format.trimmingCharacters(in: .whitespaces), channels: Int(text(track, "Channels")), layout: text(track, "ChannelLayout"), mode: text(track, "Format_Settings_Mode")) ?? format
            return "#\(text(track, "StreamOrder")) (\(name))"
        }
        guard try FileStamp(source) == stamp else { throw DoviRemuxerError(localized("Input changed while reading MediaInfo.")) }
        return MediaReport(hdr: text(video, "HDR_Format"), width: Int(text(video, "Width")), height: Int(text(video, "Height")),
                           fps: text(video, "FrameRate"), primaries: text(video, "MasteringDisplay_ColorPrimaries"),
                           luminance: text(video, "MasteringDisplay_Luminance").replacingOccurrences(of: "cd/m2", with: "nits"),
                           maxCLL: text(video, "MaxCLL"), maxFALL: text(video, "MaxFALL"), losslessAudio: audio)
    }
}
