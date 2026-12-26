import SwiftUI
import DoviRemuxerCore

struct DirectoryPathField: View {
    let title: String
    @Binding var path: String
    let allocations: [DiskAllocation]
    let emptyDirectories: [URL]
    let choose: () -> Void
    var placeholder: String? = nil
    var capacityDirectory: URL? = nil
    var inlineLabelWidth: CGFloat? = nil

    private var directories: [URL] {
        if let capacityDirectory { return [capacityDirectory] }
        return path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? emptyDirectories : [URL(fileURLWithPath: (path as NSString).expandingTildeInPath)]
    }

    var body: some View {
        let layout = inlineLabelWidth == nil
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Text(title).font(inlineLabelWidth == nil ? .caption : .body).foregroundStyle(.secondary)
                .frame(width: inlineLabelWidth, alignment: .leading)
            HStack(spacing: 6) {
                DraftTextField(placeholder ?? title, text: $path).accessibilityLabel(title)
                DirectoryActions(allocations: allocations, directories: directories, choose: choose,
                                 label: localized("Choose \(title)"))
            }
        }
    }
}

struct DirectoryActions: View {
    let allocations: [DiskAllocation]
    let directories: [URL]
    let choose: () -> Void
    let label: String

    var body: some View {
        Button(action: choose) { DiskSpaceIndicator(allocations: allocations, directories: directories, folder: label).frame(width: 24) }
            .buttonStyle(.plain).iconHover().help(label)
    }
}

extension NSOpenPanel {
    static func chooseDirectory(from current: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.directoryURL = current
        return panel.runModal() == .OK ? panel.url : nil
    }
}
