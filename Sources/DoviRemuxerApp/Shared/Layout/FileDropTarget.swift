import SwiftUI

extension View {
    /// Accepts files and outlines the view while they are over it, for places where the target decides what the files are used for.
    func fileDropTarget(action: @escaping ([URL]) -> Bool) -> some View { modifier(FileDropTarget(action: action)) }
}

private struct FileDropTarget: ViewModifier {
    let action: ([URL]) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self, action: { urls, _ in action(urls) }, isTargeted: { targeted = $0 })
    }
}
