import DoviRemuxerCore
import SwiftUI

struct SubtitleView: View {
    @Bindable var model: SubtitleModel
    let context: RemuxModel

    private func acceptDrop(_ urls: [URL], _ target: Bool) -> Bool {
        model.acceptDrop(urls, session: context.session, asTarget: target)
    }
    private var sourceHistory: [SourceSession.Source] {
        let current = Set(model.sources.map { $0.url.resolvingSymlinksInPath() })
        return context.session.history.filter {
            !current.contains($0.url) && (["srt", "txt"].contains($0.url.pathExtension.lowercased()) ||
                ($0.stamp.path != $0.url.path && FileManager.default.fileExists(atPath: $0.url.appendingPathComponent(TopsubsIndex.filename).path)))
        }
    }

    private func addSources(_ history: [SourceSession.Source], plain: Bool, asTarget: Bool = false) -> some View {
        SourceAddButton(sources: history, browse: { model.choose(session: context.session, asTarget: asTarget) },
                        choose: { _ = acceptDrop([$0], asTarget) }, plain: plain)
            .disabled(model.scanning)
    }

    var body: some View {
        let history = sourceHistory
        VStack(spacing: 12) {
            header
            if model.sources.count < 3 {
                compactInputs(history)
                content
            } else {
                RememberingHSplitView(size: model.sourceColumnSize, limits: 315...380, otherMinimum: 500) {
                    VStack(spacing: 10) {
                        AnalysisSourcesHeader(count: model.sources.count) {
                            SourceClearButton(disabled: model.sources.isEmpty) {
                                for source in model.sources { model.remove(source) }
                            }
                            addSources(history, plain: false)
                        }
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(model.existingGroups, id: \.self) { group in
                                    sourceGroup(localized("Group \(SubtitleModel.groupName(group))"), sources: model.sources.filter { $0.group == group })
                                }
                                sourceGroup(localized("Ungrouped TopSubs"), sources: model.sources.filter { $0.isTopSubs && $0.group == nil })
                                sourceGroup(localized("Ungrouped"), sources: model.sources.filter { !$0.isTopSubs && $0.group == nil })
                            }
                        }
                    }.padding(.trailing, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } detail: {
                    content.padding(.leading, 10)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { urls, _ in model.acceptDrop(urls, session: context.session) }
        .onAppear {
            model.configure(context.configuration.subtitleNormalization)
            model.restoreEditsPreference()
        }
        .onChange(of: context.configuration.subtitleNormalization) { _, value in model.configure(value) }
        .onChange(of: context.configuration.subtitleOffsetsFollowShift, initial: true) { _, value in model.offsetsFollowShift = value }
    }

    private var header: some View {
        Picker(localized("Subtitle view"), selection: $model.tab) {
            ForEach(SubtitleModel.Tab.allCases, id: \.self) {
                Text($0.title).tag($0).disabled($0 == .compare && model.reference?.isImages == true)
            }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.large)
        .font(.system(size: 14, weight: .medium))
        .frame(width: 280).frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            HStack(spacing: 12) {
                SubtitleFPSField(title: localized("Target FPS"), value: $model.targetFPS, custom: $model.usesCustomTargetFPS)
                ActivityIndicator(active: model.scanning)
            }.fixedSize().font(.callout).controlSize(.small)
        }
        .overlay(alignment: .trailing) {
            Button(localized("Export SRT…"), systemImage: "square.and.arrow.up") {
                if let target = model.target { model.export(target) }
            }
            .disabled(model.target?.document == nil || model.target?.loading == true || model.busy)
            .fixedSize()
        }
    }

    private func compactInputs(_ history: [SourceSession.Source]) -> some View {
        let left = model.target ?? model.sources.first { !$0.isTopSubs }
            ?? (model.sources.count == 2 ? model.sources.first : nil)
        let right = model.sources.first { $0 !== left }
        return AnalysisSourcePair(swap: { if let right { model.setTarget(right) } },
                                  canSwap: model.target?.isReady == true && right?.document != nil && right?.loading == false,
                                  swapLabel: localized("Swap target and reference")) {
            compactInput(left, asTarget: true, history: history)
        } add: {
            addSources(history, plain: true)
        } trailing: {
            compactInput(right, asTarget: false, history: history)
        }
    }

    @ViewBuilder private func compactInput(_ source: SubtitleSource?, asTarget: Bool, history: [SourceSession.Source]) -> some View {
        if let source {
            SubtitleSourceCard(source: source, model: model, dropInputs: acceptDrop, targetSlot: asTarget)
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(asTarget ? localized("Target") : localized("Reference")).font(.callout.weight(.semibold))
                    Text(localized("Add / drop file")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                addSources(history, plain: true, asTarget: asTarget).font(.system(size: 17))
            }
            .padding(.horizontal, 12).frame(height: AnalysisSourceField.standardHeight)
            .analysisSourceBackground()
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in acceptDrop(urls, asTarget) }
        }
    }

