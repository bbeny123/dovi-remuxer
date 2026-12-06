import Foundation

public struct DiffAppearance: Codable, Equatable, Sendable {
    public static let fontSizeRange = 8...32
    public var fontSize = 12
    public var colorText = true
    public var background = false
    public var bold = true
    public var underline = false
    public var italic = false

    public init() {}
    enum CodingKeys: String, CodingKey {
        case fontSize = "font_size", colorText = "color_text", background, bold, underline, italic
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontSize = try c.decodeIfPresent(Int.self, forKey: .fontSize) ?? fontSize
        colorText = try c.decodeIfPresent(Bool.self, forKey: .colorText) ?? colorText
        background = try c.decodeIfPresent(Bool.self, forKey: .background) ?? background
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? bold
        underline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? underline
        italic = try c.decodeIfPresent(Bool.self, forKey: .italic) ?? italic
        try validate()
    }
    func validate() throws {
        guard Self.fontSizeRange.contains(fontSize) else { throw DoviRemuxerError(localized("Diff font size must be between 8 and 32 pt.")) }
    }
}
