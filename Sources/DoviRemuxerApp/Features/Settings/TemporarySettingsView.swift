import SwiftUI
import DoviRemuxerCore

struct TemporarySettingsView: View {
    private struct DirectoryRequest: Equatable {
        let path: String
        let defaults: [String]
        let revision: Int
    }
    @Bindable var model: RemuxModel
    let cleanTemp: (URL) -> Void
    var cleanAppData: () -> Void = {}
    @State private var activeDirectory: URL?
    @State private var checkingDirectory = true
    @State private var revision = 0
    private var activePath: String {
        if checkingDirectory { return localized("Checking…") }
        return activeDirectory?.path ?? localized("No directory available")
    }

    var body: some View {
        let request = DirectoryRequest(path: model.directories.working.path, defaults: model.directories.workingDefaults, revision: revision)
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(localized("Directory sharing")) { sharing }
            SettingsCard(localized("Working directory")) { directories }
            SettingsCard(localized("App data")) { appData }
            SettingsLayout {
                SettingsCard(localized("Intermediate RPU")) { rpu }
                SettingsCard(localized("Working files")) { workingFiles }
            }
        }.task(id: request) {
            activeDirectory = nil; checkingDirectory = true
            let directory = await selectedTempDirectory(request.path, defaults: request.defaults)
            guard !Task.isCancelled else { return }
            activeDirectory = directory
            checkingDirectory = false
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in refreshDirectory() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refreshDirectory() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshDirectory() }
    }
    private func refreshDirectory() {
        activeDirectory = nil; checkingDirectory = true; revision += 1
    }
    private var directories: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized("Default working directories — first available and writable")).font(.caption).foregroundStyle(.secondary)
            Text(localized("Working files can take up hundreds of GB. Choose a drive with enough free space."))
                .font(.caption).foregroundStyle(.secondary)
            locations($model.configuration.tempDirectories, placeholder: localized("Working directory path"), allowEmpty: true)
            HStack {
                Text(localized("Active: \(activePath)"))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).help(activePath)
                Spacer()
                if !checkingDirectory && activeDirectory == nil && (!model.directories.working.path.isEmpty || !model.directories.workingDefaults.isEmpty) {
                    Button(localized("Retry"), action: refreshDirectory)
                }
                Button(model.cleaningTemp ? localized("Cleaning…") : localized("Clean working files")) {
                    if let activeDirectory { cleanTemp(activeDirectory) }
                    refreshDirectory()
                }.disabled(model.cleaningTemp || activeDirectory == nil)
            }
            SettingsToggle(localized("Clean working files when quitting"), isOn: $model.configuration.cleanTempOnExit,
                help: localized("Removes application-owned files from the shared session Working directory, including ProRes/MOV checkpoints. App data is cleaned separately. Files stored beside the source or in the output directory remain unchanged."))
            if let status = model.tempCleanupStatus { Text(status).font(.caption).textSelection(.enabled) }
        }
    }
    private var sharing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized("Default shared base directory")).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            HStack {
                TextField(localized("Beside each source"), text: $model.configuration.storage.outputDirectory)
                    .accessibilityLabel(localized("Default shared base directory"))
                Button { chooseDirectory { model.configuration.storage.outputDirectory = $0 } } label: { Image(systemName: "folder") }.buttonStyle(.plain).iconHover()
                    .accessibilityLabel(localized("Choose default shared base directory"))
            }
            sharingRow(localized("Remux"), settings: $model.configuration.storage.remux)
            sharingRow(localized("Export"), settings: $model.configuration.storage.export)
            sharingRow(localized("Hybrid"), settings: $model.configuration.storage.hybrid)
            sharingRow(localized("Info / Compare"), settings: $model.configuration.storage.info)
            Text(localized("Checked fields share session paths. Detaching a field keeps its current folder. Directory defaults and App data locations apply at the next launch; queued jobs keep their captured paths."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func sharingRow(_ title: String, settings: Binding<DirectorySharing>) -> some View {
        let output = localized("Shared Output"), working = localized("Shared Working")
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Toggle(output, isOn: settings.output).frame(width: 160, alignment: .leading)
                    .accessibilityLabel(localized("\(title), \(output)"))
                Toggle(working, isOn: settings.working).frame(width: 160, alignment: .leading)
                    .accessibilityLabel(localized("\(title), \(working)"))
            }
            if !settings.wrappedValue.output || !settings.wrappedValue.working {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    if !settings.wrappedValue.output {
                        GridRow {
                            Text(localized("Default output directory")).font(.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextField(localized("Beside each source"), text: settings.outputDirectory)
                                .accessibilityLabel(localized("\(title), default output directory"))
                                .accessibilityHint(localized("Leave blank to save beside the source."))
                        }
                    }
                    if !settings.wrappedValue.working {
                        GridRow {
                            Text(localized("Default working directory")).font(.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextField(localized("Shared default"), text: settings.workingDirectory)
                                .accessibilityLabel(localized("\(title), default working directory"))
                                .accessibilityHint(localized("Leave blank to use the shared default."))
                        }
                    }
                }
            }
        }
    }
    private var appData: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized("Small metadata and recovery records only. First available and writable location wins at launch."))
                .font(.caption).foregroundStyle(.secondary)
            locations($model.configuration.storage.appDataDirectories, placeholder: localized("App data directory"))
            HStack {
                Text(localized("Active: \(AppDataStorage.root.path)")).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).help(AppDataStorage.root.path)
                Spacer()
                Button(model.cleaningAppData ? localized("Cleaning…") : localized("Clean App data"), action: cleanAppData).disabled(model.cleaningAppData)
            }
            SettingsToggle(localized("At startup, clean App data unused for 7 days"), isOn: $model.configuration.storage.cleanAppDataOnStartup)
            SettingsToggle(localized("Include recovery records"), isOn: $model.configuration.storage.includeRecoveryRecords,
                help: localized("Includes checkpoint records and remembered Custom locations in automatic and manual App data cleanup. Removing them may prevent resuming stages or finding custom intermediates. Working files are not deleted. Active and queued jobs are protected."))
            if let status = model.appDataCleanupStatus { Text(status).font(.caption).textSelection(.enabled) }
        }
    }
    private func locations(_ paths: Binding<[String]>, placeholder: String, allowEmpty: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(paths.wrappedValue.indices), id: \.self) { index in
                HStack(spacing: 6) {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary).frame(width: 20)
                    TextField(placeholder, text: Binding(get: {
                        paths.wrappedValue.indices.contains(index) ? paths.wrappedValue[index] : ""
                    }, set: { value in
                        if paths.wrappedValue.indices.contains(index) { paths.wrappedValue[index] = value }
                    }))
                    Button { chooseDirectory { paths.wrappedValue[index] = $0 } } label: { Image(systemName: "folder") }.buttonStyle(.plain).iconHover().help(localized("Choose directory"))
                        .accessibilityLabel(localized("Choose directory"))
                    Button { paths.wrappedValue.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up").frame(width: 14, height: 14) }.frame(width: 28, height: 24).disabled(index == 0).help(localized("Higher priority"))
                        .accessibilityLabel(localized("Higher priority"))
                    Button { paths.wrappedValue.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down").frame(width: 14, height: 14) }.frame(width: 28, height: 24).disabled(index + 1 == paths.wrappedValue.count).help(localized("Lower priority"))
                        .accessibilityLabel(localized("Lower priority"))
                    Button { paths.wrappedValue.remove(at: index) } label: { Image(systemName: "minus").frame(width: 14, height: 14) }.frame(width: 28, height: 24).disabled(!allowEmpty && paths.wrappedValue.count == 1).help(localized("Remove location"))
                        .accessibilityLabel(localized("Remove location"))
                }
            }
            Button(localized("Add location"), systemImage: "plus") { paths.wrappedValue.append("") }
        }
    }
    private var rpu: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsRow(title: localized("Full intermediate RPU")) {
                PopUpPicker(title: localized("Full intermediate RPU"), selection: $model.configuration.rpuLocation,
                    labels: { $0.title }, values: [.temp, .source, .output])
            }
            VStack(alignment: .leading, spacing: 8) {
                SettingsToggle(localized("Look for Original RPU in the output directory"), isOn: $model.configuration.findRPUInOutput)
                SettingsToggle(localized("Look for Original RPU beside the source"), isOn: $model.configuration.findRPUAtSource)
            }
            Text(localized("Searches enabled locations in this order: output directory → source directory → active temp. Looks for <full input filename>.Original.bin (e.g. Movie.mkv.Original.bin). Samples stay in temp."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var workingFiles: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(WorkingFileKind.allCases, id: \.self) { kind in
                SettingsRow(title: kind.title) {
                    PopUpPicker(title: kind.title, selection: $model.configuration.workingFiles[kind].location,
                        labels: { $0 == .output ? localized("Output") : $0.title },
                        values: [.temp, .source, .output], selectedLabel: { $0 == .source ? localized("Source") : $0.title })
                        .frame(height: 24)
                }
            }
            Text(localized("Default directories for intermediate files. Each operation can override them, including Custom. ProRes and RPU are kept; owned large intermediates are removed after their last successful use."))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            SettingsRow(title: localized("Generate XML")) {
                PopUpPicker(title: localized("Generate XML"), selection: $model.configuration.generateXMLInOutput,
                            labels: { $0 ? localized("Output") : localized("Working files") }, values: [false, true])
                    .frame(height: 24)
            }
            Text(localized("Output saves the XML used to generate the RPU beside the result. Analysis checkpoints stay in working files."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func chooseDirectory(_ apply: (String) -> Void) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { apply(url.path) }
    }
}

@concurrent private func selectedTempDirectory(_ path: String, defaults: [String]) async -> URL? {
    try? TemporaryStorage.resolve(path, defaults: defaults)
}
