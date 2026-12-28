import AppKit
import SwiftUI
import DoviRemuxerCore

struct WatcherView: View {
    @Bindable var watcher: WatcherModel
    @Bindable var context: RemuxModel
    @State private var showsSettings = false
    @State private var settingsDraft = WatcherOptions()
    @State private var reportFile: WatchedFile?
    private let toolbarLabelHeight: CGFloat = 17

    var body: some View {
        let files = watcher.visibleFiles
        let scope = watcher.scanLevels(context.session) > 1
            ? localized("New videos in this folder and its subfolders will appear here.")
            : localized("New videos in this folder will appear here.")
        VStack(alignment: .leading, spacing: 10) {
            controls(files)
            Divider()
            if files.isEmpty, watcher.hasHiddenFiles {
                AnalysisPlaceholder(title: localized("No visible Watcher results"), symbol: "eye",
                                    detail: localized("Use the trash menu to restore hidden files."),
                                    busy: watcher.running)
            } else if files.isEmpty {
                AnalysisPlaceholder(title: watcher.running ? localized("Watching for videos…") : localized("Watch downloading videos"), symbol: "eye",
                                    detail: watcher.running ? scope : localized("Choose a folder and start watching. A failure for one file does not stop the others."),
                                    busy: watcher.running, actionTitle: watcher.folderPath.isEmpty ? localized("Choose folder…") : localized("Start"), action: {
                    if watcher.folderPath.isEmpty { watcher.chooseFolder() }
                    else { watcher.start(context) }
                }, actionDisabled: !watcher.folderPath.isEmpty && context.tools == nil)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(files) { file in row(file) }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding(16).textFieldStyle(.roundedBorder)
        .dropDestination(for: URL.self) { urls, _ in watcher.acceptDrop(urls) }
        .sheet(item: $reportFile) { file in
            WatcherReportView(file: file, context: context)
        }
    }

    private func controls(_ files: [WatchedFile]) -> some View {
        HStack(spacing: 8) {
            Button { watcher.chooseFolder() } label: {
                toolbarIcon("folder")
            }
            .accessibilityLabel(localized("Choose watched folder"))
            .help(localized("Choose watched folder"))
            .disabled(watcher.running)
            TextField(localized("Watched folder"), text: $watcher.folderPath)
                .accessibilityLabel(localized("Watched folder"))
                .disabled(watcher.running)
            InfoTip(text: localized("Results describe the sample from the start of the video. Mixed samples within the CM 4.0 threshold show CM 2.9. While watching, changed files retry failed or incomplete samples."))
            Button {
                if !showsSettings { settingsDraft = watcher.options }
                showsSettings.toggle()
            } label: {
                toolbarIcon("slider.horizontal.3")
            }
            .accessibilityLabel(localized("Watcher settings"))
            .help(localized("Watcher settings"))
            .popover(isPresented: $showsSettings, arrowEdge: .bottom) { quickSettings }
            hideControls(canHideReady: files.contains(where: \.isReady), canHideAll: files.contains(where: \.hasOutcome))
            Button { watcher.refresh() } label: {
                Label(localized("Refresh"), systemImage: "arrow.clockwise").frame(height: toolbarLabelHeight)
            }
            .help(localized("Recheck visible files on the next scan, including unchanged files."))
            .disabled(!files.contains { $0.hasOutcome || $0.active })
            Button {
                if watcher.running { watcher.stop() } else { watcher.start(context) }
            } label: {
                Label(watcher.running ? localized("Stop") : localized("Start"),
                      systemImage: watcher.running ? "stop.fill" : "play.fill")
                    .frame(minWidth: 52)
                    .frame(height: toolbarLabelHeight)
            }
            .buttonStyle(watcher.running ? .hoverBordered : .hoverProminent)
            .disabled(!watcher.running && context.waitingForTools)
        }
        .buttonStyle(.hoverBordered)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func toolbarIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 18, height: toolbarLabelHeight)
    }

    private func hideControls(canHideReady: Bool, canHideAll: Bool) -> some View {
        ControlGroup {
            Button { watcher.hideReady() } label: { toolbarIcon("trash") }
                .accessibilityLabel(localized("Hide ready"))
                .help(localized("Hide ready results"))
                .disabled(!canHideReady)
            Menu {
                Button(localized("Hide ready")) { watcher.hideReady() }.disabled(!canHideReady)
                Button(localized("Hide all results")) { watcher.hideAll() }.disabled(!canHideAll)
                Divider()
                Button(localized("Restore all")) { watcher.restoreAll() }.disabled(!watcher.hasHiddenFiles)
                Button(localized("Restore last")) { watcher.restoreLast() }.disabled(!watcher.hasHiddenFiles)
            } label: {
                Image(systemName: "chevron.down").font(.caption).frame(height: toolbarLabelHeight)
            }
            .menuIndicator(.hidden)
            .accessibilityLabel(localized("Hide and restore results"))
            .help(localized("Hide and restore results"))
        }
        .fixedSize()
        // The native ControlGroup is 24 pt high. Its top edge is 1 pt below the other buttons.
        .scaleEffect(y: 25.0 / 24.0, anchor: .bottom)
        .disabled(!canHideAll && !watcher.hasHiddenFiles)
    }

    private var quickSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if watcher.running { Text(localized("Stop Watcher to change these settings.")).foregroundStyle(.secondary) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                number(localized("Scan interval (s)"), value: $settingsDraft.interval)
                number(localized("Sample (s)"), value: $settingsDraft.sample)
                number(localized("Timeout (s)"), value: $settingsDraft.timeout)
                number(localized("Time limit (min)"), value: $settingsDraft.minutes)
                GridRow {
                    Text(localized("CM 4.0 threshold"))
                    TextField(localized("CM 4.0 threshold"), value: $settingsDraft.cm40Threshold, format: .number)
                        .accessibilityLabel(localized("CM 4.0 threshold")).frame(width: 72)
                }
            }
            Toggle(localized("Always include subfolders"), isOn: $settingsDraft.alwaysIncludeSubfolders)
                .toggleStyle(.checkbox)
                .help(localized("Include subfolders up to the folder search limit, regardless of the Subfolders switch in the window title bar."))
            HStack(spacing: 8) {
                Button {
                    finishQuickSettings(saveDefaults: true)
                } label: {
                    Text(localized("Save as defaults")).frame(height: toolbarLabelHeight)
                }
                Button {
                    finishQuickSettings(saveDefaults: false)
                } label: {
                    toolbarIcon("checkmark")
                }
                .accessibilityLabel(localized("Apply for this session"))
                .help(localized("Apply for this session"))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.callout).textFieldStyle(.roundedBorder).padding(14).disabled(watcher.running)
    }

