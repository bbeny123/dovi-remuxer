import SwiftUI
import DoviRemuxerCore

@MainActor @Observable final class TextDisplayPreferences {
    var onlyDifferences = false
    var wraps = true
    init(configuration: Configuration = Configuration()) {
        onlyDifferences = configuration.onlyDifferences
        wraps = configuration.wrapText
    }
}

struct TextDiffView<Leading: View>: View {
    let texts: [String]
    @Bindable var preferences: TextDisplayPreferences
    let titles: [String]
    let appearance: DiffAppearance
    let compares: Bool
    let showsLeadingControls: Bool
    let leading: Leading
    @State private var prepared: PreparedTextDiff?
    @State private var navigation: DiffNavigationRequest?

    init(texts: [String], preferences: TextDisplayPreferences, titles: [String] = [], appearance: DiffAppearance = DiffAppearance(),
         compares: Bool = true, showsLeadingControls: Bool = true, @ViewBuilder leading: () -> Leading = { EmptyView() }) {
        self.texts = texts
        self.preferences = preferences
        self.titles = titles
        self.appearance = appearance
        self.compares = compares
        self.showsLeadingControls = showsLeadingControls
        self.leading = leading()
    }

    var body: some View {
        let input = TextDiffInput(texts: texts, compares: compares)
        let current = prepared?.input == input ? prepared : nil
        let showsDifferences = compares && texts.count > 1
        return VStack(spacing: 6) {
            if showsLeadingControls || showsDifferences {
                HStack(spacing: 8) {
                    if showsLeadingControls { leading }
                    Spacer(minLength: 8)
                    if showsDifferences {
                        TextComparisonToolbar(preferences: preferences, added: current?.addedLines, removed: current?.removedLines) {
                            navigation = DiffNavigationRequest(forward: $0)
                        }
                    }
                }.frame(height: 28)
            }
            panel(current: current, showsDifferences: showsDifferences)
        }
        .task(id: input) {
            prepared = nil; navigation = nil
            let result = await prepareTextDiff(input)
            guard !Task.isCancelled else { return }
            prepared = result
        }
    }

    private func panel(current: PreparedTextDiff?, showsDifferences: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(texts.indices, id: \.self) { side in
                    HStack(spacing: 8) {
                        Text(titles.indices.contains(side) ? titles[side] : (side == 0 ? "A" : "B")).font(.caption.weight(.semibold)).lineLimit(1)
                        Spacer()
                        if !showsDifferences, side == texts.count - 1 { TextWrapButton(wraps: $preferences.wraps) }
                        Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(texts[side], forType: .string) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.plain).iconHover().help(localized("Copy text \(side == 0 ? "A" : "B")"))
                            .accessibilityLabel(localized("Copy text \(side == 0 ? "A" : "B")"))
                    }.padding(.horizontal, 10).frame(maxWidth: .infinity)
                }
            }.frame(height: 38)
            Divider()
            if let current {
                SelectableDiff(rows: showsDifferences && preferences.onlyDifferences ? current.differentRows : current.rows,
                               columns: texts.count > 1 ? 2 : 1, wraps: preferences.wraps, navigation: navigation,
                               appearance: showsDifferences ? appearance : DiffAppearance())
            } else {
                DelayedActivity(active: true) { visible in
                    if visible { ProgressView(localized("Preparing text…")) }
                    else { Color.clear }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct TextDiffInput: Equatable, Sendable {
    let texts: [String]
    let compares: Bool
}

private struct PreparedTextDiff: Sendable {
    let input: TextDiffInput
    let rows: [TextDifference.Row]
    let differentRows: [TextDifference.Row]
    let addedLines: Int
    let removedLines: Int
}

// Text comparison can take seconds for long cut lists; keep it off the UI executor.
@concurrent private func prepareTextDiff(_ input: TextDiffInput) async -> PreparedTextDiff? {
    guard !Task.isCancelled else { return nil }
    let left = input.texts.first ?? "", right = input.texts.dropFirst().first ?? left
    let rows = input.compares ? TextDifference.compare(left, right) : TextDifference.uncompared(left, right)
    guard !Task.isCancelled else { return nil }
    let different = rows.filter(\.different)
    return PreparedTextDiff(input: input, rows: rows, differentRows: different,
                            addedLines: different.lazy.filter { $0.right != nil }.count,
                            removedLines: different.lazy.filter { $0.left != nil }.count)
}
