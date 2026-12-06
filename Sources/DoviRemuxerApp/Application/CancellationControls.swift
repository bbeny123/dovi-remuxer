import SwiftUI
import DoviRemuxerCore

struct CancellationAction: Identifiable {
    let id: String
    let title: String
    let detail: String
    var enabled = true
    let cancel: () -> Void
}

struct CancellationControls: View {
    let actions: [CancellationAction]

    var body: some View {
        if actions.count == 1, let action = actions.first {
            Button(action: action.cancel) { stopIcon }
                .buttonStyle(.plain).iconHover(.red).disabled(!action.enabled)
                .help("\(action.title) · \(action.detail)").accessibilityLabel(action.title)
        } else if !actions.isEmpty {
            Menu {
                ForEach(actions) { action in
                    Button("\(action.title) · \(action.detail)", action: action.cancel).disabled(!action.enabled)
                }
            } label: { stopIcon }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(width: 36, height: 36)
            .iconHover(.red).help(localized("Stop / cancel")).accessibilityLabel(localized("Stop / cancel"))
        }
    }

    private var stopIcon: some View {
        Image(systemName: "xmark").font(.system(size: 20, weight: .bold))
            .frame(width: 36, height: 36).contentShape(Rectangle())
    }
}
