import SwiftUI
import DoviRemuxerCore

private enum SettingsSection: CaseIterable {
    case general, storage, text, tools
    case remux, export, hybrid, analysis, check, subtitles, watcher
    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .remux: "film.stack"
        case .hybrid: "square.3.layers.3d"
        case .export: "square.and.arrow.up"
        case .storage: "externaldrive"
        case .analysis: "chart.xyaxis.line"
        case .check: "checkmark.seal"
        case .subtitles: "captions.bubble"
        case .text: "textformat"
        case .tools: "wrench.and.screwdriver"
        case .watcher: "eye"
        }
    }

    var title: String {
        switch self {
        case .general: localized("General")
        case .remux: localized("Remux")
        case .hybrid: localized("Hybrid")
        case .export: localized("Export")
        case .storage: localized("Working files")
        case .analysis: localized("Info / Compare")
        case .check: localized("Check")
        case .subtitles: localized("Subtitles")
        case .text: localized("Text and diffs")
        case .tools: localized("Tools")
        case .watcher: localized("Watcher")
        }
    }
}

struct SettingsView: View {
    @Bindable var model: RemuxModel
    let cleanTemp: () -> Void
    let cleanAppData: () -> Void
    @State private var section = SettingsSection.general
    @State private var textEdit: (field: NSTextField, original: String, changed: Bool)?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(localized("Settings")).font(.title2.weight(.semibold))
                Spacer()
                Text(localized("Application defaults")).foregroundStyle(.secondary)
            }.padding(20)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 4) {
                    ForEach(SettingsSection.allCases, id: \.self) { item in
                        if item == .remux { Divider().padding(.vertical, 8) }
                        Button { NSApp.keyWindow?.makeFirstResponder(nil); section = item } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol).frame(width: 20, height: 16).accessibilityHidden(true)
                                Text(item.title)
                            }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 10)
                                .background(section == item ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).buttonHover().accessibilityLabel(item.title)
                            .accessibilityAddTraits(section == item ? [.isSelected] : [])
                    }
                    Spacer(minLength: 0)
                }.padding(12).frame(width: 188)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch section {
                        case .general: general
                        case .remux: RemuxDefaultsView(defaults: $model.configuration.remux)
                        case .hybrid: HybridDefaultsView(defaults: $model.configuration.hybrid)
                        case .export: ExportDefaultsView(defaults: $model.configuration.export)
                        case .storage: TemporarySettingsView(model: model, cleanTemp: cleanTemp, cleanAppData: cleanAppData)
                        case .analysis: analysis
                        case .check: CheckSettingsView(options: $model.configuration.check)
                        case .text: textSettings
                        case .subtitles: subtitleSettings
                        case .tools: ToolSettingsView(model: model)
                        case .watcher: WatcherSettingsView(options: $model.configuration.watcher, folder: $model.configuration.watcherFolder)
                        }
                    }.textFieldStyle(.roundedBorder).padding(20).frame(maxWidth: 1400, alignment: .leading).frame(maxWidth: .infinity, alignment: .topLeading)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(section) // Each section opens at its top.
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidBeginEditingNotification)) { event in
            guard let window = NSApp.keyWindow, let field = event.object as? NSTextField, field.window === window else { return }
            textEdit = (field, field.stringValue, false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidChangeNotification)) { event in
            guard let field = event.object as? NSTextField, let edit = textEdit, field === edit.field else { return }
            let changed = field.stringValue != edit.original
            if changed != edit.changed { textEdit?.changed = changed }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { event in
            if let field = event.object as? NSTextField, field === textEdit?.field { textEdit = nil }
        }
    }

    private var general: some View {
        SettingsLayout {
            SettingsCard(localized("External subtitles")) {
                SettingsToggle(localized("Copy external SRT beside output"), isOn: $model.configuration.copyExternalSRT)
                Text(localized("Applies to Remux and Hybrid. Selected subtitles are muxed either way."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Commentary")) {
                SettingsToggle(localized("Skip commentary audio"), isOn: $model.configuration.skipCommentary.audio)
                SettingsToggle(localized("Skip commentary subtitles"), isOn: $model.configuration.skipCommentary.subtitles)
                Text(localized("Applies to automatic selection in Remux, Export and Hybrid. You can still select these tracks manually."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Source folders")) {
                SettingsToggle(localized("Search subfolders by default"), isOn: $model.configuration.subfolders)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "arrow.down")
                        Text(verbatim: "/")
                        Image(systemName: "arrow.triangle.branch")
                    }.accessibilityHidden(true)
                    Text(localized("The Subfolders button in the window title bar sets the mode for the current session."))
                }.foregroundStyle(.secondary)
                SettingsToggle(localized("Auto-enable Subfolders for an empty list"), isOn: $model.configuration.searchSubfoldersIfEmpty)
                SettingsNumberField(localized("Folder search levels"), value: $model.configuration.folderSearchLevels, in: 1...Int.max)
                Text(localized("The selected folder counts as level 1. With auto-enable on, adding a folder to an empty list searches deeper if nothing matches at the top level and enables Subfolders when it finds a match."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Output")) {
                SettingsToggle(localized("Create title subfolder by default"), isOn: $model.configuration.createSubfolder,
                    help: localized("Creates a subfolder named after the movie title or episode, e.g. S01E01. Contains the output and copies of selected external SRT files."))
                SettingsToggle(localized("Keep movie year in filenames"), isOn: $model.configuration.keepYear,
                    help: localized("Names a movie and its subfolder “Movie (2024)” when the source name has a release year. The metadata title stays without it."))
                SettingsToggle(localized("Remember last output directory"), isOn: $model.configuration.rememberOutputDirectory)
                SettingsToggle(localized("Clear video track title"), isOn: $model.configuration.clearVideoTitle,
                    help: localized("Applies when Remux or Hybrid reads a source. Titles stay editable in Remux."))
                SettingsNumberField(localized("Sample length"), value: $model.configuration.sampleLength,
                    in: Configuration.sampleLengthRange, increment: 1, unit: "s",
                    help: localized("Starting length for manually enabled samples in Remux, Export, Hybrid, Info and RPU Compare. Changes apply at the next launch."))
            }
            SettingsCard(localized("Cleanup menu")) {
                SettingsToggle(localized("Show confirmations and results"), isOn: $model.configuration.confirmCleanup,
                    help: localized("When off, actions run immediately and show results in the status bar. Errors still open a dialog."))
            }
            SettingsCard(localized("Job log")) {
                SettingsToggle(localized("Start with log collapsed"), isOn: $model.configuration.logCollapsed)
                SettingsNumberField(localized("Starting log height"), value: $model.configuration.logHeight,
                    in: Configuration.logHeightRange, step: 10, unit: "pt",
                    help: localized("Height of the expanded log at launch."))
                SettingsToggle(localized("Pause Follow when scrolling up"), isOn: $model.configuration.pauseLogFollowOnScroll)
                SettingsToggle(localized("Resume Follow at the bottom"), isOn: $model.configuration.resumeLogFollowAtBottom,
                    help: localized("Resumes following after a scroll pause. Follow stays off when you turn it off with the button."))
                SettingsRow(title: localized("Tool output")) {
                    PopUpPicker(title: localized("Tool output"), selection: $model.configuration.ffmpegLogOutput, labels: { $0.title }, values: FFmpegLogOutput.allCases)
                }
                Text(localized("Compact shows progress and errors. Detailed also shows raw FFmpeg diagnostics, commands and cm_analyze frame updates. Full commands remain in job archives. Applies immediately.")).foregroundStyle(.secondary)
                Text(localized("Changes to log height and visibility in the main window last for the current session.")).foregroundStyle(.secondary)
            }
        }
    }
    private var analysis: some View {
        SettingsLayout {
            SettingsCard(localized("L5 — auto detection")) {
                SettingsNumberField(localized("Samples"), value: $model.configuration.l5SampleCount, in: L5DetectionSettings.sampleCountRange)
                SettingsToggle(localized("Detect HDR from source luminance"), isOn: $model.configuration.l5HDRLuminance)
                if model.configuration.l5HDRLuminance {
                    SettingsNumberField(localized("HDR black threshold"), value: $model.configuration.l5HDRThreshold, in: 0...9, step: 0.1,
                        help: localized("Measures source luminance before tone mapping, at full precision. 0–9 in 0.1 steps, normalized to the source black and white levels. Lower values retain fainter detail but can detect noise in black bars. Shadows and tone mapping affect the preview only."))
                }
                SettingsNumberField(localized("Black threshold"), value: $model.configuration.l5BlackThreshold, in: 0...9,
                    help: localized("RGB black threshold, 0–9. Lower values preserve darker image content but are more sensitive to noise in black bars. 0 treats only RGB 0,0,0 as black. Used for SDR and when HDR source-luminance detection is off. Shadows affects the preview only."))
                SettingsNumberField(localized("Pixel tolerance"), value: $model.configuration.l5PixelTolerance, in: 0...1, step: 0.1, unit: "%",
                    help: localized("Maximum percentage of pixels above the black threshold allowed in each row or column. Higher values tolerate more noise but may hide small image details. 0% allows none. Applies to L5 detection in every workspace."))
                SettingsNumberField(localized("Edge refinement"), value: $model.configuration.l5EdgeRefinement, in: L5DetectionSettings.edgeRefinementRange, unit: "px",
                    help: localized("Maximum extra inward correction at an already detected border. 0 disables refinement. Weak lines normally require two stable image lines; the sub-black option also allows a changing image. Applies to rows and columns; no additional video capture."))
                if model.configuration.l5EdgeRefinement > 0 {
                    SettingsNumberField(localized("Edge threshold"), value: $model.configuration.l5EdgeThreshold, in: L5DetectionSettings.edgeThresholdRange, unit: "%",
                        help: localized("Removed lines must have less than this percentage of the retained image signal above black. Normally, the first two retained lines may differ by at most this percentage of the brighter one. Higher values are more aggressive. Default: 10%."))
                }
                SettingsToggle(localized("Refine stable-image edges"), isOn: $model.configuration.l5StableRefinement,
                    help: localized("Remove weak border lines only when the following two image lines have similar average brightness. Uses the edge threshold for both comparisons. Default: on."))
                    .disabled(model.configuration.l5EdgeRefinement == 0)
                SettingsToggle(localized("Refine sub-black edges"), isOn: $model.configuration.l5SubBlackRefinement,
                    help: localized("Also remove lines whose average signal is below the black threshold when each is weaker than both following image lines by the edge threshold ratio. Those image lines need not have similar brightness. Up to 1 or 2 pixels, according to Edge refinement. Default: on."))
                    .disabled(model.configuration.l5EdgeRefinement == 0)
                SettingsToggle(localized("Protect bright details"), isOn: $model.configuration.l5ProtectBrightDetails,
                    help: localized("Blocks the sub-black exception when a candidate row or column contains enough adjacent pixels above the bright-detail level, even if its average is low. Stable-image refinement has priority and is unchanged. Does not change the initial black-bar scan. Default: on."))
                    .disabled(model.configuration.l5EdgeRefinement == 0)
                if model.configuration.l5ProtectBrightDetails {
                    Group {
                        SettingsNumberField(localized("Adjacent pixels"), value: $model.configuration.l5BrightRun, in: L5DetectionSettings.brightRunRange)
                        SettingsNumberField(localized("Bright-detail level"), value: $model.configuration.l5BrightThreshold, in: L5DetectionSettings.edgeThresholdRange, unit: "%",
                            help: localized("Percentage of the nominal signal range above black, before tone mapping for HDR source luminance, or RGB 0–255 otherwise. Not a percentage of nits. Lower levels and shorter runs protect fainter or smaller details. Defaults: 16 pixels, 5%."))
                    }.disabled(model.configuration.l5EdgeRefinement == 0)
                }
                Text(localized("Checks evenly spaced keyframes by time. Dark, repeated or conflicting samples need review. Changes apply to the next detection; captured frames are reused."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("L5 — preview")) {
                SettingsRow(title: localized("Initial view"),
                    help: localized("Starting view for new sources in Info and Inspect L5. Changes apply at the next launch.")) {
                    PopUpPicker(title: localized("Initial view"), selection: $model.configuration.l5Preview.initialView,
                        labels: { $0.title }, values: L5PreviewDefaults.InitialView.allCases)
                }
                SettingsRow(title: localized("Tone mapping"), help: localized("HDR-to-SDR mapping used by all L5 previews. SDR is unchanged. Source-luminance HDR detection is independent of this setting.") + "\n" + HDRToneMap.modesHelp) {
                    PopUpPicker(title: localized("Tone mapping"), selection: $model.configuration.l5ToneMap, labels: { $0.title }, values: HDRToneMap.allCases)
                }
                SettingsNumberField(localized("Full zoom"), value: $model.configuration.l5Preview.fullZoom, in: L5PreviewDefaults.fullZoomRange, step: 0.1)
                SettingsNumberField(localized("Corner zoom"), value: $model.configuration.l5Preview.cornerZoom, in: L5PreviewDefaults.cornerZoomRange, step: 0.1)
                SettingsNumberField(localized("Shadows"), value: $model.configuration.l5Preview.shadows, in: 0...100, step: 1)
                HStack(spacing: 8) {
                    Text(localized("Scroll zoom"))
                    InfoTip(text: localized("Hold any selected modifier while scrolling over the image to zoom. No selection disables scroll zoom. Full and single-corner previews zoom around the pointer; Corners preserves the visible center in each pane. Scrolling without a selected modifier pans."))
                    Spacer(minLength: 0)
                    ForEach(L5ZoomModifier.allCases, id: \.self) { modifier in
                        Toggle(modifier.symbol, isOn: Binding(
                            get: { model.configuration.l5Preview.zoomModifiers.contains(modifier) },
                            set: { enabled in
                                model.configuration.l5Preview.zoomModifiers.removeAll { $0 == modifier }
                                if enabled { model.configuration.l5Preview.zoomModifiers.append(modifier) }
                            }
                        )).toggleStyle(.checkbox).accessibilityLabel(modifier.title).help(modifier.title)
                    }
                }
                SettingsToggle(localized("Swap left/right click actions"), isOn: $model.configuration.l5Preview.swapBoundaryClicks)
                Text(localized("By default: left-click toggles shading; right-click hides both lines and shading. Either click restores hidden boundaries. Swap exchanges these actions. The Boundaries checkbox controls both lines and shading."))
                    .foregroundStyle(.secondary)
                SettingsToggle(localized("Remember preview adjustments per source"), isOn: $model.configuration.l5Preview.perSource)
                Text(localized("Starting values for each source. When per-source memory is off, adjustments are shared. Zoom stays separate for Full and other modes; Shadows is shared by all modes. Session adjustments are kept only in memory. Shadows: 0–100; 0 shows the original image."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Plots — trim edge frames")) {
                SettingsNumberField(localized("Trim"), value: $model.configuration.plotTrim, help: localized("Skip this many frames at both the start and end of plots. 0 keeps the full aligned range. Source RPU is unchanged."))
                    .accessibilityLabel(localized("Default plot trim"))
                Text(localized("Changes the plot range; does not modify source RPU.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("RPU Compare — normalization")) {
                SettingsNumberField(localized("Trim"), value: $model.configuration.comparisonTrim, help: localized("Remove this many frames from both ends of normalized RPU copies. Original RPU is unchanged."))
                    .accessibilityLabel(localized("Default RPU comparison trim"))
                Text(localized("Trims edge frames before checksum comparison.")).foregroundStyle(.secondary)
                Divider()
                SettingsRow(title: localized("Inject")) {
                    PopUpPicker(title: localized("Inject"), selection: $model.configuration.comparisonInjectPreset, labels: { $0.title }, values: RPUInjectPreset.allCases)
                }
                if model.configuration.comparisonInjectPreset == .custom {
                    TextField("1,2,3,8,9,10", text: $model.configuration.comparisonCustomInjectLevels)
                        .accessibilityLabel(localized("Default custom injection levels"))
                } else { SettingsToggle(localized("+ L4"), isOn: $model.configuration.comparisonInjectL4) }
                SettingsToggle(localized("Enable Inject for new donors by default"), isOn: $model.configuration.comparisonInjectDefault)
            }
            SettingsCard(localized("Auto shift")) {
                SettingsToggle(localized("Use 0 when no reliable match is found"), isOn: $model.configuration.comparisonAutoShiftFallback)
                Text(localized("Applies to Info/RPU comparisons. Missing or ambiguous cut matches may use shift 0 with a warning. Read and tool errors still stop the operation. Hybrid does not use this setting."))
                    .foregroundStyle(.secondary)
            }
        }
    }
    private var textSettings: some View {
        SettingsLayout {
            SettingsCard(localized("Text view — startup defaults")) {
                SettingsToggle(localized("Wrap text"), isOn: $model.configuration.wrapText)
                SettingsToggle(localized("Differences only"), isOn: $model.configuration.onlyDifferences)
                Text(localized("Defaults for the next launch. View toggles apply only to the current session.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Difference navigation")) {
                SettingsRow(title: localized("Next / previous change"),
                    help: localized("Block stops at each group of adjacent changes. Line stops at every changed line or subtitle cue.")) {
                    PopUpPicker(title: localized("Next / previous change"), selection: $model.configuration.diff.jumpByLine,
                        labels: { $0 ? localized("Line") : localized("Block") }, values: [false, true])
                }
            }
            SettingsCard(localized("Diff appearance")) {
                SettingsNumberField(localized("Font size"), value: $model.configuration.diff.fontSize, in: DiffAppearance.fontSizeRange, unit: "pt")
                SettingsToggle(localized("Text color"), isOn: $model.configuration.diff.colorText)
                SettingsToggle(localized("Highlight background"), isOn: $model.configuration.diff.background)
                SettingsToggle(localized("Bold"), isOn: $model.configuration.diff.bold)
                SettingsToggle(localized("Underline"), isOn: $model.configuration.diff.underline)
                SettingsToggle(localized("Italic"), isOn: $model.configuration.diff.italic)
                Text(localized("Changed-text styling updates immediately. Save settings to keep it after restart. Whole-line highlighting is unaffected.")).foregroundStyle(.secondary)
            }
        }
    }

    private var subtitleSettings: some View {
        SettingsLayout {
            SettingsCard(localized("Subtitle normalization")) {
                SettingsRow(title: localized("Ellipsis")) {
                    PopUpPicker(title: localized("Ellipsis"), selection: $model.configuration.subtitleNormalization.ellipsis, labels: { $0.title }, values: EllipsisStyle.allCases)
                }
                SettingsRow(title: localized("Italics")) {
                    PopUpPicker(title: localized("Italics"), selection: $model.configuration.subtitleNormalization.italics, labels: { $0.title }, values: SubtitleItalicsStyle.allCases)
                }
                Text(localized("Used in preview and export. Preserves partial italics, line breaks and dashes.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Subtitle comparison — startup defaults")) {
                SettingsToggle(localized("Ignore italics"), isOn: $model.configuration.subtitleComparison.ignoreItalics)
                SettingsToggle(localized("Ignore placement tags"), isOn: $model.configuration.subtitleComparison.ignorePosition)
                SettingsToggle(localized("Ignore hyphen and en dash differences"), isOn: $model.configuration.subtitleComparison.ignoreDashes)
                SettingsToggle(localized("Ignore ellipsis differences"), isOn: $model.configuration.subtitleComparison.ignoreEllipsis)
                Text(localized("Defaults for the next launch. View toggles apply only to the current session.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Subtitle timing")) {
                subtitleFPSRow(localized("Input FPS"), selection: $model.configuration.subtitleInputFPS,
                    help: localized("Starting frame rate for SRT and TXT files added in the next session."))
                subtitleFPSRow(localized("Target FPS"), selection: $model.configuration.subtitleTargetFPS,
                    help: localized("Sets the initial target frame rate when the app launches."))
                SettingsToggle(localized("Move saved offsets with target shift"), isOn: $model.configuration.subtitleOffsetsFollowShift)
                Text(localized("Applies to saved reference offsets for that target, including an explicit zero. Empty offsets stay empty.")).foregroundStyle(.secondary)
            }
        }
    }
    private func subtitleFPSRow(_ title: String, selection: Binding<String>, help: String) -> some View {
        let fps = selection.wrappedValue
        let presets = SubtitleFPSField.presets
        return SettingsRow(title: title, help: help, width: 112) {
            PopUpPicker(title: title, selection: selection, labels: { $0 },
                values: presets.contains(fps) ? presets : presets + [fps])
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.settingsError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack(spacing: 12) {
                Button(localized("Open config file")) { model.openConfig() }
                Button(localized("Reload settings")) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    Task { await model.reloadSettings() }
                }.steadyDisabled(model.checkingTools)
                Text(Configuration.defaultURL.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(Configuration.defaultURL.path).textSelection(.enabled)
                Spacer(minLength: 0)
                InfoTip(text: localized("Save settings to keep changes after restart. Default rules, ranges, text wrapping, the differences filter and log visibility apply at startup. Diff styling and Check rules also update immediately."))
                Button(localized("Save settings")) { saveSettings() }.buttonStyle(.hoverProminent)
                    .disabled(model.checkingTools || !model.hasUnsavedSettings && textEdit?.changed != true)
            }
        }.font(.callout).padding(16)
    }
    private func saveSettings() {
        guard NSApp.keyWindow?.makeFirstResponder(nil) != false else { return }
        Task {
            if model.hasUnsavedSettings { await model.saveSettings() }
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}
