import SwiftUI
import DoviRemuxerCore

/// Keeps provenance and values together, abbreviating labels to fit the available width.
struct RPUMetadataPreview: View {
    let source: String?
    let full: String
    let compact: String
    var warning: String? = nil

    var body: some View {
        let prefix = source.map { sourceTitle($0) + ": " } ?? ""
        HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text(prefix + full).fixedSize()
                Text(prefix + compact).fixedSize()
                Text(prefix + compact.replacingOccurrences(of: " · ", with: " ")).lineLimit(1).minimumScaleFactor(0.8)
            }.textSelection(.enabled)
                .help([source, full].compactMap { $0 }.joined(separator: "\n"))
                .accessibilityLabel(prefix + full)
            if let warning {
                Image(systemName: "exclamationmark.triangle.fill").fixedSize()
                    .fastHelp(warning).accessibilityLabel(warning)
            }
        }.font(.caption.monospaced()).foregroundStyle(warning != nil ? Color.orange : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceTitle(_ source: String) -> String {
        switch source {
        case localized("Base RPU L5"), localized("Base RPU L6"): localized("Base")
        case localized("Donor RPU L5"), localized("Donor RPU L6"): localized("Donor")
        case localized("Base HDR metadata"): localized("Base HDR")
        case localized("Donor HDR metadata"): localized("Donor HDR")
        case localized("Detected L5"): localized("Detected")
        default: source.contains(localized("L1 fallback")) ? localized("Auto") : source
        }
    }
}
