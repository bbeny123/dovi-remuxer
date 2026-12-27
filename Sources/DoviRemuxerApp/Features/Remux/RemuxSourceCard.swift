import SwiftUI
import DoviRemuxerCore

struct RemuxSourceCard: View {
    @Binding var source: RemuxSource
    let rules: BatchRules
    var draft: RemuxPlanningInput.Source.Draft?
    var detectingL5: URL?
    var busy = false
    let preview: Result<RemuxPlan, Error>?
    var jobStatus: JobStatus? = nil
    let add: (Bool) -> Void
    let drop: ([URL]) -> Bool
    let remove: () -> Void
    var detectMetadata: () -> Void = {}
    var detectL5: () -> Void = {}
    var chooseL5: () -> Void = {}
    var saveL5Example: () -> Void = {}
    var inspectL5: () -> Void = {}
    var auxiliaryHistory: (Bool) -> [SourceSession.Source] = { _ in [] }
    @State private var outputFilesExpanded = false
    @State private var headerHovered = false
    @Environment(\.isEnabled) private var isEnabled
    private var previewError: Error? { if case .failure(let error) = preview { error } else { nil } }
    private func reviews(for request: RemuxRequest?) -> [(name: String, detail: String)] {
        guard let request, source.status == .ready else { return [] }
        var result: [(String, String)] = []
        if request.hasAudioOrderWarning { result.append((localized("Audio"), localized("Lossy audio precedes lossless audio."))) }
        if request.hasDVWarning { result.append(("DV", localized("DV profile is unknown. Existing RPU or a 2 s sample will be checked before MP4."))) }
        if request.hasTitleWarning { result.append((localized("Title"), localized("Metadata title is empty."))) }
        if source.effectiveRPU(rules: rules).enabled, source.usesDetectedL5(rules: rules) {
            if !source.hasL5DetectionAttempt {
                result.append(("L5", localized("Detection runs when you click Run.\nAll samples agree → use the result\nMajority → use the result; review in Inspect L5\nNo majority → Run is blocked")))
            } else if source.detectedL5Area != nil, source.l5Detection?.status != .consistent {
                result.append(("L5", localized("A majority of samples agree. This L5 will be used; review in Inspect L5.")))
            }
        }
        return result
    }
    private func status(reviews: [(name: String, detail: String)]) -> (title: String, color: Color) {
        if let jobStatus { return (jobStatus.title, .accentColor) }
        if source.status == .ready, case .failure(let error) = preview {
            return (error is RemuxConflict ? localized("Conflict") : localized("Invalid"), .red)
        }
        if !reviews.isEmpty {
            return (reviews.count == 1 ? localized("Review: \(reviews[0].name)") : localized("Review: \(reviews.count)"), .orange)
        }
        return (source.status.title, source.status == .reading ? .secondary : source.status.color)
    }

