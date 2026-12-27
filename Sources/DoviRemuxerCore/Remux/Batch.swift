import Foundation

public struct BatchRules: Equatable, Sendable {
    public var audioLanguages: [String]
    public var srtLanguages: [String]
    public var pgsLanguages: [String]
    public var audioAllLanguages: Bool
    public var srtAllLanguages: Bool
    public var pgsAllLanguages: Bool
    public var format: OutputFormat = .auto
    public var outputDirectory: URL?
    public var tempDirectory: URL
    public var createSubfolder: Bool
    public var keepYear: Bool
    public var autoSubtitles = true
    public var copyExternalSRT: Bool
    public var skipCommentary: CommentaryRules
    public var keepChapters = true
    public var keepAttachments = true
    public var sampleSeconds: Double?
    public var rpu = RemuxRPUOptions()
    public var workingFiles: WorkingFiles
    public var useDetectedL5 = false

    public init(configuration: Configuration) {
        audioLanguages = configuration.remux.audioLanguages
        srtLanguages = configuration.remux.srtLanguages
        pgsLanguages = configuration.remux.pgsLanguages
        audioAllLanguages = configuration.remux.audioAllLanguages
        srtAllLanguages = configuration.remux.srtAllLanguages
        pgsAllLanguages = configuration.remux.pgsAllLanguages
        copyExternalSRT = configuration.copyExternalSRT
        skipCommentary = configuration.skipCommentary
        format = configuration.remux.format; autoSubtitles = configuration.remux.autoSubtitles
        keepChapters = configuration.remux.keepChapters; keepAttachments = configuration.remux.keepAttachments
        rpu = configuration.remux.rpu; useDetectedL5 = configuration.remux.useDetectedL5
        let directory = (configuration.storage.remux.output ? configuration.storage.outputDirectory : configuration.storage.remux.outputDirectory)
        if !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outputDirectory = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        }
        workingFiles = configuration.workingFiles
        tempDirectory = configuration.tempURL
        createSubfolder = configuration.createSubfolder; keepYear = configuration.keepYear
    }
    public func request(for original: MediaAsset, subtitles: [Track]) -> RemuxRequest {
        var asset = original
        if !keepAttachments { asset.attachments = [] }
        let tracks = TrackSelection.apply(to: asset.tracks + (autoSubtitles ? subtitles : []),
                                          audioLanguages: audioLanguages, srtLanguages: srtLanguages, pgsLanguages: pgsLanguages,
                                          audioAllLanguages: audioAllLanguages, srtAllLanguages: srtAllLanguages, pgsAllLanguages: pgsAllLanguages,
                                          skipCommentary: skipCommentary)
        let name = MediaName(asset.url).output(keepYear: keepYear)
        return RemuxRequest(asset: asset, tracks: tracks, options: options(for: asset.url, title: name.title, filename: name.filename))
    }
    package func options(for input: URL, title: String, filename: String) -> RemuxOptions {
        var options = RemuxOptions(title: title, filename: filename,
                                   outputDirectory: outputDirectory ?? input.deletingLastPathComponent(), tempDirectory: tempDirectory)
        options.format = format
        options.createSubfolder = createSubfolder; options.keepYear = keepYear; options.keepChapters = keepChapters
        options.sampleSeconds = sampleSeconds
        options.rpu = rpu; options.workingFiles = workingFiles
        options.copyExternalSRT = copyExternalSRT
        return options
    }
}

public struct RemuxConflict: LocalizedError, Sendable {
    public let destination: URL
    package let reserved: Bool
    public init(destination: URL) { self.destination = destination; reserved = false }
    package init(reservation: URL) { destination = reservation; reserved = true }
    public var errorDescription: String? { localized("Output file conflict: \(destination.path)") }
}

public enum Batch {
    public static let inputExtensions: Set<String> = ["mkv", "mp4", "m2ts", "ts"]

    public static func discoverInputs(_ urls: [URL], recursive: Bool, searchSubfoldersIfEmpty: Bool,
                                      extensions: Set<String> = inputExtensions, maxLevels: Int = 3,
                                      sourceDirectory: (URL) -> Bool = { _ in false }, checkCancellation: () throws -> Void = {}) throws -> (inputs: [URL], recursive: Bool) {
        let found = try inputs(urls, recursive: recursive, extensions: extensions, maxLevels: maxLevels, sourceDirectory: sourceDirectory, checkCancellation: checkCancellation)
        guard !recursive, searchSubfoldersIfEmpty, found.isEmpty,
              urls.contains(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else { return (found, recursive) }
        let deeper = try inputs(urls, recursive: true, extensions: extensions, maxLevels: maxLevels, sourceDirectory: sourceDirectory, checkCancellation: checkCancellation)
        return (deeper, !deeper.isEmpty)
    }

    public static func inputs(_ urls: [URL], recursive: Bool, extensions: Set<String> = inputExtensions, maxLevels: Int = 3,
                              sourceDirectory: (URL) -> Bool = { _ in false }, checkCancellation: () throws -> Void = {}) throws -> [URL] {
        let manager = FileManager.default
        var found = Set<URL>()
        var result: [URL] = []
        func add(_ url: URL) {
            let url = url.resolvingSymlinksInPath()
            if found.insert(url).inserted { result.append(url) }
        }
        func eligible(_ url: URL) throws -> Bool {
            try checkCancellation()
            if sourceDirectory(url) { return true }
            guard extensions.contains(url.pathExtension.lowercased()) else { return false }
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        }
        for input in urls {
            try checkCancellation()
            let url = input.resolvingSymlinksInPath()
            if sourceDirectory(url) { add(url); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                var contents: [URL] = []
                if recursive {
                    var failure: Error?
                    guard let files = manager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                        errorHandler: { _, error in failure = error; return false }) else {
                        throw DoviRemuxerError(localized("Cannot read folder: \(url.path)"))
                    }
                    while let file = files.nextObject() as? URL {
                        try checkCancellation()
                        if files.level >= max(1, maxLevels) || sourceDirectory(file) { files.skipDescendants() }
                        if try eligible(file) { contents.append(file) }
                    }
                    if let failure { throw failure }
                } else {
                    for file in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                        if try eligible(file) { contents.append(file) }
                    }
                }
                for file in contents.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) { add(file) }
            } else {
                guard extensions.contains(url.pathExtension.lowercased()) else { throw DoviRemuxerError(localized("Unsupported input file: \(url.lastPathComponent)")) }
                add(url)
            }
        }
        return result
    }
    public static func conflicts(in plans: [RemuxPlan]) -> [URL: RemuxConflict] {
        var owners: [URL: [URL]] = [:]
        let inputs = Set(plans.map { $0.request.asset.url.resolvingSymlinksInPath() })
        for plan in plans {
            for path in plan.outputFiles {
                owners[path.resolvingSymlinksInPath(), default: []].append(plan.request.asset.url)
            }
        }
        var problems: [URL: RemuxConflict] = [:]
        for (destination, sources) in owners {
            if sources.count > 1 || inputs.contains(destination) {
                for source in sources { problems[source] = RemuxConflict(destination: destination) }
            }
        }
        return problems
    }
}
