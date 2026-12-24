public enum AudioTrackName {
    // Same recognized formats and channel notation as Bash audio_track_info(known_only=1).
    public static func make(format: String, channels: Int?, layout: String, mode: String? = nil) -> String? {
        let format = format.uppercased()
        let name: String
        switch format {
        case let value where value.contains("DTS-UHD") || value.contains("DTS XLL X IMAX"): name = "DTS:X IMAX"
        case let value where value.contains("DTS XLL X"): name = "DTS:X"
        case let value where value.contains("DTS XLL"): name = "DTS-HD MA"
        case let value where value.contains("DTS-ES"): name = "DTS-ES"
        case let value where value.contains("DTS"): name = "DTS"
        case let value where value.contains("MLP FBA 16-CH"): name = "TrueHD Atmos"
        case let value where value.contains("MLP FBA") || value.contains("TRUEHD"): name = "TrueHD"
        case let value where value.contains("E-AC-3") && value.contains("JOC"): name = "EAC-3 Atmos"
        case let value where value.contains("E-AC-3"): name = "EAC-3"
        case let value where value.contains("AC-3"): name = "AC-3"
        default: return nil
        }
        guard let channels, channels > 0 else { return name }
        let lfe = layout.split(whereSeparator: \.isWhitespace).contains("LFE")
        let ex = (name == "AC-3" || name == "EAC-3") && mode == "Dolby Surround EX"
        return name + (lfe ? " \(channels - 1).1" : " \(channels).0") + (ex ? "-EX" : "")
    }
}
