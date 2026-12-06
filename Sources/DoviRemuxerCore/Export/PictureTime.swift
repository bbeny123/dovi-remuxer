import Foundation

public enum PictureTime: Equatable, Sendable {
    case seconds(Double)
    case percent(Int)

    public static func parse(_ text: String) throws -> [PictureTime] {
        let tokens = text.split(whereSeparator: { $0 == "," || $0.isWhitespace })
        guard !tokens.isEmpty else { throw DoviRemuxerError(localized("Enter at least one PNG timestamp.")) }
        return try tokens.map { token in
            if token.hasSuffix("%") {
                let digits = token.dropLast()
                guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(digits), (0...99).contains(value) else {
                    throw DoviRemuxerError(localized("PNG percentages must be whole numbers from 0% to 99%."))
                }
                return .percent(value)
            }
            return .seconds(try MediaTime.seconds(String(token)))
        }
    }

    public func seconds(duration: Double?) -> Double? {
        switch self {
        case .seconds(let seconds): seconds
        case .percent(let percent):
            if let duration, duration.isFinite, duration > 0 { duration * Double(percent) / 100 }
            else { nil }
        }
    }
}
