import Foundation
import Observation
import DoviRemuxerCore

enum RemuxRule: CaseIterable, Hashable {
    case audio, subtitles, container, chapters, attachments, rpu, l5, l6, convertP7, firstCut, edgeCuts, lastCut, saveRPU
    var title: String {
        switch self {
        case .audio: localized("Audio")
        case .subtitles: localized("Subtitles")
        case .container: localized("Container")
        case .chapters: localized("Chapters")
        case .attachments: localized("Attachments")
        case .rpu: localized("Fix RPU")
        case .l5: localized("L5")
        case .l6: localized("L6")
        case .convertP7: localized("P7 → P8.1")
        case .firstCut: localized("First frame scene cut")
        case .edgeCuts: localized("Clear consecutive cuts at start/end")
        case .lastCut: localized("Remove last frame scene cut")
        case .saveRPU: localized("Save RPU beside output")
        }
    }
}

@MainActor @Observable final class RemuxWorkspace {
    var queue: JobQueue?
    private let defaultRules: BatchRules
    var detectingL5: URL?
    var items: [RemuxSource] = []
    /// Reads a source for its card without observing the list. The list updates the card when its source changes.
    func unobservedItem(_ source: RemuxSource, at index: Int) -> RemuxSource? {
        if _items.indices.contains(index), _items[index].inclusion === source.inclusion { return _items[index] }
        return _items.first { $0.inclusion === source.inclusion }
    }
    @ObservationIgnored var session: SourceSession?
    @ObservationIgnored var deferredInheritance = Set<ObjectIdentifier>()
    var format = OutputFormat.auto
    var audioLanguages: String
    var srtLanguages: String
    var pgsLanguages: String
    var audioAllLanguages: Bool
    var srtAllLanguages: Bool
    var pgsAllLanguages: Bool
    var directories: WorkspaceDirectories
    var outputPath: String { get { directories.outputPath } set { directories.outputPath = newValue } }
    var tempPath: String { get { directories.workingPath } set { directories.workingPath = newValue } }
    var createSubfolder: Bool { get { directories.createSubfolder } set { directories.createSubfolder = newValue } }
    var autoSubtitles = true
    var copyExternalSRT: Bool
    var skipCommentary: CommentaryRules
    var keepChapters = true
    var keepAttachments = true
    var sampleSeconds: Double?
    var sampleLength: Double
    var rpu = RemuxRPUOptions()
    var workingFiles: WorkingFiles
    var useDetectedL5 = false
    var planningRevision = 0
    var displayRevision = 0
    @ObservationIgnored var sharedDisplay: DisplayPlanning?
    @ObservationIgnored var planningRead: UUID?
    @ObservationIgnored var plannedSources: [ObjectIdentifier: (item: RemuxSource, rules: BatchRules, source: RemuxPlanningInput.Source)] = [:]
    var planning: (input: RemuxPlanningInput, result: RemuxPlanningResult)?

    init(configuration: Configuration, directories: WorkspaceDirectories? = nil) {
        sampleLength = configuration.sampleLength
        self.directories = directories ?? DirectorySession(configuration: configuration).remux
        workingFiles = configuration.workingFiles
        defaultRules = BatchRules(configuration: configuration)
        audioLanguages = configuration.remux.audioLanguages.joined(separator: ", ")
        srtLanguages = configuration.remux.srtLanguages.joined(separator: ", ")
        pgsLanguages = configuration.remux.pgsLanguages.joined(separator: ", ")
        audioAllLanguages = configuration.remux.audioAllLanguages
        srtAllLanguages = configuration.remux.srtAllLanguages
        pgsAllLanguages = configuration.remux.pgsAllLanguages
        copyExternalSRT = configuration.copyExternalSRT
        skipCommentary = configuration.skipCommentary
        format = configuration.remux.format; autoSubtitles = configuration.remux.autoSubtitles
        keepChapters = configuration.remux.keepChapters; keepAttachments = configuration.remux.keepAttachments
        rpu = configuration.remux.rpu; useDetectedL5 = configuration.remux.useDetectedL5
    }
    var rules: BatchRules { rules(working: try? directories.workingDirectory) }
    func rules(working: URL?) -> BatchRules {
        var result = defaultRules
        result.audioLanguages = audioLanguages.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        result.srtLanguages = srtLanguages.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        result.pgsLanguages = pgsLanguages.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        if let working { result.tempDirectory = working }
        result.createSubfolder = createSubfolder; result.workingFiles = workingFiles
        result.audioAllLanguages = audioAllLanguages
        result.srtAllLanguages = srtAllLanguages
        result.pgsAllLanguages = pgsAllLanguages
        result.format = format; result.autoSubtitles = autoSubtitles
        result.copyExternalSRT = copyExternalSRT
        result.skipCommentary = skipCommentary
        result.keepChapters = keepChapters; result.keepAttachments = keepAttachments
        result.sampleSeconds = sampleSeconds
        result.rpu = rpu
        result.useDetectedL5 = useDetectedL5
        result.outputDirectory = directories.outputDirectory
        return result
    }
    func applyToAll(_ rule: RemuxRule) {
        for i in items.indices { items[i].customRules.remove(rule) }
    }
    var settingsError: Error? {
        do {
            _ = try directories.workingDirectory
            return sampleError
        } catch { return error }
    }
    var sampleError: Error? {
        guard let seconds = sampleSeconds else { return nil }
        guard seconds.isFinite, seconds > 0, seconds < 10_000_000_000 else {
            return DoviRemuxerError(localized("Sample duration must be a positive number of seconds."))
        }
        if items.contains(where: { $0.selected && $0.asset?.dualTrackDV7 != nil }) {
            return DoviRemuxerError(DualTrackDV7.sampleMessage)
        }
        return nil
    }
    func remove(_ url: URL) {
        session?.remove([url])
        items.removeAll { $0.url == url }
    }
    func clear() {
        planning = nil
        session?.clear(types: Batch.inputExtensions)
        items.removeAll()
    }
}
