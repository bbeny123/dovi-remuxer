import SwiftUI
import DoviRemuxerCore

struct HybridDonorBadge: View {
    let source: URL
    let session: SourceSession
    var compact = true

    var body: some View {
        if session.donor == source {
            Text(localized("Donor")).font(.caption)
                .padding(.horizontal, 6).frame(height: compact ? 14 : 22)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                .fixedSize().help(localized("Hybrid donor"))
                .accessibilityLabel(localized("Hybrid donor"))
        }
    }
}
