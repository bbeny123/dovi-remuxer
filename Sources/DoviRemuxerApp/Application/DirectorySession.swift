import Foundation
import Observation
import DoviRemuxerCore

@MainActor @Observable final class DirectoryValue {
    var path: String
    init(_ path: String) { self.path = path }
}

@MainActor @Observable final class OutputSubfolder {
    var enabled: Bool
    init(_ enabled: Bool) { self.enabled = enabled }
}

/// Shared values are references, so editing one tab never copies paths through other models.
@MainActor @Observable final class WorkspaceDirectories {
    private let sharedOutput: DirectoryValue
    private let sharedWorking: DirectoryValue
    private let subfolder: OutputSubfolder
    private var localOutput: String
    private var localWorking = ""
    private let localWorkingDefault: String
    private let sharedWorkingDefaults: [String]
    private(set) var sharing: DirectorySharing
    private let rememberedKey: String
    init(output: DirectoryValue, working: DirectoryValue, subfolder: OutputSubfolder, sharing: DirectorySharing, defaults: [String], workspace: String, rememberOutput: Bool) {
        sharedOutput = output; sharedWorking = working; self.sharing = sharing; sharedWorkingDefaults = defaults
        self.subfolder = subfolder
        rememberedKey = "lastOutputBase." + workspace
        localOutput = rememberOutput ? UserDefaults.standard.string(forKey: rememberedKey) ?? sharing.outputDirectory : sharing.outputDirectory
        localWorkingDefault = sharing.workingDirectory
    }
    var outputPath: String {
        get { sharing.output ? sharedOutput.path : localOutput }
        set { if sharing.output { sharedOutput.path = newValue } else { localOutput = newValue } }
    }
    var workingPath: String {
        get { sharing.working ? sharedWorking.path : localWorking }
        set { if sharing.working { sharedWorking.path = newValue } else { localWorking = newValue } }
    }
    var workingDefaults: [String] {
        sharing.working || localWorkingDefault.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? sharedWorkingDefaults : [localWorkingDefault]
    }
    var createSubfolder: Bool { get { subfolder.enabled } set { subfolder.enabled = newValue } }
    var outputDirectory: URL? {
        outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath, isDirectory: true)
    }
    var workingDirectory: URL { get throws { try TemporaryStorage.resolve(workingPath, defaults: workingDefaults) } }
    func rememberOutput() {
        UserDefaults.standard.set(outputPath, forKey: sharing.output ? "lastOutputBase" : rememberedKey)
    }
    func apply(_ value: DirectorySharing) {
        guard sharing != value else { return }
        if sharing.output && !value.output { localOutput = outputPath }
        if sharing.working && !value.working {
            localWorking = workingPath
            if localWorking.isEmpty, !localWorkingDefault.isEmpty, let current = try? workingDirectory {
                localWorking = current.path
            }
        }
        sharing = value
    }
}

@MainActor @Observable final class DirectorySession {
    let output: DirectoryValue
    let working: DirectoryValue
    let remux: WorkspaceDirectories
    let export: WorkspaceDirectories
    let hybrid: WorkspaceDirectories
    let info: WorkspaceDirectories
    let workingDefaults: [String]
    var workingDirectory: URL { get throws { try TemporaryStorage.resolve(working.path, defaults: workingDefaults) } }
    init(configuration: Configuration) {
        let output = DirectoryValue(configuration.rememberOutputDirectory ? UserDefaults.standard.string(forKey: "lastOutputBase") ?? configuration.storage.outputDirectory : configuration.storage.outputDirectory)
        let working = DirectoryValue("")
        let subfolder = OutputSubfolder(configuration.createSubfolder)
        self.output = output; self.working = working
        workingDefaults = configuration.tempDirectories
        remux = WorkspaceDirectories(output: output, working: working, subfolder: subfolder, sharing: configuration.storage.remux, defaults: configuration.tempDirectories, workspace: "remux", rememberOutput: configuration.rememberOutputDirectory)
        export = WorkspaceDirectories(output: output, working: working, subfolder: subfolder, sharing: configuration.storage.export, defaults: configuration.tempDirectories, workspace: "export", rememberOutput: configuration.rememberOutputDirectory)
        hybrid = WorkspaceDirectories(output: output, working: working, subfolder: subfolder, sharing: configuration.storage.hybrid, defaults: configuration.tempDirectories, workspace: "hybrid", rememberOutput: configuration.rememberOutputDirectory)
        info = WorkspaceDirectories(output: output, working: working, subfolder: subfolder, sharing: configuration.storage.info, defaults: configuration.tempDirectories, workspace: "info", rememberOutput: configuration.rememberOutputDirectory)
    }
    func applySharing(_ settings: StoragePreferences) {
        remux.apply(settings.remux); export.apply(settings.export); hybrid.apply(settings.hybrid); info.apply(settings.info)
    }
}
