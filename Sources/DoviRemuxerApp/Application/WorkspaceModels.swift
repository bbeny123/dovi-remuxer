import DoviRemuxerCore

@MainActor struct WorkspaceModels {
    let info: InfoModel
    let comparison: InfoModel
    let subtitles: SubtitleModel
    let export: ExportModel
    let hybrid: HybridModel
    private(set) var watcher: WatcherModel

    init(model: RemuxModel, info: InfoModel? = nil, comparison: InfoModel? = nil, subtitles: SubtitleModel? = nil,
         export: ExportModel? = nil, hybrid: HybridModel? = nil, watcher: WatcherModel? = nil) {
        let config = model.configuration
        export?.directories = model.directories.export
        hybrid?.directories = model.directories.hybrid
        self.info = info ?? InfoModel(configuration: config)
        self.comparison = comparison ?? InfoModel(configuration: config, comparison: true)
        self.subtitles = subtitles ?? SubtitleModel(configuration: config)
        self.export = export ?? ExportModel(configuration: config, directories: model.directories.export)
        self.hybrid = hybrid ?? HybridModel(configuration: config, directories: model.directories.hybrid)
        self.watcher = watcher ?? WatcherModel(configuration: config)
    }

    mutating func clear(model: RemuxModel, queue: JobQueue, reset: Bool) {
        watcher.stop()
        hybrid.stopAnalysis()
        info.check.clearSources()
        model.analysis.cancel()
        subtitles.clearSources()
        model.statusMessage = nil
        model.error = nil
        let config = model.configuration
        if reset {
            model.directories = DirectorySession(configuration: config)
            model.session = SourceSession(configuration: config)
            model.remux = RemuxWorkspace(configuration: config, directories: model.directories.remux)
            model.remux.session = model.session
            model.remux.queue = queue
            queue.session = model.session
            self = WorkspaceModels(model: model)
            export.queue = queue
        } else {
            let options = watcher.options, folder = watcher.folderPath
            watcher = WatcherModel(configuration: config)
            watcher.options = options
            watcher.folderPath = folder
            model.session.remove(model.session.inputs)
            model.session.setDonor(nil)
            model.remux.clear()
            export.clear()
            hybrid.load(base: nil, donor: nil, context: model, detect: false)
            hybrid.error = nil
            hybrid.status = localized("Choose Base and optional Donor")
            info.clearSources(model.session)
            comparison.clearSources(model.session)
        }
    }
}
