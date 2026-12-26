import Foundation
import Observation
import DoviRemuxerCore

@MainActor @Observable final class SourceSession {
    var recursive: Bool { didSet { if oldValue != recursive { recursionRevision += 1 } } }
    @ObservationIgnored private(set) var recursionRevision = 0
    var folderSearchLevels: Int
    var searchSubfoldersIfEmpty: Bool
    init(configuration: Configuration = Configuration()) {
        recursive = configuration.subfolders
        folderSearchLevels = configuration.folderSearchLevels
        searchSubfoldersIfEmpty = configuration.searchSubfoldersIfEmpty
    }
    struct Source: Identifiable {
        let stamp: FileStamp
        var id: String { stamp.key }
        let url: URL
    }
    @ObservationIgnored private(set) var donorRevision = 0
    private(set) var sourcesRevision = 0
    private(set) var inputs: [URL] = []
    private var inclusion: [URL: SourceInclusion] = [:]
    func sourceInclusion(_ url: URL) -> SourceInclusion {
        if let value = inclusion[url] { return value }
        let key = url.resolvingSymlinksInPath()
        if let value = inclusion[key] { return value }
        let value = SourceInclusion(); inclusion[key] = value; return value
    }
    private(set) var donor: URL?
    var infoInputs: [URL] { inputs + (donor.map { inputs.contains($0) ? [] : [$0] } ?? []) }
    private(set) var history: [Source] = []
    @ObservationIgnored private var shifts = LRUCache<String, (value: Int, manual: Bool, warning: String?)>(capacity: 10_000)

    func availableHistory(excluding inputs: [URL], types: Set<String>) -> [Source] {
        guard !history.isEmpty else { return [] }
        let known = Set(history.map { $0.url.path })
        let paths = Set(inputs.map { known.contains($0.path) ? $0.path : $0.resolvingSymlinksInPath().path })
        return history.filter { types.contains($0.url.pathExtension.lowercased()) && !paths.contains($0.url.path) }
    }

    private func pairKey(_ a: URL, _ b: URL) -> String? {
        guard let first = try? FileStamp(a), let second = try? FileStamp(b) else { return nil }
        return pairKey(first, second)
    }
    private func pairKey(_ a: FileStamp, _ b: FileStamp) -> String { a.key + "|" + b.key }
    private func savedShift(_ a: URL, _ b: URL) -> (value: Int, manual: Bool, warning: String?)? {
        // Views ask for every source, so skip reading the files when nothing is saved.
        shifts.isEmpty ? nil : pairKey(a, b).flatMap { shifts[$0] }
    }
    func shift(_ a: URL, _ b: URL) -> Int? { savedShift(a, b)?.value }
    func shiftWarning(_ a: URL, _ b: URL) -> String? { savedShift(a, b)?.warning }
    func manualShift(_ a: URL, _ b: URL) -> Int? { savedShift(a, b).flatMap { $0.manual ? $0.value : nil } }
    func rememberShift(_ shift: Int, warning: String? = nil, a: URL, b: URL) {
        guard let first = try? FileStamp(a), let second = try? FileStamp(b) else { return }
        rememberShift(shift, warning: warning, a: first, b: second)
    }
    func rememberShift(_ shift: Int, warning: String? = nil, a: FileStamp, b: FileStamp) {
        let key = pairKey(a, b)
        let previous = shifts[key]
        guard previous?.manual != true else { return }
        // A reused shift arrives without the alignment that produced it.
        shifts[key] = (value: shift, manual: false, warning: warning ?? (previous?.value == shift ? previous?.warning : nil))
    }
    func rememberManualShift(_ shift: Int?, a: URL, b: URL) {
        guard let key = pairKey(a, b) else { return }
        shifts[key] = shift.map { (value: $0, manual: true, warning: nil) }
    }

    func add(_ urls: [URL]) {
        var known = Set(inputs)
        var additions: [URL] = []
        for value in urls {
            let url = value.resolvingSymlinksInPath()
            if known.insert(url).inserted { additions.append(url) }
            register(url)
        }
        if !additions.isEmpty {
            inputs.append(contentsOf: additions)
            sourcesRevision += 1
        }
    }
    func discoverInputs(_ roots: [URL], types: Set<String>, runner: ToolRunner) async throws -> [URL] {
        let recursive = recursive, maxLevels = folderSearchLevels
        let revision = recursionRevision
        let searchDeeper = searchSubfoldersIfEmpty && !inputs.contains { types.contains($0.pathExtension.lowercased()) }
        let result = try await Task.detached {
            try Batch.discoverInputs(roots, recursive: recursive, searchSubfoldersIfEmpty: searchDeeper,
                                     extensions: types, maxLevels: maxLevels, checkCancellation: runner.checkCancellation)
        }.value
        try runner.checkCancellation()
        updateRecursion(result.recursive, ifUnchangedSince: revision)
        return result.inputs
    }
    func updateRecursion(_ enabled: Bool, ifUnchangedSince revision: Int) {
        if recursionRevision == revision, recursive != enabled { recursive = enabled }
    }
    func remove(_ urls: [URL]) {
        let removed = Set(urls.map { $0.resolvingSymlinksInPath() })
        let remaining = inputs.filter { !removed.contains($0) }
        if remaining.count != inputs.count {
            inputs = remaining
            sourcesRevision += 1
        }
        for url in removed { inclusion[url] = nil }
        if let donor, removed.contains(donor) { setDonor(nil) }
    }
    func clear(types: Set<String>) {
        remove(inputs.filter { types.contains($0.pathExtension.lowercased()) })
    }
    func makeReference(_ value: URL) {
        let url = value.resolvingSymlinksInPath()
        guard inputs.first != url else { return }
        register(url)
        inputs.removeAll { $0 == url }
        inputs.insert(url, at: 0)
        sourcesRevision += 1
    }
    func setDonor(_ value: URL?) {
        donorRevision += 1
        let url = value?.resolvingSymlinksInPath()
        if donor != url {
            donor = url
            sourcesRevision += 1
        }
        if let donor { register(donor) }
    }
    func register(_ url: URL) {
        let url = url.resolvingSymlinksInPath()
        let stampURL = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? url.appendingPathComponent(TopsubsIndex.filename) : url
        guard let stamp = try? FileStamp(stampURL) else { return }
        history.removeAll { $0.stamp.path == stamp.path }
        history.insert(Source(stamp: stamp, url: url), at: 0)
        if history.count > 200 { history.removeLast(history.count - 200) }
    }
    func discardMissingTemporarySources(in root: URL) {
        let prefix = TemporaryStorage.namespace(root).path + "/"
        func removed(_ url: URL) -> Bool { url.path.hasPrefix(prefix) && !FileManager.default.fileExists(atPath: url.path) }
        remove(infoInputs.filter(removed))
        history.removeAll { removed($0.url) }
    }
}

@MainActor @Observable final class SourceInclusion {
    var selected = true
    nonisolated init() {}
}
extension SourceInclusion: Equatable {
    nonisolated static func == (a: SourceInclusion, b: SourceInclusion) -> Bool { a === b }
}
