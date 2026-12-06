import SwiftUI
import DoviRemuxerCore

struct TextDifferenceFilter: View {
    @Binding var onlyDifferences: Bool
    let added: Int?
    let removed: Int?
    var showsFilter = true

    var body: some View {
        HStack(spacing: 6) {
            if showsFilter {
                Button { onlyDifferences.toggle() } label: {
                    Label(localized("Differences only"), systemImage: "line.3.horizontal.decrease")
                        .labelStyle(.iconOnly).frame(width: 18, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).iconHover(onlyDifferences ? .accentColor : .secondary)
                .accessibilityValue(onlyDifferences ? localized("Enabled") : localized("Disabled"))
                .help(onlyDifferences ? localized("Show all lines") : localized("Show differences only"))
            }
            HStack(spacing: 6) {
                Text(added.map { "+" + Self.compactCount($0) } ?? "+…").foregroundStyle(.green)
                Text(removed.map { "−" + Self.compactCount($0) } ?? "−…").foregroundStyle(.red)
            }.monospacedDigit()
                .accessibilityElement(children: .ignore).accessibilityLabel(countsDescription)
                .help(countsDescription + "\n" + (showsFilter
                    ? localized("+ counts lines added on the right, − lines removed on the left. A modified line counts as +1 and −1.")
                    : localized("+ counts added lines, − counts removed lines. A modified line counts as +1 and −1.")))
        }.fixedSize()
    }

    static func compactCount(_ count: Int) -> String {
        if count > 99_000 { return "99k+" }
        if count >= 10_000 { return "\(count / 1_000)k" }
        return String(count)
    }

    private var countsDescription: String {
        guard let added, let removed else { return localized("Preparing text…") }
        return localized("Lines added: \(added); removed: \(removed)")
    }
}

struct TextComparisonToolbar: View {
    @Bindable var preferences: TextDisplayPreferences
    let added: Int?
    let removed: Int?
    var showsFilter = true
    let navigate: (Bool) -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextWrapButton(wraps: $preferences.wraps)
            TextDifferenceFilter(onlyDifferences: $preferences.onlyDifferences, added: added, removed: removed, showsFilter: showsFilter)
            HStack(spacing: 4) {
                Button { navigate(false) } label: {
                    Label(localized("Previous change"), systemImage: "arrow.up").labelStyle(.iconOnly)
                        .frame(width: 18, height: 20).contentShape(Rectangle())
                }.iconHover().help(localized("Previous block of differences; loops back to the last."))
                Button { navigate(true) } label: {
                    Label(localized("Next change"), systemImage: "arrow.down").labelStyle(.iconOnly)
                        .frame(width: 18, height: 20).contentShape(Rectangle())
                }.iconHover().help(localized("Next block of differences; loops back to the first."))
            }.disabled((added ?? 0) == 0 && (removed ?? 0) == 0)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).frame(height: 28)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
    }
}
