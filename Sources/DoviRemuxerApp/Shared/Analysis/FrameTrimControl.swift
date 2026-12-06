import SwiftUI
import DoviRemuxerCore

struct FrameTrimControl<Input: View>: View {
    let help: String
    var issue: String? = nil
    @ViewBuilder let input: () -> Input

    var body: some View {
        HStack(spacing: 6) {
            Text(localized("Trim")).inlineFont(.body).foregroundStyle(.primary)
            input().frame(width: 55)
            Group {
                if let issue {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        .fastHelp(issue).accessibilityLabel(issue)
                } else { InfoTip(text: help) }
            }.frame(width: 14, height: 14)
        }.fixedSize()
    }
}
