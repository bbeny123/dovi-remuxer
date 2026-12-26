import DoviRemuxerCore
import SwiftUI

struct RPUAvailabilityBadge: View {
    let state: RPUAvailability?
    var sampleSeconds: Double? = nil
    var sampleFrames: Int? = nil
    var extract: (() -> Void)? = nil
    var compact = true
    var width: CGFloat? = nil

    var body: some View {
        if let state {
            let actionable = state == .missing && extract != nil
            let color: Color = state == .available ? .green : state == .extracting ? .cyan : .secondary
            let label = RPUBadgeLabel(title: "RPU", symbol: state == .extracting ? nil : symbol(state), color: actionable ? .white : color,
                                      background: actionable ? .accentColor : color.opacity(0.10), width: width, height: compact ? 20 : 22)
            Group {
                if let extract, actionable {
                    Button(action: extract) { label.contentShape(Rectangle()) }.buttonStyle(.plain).buttonHover()
                } else { label.accessibilityElement(children: .ignore) }
            }
                .fixedSize()
                .accessibilityLabel(localized("RPU") + ": " + state.title)
                .help(scope + detail(state))
        }
    }
    private var scope: String {
        if sampleFrames == 1 { return localized("First RPU frame. ") }
        if let sampleFrames { return localized("First \(sampleFrames) RPU frames. ") }
        if let sampleSeconds { return localized("RPU sample: \(sampleSeconds.formatted()) s. ") }
        return localized("Full RPU. ")
    }
    private func symbol(_ state: RPUAvailability) -> String {
        switch state {
        case .available: "checkmark.circle"
        case .missing: "tray.and.arrow.down"
        case .queued: "clock"
        case .extracting: "arrow.triangle.2.circlepath"
        case .noDV: "minus.circle"
        }
    }
    private func detail(_ state: RPUAvailability) -> String {
        switch state {
        case .available: localized("Existing RPU will be reused without extraction.")
        case .missing: localized("Extract missing RPU for this source and selected range only.")
        case .queued: localized("Extraction is already queued.")
        case .extracting: localized("A job is preparing the missing RPU.")
        case .noDV: localized("No Dolby Vision RPU found in this range. Extraction will be skipped.")
        }
    }
}

struct RPUBadgeLabel: View {
    let title: String
    /// nil shows progress.
    let symbol: String?
    let color: Color
    let background: Color
    var width: CGFloat? = nil
    var height: CGFloat = 20

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if let symbol { Image(systemName: symbol).font(.caption) }
                else { ProgressView().controlSize(.mini) }
            }
            .frame(width: 12, height: 12)
            Text(title).inlineFont(.caption1, weight: .medium)
        }
        .padding(.horizontal, 7).frame(width: width, height: height)
        .foregroundStyle(color)
        .background(background, in: RoundedRectangle(cornerRadius: 5))
    }
}
