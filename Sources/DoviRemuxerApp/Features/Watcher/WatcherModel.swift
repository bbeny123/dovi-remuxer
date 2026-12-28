import AppKit
import Observation
import DoviRemuxerCore

struct WatchedFile: Identifiable {
    var stamp: FileStamp
    var attempted: FileStamp?
    var result: WatcherResult?
    var error: String?
    var active = false
    var hiddenOrder: Int?
    var sampleRevision = 0
    var id: String { stamp.path }
    var url: URL { stamp.url }
    var isVisible: Bool { hiddenOrder == nil }
    var hasOutcome: Bool { !active && (result != nil || error != nil) }
    var isReady: Bool { !active && error == nil && result?.complete == true }
    var canRetry: Bool { hasOutcome && !isReady }
    mutating func resetSample() {
        sampleRevision += 1
        result = nil
        attempted = nil
        error = nil
    }

    var needsProbe: Bool {
        guard attempted != stamp else { return false }
        if let result, result.complete, Watcher.retains(result.stamp, after: stamp) { return false }
        return true
    }
    var profileLabel: String {
        if let summary = result?.summary { return summary.profileName }
        guard let result else { return "—" }
        return result.videoFrames > 0 ? localized("No RPU") : localized("No DV")
    }
    var status: String {
        if active { return localized("Checking…") }
        if error != nil { return localized("Check failed") }
        if result?.complete == false { return localized("Incomplete sample") }
        return result != nil ? localized("Ready") : localized("Waiting")
    }
}

