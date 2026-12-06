import SwiftUI

extension View {
    func iconHover(_ color: Color = .primary) -> some View {
        modifier(IconHover(color: color))
    }
}

private struct IconHover: ViewModifier {
    let color: Color
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(hovered && isEnabled ? Color.accentColor : color)
            // Native menu labels use tint rather than the SwiftUI foreground style.
            .tint(hovered && isEnabled ? Color.accentColor : color)
            .onHover { hovered = $0 }
    }
}
