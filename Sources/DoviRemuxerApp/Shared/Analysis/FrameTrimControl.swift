import SwiftUI
import DoviRemuxerCore

struct FrameTrimControl<Input: View>: View {
    let help: String
    var issue: String? = nil
    @ViewBuilder let input: () -> Input

    var body: some View {
        HStack(spacing: 6) {
            Text(localized("Trim")).inlineFont(.body).foregroundStyle(.secondary)
            input().frame(width: 55)
            Group {
                if let issue {
                    WarningIcon(text: issue, color: .red)
                } else { InfoTip(text: help) }
            }.frame(width: 14, height: 14)
        }.fixedSize()
    }
}
