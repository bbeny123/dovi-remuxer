import SwiftUI
import DoviRemuxerCore

struct WatcherReportView: View {
    let file: WatchedFile
    let context: RemuxModel
    @Environment(\.dismiss) private var dismiss
    @State private var mediaInfo: String?

    private var report: String {
        let rpu = file.result?.summary?.text ?? ((file.result?.videoFrames ?? 0) > 0
            ? localized("No RPU found in the sample from the start of the video.")
            : localized("No Dolby Vision RPU metadata found."))
        return localized("Dolby Vision RPU sample") + "\n\n" + rpu
            + "\n\nMediaInfo\n\n" + (mediaInfo ?? localized("Reading MediaInfo…"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 12, height: 16)
                }
                .tint(.red.opacity(0.65))
                .help(localized("Close")).accessibilityLabel(localized("Close"))
                .keyboardShortcut("w")
                Text(localized("Sample report")).font(.headline)
                Spacer()
                ActivityIndicator(active: mediaInfo == nil)
            }
            TextDiffView(texts: [report], preferences: context.textDisplay, titles: [file.url.lastPathComponent],
                         appearance: context.configuration.diff, compares: false, showsLeadingControls: false)
        }
        .padding(16).frame(width: 860, height: 650)
        .sheetDismissal { dismiss() }
        .task { await readMediaInfo() }
    }

    private func readMediaInfo() async {
        guard let tools = context.tools else {
            mediaInfo = localized("Tools unavailable")
            return
        }
        let source = file.url, stamp = file.stamp
        let runner = ToolRunner(timeout: 30), id = UUID()
        context.lightRunners[id] = runner
        context.lightInputs[id] = [source]
        defer { context.lightRunners[id] = nil; context.lightInputs[id] = nil }
        let result = await withTaskCancellationHandler {
            await Task.detached { Result {
                try Watcher.mediaInfo(for: stamp, tools: tools, runner: runner) { event in
                    Task { @MainActor in context.append(event) }
                }
            } }.value
        } onCancel: { runner.cancel() }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let report): mediaInfo = report
        case .failure(let error): mediaInfo = error.localizedDescription
        }
    }
}
