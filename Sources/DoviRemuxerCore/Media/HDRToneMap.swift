import Foundation

public enum HDRToneMap: String, CaseIterable, Codable, Sendable {
    case reinhard, hable, mobius, clip, none
    public var title: String { self == .none ? localized("No tone mapping") : rawValue.capitalized }
    public var warning: String? {
        self == .none ? localized("HDR without tone mapping — preview colors may be incorrect. Dimensions and pixel coordinates remain unchanged.") : nil
    }
    public func filter(for video: VideoDetails) -> String? {
        guard video.isHDR, self != .none else { return nil }
        let peak = video.peakNits.map { ":peak=\($0 / 1000)" } ?? ""
        return "format=gbrpf32le,scale=in_chroma_loc=topleft:out_transfer=linear,tonemap=\(rawValue)\(peak):desat=0,scale=out_primaries=bt709:out_transfer=bt709:out_color_matrix=bt709,format=rgb24"
    }
}
