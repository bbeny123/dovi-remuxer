import SwiftUI
import DoviRemuxerCore

struct ExportSourceCard: View {
    @Binding var source: ExportSource
    let options: ExportOptions
    let preview: Result<ExportPlan, Error>?
    let jobStatus: JobStatus?
    let applyFilters: (ExportKind?) -> Void
    let detect: () -> Void
    let remove: () -> Void
    @State private var headerHovered = false
    @Environment(\.isEnabled) private var isEnabled
    private var trackKinds: [ExportKind] { [ExportKind.mp3, .srt, .topsubs].filter { options.kinds.contains($0) } }
    private var failure: String? {
        if let error = source.error { return error }
        if jobStatus == nil, source.status == .ready, case .failure(let error) = preview { return error.localizedDescription }
        return nil
    }
    private var warnings: [String] { (try? preview?.get().warnings) ?? [] }
    private var status: (String, Color) {
        if let jobStatus { return (jobStatus.title, .accentColor) }
        if failure != nil {
            if case .failure(let error) = preview, error is RemuxConflict { return (localized("Conflict"), .red) }
            return (source.status == .failed ? localized("Error") : localized("Invalid"), .red)
        }
        if !warnings.isEmpty { return (localized("Review"), .orange) }
        return (source.status.title, source.status == .reading ? .secondary : source.status.color)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Toggle(localized("Export \(source.url.lastPathComponent)"), isOn: $source.selected).labelsHidden()
                if trackKinds.isEmpty { heading }
                else {
                    Button { source.initialExpansionPending = false; source.tracksExpanded.toggle() } label: { heading }
                        .buttonStyle(.plain).onHover { headerHovered = $0 }
                        .accessibilityLabel(localized("Tracks for \(source.url.lastPathComponent)"))
                        .accessibilityValue(source.tracksExpanded ? localized("Expanded") : localized("Collapsed"))
                }
                badges
                if source.status == .failed {
                    SourceAnalysisBadge(source: source.url, action: detect)
                }
                Button(action: remove) {
                    Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.plain).iconHover(.secondary)
                    .help(localized("Remove source")).accessibilityLabel(localized("Remove \(source.url.lastPathComponent)"))
            }.frame(minHeight: 22)
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            else {
                Text(source.url.deletingLastPathComponent().path)
                    .font(source.status == .ready ? .caption.monospaced() : .caption)
                    .foregroundStyle(source.status == .ready ? Color.primary : .secondary)
                    .lineLimit(1).truncationMode(.head).help(source.url.path).textSelection(.enabled)
            }
            if !trackKinds.isEmpty, source.tracksExpanded {
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    if source.asset != nil {
                        ForEach(trackKinds, id: \.self) { kind in trackGroup(kind) }
                    } else {
                        HStack {
                            Text(source.status == .reading ? localized("Analyzing…") : localized("Read metadata to select tracks.")).font(.callout).foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                }.disabled(source.status == .reading)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(source.selected ? 0.05 : 0.025), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: source.tracksExpanded) { if source.tracksExpanded, source.status == .failed { detect() } }
    }
    private var heading: some View {
        HStack(spacing: 8) {
            if !trackKinds.isEmpty {
                Image(systemName: source.tracksExpanded ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                    .frame(width: 14).foregroundStyle(headerHovered && isEnabled ? Color.primary : .secondary)
            }
            Text(source.url.lastPathComponent).inlineFont(.body, weight: .semibold).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(Color.primary.opacity(headerHovered && isEnabled ? 1 : 0.85))
                .help(source.url.path)
            Spacer(minLength: 0)
        }.contentShape(Rectangle())
    }
    @ViewBuilder private var badges: some View {
        if let profile = source.asset?.tracks.first(where: { $0.kind == .video })?.dvProfile { SourceBadge("DV \(profile)", color: .purple) }
        ForEach(trackKinds, id: \.self) { kind in
            let tracks = source.tracks(for: kind)
            let selected = tracks.filter { source.trackIDs.contains($0.id) }.count
            SourceBadge(source.asset == nil ? title(kind) : "\(title(kind)): \(selected)/\(tracks.count)")
        }
        if !trackKinds.isEmpty, source.asset != nil, !source.matchesFilters(options) { restore(nil) }
        if source.status == .pending {
            SourceBadge(source.status.title, status: true)
        } else if source.status != .failed {
            SourceBadge(status.0, color: status.1, status: true).fastHelp(failure ?? warnings.joined(separator: "\n"))
        }
    }
    @ViewBuilder private func restore(_ kind: ExportKind?) -> some View {
        let custom = source.asset != nil && !source.matchesFilters(options, kind: kind)
        let color = custom && isEnabled ? Color.orange : Color(nsColor: .disabledControlTextColor)
        let button = Button { applyFilters(kind) } label: {
            if kind == nil {
                Image(systemName: "arrow.counterclockwise").foregroundStyle(color).frame(width: 12)
            } else {
                Image(systemName: "arrow.counterclockwise").frame(width: 20, height: 20).contentShape(Rectangle()).iconHover(color)
            }
        }
        .controlSize(.small).disabled(!custom)
        .help(localized("Restore language filters"))
        .accessibilityLabel(kind.map { localized("Restore \(title($0)) filters for \(source.url.lastPathComponent)") } ?? localized("Use filters for \(source.url.lastPathComponent)"))
        if kind == nil { button }
        else if custom { button.buttonStyle(.plain) }
    }
    private func trackGroup(_ kind: ExportKind) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: kind == .mp3 ? "waveform" : "captions.bubble").font(.headline)
                Text(title(kind)).inlineFont(.headline, weight: .semibold)
                restore(kind); Spacer()
            }.frame(height: 24)
            let tracks = source.tracks(for: kind)
            if tracks.isEmpty { Text(localized("No tracks")).font(.callout).foregroundStyle(.secondary) }
            ForEach(tracks) { track in
                let description = track.displayName
                Toggle("#\(track.index) · \(description)", isOn: Binding(get: { source.trackIDs.contains(track.id) }, set: {
                    if $0 { source.trackIDs.insert(track.id) } else { source.trackIDs.remove(track.id) }
                })).font(.callout)
                    .accessibilityLabel(localized("Export \(description), track \(track.index) from \(source.url.lastPathComponent)"))
            }
        }
    }
    private func title(_ kind: ExportKind) -> String { kind == .mp3 ? localized("Audio") : kind == .topsubs ? "PGS" : "SRT" }
}
