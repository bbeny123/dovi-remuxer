import SwiftUI
import DoviRemuxerCore

struct AnalysisSourceField: View {
    static let standardHeight: CGFloat = 65

    let title: String
    let url: URL?
    let session: SourceSession
    let types: Set<String>
    let choose: () -> Void
    let set: (URL?) -> Void
    var showsRemoveButton = false
    var compact = false
    var showsTitle = true
    var dropInputs: (([URL]) -> Bool)? = nil
    var selected: Bool = false
    var select: (() -> Void)? = nil
    var donorRole = false
    var automatic: Bool? = nil
    var useAutomatic: (() -> Void)? = nil
    var rpuState: RPUAvailability? = nil
    var sampleSeconds: Double? = nil
    var sampleFrames: Int? = nil
    var extractRPU: (() -> Void)? = nil
    var unavailable: URL? = nil
    var issue: String? = nil
    var metadataStatus: InputStatus? = nil
    var retryMetadata: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 10) {
            if showsTitle, title.count == 1 {
                Text(title).inlineFont(.headline, weight: .semibold).foregroundStyle(.secondary)
            } else if showsTitle, url != nil {
                Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .fixedSize().rotationEffect(.degrees(-90))
                    .frame(width: 14, height: compact ? 40 : 52).accessibilityLabel(title)
            }
            Group {
                if let url, let select {
                    SourceSelectionButton(selected: selected, select: select) { sourceLabel }
                        .accessibilityLabel(url.lastPathComponent)
                } else {
                    sourceLabel
                }
            }.help(url?.path ?? title)
            if metadataStatus == .reading { ActivityIndicator(active: true) }
            if donorRole, let url { HybridDonorBadge(source: url, session: session, compact: false) }
            // Read the source again before extracting its RPU.
            if let url, let retryMetadata, metadataStatus == .failed || issue != nil {
                SourceAnalysisBadge(source: url, action: retryMetadata, compact: false)
            } else {
                RPUAvailabilityBadge(state: rpuState, sampleSeconds: sampleSeconds, sampleFrames: sampleFrames, extract: extractRPU, compact: false)
            }
            if showsRemoveButton, let url {
                RemoveSourceButton(url: url) { set(nil) }
            } else {
                inputControl
                    .frame(width: 24, height: 20).iconHover()
                    .help(localized("Input menu")).accessibilityLabel(localized("Input menu \(title)"))
                    .font(.system(size: 17)).foregroundStyle(.primary).buttonStyle(.plain)
            }
        }
        .padding(.leading, 12).padding(.trailing, compact ? 9 : 12)
        .frame(maxWidth: .infinity, minHeight: compact ? 44 : Self.standardHeight)
        .analysisSourceBackground(selected: selected)
        .contentShape(Rectangle()).onTapGesture { select?() }
        .dropDestination(for: URL.self) { urls, _ in acceptDrop(urls) }
    }
    private var sourceLabel: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsTitle, title.count > 1, url == nil { Text(title).inlineFont(.caption1, weight: .semibold).foregroundStyle(.secondary) }
            if compact, let url {
                HStack(spacing: 12) {
                    Text(url.lastPathComponent).inlineFont(.body, weight: .medium).foregroundStyle(.primary)
                        .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    Text(url.deletingLastPathComponent().path).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            } else {
                Text(url?.lastPathComponent ?? localized("Add / drop file")).inlineFont(.callout, weight: .medium).lineLimit(1).truncationMode(.middle)
            }
            if let issue {
                Text(issue).inlineFont(.caption1).foregroundStyle(.red).lineLimit(1).help(issue)
            } else if !compact, let url { Text(url.deletingLastPathComponent().path).inlineFont(.caption1).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var history: [SourceSession.Source] {
        session.availableHistory(excluding: [url, unavailable].compactMap { $0 }, types: types)
    }
    @ViewBuilder private var inputControl: some View {
        if url == nil, history.isEmpty {
            Button(action: choose) { Image(systemName: "plus").frame(width: 24, height: 20).contentShape(Rectangle()) }
        } else {
            Menu {
                if let automatic, let useAutomatic {
                    Button(action: useAutomatic) {
                        if automatic { Label(localized("Auto"), systemImage: "checkmark") }
                        else { Text(localized("Auto")) }
                    }.disabled(automatic).help(localized("Use the first eligible source in the shared list"))
                    Divider()
                }
                Button(localized("Browse…"), action: choose)
                if url != nil { Button(localized("Remove")) { set(nil) } }
                if !history.isEmpty {
                    Divider()
                    ForEach(history.prefix(20)) { source in
                        Button(source.url.lastPathComponent) { set(source.url) }.help(source.url.path)
                    }
                }
            } label: { Image(systemName: url == nil ? "plus" : "chevron.down").frame(width: 24, height: 20).contentShape(Rectangle()) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
        }
    }
    func acceptDrop(_ urls: [URL]) -> Bool {
        if let dropInputs { return dropInputs(urls) }
        guard urls.count == 1, urls[0].isFileURL, types.contains(urls[0].pathExtension.lowercased()) else { return false }
        set(urls[0]); return true
    }
}

struct RemoveSourceButton: View {
    let url: URL
    var color: Color = .primary
    /// Centers the visible X with an adjacent badge.
    var yOffset: CGFloat = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").offset(y: yOffset).frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover(color)
        .help(localized("Remove source")).accessibilityLabel(localized("Remove \(url.lastPathComponent)"))
    }
}

struct SourceSelectionButton<Label: View>: View {
    let selected: Bool
    let select: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: select) { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    func analysisSourceBackground(selected: Bool = false) -> some View {
        background(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.05),
                   in: RoundedRectangle(cornerRadius: 9))
    }
}

struct AnalysisSourcePair<Leading: View, Add: View, Trailing: View>: View {
    let swap: () -> Void
    let canSwap: Bool
    let swapLabel: String
    var swapHelp: String? = nil
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let add: () -> Add
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            leading()
            VStack(spacing: 12) {
                Button(action: swap) {
                    Image(systemName: "arrow.left.arrow.right")
                        .frame(width: 22, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).iconHover().disabled(!canSwap)
                .accessibilityLabel(swapLabel).help(swapHelp ?? swapLabel)
                add()
            }.font(.title3)
            trailing()
        }
    }
}
