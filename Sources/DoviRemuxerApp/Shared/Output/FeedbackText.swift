import Foundation

extension String {
    var withoutFinalPeriod: String {
        let text = trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix(".") && !text.hasSuffix("..") ? String(text.dropLast()) : text
    }
}
