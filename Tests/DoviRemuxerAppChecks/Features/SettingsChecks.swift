import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSettingsFailures(context configured: RemuxModel, root: URL) async throws {
        let context = modelCopy(configured), watcher = WatcherModel(configuration: configured.configuration)
        let file = root.appendingPathComponent("settings-failures.json")
        context.configuration.watcherFolder = root.path
        try context.configuration.save(to: file)
        let saved = try Data(contentsOf: file), paths = context.tools?.paths
        let restoreConfiguration = useConfiguration(file)
        defer { restoreConfiguration() }
        let initial = watcher.options
        let stamp = try FileStamp(root.appendingPathComponent("A.2024.mkv"))
        watcher.files = [WatchedFile(stamp: stamp, attempted: stamp, error: "Previous sample failed")]
        var draft = initial
        draft.sample = 0
        watcher.applySettings(draft, savingDefaultsIn: context)
        try expect(try watcher.error != nil && watcher.options == initial && context.configuration.watcher == initial
                   && watcher.files.first?.attempted == stamp && context.tools?.paths == paths && Data(contentsOf: file) == saved,
                   "Invalid Watcher drafts preserve the current options, sample results, usable tools and saved settings")
        draft.sample = initial.sample; draft.interval += 1
        watcher.applySettings(draft)
        try expect(watcher.files[0].attempted == stamp && !watcher.files[0].needsProbe,
                   "Unrelated Watcher timing changes preserve the sample attempt")
        draft.sample = initial.sample + 0.5
        watcher.applySettings(draft)
        try expect(try watcher.error == nil && watcher.options == draft && watcher.files[0].attempted == nil
                   && watcher.files[0].error == nil && watcher.files[0].needsProbe
                   && context.configuration.watcher == initial && Data(contentsOf: file) == saved,
                   "Applying a valid draft updates only the current Watcher and invalidates results for the changed sample")
        context.configuration.rememberOutputDirectory.toggle()
        context.configuration.watcherFolder = "/session/watcher"
        watcher.applySettings(draft, savingDefaultsIn: context)
        let defaults = try Configuration.load()
        try expect(watcher.error == nil && context.tools?.paths == paths && watcher.status == "Settings saved"
                   && defaults.watcher == draft && context.configuration.watcher == draft
                   && defaults.watcherFolder == root.path && context.configuration.watcherFolder == "/session/watcher"
                   && defaults.rememberOutputDirectory != context.configuration.rememberOutputDirectory,
                   "Save as defaults persists Watcher settings and leaves other session edits unsaved")
        setenv("DOVI_REMUXER_CONFIG", root.path, 1)
        var other = draft
        other.sample += 0.5
        watcher.applySettings(other, savingDefaultsIn: context)
        try expect(watcher.error != nil && watcher.options == draft && context.configuration.watcher == draft && context.tools?.paths == paths,
                   "Watcher persistence failures leave the active settings and usable tools intact")
        setenv("DOVI_REMUXER_CONFIG", file.path, 1)
        try "{invalid".write(to: file, atomically: true, encoding: .utf8)
        let failedStartup = RemuxModel()
        try expect(!failedStartup.waitingForTools, "Unreadable settings are reported at launch instead of waiting for tools")
        try expect(failedStartup.settingsError != nil && failedStartup.tools == nil, "Malformed startup settings remain visible and disable tools")
        failedStartup.cleanAppData(queue: JobQueue(), startup: true)
        try expect(!failedStartup.cleaningAppData, "Unread settings must not start the automatic App data cleanup")
        let remuxError = "Previous Remux operation failed"
        context.error = remuxError
        await context.reloadSettings()
        let reloadError = context.settingsError
        try expect(reloadError != nil && reloadError != remuxError && context.error == remuxError && context.tools?.paths == paths,
                   "A failed reload retains the currently loaded tools and shows its error in Settings")
        context.error = nil
        context.configuration.rememberOutputDirectory.toggle()
        try expect(context.settingsError == reloadError && context.hasUnsavedSettings,
                   "Dismissing a Remux error and editing the draft leave the Settings recovery message visible")
        let unreadable = try Data(contentsOf: file), backup = file.appendingPathExtension("bak")
        await context.saveSettings()
        try expect(try Data(contentsOf: backup) == unreadable && Configuration.load() == context.configuration && context.settingsNotice?.contains("config.json.bak") == true,
                   "Saving over unreadable settings keeps the user's file as a backup")
        try FileManager.default.removeItem(at: backup)
        try saved.write(to: file)
        await context.reloadSettings()
        try expect(context.settingsError == nil && !context.hasUnsavedSettings && context.tools?.paths == paths,
                   "Reloading a corrected file clears the Settings error")
        context.error = remuxError
        try expect(context.settingsError == nil, "Settings does not show a Remux error")
        await context.saveSettings()
        try expect(context.error == remuxError && context.settingsNotice == "Settings saved", "Saving settings keeps the Remux error")
        context.error = nil

        try "{invalid".write(to: file, atomically: true, encoding: .utf8)
        await context.reloadSettings()
        watcher.applySettings(other, savingDefaultsIn: context)
        try expect(watcher.error != nil && context.settingsError == reloadError,
                   "A failed Watcher save keeps the Settings recovery message visible")
        try saved.write(to: file)
        watcher.applySettings(other, savingDefaultsIn: context)
        try expect(try watcher.error == nil && context.settingsError == nil && !context.hasUnsavedSettings
                   && Configuration.load().watcher == other,
                   "Saving Watcher defaults after the file is corrected clears the Settings recovery message")

        await failedStartup.reloadSettings()
        try expect(failedStartup.settingsError == nil && failedStartup.tools?.paths == paths, "Corrected startup settings enable tools")
        failedStartup.remux.outputPath = root.appendingPathComponent("recovered-output").path
        failedStartup.directories.info.workingPath = root.appendingPathComponent("recovered-working").path
        try expect(failedStartup.directories.export.outputPath == failedStartup.remux.outputPath
                   && failedStartup.remux.tempPath == failedStartup.directories.info.workingPath,
                   "Recovering startup settings preserves shared output and working directories")
        var storage = failedStartup.configuration.storage
        storage.remux.output = false
        failedStartup.directories.applySharing(storage)
        let detached = failedStartup.remux.outputPath
        failedStartup.directories.export.outputPath = root.appendingPathComponent("other-output").path
        try expect(failedStartup.remux.outputPath == detached, "Recovered Remux can detach its output from shared paths")
        storage.remux.output = true
        failedStartup.directories.applySharing(storage)
        try expect(failedStartup.remux.outputPath == failedStartup.directories.export.outputPath,
                   "Recovered Remux can rejoin shared output paths")
        context.configuration.tools["ffmpeg"] = "/missing/ffmpeg"
        await context.saveSettings()
        try expect(context.settingsError != nil && context.tools == nil,
                   "Successfully saving an invalid tool path still disables tools until corrected")
        try expect(!context.waitingForTools && RemuxModel().waitingForTools,
                   "Failed tools are an error. Tools not checked yet at launch are not.")
        guard let ffmpeg = paths?["ffmpeg"] else { throw DoviRemuxerError("Missing fixture FFmpeg") }
        let gate = try ToolGate(tool: ffmpeg, root: root.appendingPathComponent("settings-tool-check"), includeVersion: true)
        defer { gate.release() }
        context.configuration.tools["ffmpeg"] = gate.wrapper.path
        let save = Task { await context.saveSettings() }
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        try expect(context.checkingTools && context.tools == nil,
                   "Settings remains responsive while the executable version is being checked")
        gate.release()
        await save.value
        try expect(!context.checkingTools && context.tools?.paths["ffmpeg"] == gate.wrapper && context.settingsNotice == "Settings saved",
                   "Finishing version checks applies the saved tools")

        let oldData = AppDataStorage.root
        defer { _ = try? AppDataStorage.configure([oldData.path]) }
        var recovered = context.configuration
        for (name, reload) in [("unavailable-data", false), ("malformed-config", true)] {
            let data = root.appendingPathComponent(name)
            recovered.storage.appDataDirectories = ["/Volumes/Offline-\(UUID().uuidString)/data"]
            if reload { try "{invalid".write(to: file, atomically: true, encoding: .utf8) } else { try recovered.save(to: file) }
            let launched = RemuxModel()
            await launched.loadInitialTools()
            try expect(launched.tools == nil && launched.settingsError != nil, "A bad launch configuration disables tools")
            recovered.storage.appDataDirectories = [data.path]
            if reload { try recovered.save(to: file); await launched.reloadSettings() }
            else { launched.configuration = recovered; await launched.saveSettings() }
            try expect(launched.tools != nil && launched.settingsError == nil && AppDataStorage.root.path == data.path,
                       "Correcting the configuration (\(name)) enables tools and its App data directory without a relaunch: \(launched.settingsError ?? AppDataStorage.root.path)")
        }
        print("PASS: Watcher drafts, session and default persistence, Settings failure recovery")
    }

    @MainActor static func checkSettingsDefaults() async throws {
        let oldData = AppDataStorage.root
        defer { _ = try? AppDataStorage.configure([oldData.path]) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remuxer-settings-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("config.json"), defaults = customDefaults(root)
        try checkSettingsFile(file, defaults: defaults)
        try checkComparisonDefaults(defaults, root: root)
        try checkRememberedOutputs(defaults, root: root)
        try await checkStartupDefaults(file, defaults: defaults, root: root)
        print("PASS: startup defaults persist in JSON, support partial configuration, validate input and stay separate from session edits")
    }

    /// Every setting that a workspace reads at startup, away from its built-in value.
    @MainActor private static func customDefaults(_ root: URL) -> Configuration {
        var defaults = Configuration()
        defaults.sampleLength = 18.5
        defaults.hybrid.proresEncoder = .software
        defaults.hybrid.proresProfile = 0
        defaults.subtitleInputFPS = "24"
        defaults.subtitleTargetFPS = "25"
        defaults.l5Preview.initialView = .full
        defaults.watcherFolder = root.path
        defaults.comparisonAutoShiftFallback = false
        defaults.comparisonTrim = 20
        defaults.plotTrim = 40
        defaults.comparisonInjectPreset = .cm29; defaults.comparisonInjectL4 = true; defaults.comparisonInjectDefault = true
        defaults.comparisonCustomInjectLevels = "9,11,254"
        defaults.storage.appDataDirectories = [root.appendingPathComponent("app-data").path]
        defaults.tempDirectories = [root.appendingPathComponent("primary").path, root.appendingPathComponent("fallback").path]
        defaults.cleanTempOnExit = true; defaults.rpuLocation = .source; defaults.findRPUInOutput = false
        defaults.workingFiles.prores.location = .output
        defaults.wrapText = false; defaults.onlyDifferences = true; defaults.logCollapsed = true
        defaults.diff.fontSize = 20; defaults.diff.colorText = false; defaults.diff.background = true
        defaults.diff.bold = false; defaults.diff.underline = true; defaults.diff.italic = true
        defaults.remux.srtLanguages = ["eng"]; defaults.remux.pgsLanguages = ["pol"]
        defaults.subfolders = true; defaults.searchSubfoldersIfEmpty = false; defaults.createSubfolder = true
        defaults.remux.format = .mkv; defaults.remux.autoSubtitles = false
        defaults.storage.remux.output = false; defaults.storage.export.output = false
        defaults.storage.remux.outputDirectory = root.appendingPathComponent("remux-default-output").path
        defaults.remux.keepChapters = false; defaults.remux.keepAttachments = false
        defaults.remux.rpu.enabled = true; defaults.remux.useDetectedL5 = true
        defaults.remux.rpu.fixL6 = false; defaults.remux.rpu.firstCut = false
        defaults.remux.rpu.edgeCuts = false; defaults.remux.rpu.saveRPU = false
        defaults.export.kinds = [.hevc, .png, .srt]; defaults.export.layers = [.combined, .base]
        defaults.export.audioAllLanguages = true; defaults.export.srtAllLanguages = true; defaults.export.pgsAllLanguages = true
        defaults.export.maximumY = 240; defaults.export.automaticPictures = false; defaults.export.pictureTimes = "1, 00:00:02.5"
        defaults.export.toneMap = .clip; defaults.export.fps = "25"
        defaults.storage.export.outputDirectory = root.appendingPathComponent("export-default-output").path
        return defaults
    }

    @MainActor private static func checkSettingsFile(_ file: URL, defaults: Configuration) throws {
        try #"{"remux":{"srt_languages":["pol"]}}"#.write(to: file, atomically: true, encoding: .utf8)
        let partial = try Configuration.load(from: file)
        var expected = Configuration(); expected.remux.srtLanguages = partial.remux.srtLanguages
        try expect(partial == expected && partial.remux.srtLanguages == ["pol"], "A partial configuration changes only its own fields")
        try defaults.save(to: file)
        try expect(try Configuration.load(from: file) == defaults, "Every setting survives JSON save/load")
        let saved = try Data(contentsOf: file)
        for invalid in [#"{"comparison_trim":-1}"#, #"{"plot_trim":-1}"#, #"{"comparison_inject_preset":"invalid"}"#,
                        #"{"comparison_inject_preset":"Custom","comparison_custom_inject_levels":"1,999"}"#,
                        #"{"sample_length":0}"#, #"{"subtitle_input_fps":"0"}"#, #"{"subtitle_target_fps":"0"}"#,
                        #"{"hybrid":{"prores_profile":6}}"#, #"{"diff":{"font_size":7}}"#, #"{"diff":{"font_size":33}}"#,
                        #"{"diff":{"font_size":12.5}}"#, #"{"diff":{"color_text":"yes"}}"#] {
            try invalid.write(to: file, atomically: true, encoding: .utf8)
            do { _ = try Configuration.load(from: file); throw DoviRemuxerError("Invalid defaults were accepted") }
            catch { try expect(error.localizedDescription != "Invalid defaults were accepted", "Invalid defaults are rejected when loading") }
        }
        try saved.write(to: file)
        var invalid = defaults; invalid.comparisonTrim = -1
        do { try invalid.save(to: file); throw DoviRemuxerError("Invalid defaults were saved") }
        catch { try expect(error.localizedDescription != "Invalid defaults were saved", "Invalid defaults are rejected when saving") }
        try expect(try Data(contentsOf: file) == saved, "Rejected settings do not replace the saved config")
        invalid = defaults; invalid.diff.fontSize = 0
        do { try invalid.save(to: file); throw DoviRemuxerError("Invalid font size was saved") }
        catch { try expect(error.localizedDescription != "Invalid font size was saved", "Invalid font sizes are rejected when saving") }
        try expect(try Data(contentsOf: file) == saved, "An invalid font size cannot replace the saved config")
    }

    @MainActor private static func checkComparisonDefaults(_ defaults: Configuration, root: URL) throws {
        let info = InfoModel(configuration: defaults, comparison: true), session = SourceSession()
        let a = root.appendingPathComponent("A.mkv"), b = root.appendingPathComponent("B.mkv"), c = root.appendingPathComponent("C.mkv")
        info.setInputs([a, b], session: session)
        try expect(try info.comparisonTrim == 20 && info.injectPreset == .cm29
                   && info.plotTrim == 40
                   && info.injectL4 && info.comparisonLevels() == [1, 2, 4] && info.comparisonInject == [b],
                   "Saved comparison defaults initialize the next session and enable only donor injection")
        info.comparisonInject.remove(b); info.setInputs([a, b], session: session)
        info.setInputs([c], session: session)
        try expect(info.comparisonInject == [c], "New donors inherit Inject without resetting manual choices on existing donors")
        info.setComparisonBase(c)
        try expect(info.comparisonInject == [a], "Changing the base excludes it and applies the default only to the new donor")
        var custom = defaults; custom.comparisonInjectPreset = .custom
        try expect(try InfoModel(configuration: custom).comparisonLevels() == [9, 11, 254], "Custom levels replace the preset's separate L4 toggle")
    }

    @MainActor private static func checkRememberedOutputs(_ defaults: Configuration, root: URL) throws {
        let keys = ["lastOutputBase", "lastOutputBase.remux", "lastOutputBase.export"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        var remembered = defaults; remembered.rememberOutputDirectory = true
        try expect(RemuxWorkspace(configuration: remembered).outputPath == defaults.storage.remux.outputDirectory,
                   "No remembered directory retains the configured startup directory")
        try expect(ExportModel(configuration: remembered).outputPath == defaults.storage.export.outputDirectory,
                   "No remembered directory retains the configured Export directory")
        let directory = root.appendingPathComponent("remembered-output").path
        UserDefaults.standard.set(directory, forKey: "lastOutputBase")
        try expect(RemuxWorkspace(configuration: remembered).outputPath == defaults.storage.remux.outputDirectory,
                   "Shared history does not replace an independent Remux directory")
        try expect(ExportModel(configuration: remembered).outputPath == defaults.storage.export.outputDirectory,
                   "Shared history does not replace an independent Export directory")
        let privateDirectory = root.appendingPathComponent("private-remembered-output").path
        let privateWorkspace = RemuxWorkspace(configuration: remembered)
        privateWorkspace.outputPath = privateDirectory; privateWorkspace.directories.rememberOutput()
        try expect(RemuxWorkspace(configuration: remembered).outputPath == privateDirectory
                   && ExportModel(configuration: remembered).outputPath == defaults.storage.export.outputDirectory,
                   "Independent output history is restored only in its owning workspace")
    }

    @MainActor private static func checkStartupDefaults(_ file: URL, defaults: Configuration, root: URL) async throws {
        let info = InfoModel(configuration: defaults, comparison: true), session = SourceSession()
        let a = root.appendingPathComponent("A.mkv"), b = root.appendingPathComponent("B.mkv")
        let generate = HybridModel(configuration: defaults)
        try expect(generate.generationOptions.remux.workingFiles.prores.location == .output
                   && generate.generationOptions.encoder == .software && generate.generationOptions.profile == 0,
                   "Generate initializes the saved ProRes directory, encoder and profile")
        generate.generationOptions.remux.workingFiles.prores.location = .source

        let restoreConfiguration = useConfiguration(file)
        defer { restoreConfiguration() }
        let model = RemuxModel()
        let export = ExportModel(configuration: model.configuration)
        let comparison = InfoModel(configuration: defaults, comparison: true)
        try expect([model.remux.sampleLength, export.sampleLength, generate.sampleLength, info.sampleLength, comparison.sampleLength]
                    .allSatisfy { $0 == 18.5 }
                   && generate.options.remux.sampleSeconds == nil && info.sampleSeconds == nil && comparison.sampleSeconds == nil,
                   "All sample controls start with the saved duration and remain off")
        let subtitles = SubtitleModel(configuration: defaults)
        let inputs = ["Input.srt", "Input.txt"].map { root.appendingPathComponent($0) }
        for input in inputs {
            try "1\n00:00:10,000 --> 00:00:12,000\nTest\n".write(to: input, atomically: true, encoding: .utf8)
        }
        try expect(subtitles.acceptDrop(inputs, session: session), "Subtitles accepts SRT and TXT")
        try await waitUntil { !subtitles.anyLoading && !subtitles.busy && subtitles.difference != nil }
        try expect(subtitles.sources.count == 2 && subtitles.sources.allSatisfy { $0.fps == "24" }
                   && subtitles.targetFPS == "25" && subtitles.left.first?.start == 9_600,
                   "New text subtitles use the saved input and target FPS in preview")
        let exported = root.appendingPathComponent("Retimed.srt")
        try subtitles.export(subtitles.sources[0], to: exported)
        try expect(try SRTDocument(String(contentsOf: exported, encoding: .utf8)).cues.first?.start == 9_600,
                   "Subtitle export uses the same saved input and target FPS")
        try expect(model.l5Preview.mode(a) == .full, "L5 uses the saved initial view")
        model.l5Preview.setMode(.topLeft, source: a)
        try expect(model.l5Preview.mode(a) == .topLeft && model.l5Preview.mode(b) == .full,
                   "Changing L5 mode for one source does not affect a new source")
        let watcher = WatcherModel(configuration: defaults)
        try expect(watcher.folderPath == root.path && !watcher.running && watcher.files.isEmpty,
                   "Watcher prefills the saved folder and waits for Start")
        try expect(export.options.kinds == [.hevc, .png, .srt] && export.options.layers == [.combined, .base]
                   && export.options.audioLanguages.all && export.options.srtLanguages.all && export.options.topsubsLanguages.all
                   && export.options.maximumY == 240 && export.options.toneMap == .clip && export.options.fps == "25"
                   && !export.automaticPictures && export.pictureTimes == "1, 00:00:02.5" && export.options.sampleSeconds == nil
                   && export.createSubfolder && export.outputPath == defaults.storage.export.outputDirectory,
                   "Export startup uses the saved defaults, including output subfolders, without enabling Sample")
        try expect(try export.resolvedOptions().pictureTimes == [.seconds(1), .seconds(2.5)], "Export parses configured manual PNG timestamps")
        export.options.kinds = [.rpu]; export.createSubfolder = false; export.options.sampleSeconds = 4
        try expect(model.session.recursive && !model.session.searchSubfoldersIfEmpty && model.remux.createSubfolder
                   && model.remux.srtLanguages == "eng" && model.remux.pgsLanguages == "pol"
                   && model.remux.format == .mkv && model.remux.outputPath == defaults.storage.remux.outputDirectory
                   && !model.remux.autoSubtitles && !model.remux.keepChapters && !model.remux.keepAttachments
                   && model.remux.rpu == defaults.remux.rpu && model.remux.useDetectedL5 && model.remux.sampleSeconds == nil,
                   "App startup loads all scan and Shared rules defaults without starting Detection or Sample")
        try expect(model.configuration.diff == defaults.diff, "App startup loads the saved diff appearance")
        try expect(!model.textDisplay.wraps && model.textDisplay.onlyDifferences && model.configuration.logCollapsed,
                   "App startup loads saved text and log defaults")
        model.textDisplay.wraps = true; model.textDisplay.onlyDifferences = false
        info.comparisonTrim = 7; info.injectPreset = .cm40; info.injectL4 = false
        info.plotTrim = 3
        model.session.recursive = false; model.remux.createSubfolder = false
        model.remux.srtLanguages = "jpn"; model.remux.pgsLanguages = "eng"
        model.remux.format = .mp4; model.remux.autoSubtitles = true
        model.remux.outputPath = root.appendingPathComponent("session-output").path
        model.remux.keepChapters = true; model.remux.keepAttachments = true
        model.remux.rpu.enabled = false; model.remux.useDetectedL5 = false; model.remux.sampleSeconds = 4
        await model.saveSettings()
        let afterSession = try Configuration.load(from: file)
        try expect(afterSession == defaults, "Saving settings keeps session changes out of the saved defaults")
        try await checkInitialLog(model)
    }

    @MainActor static func checkTemporaryCleanup(context: RemuxModel, queue: JobQueue, root: URL, window: NSWindow, navigation: CheckNavigation) async throws {
        let previous = context.configuration.tempDirectories, previousPath = context.directories.working.path, directories = context.directories
        defer { context.configuration.tempDirectories = previous; context.directories = directories; context.directories.working.path = previousPath }
        let active = root.appendingPathComponent("settings-cleanup"), input = root.appendingPathComponent("cleanup-source.txt")
        context.configuration.tempDirectories = ["/Volumes/Remuxer-not-connected/temp", active.path]
        context.directories.working.path = active.path
        try Data("source".utf8).write(to: input)
        var lease: TemporarySourceLease? = try TemporarySourceLease(input: input, root: active)
        let artifact = lease!.folder.appendingPathComponent("checkpoint.bin")
        try Data("checkpoint".utf8).write(to: artifact)
        withExtendedLifetime(lease) {}; lease = nil
        context.session.register(artifact)
        try await select(.settings, window: window, navigation: navigation)
        try await snapshot(window, name: "storage-settings")
        let generation = context.tempCleanupGeneration
        context.cleanTemp(queue: queue, expectedRoot: active)
        try await waitUntil { !context.cleaningTemp }
        try expect(!FileManager.default.fileExists(atPath: artifact.path) && context.tempCleanupGeneration > generation,
                   "GUI cleanup resolves only the active root and invalidates temporary results")
        try expect(!context.session.history.contains { $0.url == artifact }, "Deleted temporary sources leave the session source picker")
        var noDefaults = context.configuration; noDefaults.tempDirectories = []
        context.directories = DirectorySession(configuration: noDefaults)
        let info = InfoModel()
        info.setInputs([root.appendingPathComponent("A.2024.mkv")], session: context.session)
        info.perform(.report, context: context, queue: queue)
        try expect(!info.busy && info.error?.contains("Set a default in Settings") == true, "An absent working directory blocks disk work and points to Settings")
        print("PASS: settings select the active fallback, clean owned data and invalidate deleted sources")
    }

    @MainActor static func checkCleanupMenu(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default, folder = root.appendingPathComponent("cleanup-menu")
        try expect(AppDataStorage.root.path.hasPrefix(root.path), "Cleanup checks require isolated App data")
        let context = modelCopy(configured), queue = JobQueue(), source = root.appendingPathComponent("A.2024.mkv")
        var artifacts: [URL] = []
        for name in ["session", "default"] {
            let directory = folder.appendingPathComponent(name)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var lease: TemporarySourceLease? = try TemporarySourceLease(input: source, root: directory)
            let artifact = lease!.folder.appendingPathComponent("checkpoint.bin")
            try Data("checkpoint".utf8).write(to: artifact); artifacts.append(artifact)
            withExtendedLifetime(lease) {}; lease = nil
        }
        context.configuration.confirmCleanup = false
        context.configuration.tempDirectories = [folder.appendingPathComponent("default").path]
        context.directories = DirectorySession(configuration: context.configuration)
        context.remux = RemuxWorkspace(configuration: context.configuration, directories: context.directories.remux)
        context.directories.working.path = folder.appendingPathComponent("session").path
        context.session.add([source])
        let host = NSHostingView(rootView: AppView(model: context, queue: queue, section: .constant(.remux)))
        let window = testWindow(1200, 900, content: host)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitUntil { !context.remux.items.isEmpty && !context.busy && !context.analysis.busy }

        func choose(_ title: String) async throws {
            try await useMenu(choosing: title) { try await pressControl("Cleanup", in: window, role: .menuButton) }
        }

        try await choose("Reset & Clean All")
        try await waitUntil { context.session.inputs.isEmpty && !context.cleaningTemp && !context.cleaningAppData && context.tempCleanupStatus != nil }
        try expect(!fm.fileExists(atPath: artifacts[0].path) && fm.fileExists(atPath: artifacts[1].path) && fm.fileExists(atPath: source.path),
                   "Reset & Clean All cleans the working directory active before the reset, and only that one")
        try expect(context.remux.items.isEmpty && context.directories.working.path.isEmpty && context.appDataCleanupStatus != nil,
                   "Reset & Clean All also resets the session and cleans App data")
        let result = context.tempCleanupStatus!.components(separatedBy: "\n")[0]
        func shows(_ text: String) -> Bool {
            func contains(_ element: Any) -> Bool {
                guard let node = element as? NSObject else { return false }
                if ["accessibilityLabel", "accessibilityValue"].contains(where: { (controlAttribute(node, $0) as? String)?.contains(text) == true }) { return true }
                return (controlAttribute(node, "accessibilityChildren") as? [Any])?.contains(where: contains) == true
            }
            host.layoutSubtreeIfNeeded()
            return contains(host)
        }
        try await waitUntil { shows(result) }
        try expect(window.attachedSheet == nil, "With confirmations off, a successful cleanup reports only in the status bar")

        context.directories.working.path = "/Volumes/Remuxer-not-connected/temp"
        try await choose("Clean Working Files")
        try await waitUntil { window.attachedSheet != nil }
        window.endSheet(window.attachedSheet!)

        context.configuration.confirmCleanup = true
        context.directories.working.path = folder.appendingPathComponent("default").path
        host.rootView = AppView(model: context, queue: queue, section: .constant(.settings))
        try await pressControl("Working files", in: window, role: .button)
        for title in ["Clean working files", "Clean App data"] {
            try await pressControl(title, in: window, role: .button)
            try await waitUntil { window.attachedSheet != nil }
            try expect(!context.cleaningTemp && !context.cleaningAppData && fm.fileExists(atPath: artifacts[1].path),
                       "\(title) in Settings asks before removing anything")
            window.endSheet(window.attachedSheet!)
            try await waitUntil { window.attachedSheet == nil }
        }
        print("PASS: Cleanup menu without confirmations resets, cleans only the active directory and still opens a dialog for errors")
    }

    @MainActor private static func checkInitialLog(_ model: RemuxModel) async throws {
        let queue = JobQueue()
        let host = NSHostingView(rootView: AppView(model: model, queue: queue, section: .constant(.remux)))
        let window = testWindow(1200, 900, content: host)
        window.orderBack(nil)
        defer { window.close() }
        try await waitUntil { host.layoutSubtreeIfNeeded(); return firstView(NSSplitView.self, in: host, where: { !$0.isVertical })?.arrangedSubviews.last?.frame.height ?? 900 <= 55 }
        guard let log = firstView(NSSplitView.self, in: host, where: { !$0.isVertical })?.arrangedSubviews.last else { throw DoviRemuxerError("Missing log panel") }
        model.configuration.logCollapsed = false
        try await settle(host)
        try expect(log.frame.height <= 55, "Editing the startup default does not expand the current log")
        click(window, at: log.convert(NSPoint(x: 35, y: log.isFlipped ? 26 : log.bounds.height - 26), to: nil))
        try await waitUntil { host.layoutSubtreeIfNeeded(); return log.frame.height >= 72 }
        try expect(!model.configuration.logCollapsed && (try Configuration.load()).logCollapsed,
                   "The log can expand in-session without writing back to the saved config")
    }
}
