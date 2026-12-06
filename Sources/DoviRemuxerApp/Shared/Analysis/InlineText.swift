import AppKit
import SwiftUI

extension Text {
    /// Center visible capitals and digits, rather than unequal line boxes in mixed-size rows.
    func inlineFont(_ style: NSFont.TextStyle, weight: NSFont.Weight = .regular) -> some View {
        let size = NSFont.preferredFont(forTextStyle: style).pointSize
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let capHeight = font.capHeight
        return self.font(Font(font)).alignmentGuide(VerticalAlignment.center) { dimensions in
            (dimensions[.firstTextBaseline] + dimensions[.lastTextBaseline] - capHeight) / 2
        }
    }
}
