import SwiftUI
import DoviRemuxerCore

private actor DiskCapacityCache {
    static let shared = DiskCapacityCache()
    private var values: [URL: (Date, DiskCapacity)] = [:]
    func reports(_ files: [DiskAllocation], directories: [URL]?) -> [URL: DiskSpaceReport] {
        var capacities: [URL: DiskCapacity] = [:]
        for path in Set(files.map(\.directory) + (directories ?? [])) {
            if let value = values[path], Date().timeIntervalSince(value.0) < 15 { capacities[path] = value.1 }
            else if let value = try? DiskCapacity.read(path) { values[path] = (Date(), value); capacities[path] = value }
        }
        return DiskSpace.reports(files, capacities: capacities)
    }
}

struct DiskSpaceIndicator: View {
    private struct Request: Equatable {
        let allocations: [DiskAllocation]
        let directories: [URL]?
        let revision: Int
    }
    let allocations: [DiskAllocation]
    let directories: [URL]?
    let folder: String?
    @State private var reports: [URL: DiskSpaceReport] = [:]
    @State private var revision = 0
    init(allocations: [DiskAllocation], directories: [URL]? = nil, folder: String? = nil) {
        self.allocations = allocations; self.directories = directories; self.folder = folder
    }
    var body: some View {
        HStack(spacing: 0) {
            let report = reports.values.max(by: { $0.severity.rawValue < $1.severity.rawValue })
            if let folder {
                if let report {
                    Image(systemName: "folder").font(.body)
                        .foregroundStyle(report.severity == .error ? AnyShapeStyle(.orange) : AnyShapeStyle(.foreground))
                        .fastHelp(summary(report)).accessibilityLabel(folder + ". " + summary(report))
                } else { Image(systemName: "folder").font(.body).accessibilityLabel(folder) }
            } else if let report {
                // An estimate never blocks Run, so it is not shown as an error.
                Image(systemName: report.severity == .error ? "exclamationmark.triangle.fill" : "internaldrive")
                    .foregroundStyle(report.severity == .error ? Color.orange : .secondary).fastHelp(help)
                    .accessibilityLabel(help)
                    .font(.system(size: 14)).frame(width: 18, height: 20)
            }
        }
            .task(id: Request(allocations: allocations, directories: directories, revision: revision)) { await refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in revision += 1 }
    }
    private var help: String {
        let groups = Dictionary(grouping: reports, by: { $0.value.message })
        return groups.map { message, values in
            values.map { $0.key.path }.sorted().joined(separator: "\n") + "\n" + message
        }.sorted().joined(separator: "\n\n")
    }
    private func summary(_ report: DiskSpaceReport) -> String {
        let peak = ByteCountFormatter.string(fromByteCount: Int64(min(report.demand, Double(Int64.max / 2))), countStyle: .decimal)
        let free = ByteCountFormatter.string(fromByteCount: report.available, countStyle: .decimal)
        return localized("Estimated peak: \(peak) · Free: \(free)")
    }
    private func refresh() async {
        let files = allocations, paths = directories
        let values = await DiskCapacityCache.shared.reports(files, directories: paths)
        guard !Task.isCancelled else { return }
        let selected = paths.map(Set.init)
        let current = values.filter { (selected?.contains($0.key) ?? true) && $0.value.severity != .none }
        // Estimates disappear for a moment while an edit is planned.
        if files.isEmpty, !reports.isEmpty { do { try await Task.sleep(for: steadyDelay) } catch { return } }
        reports = current
    }
}
