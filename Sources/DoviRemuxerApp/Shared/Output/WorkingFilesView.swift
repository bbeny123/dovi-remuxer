import SwiftUI
import AppKit
import DoviRemuxerCore

struct WorkingFileStatus: Sendable {
    enum State: Sendable { case verified, review, notNeeded }
    let state: State
    let help: String

    init(_ candidate: WorkingFileCandidate) {
        self.init(verified: candidate.verified, file: candidate.url)
    }
    init(verified: Bool, file: URL) {
        self.init(verified: verified, help: verified ? localized("Verified working file: ") + file.path
            : localized("Matching file without provenance. Run accepts it for this source and settings; the file will be preserved.\n") + file.path)
    }
    init(verified: Bool, help: String) { state = verified ? .verified : .review; self.help = help }
    init(notNeeded help: String) { state = .notNeeded; self.help = help }
    static func skipped(reusing kinds: [WorkingFileKind]) -> Self {
        Self(notNeeded: localized("Skipped — reusing ") + kinds.map(\.title).sorted().joined(separator: ", ") + ".")
    }
    var color: Color {
        switch state { case .verified: .green; case .review: .orange; case .notNeeded: .secondary }
    }
}

struct WorkingFilesView: View {
    @Binding var options: WorkingFiles
    let kinds: [WorkingFileKind]
    let locations: [(source: URL, output: URL?)]
    let temp: URL?
    var pendingSources = false
    var statuses: [WorkingFileKind: WorkingFileStatus] = [:]
    var allocations: [DiskAllocation] = []
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 8) {
            ForEach(kinds, id: \.self) { kind in
                let paths = directories(kind)
                let status = statuses[kind]
                let notNeeded = status?.state == .notNeeded
                let location = options[kind].location
                let pending = location == .source && pendingSources
                    || location == .output && (pendingSources || locations.contains { $0.output == nil })
                GridRow {
                    Text(kind.title).font(.caption)
                        .foregroundStyle(status?.color ?? .primary)
                        .fixedSize(horizontal: true, vertical: false).frame(minHeight: 24)
                        .fastHelp(statuses[kind]?.help ?? "")
                    PopUpPicker(title: kind.title, selection: Binding<ArtifactLocation?>(get: { notNeeded ? nil : options[kind].location }, set: {
                        if let location = $0 { options[kind].location = location }
                    }), labels: locationTitle,
                        values: (notNeeded ? [nil] : []) + ArtifactLocation.allCases.map(Optional.some),
                        selectedLabel: { $0 == .source ? localized("Source") : locationTitle($0) }, controlSize: .small, showsArrow: !notNeeded)
                        .frame(width: 84).disabled(notNeeded).fastHelp(status?.help ?? "")
                    if notNeeded {
                        Spacer(minLength: 0)
                    } else {
                        HStack(spacing: location == .custom ? 6 : 2) {
                            if options[kind].location == .custom {
                                TextField(localized("Directory"), text: Binding(get: { options[kind].customDirectory }, set: { options[kind].customDirectory = $0 }))
                                    .frame(minWidth: 0).accessibilityLabel(localized("Directory for \(kind.title)"))
                            } else {
                                Text(paths.count == 1 && !pending ? paths[0].path
                                     : location == .source ? localized("Beside each video")
                                     : location == .temp ? localized("Choose a working directory") : localized("In each output folder"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).frame(maxWidth: .infinity, alignment: .leading)
                                    .help((pending ? localized("Metadata must be ready and source errors resolved to show all directories.\n") : "") + paths.map(\.path).joined(separator: "\n"))
                            }
                            DirectoryActions(allocations: allocations, directories: paths, choose: { choose(kind) },
                                             label: localized("Choose directory for \(kind.title)"))
                        }
                    }
                }.controlSize(.small)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func locationTitle(_ location: ArtifactLocation?) -> String {
        guard let location else { return localized("Not needed") }
        return location == .output ? localized("Output") : location == .custom ? localized("Custom") : location.title
    }
    private func directories(_ kind: WorkingFileKind) -> [URL] {
        let destination = options[kind]
        let paths: [URL]
        switch destination.location {
        case .temp: return temp.map { [$0] } ?? []
        case .custom:
            let path = destination.customDirectory
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL]
        case .source: paths = locations.map { $0.source.deletingLastPathComponent() }
        case .output: paths = locations.compactMap(\.output)
        }
        return Set(paths.map(\.standardizedFileURL)).sorted { $0.path < $1.path }
    }
    private func choose(_ kind: WorkingFileKind) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            options[kind] = WorkingFileDestination(location: .custom, customDirectory: url.path)
        }
    }
}