    @ViewBuilder private func sourceGroup(_ title: String, sources: [SubtitleSource]) -> some View {
        if !sources.isEmpty {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            ForEach(sources) { source in
                SubtitleSourceCard(source: source, model: model, dropInputs: acceptDrop)
            }
        }
    }

    private var previewControls: some View {
        HStack(spacing: 8) {
            if model.reference == nil {
                if model.target != nil {
                    Toggle(localized("Show edits"), isOn: Binding(get: { model.showsEdits }, set: { model.setShowEdits($0) }))
                        .toggleStyle(.checkbox).disabled(!model.canShowEdits)
                        .help(localized("Compare the edited text with the original subtitle."))
                }
            } else {
                Text(localized("Ignore:")).foregroundStyle(.secondary)
                HStack(spacing: 0) {
                    ignoreButton("<i>", isOn: $model.options.ignoreItalics, title: localized("Ignore italics"),
                                 help: localized("Ignore italic markup when comparing text."))
                    ignoreSeparator
                    ignoreButton("an8", isOn: $model.options.ignorePosition, title: localized("Ignore placement tags"),
                                 help: localized("Ignore an1–an9 placement tags when comparing text."))
                    ignoreSeparator
                    ignoreButton("–", isOn: $model.options.ignoreDashes, title: localized("Ignore hyphen and en dash differences"),
                                 help: localized("Treat a hyphen and an en dash as equivalent."))
                    ignoreSeparator
                    ignoreButton("…", isOn: $model.options.ignoreEllipsis, title: localized("Ignore ellipsis differences"),
                                 help: localized("Treat an ellipsis and three periods as equivalent."))
                }
                .padding(.horizontal, 4)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                .fixedSize()
            }
        }.buttonStyle(.hoverBordered)
    }

    private var ignoreSeparator: some View {
        Rectangle().fill(.secondary.opacity(0.28)).frame(width: 1, height: 12)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func ignoreButton(_ example: String, isOn: Binding<Bool>, title: String, help: String) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Text(example).font(.system(.callout, design: .monospaced))
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : .primary)
                .frame(width: 34, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isOn.wrappedValue ? localized("Enabled") : localized("Disabled"))
        .help(help)
    }

    private var content: some View {
        VStack(spacing: 10) {
            if let difference = model.difference, model.tab == .compare {
                SubtitleDiffView(model: model, difference: difference, preferences: context.textDisplay, appearance: context.configuration.diff) {
                    previewControls
                }
            } else if model.difference != nil {
                SubtitleTimingView(model: model, appearance: context.configuration.diff)
            } else {
                AnalysisPlaceholder(title: model.target?.failure ?? model.reference?.failure ?? localized("Subtitle workshop"), symbol: "captions.bubble",
                    detail: localized("Compare and edit SRT text, adjust timing, or use a TopSubs folder as a placement reference. Source files stay unchanged."),
                    busy: model.busy || model.anyLoading, actionTitle: localized("Add…"), action: { model.choose(session: context.session) })
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SubtitleFPSField: View {
    let title: String
    @Binding var value: String
    @Binding var custom: Bool
    var fieldLabel: String? = nil
    @FocusState private var inputFocused: Bool
    static let presets = ["23.976", "24", "25", "29.97", "30", "50", "59.94", "60"]

    var body: some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                if !custom, Self.presets.contains(value) {
                    Text(value).monospacedDigit().padding(.trailing, 3)
                } else {
                    TextField("23.976", text: $value).focused($inputFocused).accessibilityLabel(fieldLabel ?? title)
                        .frame(width: 56)
                }
                Menu {
                    ForEach(Self.presets, id: \.self) { preset in
                        Button(preset) { value = preset; custom = false }
                    }
                    Divider()
                    Button(localized("Custom…")) {
                        custom = true
                        inputFocused = true
                    }
                } label: {
                    Image(systemName: "chevron.down").font(.caption).frame(width: 14, height: 24)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 14).iconHover()
                .accessibilityLabel(localized("FPS presets")).accessibilityValue(value)
                .help(localized("Choose a preset or enter a custom FPS value or fraction."))
            }
        }.font(.callout).frame(height: 26)
    }
}
