import Foundation
import CoreFoundation

public enum SubtitleEncoding: String, CaseIterable, Sendable {
    case auto, utf8, utf16LE, utf16BE, utf32LE, utf32BE, windows1250, windows1252, latin2, windows1251, macRoman
    public var title: String {
        switch self {
        case .auto: localized("Auto")
        case .utf8: "UTF-8"
        case .utf16LE: "UTF-16 LE"
        case .utf16BE: "UTF-16 BE"
        case .utf32LE: "UTF-32 LE"
        case .utf32BE: "UTF-32 BE"
        case .windows1250: "Windows-1250"
        case .windows1252: "Windows-1252"
        case .latin2: "ISO-8859-2"
        case .windows1251: "Windows-1251"
        case .macRoman: "Mac Roman"
        }
    }
    public var encoding: String.Encoding {
        switch self {
        case .auto, .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .utf32LE: .utf32LittleEndian
        case .utf32BE: .utf32BigEndian
        case .windows1250: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsLatin2.rawValue)))
        case .windows1252: .windowsCP1252
        case .windows1251: .windowsCP1251
        case .latin2: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.isoLatin2.rawValue)))
        case .macRoman: .macOSRoman
        }
    }
    public static func decode(_ data: Data, as requested: SubtitleEncoding = .auto) throws -> (text: String, encoding: SubtitleEncoding) {
        var selected = requested
        if requested == .auto {
            let bytes = Array(data.prefix(4))
            if bytes.starts(with: [0xff, 0xfe, 0, 0]) { selected = .utf32LE }
            else if bytes.starts(with: [0, 0, 0xfe, 0xff]) { selected = .utf32BE }
            else if bytes.starts(with: [0xff, 0xfe]) { selected = .utf16LE }
            else if bytes.starts(with: [0xfe, 0xff]) { selected = .utf16BE }
            else if String(data: data, encoding: .utf8) != nil, !data.contains(0) { selected = .utf8 }
            else if bytes.contains(0), let wide = [.utf32LE, .utf32BE, .utf16LE, .utf16BE].first(where: { (candidate: SubtitleEncoding) in
                guard let text = String(data: data, encoding: candidate.encoding) else { return false }
                return text.contains("-->") && !text.contains("\0") && !text.contains("\u{fffd}")
            }) { selected = wide }
            else {
                var lossy = ObjCBool(false)
                let candidates = allCases.filter { $0 != .auto }
                let detected = NSString.stringEncoding(for: data, encodingOptions: [
                    .suggestedEncodingsKey: candidates.map { NSNumber(value: $0.encoding.rawValue) },
                    .useOnlySuggestedEncodingsKey: true, .allowLossyKey: false
                ], convertedString: nil, usedLossyConversion: &lossy)
                guard !lossy.boolValue, let candidate = candidates.first(where: { $0.encoding.rawValue == detected }) else {
                    throw DoviRemuxerError(localized("Cannot detect subtitle encoding. Choose an encoding manually."))
                }
                selected = candidate
            }
        }
        guard var text = String(data: data, encoding: selected.encoding), selected == .utf8 || !text.contains("\u{fffd}") else {
            throw DoviRemuxerError(localized("Cannot decode subtitles as \(selected.title)."))
        }
        if text.first == "\u{feff}" { text.removeFirst() }
        return (text, selected)
    }
}
