import SwiftUI
import DoviRemuxerCore

struct SubfoldersButton: View {
    @Binding var recursive: Bool

    var body: some View {
        Button { recursive.toggle() } label: {
            Image(systemName: recursive ? "arrow.triangle.branch" : "arrow.down")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 26, height: 29).contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover(.secondary).fixedSize()
        .accessibilityLabel(localized("Subfolders"))
        .accessibilityValue(recursive ? localized("Enabled") : localized("Disabled"))
        .help(recursive ? localized("Exclude subfolders") : localized("Include subfolders"))
    }
}