    private func finishQuickSettings(saveDefaults: Bool) {
        guard NSApp.keyWindow?.makeFirstResponder(nil) != false else { return }
        watcher.applySettings(settingsDraft, savingDefaultsIn: saveDefaults ? context : nil)
        if watcher.error == nil { showsSettings = false }
    }

    private func number(_ label: String, value: Binding<Double>) -> some View {
        GridRow {
            Text(label)
            TextField(label, value: value, format: .number).accessibilityLabel(label).frame(width: 72)
        }
    }

    private func row(_ file: WatchedFile) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(file.url.lastPathComponent).font(.headline)
                Text(file.url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            profile(file).frame(width: 100)
            cmVersion(file.result?.cm).frame(width: 90)
            status(file).frame(width: 125)
            HStack(spacing: 6) {
                if file.canRetry {
                    rowButton(localized("Refresh sample"), symbol: "arrow.clockwise") { watcher.refresh(file.id) }
                } else {
                    rowButton(localized("Show sample report"), symbol: "info.circle",
                              disabled: !file.isReady || context.tools == nil) { reportFile = file }
                }
                rowButton(localized("Hide result"), symbol: "trash",
                          disabled: file.active) { watcher.hide(file.id) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func rowButton(_ title: String, symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { toolbarIcon(symbol) }
            .buttonStyle(.hoverBordered)
            .accessibilityLabel(title).help(title).disabled(disabled)
    }

    @ViewBuilder private func profile(_ file: WatchedFile) -> some View {
        if let result = file.result, result.summary == nil, result.videoFrames > 0 {
            Text(file.profileLabel).help(localized("No RPU found in the sample from the start of the video."))
        } else {
            Text(file.profileLabel)
        }
    }

    @ViewBuilder private func cmVersion(_ counts: CMStatistics?) -> some View {
        if let counts {
            let threshold = watcher.options.cm40Threshold
            let mixed = counts.cm29 > 0 && counts.cm40 > 0
            let label = Text(counts.label(threshold: threshold)).fontWeight(.semibold)
            if mixed {
                let detail = counts.cm40 <= threshold
                    ? counts.details + "\n" + localized("Reported as CM 2.9 within the threshold of \(threshold) CM 4.0 frames.")
                    : counts.details
                label.foregroundStyle(.orange).fastHelp(detail, width: 250)
            } else {
                label.help(counts.details)
            }
        } else {
            Text(verbatim: "—")
        }
    }

    @ViewBuilder private func status(_ file: WatchedFile) -> some View {
        let label = Text(file.status).font(.caption)
        if file.active {
            label.foregroundStyle(Color.accentColor)
        } else if let error = file.error {
            label.foregroundStyle(.red)
                .fastHelp(error + "\n" + localized("While watching, retries automatically after the file changes."))
        } else if let result = file.result, !result.complete, let counts = result.cm {
            let detail = result.sampleLengthReached
                ? localized("RPU covers \(counts.frames) of \(result.videoFrames) sampled video frames.")
                : localized("The video ends before the requested sample length.")
            label.foregroundStyle(.orange)
                .fastHelp(detail, width: 250)
        } else if file.isReady {
            label.foregroundStyle(.secondary)
        } else {
            label.foregroundStyle(.tertiary)
        }
    }
}
