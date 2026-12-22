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
    let level: Int?
    let compares: Bool
    let showsLeadingControls: Bool
    let leading: Leading
    @State private var prepared: PreparedTextDiff?
    @State private var navigation: DiffNavigationRequest?

    init(texts: [String], preferences: TextDisplayPreferences, titles: [String] = [], appearance: DiffAppearance = DiffAppearance(),
         compares: Bool = true, level: Int? = nil, showsLeadingControls: Bool = true, @ViewBuilder leading: () -> Leading = { EmptyView() }) {
        self.texts = texts
        self.preferences = preferences
        self.titles = titles
        self.appearance = appearance
        self.compares = compares
        self.level = level
        self.showsLeadingControls = showsLeadingControls
        self.leading = leading()
    }

    var body: some View {
        let input = TextDiffInput(texts: texts, level: level, compares: compares)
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
        .onChange(of: preferences.onlyDifferences) { navigation = nil }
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
                if let index = current.levelIndex {
                    LevelPages(index: index, filtered: showsDifferences && preferences.onlyDifferences,
                               columns: texts.count, wraps: preferences.wraps, appearance: appearance, navigation: $navigation)
                        .id(preferences.onlyDifferences)
                } else {
                    SelectableDiff(rows: showsDifferences && preferences.onlyDifferences ? current.differentRows : current.rows,
                                   columns: texts.count > 1 ? 2 : 1, wraps: preferences.wraps, navigation: navigation,
                                   appearance: showsDifferences ? appearance : DiffAppearance())
                }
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

// AppKit measures every wrapped line. Keep that work and character highlighting local to a page.
private struct LevelPages: View {
    let index: RPUComparisonLevel.Index
    let filtered: Bool
    let columns: Int
    let wraps: Bool
    let appearance: DiffAppearance
    @Binding var navigation: DiffNavigationRequest?
    @State private var start = 0
    @State private var destination: DiffNavigationRequest?
    @State private var target: Int?
    @State private var visible: (start: Int, rows: [TextDifference.Row])?
    private let size = 2_000

    var body: some View {
        let count = index.count(differencesOnly: filtered)
        let end = min(start + size, count)
        let request = navigation
        ZStack {
            if let visible, visible.start == start {
                SelectableDiff(rows: visible.rows, columns: columns, wraps: wraps, navigation: request, appearance: appearance,
                               page: DiffPage(start: start, blocks: filtered ? index.filteredBlocks : index.blocks,
                                              destination: destination == request ? target : nil) { row in
                    Task { @MainActor in
                        guard request == navigation else { return }
                        destination = request
                        target = row
                        start = row / size * size
                    }
                }).id(start)
            } else {
                Color.clear
            }
        }
        .task(id: start) {
            let range = start..<end
            let rows = await Self.prepare(index, range: range, filtered: filtered)
            if !Task.isCancelled { visible = (range.lowerBound, rows) }
        }
        if count > size {
            Divider()
            HStack {
                if !filtered { changedPageButton(forward: false) }
                Button { navigation = nil; start -= size } label: { Image(systemName: "chevron.left") }
                    .disabled(start == 0).accessibilityLabel(localized("Previous page"))
                Text("\(start + 1)–\(end) / \(count)").monospacedDigit()
                Button { navigation = nil; start += size } label: { Image(systemName: "chevron.right") }
                    .disabled(end == count).accessibilityLabel(localized("Next page"))
                if !filtered { changedPageButton(forward: true) }
            }.controlSize(.small).padding(5)
        }
    }

    private func changedPageButton(forward: Bool) -> some View {
        let page = index.changedPage(from: start, size: size, forward: forward)
        let label = forward ? localized("Next page with differences") : localized("Previous page with differences")
        return Button {
            if let page { navigation = nil; start = page }
        } label: {
            Image(systemName: forward ? "chevron.right.2" : "chevron.left.2")
        }.disabled(page == nil).accessibilityLabel(label).help(label)
    }

    @concurrent private static func prepare(_ index: RPUComparisonLevel.Index, range: Range<Int>, filtered: Bool) async -> [TextDifference.Row] {
        index.rows(range, differencesOnly: filtered)
    }
}

private struct TextDiffInput: Equatable, Sendable {
    let texts: [String]
    let level: Int?
    let compares: Bool
}

private struct PreparedTextDiff: Sendable {
    let input: TextDiffInput
    var levelIndex: RPUComparisonLevel.Index? = nil
    let rows: [TextDifference.Row]
    let differentRows: [TextDifference.Row]
    let addedLines: Int
    let removedLines: Int
}

// Text comparison can take seconds for long cut lists; keep it off the UI executor.
@concurrent private func prepareTextDiff(_ input: TextDiffInput) async -> PreparedTextDiff? {
    guard !Task.isCancelled else { return nil }
    let left = input.texts.first ?? "", right = input.texts.dropFirst().first ?? left
    if let level = input.level {
        guard let index = try? RPUComparisonLevel.Index(left, right, level: level) else { return nil }
        return PreparedTextDiff(input: input, levelIndex: index, rows: [], differentRows: [],
                                addedLines: index.added, removedLines: index.removed)
    }
    let rows = input.compares ? TextDifference.compare(left, right) : TextDifference.uncompared(left, right)
    guard !Task.isCancelled else { return nil }
    let different = rows.filter(\.different)
    return PreparedTextDiff(input: input, rows: rows, differentRows: different,
                            addedLines: different.lazy.filter { $0.right != nil }.count,
                            removedLines: different.lazy.filter { $0.left != nil }.count)
}
