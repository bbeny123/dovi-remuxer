import Foundation

/// Structured Bash fields for metadata analysis; Info displays the unfiltered fullText report.
public struct MediaReport: Sendable {
    public let primaries: String
    public let luminance: String
    public let maxCLL: String
    public let maxFALL: String
    public static func fullText(_ source: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> String {
        String(decoding: try tools.metadata.read(source, query: .mediaInfoText, tools: tools, runner: runner, log: log), as: UTF8.self)
    }
    public static func read(_ source: URL, tools: Tools, runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> MediaReport {
        let data = try tools.metadata.read(source, query: .mediaInfo, tools: tools, runner: runner, log: log)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = object["media"] as? [String: Any], let tracks = media["track"] as? [[String: Any]],
              let video = tracks.first(where: { $0["@type"] as? String == "Video" }) else {
            throw DoviRemuxerError(localized("MediaInfo returned no video track."))
        }
        func text(_ track: [String: Any], _ field: String) -> String {
            track[field] as? String ?? (track[field] as? NSNumber)?.stringValue ?? ""
        }
        return MediaReport(primaries: text(video, "MasteringDisplay_ColorPrimaries"),
                           luminance: text(video, "MasteringDisplay_Luminance").replacingOccurrences(of: "cd/m2", with: "nits"),
                           maxCLL: text(video, "MaxCLL"), maxFALL: text(video, "MaxFALL"))
    }
}
