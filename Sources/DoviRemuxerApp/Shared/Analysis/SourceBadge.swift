import AppKit
import SwiftUI
import DoviRemuxerCore

struct SourceBadge: View {
    static var statusMinimumWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .medium)
        let widths = [localized("Ready"), localized("Queued"), localized("Review")].map { ($0 as NSString).size(withAttributes: [.font: font]).width }
        return ceil(widths.max() ?? 0) + 14
    }
    let title: String
    var color: Color = .secondary
    var status = false
    var width: CGFloat?

    init(_ title: String, color: Color = .secondary, status: Bool = false, width: CGFloat? = nil) {
        self.title = title; self.color = color; self.status = status; self.width = width
    }

    var body: some View {
        Text(title).inlineFont(.caption1, weight: .medium).foregroundStyle(color)
            .lineLimit(1).minimumScaleFactor(width == nil ? 1 : 0.85)
            .padding(.horizontal, width == nil ? 7 : 3)
            .frame(width: width, height: 20).frame(minWidth: status ? Self.statusMinimumWidth : nil)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
            .fixedSize()
    }
}

extension InputStatus {
    var color: Color {
        switch self { case .ready: .green; case .reading: .orange; case .failed: .red; case .pending: .secondary }
    }
}

struct SourceAnalysisBadge: View {
    let source: URL
    let action: () -> Void
    var compact = true
    private let color: Color = .orange

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise").font(.caption)
                Text(localized("Retry")).inlineFont(.caption1, weight: .medium)
            }
            .foregroundStyle(color).padding(.horizontal, 7).frame(minWidth: SourceBadge.statusMinimumWidth).frame(height: compact ? 20 : 22)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).buttonHover()
            .help(localized("Retry metadata analysis for this source without extracting RPU."))
            .accessibilityLabel(localized("Retry analysis for \(source.lastPathComponent)"))
    }
}
