import SwiftUI

extension View {
    func buttonHover() -> some View { modifier(ButtonHover()) }
    func textHover() -> some View { modifier(TextHover()) }
}

private struct TextHover: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    func body(content: Content) -> some View {
        content.brightness(hovered && isEnabled ? 0.15 : 0).onHover { hovered = $0 }
    }
}

private struct ButtonHover: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .overlay {
                let highlighted = hovered && isEnabled
                RoundedRectangle(cornerRadius: 5)
                    .fill(.primary.opacity(highlighted ? 0.06 : 0))
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: highlighted)
            }
            .onHover { hovered = $0 }
    }
}

struct HoverButtonStyle: PrimitiveButtonStyle {
    var prominent = false

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if prominent {
            Button(configuration).buttonStyle(.borderedProminent).buttonHover()
        } else {
            Button(configuration).buttonStyle(.bordered).buttonHover()
        }
    }
}

extension PrimitiveButtonStyle where Self == HoverButtonStyle {
    static var hoverBordered: HoverButtonStyle { HoverButtonStyle() }
    static var hoverProminent: HoverButtonStyle { HoverButtonStyle(prominent: true) }
}
