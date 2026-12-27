import SwiftUI
import DoviRemuxerCore

struct AnalysisSourcesHeader<Actions: View>: View {
    let count: Int
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 0) {
            Text(localized("Sources · \(count)")).font(.title3.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 9)
            HStack(spacing: 6, content: actions).fixedSize()
        }.font(.callout).controlSize(.small).frame(height: 28)
    }
}

struct SourceListHeader: View {
    let selected: Int
    let count: Int
    let selectAll: (Bool) -> Void
    let clearDisabled: Bool
    let history: [SourceSession.Source]
    let clear: () -> Void
    let add: () -> Void
    let useHistory: (URL) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            // Two values give the native mixed state without a binding per source.
            Toggle(sources: [Binding(get: { selected > 0 }, set: selectAll),
                             Binding(get: { count > 0 && selected == count }, set: { _ in })], isOn: \.self) {
                Text(localized("Sources · \(selected)/\(count)")).font(.headline)
            }.toggleStyle(.checkbox).disabled(count == 0)
            Spacer(minLength: 4)
            SourceClearButton(disabled: clearDisabled, clear: clear)
            SourceAddButton(sources: history, browse: add, choose: useHistory)
        }.font(.callout).controlSize(.small).frame(height: 24)
    }
}

struct SourceAddButton: View {
    @Environment(\.isEnabled) private var isEnabled
    let sources: [SourceSession.Source]
    let browse: () -> Void
    let choose: (URL) -> Void
    var title: String? = nil
    var plain = false

    var body: some View {
        Group {
            if plain, title == nil {
                control.buttonStyle(.plain)
                    .frame(width: 22, height: 24)
                    .overlay { symbol }
                    .iconHover()
            }
            else if plain { control.buttonStyle(.plain).iconHover() }
            else if title == nil { control.buttonStyle(.bordered).overlay { symbol }.buttonHover() }
            else { control.buttonStyle(.bordered).buttonHover() }
        }
        .fixedSize().help(localized("Add sources")).accessibilityLabel(title ?? localized("Add sources"))
    }
    // The native menu and button use different symbol rendering.
    private var symbol: some View {
        Image(systemName: "plus").opacity(isEnabled ? 1 : 0.45)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
    @ViewBuilder private var control: some View {
        if sources.isEmpty { Button(action: browse) { label } }
        else if plain { menu.menuStyle(.borderlessButton) }
        else { menu.menuStyle(.button) }
    }
    private var menu: some View {
        Menu {
            Button(localized("Browse…"), action: browse)
            Divider()
            ForEach(sources.prefix(20)) { source in
                Button(source.url.lastPathComponent) { choose(source.url) }.help(source.url.path)
            }
        } label: { label }
        .menuIndicator(.hidden)
    }
    @ViewBuilder private var label: some View {
        if let title { Label(title, systemImage: "plus") }
        else if plain { Color.clear.frame(width: 22, height: 24).contentShape(Rectangle()) }
        else {
            // A native menu ignores the label's frame and takes its size from the image.
            Image(size: CGSize(width: 14, height: 14)) { _ in }
        }
    }
}

struct SourceClearButton: View {
    var disabled: Bool
    let clear: () -> Void

    var body: some View {
        Button(action: clear) { Image(systemName: "trash").frame(width: 14, height: 14) }
            .buttonStyle(.bordered).buttonHover().disabled(disabled)
            .help(localized("Clear sources")).accessibilityLabel(localized("Clear sources"))
    }
}
