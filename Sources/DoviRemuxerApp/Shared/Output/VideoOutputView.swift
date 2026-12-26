import SwiftUI
import DoviRemuxerCore

struct OutputLocationView: View {
    @Binding var options: RemuxOptions
    @Binding var outputPath: String
    @Binding var tempPath: String
    let chooseDirectory: (Bool) -> Void
    let outputDirectory: URL?
    let workingDirectory: URL?
    var derivedName: String? = nil
    var allocations: [DiskAllocation] = []
    private let labelWidth: CGFloat = 112
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let derivedName {
                field(localized("Filename")) {
                    Text(derivedName).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(1).truncationMode(.middle)
                        .help(localized("Preserves the full input filename to distinguish sources. Custom names apply only to MKV/MP4 output."))
                }
            } else {
                field(localized("Metadata title")) {
                    OutputNameLayout {
                        DraftTextField(localized("Metadata title"), text: $options.title)
                        Text(localized("Filename")).foregroundStyle(.secondary).fixedSize()
                        DraftTextField(localized("Filename without extension"), text: $options.filename)
                    }
                }
            }
            DirectoryPathField(title: localized("Base directory"), path: $outputPath, allocations: allocations,
                emptyDirectories: outputDirectory.map { [$0] } ?? [], choose: { chooseDirectory(false) }, placeholder: localized("Beside Base"), inlineLabelWidth: labelWidth)
            DirectoryPathField(title: localized("Working directory"), path: $tempPath, allocations: allocations,
                emptyDirectories: [], choose: { chooseDirectory(true) }, placeholder: workingDirectory?.path ?? localized("Choose a directory"),
                capacityDirectory: workingDirectory, inlineLabelWidth: labelWidth)
        }
    }
    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(width: labelWidth, alignment: .leading)
            content()
        }.frame(minHeight: 24)
    }
}

private struct OutputNameLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? subviews.reduce(24) { $0 + $1.sizeThatFits(.unspecified).width }, height: 24)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let labelWidth = subviews[1].sizeThatFits(.unspecified).width
        let inputWidth = max(0, bounds.width - labelWidth - 24)
        let titleWidth = inputWidth * 0.4
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: titleWidth, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + titleWidth + 16, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: labelWidth, height: bounds.height))
        subviews[2].place(at: CGPoint(x: bounds.minX + titleWidth + labelWidth + 24, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: inputWidth * 0.6, height: bounds.height))
    }
}
