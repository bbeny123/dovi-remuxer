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

/// Latest texts, shown at once when their view is created again, such as after a tab change.
@MainActor private var recentDiffs: [PreparedTextDiff] = []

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
        // The previous text stays until the new one is ready.
        let current = (prepared ?? recentDiffs.first { $0.input == input }).flatMap { ($0.input.level == nil) == (level == nil) && $0.input.texts.count == texts.count ? $0 : nil }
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
            navigation = nil
            let expiry = Task {
                do { try await Task.sleep(for: steadyDelay) } catch { return }
                prepared = nil
            }
            defer { expiry.cancel() }
            let result = await prepareTextDiff(input)
            guard !Task.isCancelled else { return }
            prepared = result
            if let result { recentDiffs = [result] + recentDiffs.filter { $0.input != input }.prefix(2) }
        }
    }

    private func panel(current: PreparedTextDiff?, showsDifferences: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(texts.indices, id: \.self) { side in
                    let copyTitle = texts.count == 1 ? localized("Copy report") : localized("Copy text \(side == 0 ? "A" : "B")")
                    HStack(spacing: 8) {
                        Text(titles.indices.contains(side) ? titles[side] : (side == 0 ? "A" : "B")).font(.caption.weight(.semibold)).lineLimit(1)
                        Spacer()
                        if !showsDifferences, side == texts.count - 1 { TextWrapButton(wraps: $preferences.wraps) }
                        Button { NSPasteboard.copy(texts[side]) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.plain).iconHover().help(copyTitle)
                            .accessibilityLabel(copyTitle)
                    }.padding(.horizontal, 10).frame(maxWidth: .infinity)
                }
            }.frame(height: 38)
            Divider()
            if let current {
                if let index = current.levelIndex {
                    LevelPages(index: index, filtered: showsDifferences && preferences.onlyDifferences,
                               columns: texts.count, wraps: preferences.wraps, appearance: appearance, navigation: $navigation)
                        .id([AnyHashable(current.id), preferences.onlyDifferences])
                } else {
                    SelectableDiff(rows: showsDifferences && preferences.onlyDifferences ? current.differentRows : current.rows,
                                   columns: texts.count > 1 ? 2 : 1, wraps: preferences.wraps, navigation: navigation,
                                   appearance: appearance)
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
                               page: DiffPage(start: start, targets: { index.targets(byLine: appearance.jumpByLine, differencesOnly: filtered) },
                                              destination: destination == request ? target : nil) { row in
                    Task { @MainActor in
                        guard request == navigation else { return }
                        destination = request
                        target = row
                        start = row / size * size
                    }
                }, bottomInset: count > size ? 48 : 0).id(start)
            } else {
                Color.clear
            }
        }
        // Kept above a horizontal scroller, which appears with wrapping off.
        .overlay(alignment: .bottom) { if count > size { pageToolbar(count: count, end: end).padding(.bottom, 18) } }
        .task(id: start) {
            let range = start..<end
            let rows = await Self.prepare(index, range: range, filtered: filtered)
            if !Task.isCancelled { visible = (range.lowerBound, rows) }
        }
    }

    private func pageToolbar(count: Int, end: Int) -> some View {
        HStack(spacing: 6) {
            if !filtered { changedPageButton(forward: false) }
            pageButton(localized("Previous page"), symbol: "chevron.left") { start -= size }.disabled(start == 0)
            Text("\(start + 1)–\(end) / \(count)").monospacedDigit()
            pageButton(localized("Next page"), symbol: "chevron.right") { start += size }.disabled(end == count)
            if !filtered { changedPageButton(forward: true) }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).frame(height: 28)
        // Opaque, unlike the top toolbar, because it floats over text.
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
        .fixedSize()
    }

    private func pageButton(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button { navigation = nil; action() } label: {
            Image(systemName: symbol).frame(width: 18, height: 20).contentShape(Rectangle())
        }.iconHover().accessibilityLabel(label).help(label)
    }

    private func changedPageButton(forward: Bool) -> some View {
        let page = index.changedPage(from: start, size: size, forward: forward)
        let label = forward ? localized("Next page with differences") : localized("Previous page with differences")
        return pageButton(label, symbol: forward ? "chevron.right.2" : "chevron.left.2") {
            if let page { start = page }
        }.disabled(page == nil)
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
    let id = UUID()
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
