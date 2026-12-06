import SwiftUI
import DoviRemuxerCore

struct ToolSettingsView: View {
    @Bindable var model: RemuxModel
    @State private var automaticPaths: [String: URL]?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(localized("Leave paths blank for automatic discovery. Save or reload settings to apply detected paths.")).foregroundStyle(.secondary)
            SettingsCard(localized("Required tools")) {
                Text(localized("FFmpeg and ffprobe 9.1 or later are required.")).foregroundStyle(.secondary)
                ForEach(Tools.requiredNames, id: \.self) { path($0) }
            }
            SettingsCard(localized("Optional tools")) {
                Text(localized("mkvpropedit adds the application name to MKV metadata in place. If unavailable, this step is skipped.")).foregroundStyle(.secondary)
                ForEach(Tools.optionalNames, id: \.self) { path($0) }
            }
            SettingsCard(localized("FEL reconstruction")) {
                Text(localized("Used only when reconstructing DV7 FEL. vspipe requires VapourSynth; FFMS2 and FELBaker are plugin libraries.")).foregroundStyle(.secondary)
                ForEach(GenerateDependencies.felRequirements, id: \.name) { tool in
                    path(tool.name, library: tool.executable ? nil : tool.filename)
                }
            }
        }.textFieldStyle(.roundedBorder)
            .task(id: model.toolDiscoveryRevision) {
                let paths = await Task.detached(priority: .utility) {
                    let commands = (Tools.requiredNames + Tools.optionalNames).map { (name: $0, filename: $0, executable: true) }
                    return Dictionary(uniqueKeysWithValues: (commands + GenerateDependencies.felRequirements).compactMap { tool in
                        Tools.locate(tool.filename, executable: tool.executable).map { (tool.name, $0) }
                    })
                }.value
                if !Task.isCancelled { automaticPaths = paths }
            }
    }
    private func path(_ name: String, library: String? = nil) -> some View {
        let missing = library.map { localized("Auto: \($0) not found") } ?? localized("Auto: Not found")
        let placeholder = automaticPaths.map { $0[name]?.path ?? missing } ?? localized("Checking…")
        return HStack(spacing: 8) {
            Text(name).font(.callout.weight(.medium)).frame(width: 100, alignment: .leading)
            TextField(placeholder, text: Binding(get: { model.configuration.tools[name] ?? "" }, set: {
                model.configuration.tools[name] = $0.isEmpty ? nil : $0
            })).accessibilityLabel(localized("Path to \(name)"))
            HStack(spacing: 0) {
                Button {
                    let panel = NSOpenPanel(); panel.message = name; panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url { model.configuration.tools[name] = url.path }
                } label: { Image(systemName: "folder").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).iconHover().accessibilityLabel(localized("Choose \(name)"))
                Button { model.configuration.tools.removeValue(forKey: name) } label: { Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).iconHover().disabled(model.configuration.tools[name] == nil).help(localized("Use automatic discovery"))
                    .accessibilityLabel(localized("Reset \(name) path"))
            }
        }
    }
}

struct WatcherSettingsView: View {
    @Binding var options: WatcherOptions
    @Binding var folder: String
    var body: some View {
        SettingsLayout {
            SettingsCard(localized("Watcher defaults")) {
                DirectoryPathField(title: localized("Default folder"), path: $folder, allocations: [], emptyDirectories: [],
                    choose: chooseFolder, placeholder: localized("Choose a folder"))
                Text(localized("The folder is filled in at launch. Click Start in Watcher to begin scanning.")).foregroundStyle(.secondary)
                SettingsToggle(localized("Always include subfolders"), isOn: $options.alwaysIncludeSubfolders,
                    help: localized("Include subfolders up to the folder search limit, regardless of the Subfolders switch in the window title bar."))
                SettingsNumberField(localized("Scan interval"), value: $options.interval, in: 0.05...3600, increment: 0.1, unit: "s")
                SettingsNumberField(localized("Sample"), value: $options.sample, in: 0.01...30, increment: 0.1, unit: "s")
                SettingsNumberField(localized("Timeout"), value: $options.timeout, in: 0.05...300, increment: 1, unit: "s")
                SettingsNumberField(localized("Time limit"), value: $options.minutes, in: 0.001...1440, increment: 1, unit: "min")
                SettingsNumberField(localized("CM 4.0 threshold"), value: $options.cm40Threshold,
                    help: localized("In a mixed sample, this many CM 4.0 frames are allowed before reporting Mixed. Pure CM 4.0 samples remain CM 4.0. Zero disables the tolerance."))
                Text(localized("Defaults apply at launch. The Watcher tab can override them for the current session.")).foregroundStyle(.secondary)
            }
        }.textFieldStyle(.roundedBorder)
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if !folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath) }
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}