@MainActor @Observable final class WatcherModel {
    var folderPath: String
    var options: WatcherOptions {
        didSet {
            if options.sample != oldValue.sample {
                for i in files.indices { files[i].resetSample() }
                for id in filesOutsideDepth.keys { filesOutsideDepth[id]?.resetSample() }
            }
        }
    }
    var files: [WatchedFile] = []
    var visibleFiles: [WatchedFile] { files.filter(\.isVisible) }
    var hasHiddenFiles: Bool { files.contains { !$0.isVisible } }
    var running = false
    var status = localized("Sample from the beginning of the file; does not establish CM version for the entire video")
    var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runner: ToolRunner?
    @ObservationIgnored private var filesOutsideDepth: [String: WatchedFile] = [:]
    private var generation = 0
    private var hideOrder = 0
    init(configuration: Configuration) {
        options = configuration.watcher
        folderPath = configuration.watcherFolder
    }
    @discardableResult func acceptDrop(_ urls: [URL]) -> Bool {
        guard !running, let first = urls.first, first.isFileURL,
              let values = try? first.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]),
              values.isDirectory == true || values.isRegularFile == true else { return false }
        folderPath = (values.isDirectory == true ? first : first.deletingLastPathComponent()).resolvingSymlinksInPath().path
        return true
    }
    func chooseFolder() {
        guard !running else { return }
        if let url = NSOpenPanel.chooseDirectory() { folderPath = url.path }
    }
    func stop(reason: String = localized("Watcher stopped")) {
        generation += 1; task?.cancel(); runner?.cancel(); task = nil; runner = nil
        running = false; status = reason
        for i in files.indices {
            if files[i].active { files[i].attempted = nil }
            files[i].active = false
        }
    }
    func refresh() {
        for i in files.indices where files[i].isVisible { files[i].resetSample() }
        explainRefresh()
    }
    func refresh(_ id: String) {
        if let index = files.firstIndex(where: { $0.id == id && $0.isVisible && $0.canRetry }) {
            files[index].resetSample()
            explainRefresh()
        }
    }
    private func explainRefresh() {
        if !running { status = localized("Start Watcher to recheck the waiting files") }
    }
    func hideReady() { hide { $0.isReady } }
    func hideAll() { hide { $0.hasOutcome } }
    func hide(_ id: String) { hide { $0.id == id } }
    private func hide(where shouldHide: (WatchedFile) -> Bool) {
        for i in files.indices where files[i].isVisible && !files[i].active && shouldHide(files[i]) {
            hideOrder += 1
            files[i].hiddenOrder = hideOrder
        }
    }
    func restoreAll() {
        discardMissingHiddenFiles()
        for i in files.indices where !files[i].isVisible { files[i].hiddenOrder = nil }
    }
    func restoreLast() {
        discardMissingHiddenFiles()
        if let last = files.indices.max(by: { (files[$0].hiddenOrder ?? 0) < (files[$1].hiddenOrder ?? 0) }),
           !files[last].isVisible {
            files[last].hiddenOrder = nil
        }
    }
    private func discardMissingHiddenFiles() {
        files.removeAll { file in
            guard !file.isVisible else { return false }
            guard let stamp = try? FileStamp(file.url) else { return true }
            return !Watcher.retains(file.stamp, after: stamp)
        }
    }
    func applySettings(_ draft: WatcherOptions, savingDefaultsIn context: RemuxModel? = nil) {
        do {
            try draft.validate()
            try context?.saveWatcherDefaults(draft)
            options = draft
            error = nil
            status = context == nil ? localized("Settings applied for this session") : localized("Settings saved")
        } catch { self.error = error.localizedDescription }
    }
    func scanLevels(_ session: SourceSession) -> Int {
        options.alwaysIncludeSubfolders || session.recursive ? session.folderSearchLevels : 1
    }

    func start(_ context: RemuxModel) {
        guard !running else { return }
        do {
            try options.validate()
            guard !folderPath.isEmpty else { throw DoviRemuxerError(localized("Choose a folder to watch.")) }
            guard let tools = context.tools else { throw DoviRemuxerError(localized("Check the tool paths in Settings → Tools.")) }
            let folder = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath).resolvingSymlinksInPath()
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw DoviRemuxerError(localized("Watcher requires a folder.")) }
            let folderPrefix = folder.path == "/" ? "/" : folder.path + "/"
            if files.contains(where: { !$0.id.hasPrefix(folderPrefix) }) || filesOutsideDepth.keys.contains(where: { !$0.hasPrefix(folderPrefix) }) {
                files = []
                filesOutsideDepth.removeAll()
            }
            let settings = options, token = generation + 1
            let deadline = ProcessInfo.processInfo.systemUptime + settings.minutes * 60
            generation = token; running = true; error = nil
            status = localized("Watching: sample \(settings.sample.formatted()) s · timeout \(settings.timeout.formatted()) s")
            task = Task { [weak self] in
                guard let self else { return }
                func remaining() -> Double { deadline - ProcessInfo.processInfo.systemUptime }
                let sink: LogSink = { event in Task { @MainActor in context.append(event) } }
                defer { if generation == token { running = false; runner = nil; task = nil } }
                while generation == token, !Task.isCancelled {
                    if remaining() <= 0 { stop(reason: localized("Stopped: reached the limit of \(settings.minutes.formatted()) min")); break }
                    let maxLevels = scanLevels(context.session)
                    let scan = ToolRunner(timeout: remaining()), scanID = UUID()
                    runner = scan; context.lightRunners[scanID] = scan
                    do {
                        let current = try await Task.detached { try Watcher.scan(folder, runner: scan, maxLevels: maxLevels, log: sink) }.value
                        context.lightRunners.removeValue(forKey: scanID)
                        guard generation == token else { break }
                        guard scanLevels(context.session) == maxLevels else { continue }
                        error = nil
                        var old = filesOutsideDepth
                        for file in files { old[file.id] = file }
                        files = current.map { stamp in
                            guard var file = old.removeValue(forKey: stamp.path), Watcher.retains(file.stamp, after: stamp) else {
                                return WatchedFile(stamp: stamp)
                            }
                            file.stamp = stamp; return file
                        }
                        // Paths beyond the depth limit were not scanned, so retain their results and hide history.
                        filesOutsideDepth = old.filter { path, _ in
                            path.hasPrefix(folderPrefix) && path.dropFirst(folderPrefix.count).split(separator: "/").count > maxLevels
                        }
                    } catch {
                        context.lightRunners.removeValue(forKey: scanID)
                        if generation == token {
                            self.error = error.localizedDescription
                            // Files that failed as the folder disappeared are read again once it returns.
                            for index in files.indices where files[index].error != nil { files[index].attempted = nil }
                        }
                    }
                    for path in error == nil ? visibleFiles.filter(\.needsProbe).map(\.id) : [] {
                        guard generation == token, !Task.isCancelled, remaining() > 0,
                              scanLevels(context.session) == maxLevels else { break }
                        guard let i = files.firstIndex(where: { $0.id == path && $0.isVisible && $0.needsProbe }) else { continue }
                        let revision = files[i].sampleRevision
                        let shortened = remaining() < settings.timeout
                        let url = files[i].url, attempted = files[i].stamp, probe = ToolRunner(timeout: min(settings.timeout, remaining())), probeID = UUID()
                        files[i].attempted = files[i].stamp; files[i].active = true; runner = probe; context.lightRunners[probeID] = probe; context.lightInputs[probeID] = [url]
                        do {
                            let value = try await Task.detached { try Watcher.probe(url, options: settings, tools: tools, runner: probe, log: sink) }.value
                            if generation == token, let index = files.firstIndex(where: { $0.id == path && $0.sampleRevision == revision }) {
                                files[index].result = value
                                files[index].stamp = value.stamp
                                files[index].attempted = value.complete ? value.stamp : attempted
                                files[index].error = nil
                            }
                        } catch {
                            if generation == token, let index = files.firstIndex(where: { $0.id == path && $0.sampleRevision == revision }) {
                                // The Watcher limit ended this probe early, so the next Start tries the file again.
                                if shortened && remaining() < 0.5 { files[index].attempted = nil }
                                else { files[index].error = error.localizedDescription }
                            }
                        }
                        context.lightRunners.removeValue(forKey: probeID); context.lightInputs.removeValue(forKey: probeID)
                        if generation == token, let index = files.firstIndex(where: { $0.id == path }) { files[index].active = false }
                    }
                    if generation != token { break }
                    if remaining() <= 0 { stop(reason: localized("Stopped: reached the limit of \(settings.minutes.formatted()) min")); break }
                    if scanLevels(context.session) != maxLevels { continue }
                    do { try await Task.sleep(for: .seconds(min(settings.interval, remaining()))) } catch { break }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}