    var body: some View {
        let request: RemuxRequest?
        if case .request(let current) = draft { request = current }
        else { request = try? source.request(rules: rules) }
        let reviews = self.reviews(for: (try? preview?.get().request) ?? request)
        let status = self.status(reviews: reviews)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Toggle(localized("Remux \(source.url.lastPathComponent)"), isOn: $source.selected).labelsHidden()
                Button {
                    source.initialExpansionPending = false; source.expanded.toggle()
                    if source.expanded, source.status == .failed, !busy { detectMetadata() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: source.expanded ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                            .frame(width: 14).foregroundStyle(headerHovered && isEnabled ? Color.primary : .secondary)
                        Text(source.url.lastPathComponent).inlineFont(.body, weight: .semibold).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.primary.opacity(headerHovered && isEnabled ? 1 : 0.85))
                            .help(source.url.path)
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).onHover { headerHovered = $0 }
                    .accessibilityLabel(localized("Details: \(source.url.lastPathComponent)"))
                    .accessibilityValue(source.expanded ? localized("Expanded") : localized("Collapsed"))
                if let request {
                    if let video = request.chosen.video, let name = video.dvName {
                        SourceBadge(request.options.appliedRPU.converts(video) ? name + " → 8.1" : name, color: .purple)
                    }
                    SourceBadge(localized("Audio: \(request.chosen.filter { $0.kind == .audio }.count)"))
                    SourceBadge(localized("Subtitles: \(request.chosen.filter { $0.kind == .subtitles }.count)"))
                }
                if !source.customRules.isEmpty {
                    Button { source.customRules.removeAll() } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .foregroundStyle(isEnabled ? Color.orange : Color(nsColor: .disabledControlTextColor)).frame(width: 12)
                    }
                    .controlSize(.small).help(localized("Restore shared rules"))
                    .accessibilityLabel(localized("Use rules for \(source.url.lastPathComponent)"))
                }
                if source.status == .pending {
                    SourceBadge(source.status.title, status: true)
                } else if source.status != .failed {
                    SourceBadge(status.title, color: status.color, status: true)
                        .fastHelp(previewError?.localizedDescription ?? reviews.map { "\($0.name): \($0.detail)" }.joined(separator: "\n"))
                }
                if source.status == .failed {
                    SourceAnalysisBadge(source: source.url, action: detectMetadata).disabled(busy)
                }
                Button(action: remove) {
                    Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.plain).iconHover(.secondary)
                    .help(localized("Remove source")).accessibilityLabel(localized("Remove \(source.url.lastPathComponent)"))
            }.frame(minHeight: 22)
            if let error = source.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if preview == nil, source.error == nil {
                Text(source.url.deletingLastPathComponent().path)
                    .font(source.status == .ready ? .caption.monospaced() : .caption)
                    .foregroundStyle(source.status == .ready ? Color.primary : .secondary)
                    .lineLimit(1).truncationMode(.head).help(source.url.path).textSelection(.enabled)
            }
            if let preview {
                switch preview {
                case .success(let plan):
                    Text(plan.output.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.head)
                        .help(plan.output.path).textSelection(.enabled)
                case .failure(let error):
                    if source.error == nil, source.asset != nil || source.status == .failed {
                        Text(error.localizedDescription).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            if source.expanded {
                Divider()
                if let request { editor(request).disabled(source.status == .reading) }
                else {
                    HStack {
                        Text(source.status == .reading ? localized("Analyzing…") : localized("Read metadata to edit tracks and output settings."))
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if source.status == .failed { Button(localized("Retry"), action: detectMetadata).disabled(busy) }
                        else { ActivityIndicator(active: source.status == .reading) }
                    }
                }
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(source.selected ? 0.05 : 0.025), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in drop(urls) }
    }
    private func editor(_ request: RemuxRequest) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            trackGroup(.video, title: localized("Video"), icon: "video", request: request)
            trackGroup(.audio, title: localized("Audio"), icon: "waveform", request: request)
            trackGroup(.subtitles, title: localized("Subtitles"), icon: "captions.bubble", request: request)
            if let asset = source.asset, asset.chapterCount > 0 {
                HStack(alignment: .center) {
                    Toggle(localized("Keep chapters (\(asset.chapterCount))"), isOn: Binding(get: {
                        source.customRules.contains(.chapters) ? source.keepChapters : rules.keepChapters
                    }, set: {
                        source.keepChapters = $0; source.customRules.insert(.chapters)
                    }))
                    RemuxRuleResetButton(source: $source, rule: .chapters)
                    Spacer(minLength: 0)
                }
            }
            if !request.asset.attachments.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(localized("Attachments")).font(.headline)
                        RemuxRuleResetButton(source: $source, rule: .attachments)
                        Spacer()
                    }
                    ForEach(request.asset.attachments) { attachment in
                        Toggle(attachment.name, isOn: Binding(get: {
                            source.customRules.contains(.attachments) ? source.attachmentIDs.contains(attachment.id) : rules.keepAttachments
                        }, set: { source.selectAttachment(attachment.id, selected: $0, rules: rules) }))
                    }
                }
            }
            if let video = request.chosen.video,
               video.codec == "hevc", video.dualTrackDV7 == nil, video.dvProfile != nil || video.dvUncertain {
                Divider()
                RemuxSourceRPUView(source: $source, rules: rules, detectingL5: detectingL5, busy: busy, detect: detectL5, chooseJSON: chooseL5, saveExample: saveL5Example, inspect: inspectL5)
            }
            Divider()
            HStack(alignment: .center, spacing: 8) {
                Text(localized("Output")).font(.headline)
                RemuxRuleResetButton(source: $source, rule: .container)
                Spacer()
                Picker(localized("Container"), selection: Binding<OutputFormat>(get: {
                    if source.asset?.dualTrackDV7 != nil { return .mkv }
                    return source.customRules.contains(.container) ? source.format : rules.format
                }, set: {
                    source.format = $0; source.customRules.insert(.container)
                })) {
                    Text(localized("Auto")).tag(OutputFormat.auto)
                    Text(localized("MKV")).tag(OutputFormat.mkv)
                    Text(localized("MP4")).tag(OutputFormat.mp4).disabled(!request.mp4Problems.isEmpty)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .disabled(source.asset?.dualTrackDV7 != nil)
                InfoTip(text: localized("Auto chooses MP4 for DV 5/8 without lossless audio, bitmap subtitles or attachments. Other cases use MKV."))
            }
            HStack(alignment: .top, spacing: 12) {
                field(localized("Metadata title"), text: $source.title)
                field(localized("Filename without extension"), text: $source.filename)
            }
            if case .success(let plan) = preview {
                DisclosureSection(localized("Output files"), isExpanded: $outputFilesExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(plan.output.path).font(.caption.monospaced()).textSelection(.enabled)
                        if let rpu = plan.rpuOutput { Text(rpu.lastPathComponent).font(.caption.monospaced()).textSelection(.enabled) }
                        ForEach(plan.subtitles, id: \.destination) { Text($0.destination.lastPathComponent).font(.caption.monospaced()).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            DraftTextField(label, text: text).textFieldStyle(.roundedBorder)
        }
    }

    private func trackGroup(_ kind: TrackKind, title: String, icon: String, request: RemuxRequest) -> some View {
        let group = request.tracks.filter { $0.kind == kind }
        // These rules do not affect tracks, so changing them should not update every row.
        var rules = rules
        rules.outputDirectory = nil; rules.createSubfolder = false; rules.format = .auto; rules.sampleSeconds = nil
        rules.keepChapters = true; rules.keepAttachments = true; rules.rpu = RemuxRPUOptions(); rules.useDetectedL5 = false
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.headline).frame(width: 20)
                Text(title).inlineFont(.headline, weight: .semibold)
                if kind != .video { RemuxRuleResetButton(source: $source, rule: kind == .audio ? .audio : .subtitles) }
                if kind == .video, request.hasDVWarning {
                    SourceBadge(localized("DV unverified"), color: .orange)
                        .fastHelp(localized("Dolby Vision is signalled, but the profile is unknown. Existing RPU or a 2 s sample will be checked before MP4."))
                }
                if kind == .audio, request.hasAudioOrderWarning {
                    SourceBadge(localized("Audio order"), color: .orange).fastHelp(localized("Lossy audio precedes lossless audio."))
                }
                Spacer()
                if kind == .video {
                    let dualTrack = source.asset?.dualTrackDV7 != nil
                    SourceAddButton(sources: auxiliaryHistory(true), browse: { add(true) }, choose: { _ = drop([$0]) }, title: localized("Add / drop HEVC…"))
                        .controlSize(.small).disabled(dualTrack || detectingL5 != nil)
                        .help(dualTrack ? DualTrackDV7.replacementMessage : localized("Add HEVC to the list and select it as the active video. Drop HEVC onto this source card."))
                } else if kind == .subtitles {
                    SourceAddButton(sources: auxiliaryHistory(false), browse: { add(false) }, choose: { _ = drop([$0]) }, title: localized("Add / drop SRT…"))
                        .controlSize(.small).disabled(detectingL5 != nil).help(localized("Drop SRT files onto this source card."))
                }
            }.frame(minHeight: 20)
            if group.isEmpty { Text(localized("No tracks")).font(.callout).foregroundStyle(.secondary) }
            ForEach(group) { track in
                RemuxTrackRow(track: track, rules: rules, asset: source.asset?.url, first: track.id == group.first?.id,
                              last: track.id == group.last?.id, source: $source).equatable()
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Updates only when its own values change, so an edit of one track leaves the other rows alone.
private struct RemuxTrackRow: View, Equatable {
    let track: Track
    let rules: BatchRules
    let asset: URL?
    let first: Bool
    let last: Bool
    @Binding var source: RemuxSource

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.track == b.track && a.first == b.first && a.last == b.last && a.asset == b.asset && a.rules == b.rules
    }
    /// Reads the current track. A field reads its text back right after an edit, before this row updates.
    private var current: Binding<Track> {
        Binding(get: {
            guard var current = source.tracks.first(where: { $0.index == track.index && $0.source == track.source }) else { return track }
            if track.kind != .video, !source.customRules.contains(track.kind == .audio ? .audio : .subtitles) {
                current.selected = track.selected
            }
            return current
        }, set: { source.updateTrack($0, rules: rules) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if track.kind == .video {
                    Toggle(localized("Select video \(track.source.lastPathComponent)"), isOn: Binding(get: { current.wrappedValue.selected }, set: { _ in
                        source.selectVideo(track.id)
                    })).toggleStyle(.checkbox).labelsHidden()
                } else if track.isExternal {
                    Toggle(localized("Keep subtitle \(track.source.lastPathComponent)"), isOn: current.selected)
                        .labelsHidden().accessibilityHint(track.source.path)
                } else {
                    Toggle(localized("Keep \(track.displayName), track \(track.index)"), isOn: current.selected).labelsHidden()
                }
                Text([track.codec.uppercased(), track.profile ?? "", track.channels.map { "\($0) ch" } ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .inlineFont(.callout, weight: .bold).lineLimit(1).help(track.displayName)
                if let profile = track.dvProfile, let name = track.dvName {
                    Text(name)
                        .inlineFont(.callout, weight: .bold).foregroundStyle(.purple)
                        .fixedSize()
                        .fastHelp(track.dualTrackDV7 == nil ? localized("Dolby Vision Profile \(profile)") : DualTrackDV7.fixMessage)
                }
                if track.lossless { Text(localized("Lossless")).inlineFont(.caption1).foregroundStyle(.secondary) }
                Text(track.isExternal || track.source != asset ? track.source.lastPathComponent : "#\(track.index)").inlineFont(.caption1).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(track.source.path)
                Spacer(minLength: 0)
                if track.kind != .video {
                    Button { source.move(track.id, by: -1) } label: { Image(systemName: "chevron.up") }.disabled(first).help(localized("Move up"))
                        .accessibilityLabel(localized("Move up"))
                    Button { source.move(track.id, by: 1) } label: { Image(systemName: "chevron.down") }.disabled(last).help(localized("Move down"))
                        .accessibilityLabel(localized("Move down"))
                }
            }.frame(height: 22)
            HStack {
                DraftTextField(localized("Track title"), text: current.title)
                TrackLanguageField(track: current).frame(width: 48)
                Toggle(localized("Default"), isOn: current.isDefault).toggleStyle(.checkbox)
                if track.kind == .subtitles { Toggle(localized("Forced"), isOn: current.forced).toggleStyle(.checkbox) }
            }.font(.caption)
        }
        .padding(10)
        .background(track.selected ? Color.accentColor.opacity(0.07) : Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}
