import Foundation

public struct RemuxDrop: Sendable {
    public let roots: [URL]
    public let inputs: [URL]
    public let auxiliary: [URL]
    public let recursive: Bool

    public init(_ urls: [URL], recursive: Bool = false, searchSubfoldersIfEmpty: Bool = false, maxLevels: Int = 3, checkCancellation: () throws -> Void = {}) throws {
        var roots: [URL] = [], auxiliary: [URL] = [], files: [URL] = []
        var seen = Set<URL>()
        for input in urls {
            try checkCancellation()
            guard input.isFileURL else { throw DoviRemuxerError(localized("Drop local files or folders.")) }
            let url = input.standardizedFileURL.resolvingSymlinksInPath()
            guard seen.insert(url).inserted else { continue }
            let directory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if directory || Batch.inputExtensions.contains(url.pathExtension.lowercased()) {
                if !directory { files.append(url) }
                roots.append(url)
            } else if ["srt", "hevc"].contains(url.pathExtension.lowercased()) {
                files.append(url); auxiliary.append(url)
            } else {
                throw DoviRemuxerError(localized("Remux accepts MKV, MP4, M2TS, TS, folders and SRT/HEVC additions: \(url.lastPathComponent)"))
            }
        }
        guard auxiliary.filter({ $0.pathExtension.lowercased() == "hevc" }).count <= 1 else {
            throw DoviRemuxerError(localized("Drop at most one HEVC file at a time. Add more in separate drops."))
        }
        let scan = try Batch.discoverInputs(roots, recursive: recursive, searchSubfoldersIfEmpty: searchSubfoldersIfEmpty, maxLevels: maxLevels, checkCancellation: checkCancellation)
        let inputs = scan.inputs
        guard roots.isEmpty || inputs.count == 1 || auxiliary.isEmpty else {
            throw DoviRemuxerError(localized("Drop SRT/HEVC additions onto one source card, or together with one video."))
        }
        for file in files { _ = try FileStamp(file) }
        self.roots = roots; self.inputs = inputs; self.auxiliary = auxiliary
        self.recursive = scan.recursive
    }
}
