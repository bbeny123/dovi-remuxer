import Foundation

public struct DiffAppearance: Codable, Equatable, Sendable {
    public static let fontSizeRange = 8...32
    public var fontSize = 12
    public var colorText = true
    public var background = false
    public var bold = true
    public var underline = false
    public var italic = false
    public var jumpByLine = false

    public init() {}
    enum CodingKeys: String, CodingKey {
        case fontSize = "font_size", colorText = "color_text", background, bold, underline, italic, jumpByLine = "jump_by_line"
    }
    func validate() throws {
        guard Self.fontSizeRange.contains(fontSize) else { throw DoviRemuxerError(localized("Diff font size must be between 8 and 32 pt.")) }
    }
}
