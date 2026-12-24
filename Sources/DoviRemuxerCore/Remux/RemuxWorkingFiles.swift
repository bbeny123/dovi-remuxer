import Foundation

/// Preview hints live in the existing checkpoints and only read file attributes.
struct WorkingFileReceipt: Codable {
    let key: String
    let kind: WorkingFileKind
    let inputs: [FileStamp]
    var toolPaths: [String: URL]?
    var sharingKey: String?

    func matches(_ key: String, files: [FileStamp], toolPaths: [String: URL]? = nil) -> Bool {
        self.key == key && self.toolPaths == toolPaths && filesAreCurrent(files)
    }

    func matchesSharedHEVC(_ key: String, files: [FileStamp], on volume: URL) -> Bool {
        sharingKey == key && kind == .baseHEVC && files.count == 2 && filesAreCurrent(files)
            && hardLinkVolume(URL(fileURLWithPath: files[0].path)) == volume
    }

    private func filesAreCurrent(_ files: [FileStamp]) -> Bool {
        !files.isEmpty && (inputs + files).allSatisfy {
            (try? FileStamp(URL(fileURLWithPath: $0.path))) == $0
        }
    }
}

private func hardLinkVolume(_ path: URL) -> URL? {
    var existing = path
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
    let values = try? existing.resourceValues(forKeys: [.volumeURLKey, .volumeSupportsHardLinksKey])
    return values?.volumeSupportsHardLinks == true ? values?.volume : nil
}

extension RemuxRequest {
    var workingFileKey: String { get throws { try workingFileKey(for: plan()) } }

    func workingFileKey(for plan: RemuxPlan) throws -> String {
        struct Settings: Encodable {
            let version: Int
            let options: RemuxOptions
            let tracks: [Track]
            let attachments: [AttachmentSelection]
            let inputs: [FileStamp]
            let fixesOnlyStartingConsecutiveCuts: Bool?
        }
        // Normal muxing identifies track IDs later.
        let tracks = tracks.map { track in var value = track; if !plan.fixesRPU { value.mkvID = nil }; return value }
        let inputs = try plan.inputFiles.map(FileStamp.init), attachments = recoveryAttachments
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let settings = Settings(version: plan.preparesVideo ? RemuxRPUJob.timestampVersion : 1, options: options.checkpointOptions,
                                tracks: tracks, attachments: attachments, inputs: inputs, fixesOnlyStartingConsecutiveCuts: plan.fixesOnlyStartingConsecutiveCuts)
        return FileStamp.hash(String(decoding: try encoder.encode(settings), as: UTF8.self))
    }

    public func cachedWorkingFiles(tools: Tools) throws -> [WorkingFileKind: FileStamp] {
        try plan().cachedWorkingFiles(tools: tools)
    }

    fileprivate func cachedWorkingFiles(includingMuxWith tools: Tools?, using plan: RemuxPlan) throws -> [WorkingFileKind: FileStamp] {
        let key = try workingFileKey(for: plan)
        let source = try TemporaryStorage.sourceDirectory(asset.url, root: options.tempDirectory)
        let folders = (try? FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
        let sharingKey = dualTrackSharingKey
        var found: [WorkingFileKind: FileStamp] = [:]
        var shared: [(receipt: WorkingFileReceipt, files: [FileStamp])] = []
        for entry in folders.sorted(by: { $0.path < $1.path }) where entry.lastPathComponent.hasPrefix("remux-") {
            let folder = try TemporaryStorage.operationDirectory(asset.url, kind: entry.lastPathComponent, root: options.tempDirectory)
            if entry.lastPathComponent.hasPrefix("remux-rpu-") {
                var matching: [WorkingFileKind: FileStamp] = [:]
                for (receipt, files) in TaskWorkspace.cachedWorkingFiles(in: folder) {
                    if receipt.matches(key, files: files) {
                        matching[receipt.kind] = files.first
                    } else if found[.baseHEVC] == nil, let sharingKey, receipt.sharingKey == sharingKey {
                        shared.append((receipt, files))
                    }
                }
                found.merge(matching) { first, _ in first }
            } else if let tools, let file = RemuxJob.cachedWorkingFile(source: asset.url, folder: folder, key: key, tools: tools) {
                found[.muxMKV] = file
            }
        }
        if found[.baseHEVC] == nil, !shared.isEmpty, let sharingKey, let video = chosen.first(where: { $0.dualTrackDV7 != nil }) {
            let output = plan.output.deletingLastPathComponent()
            let store = try WorkingFileStore(source: video.source, output: output, temp: options.tempDirectory, options: options.workingFiles)
            if let volume = try hardLinkVolume(store.directory(.baseHEVC)) {
                found[.baseHEVC] = shared.first {
                    $0.receipt.matchesSharedHEVC(sharingKey, files: $0.files, on: volume)
                }?.files.first
            }
        }
        return found
    }

    var dualTrackSharingKey: String? {
        guard let video = chosen.first(where: { $0.dualTrackDV7 != nil }), let pair = video.dualTrackDV7 else { return nil }
        // MP4 rebases BL timestamps against the selected tracks from the same container.
        let tracks = chosen.filter { $0.source == video.source && $0.kind != .video }.map(\.index).sorted()
        let settings = ["DV7 join \(RemuxRPUJob.timestampVersion)", video.source.resolvingSymlinksInPath().path,
                        String(pair.base), String(pair.enhancement)] + tracks.map(String.init)
        return FileStamp.hash(settings.joined(separator: "\0"))
    }

    func reusableDualTrackVideo(key: String, directory: URL, excluding current: URL? = nil) throws -> [[FileStamp]] {
        guard let volume = hardLinkVolume(directory) else { return [] }
        let root = try TemporaryStorage.sourceDirectory(asset.url, root: options.tempDirectory)
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return try entries.filter { $0.lastPathComponent.hasPrefix("remux-rpu-") }.flatMap { entry -> [[FileStamp]] in
            let folder = try TemporaryStorage.operationDirectory(asset.url, kind: entry.lastPathComponent, root: options.tempDirectory)
            guard folder.path != current?.path else { return [] }
            return TaskWorkspace.cachedWorkingFiles(in: folder).compactMap { receipt, files in
                receipt.matchesSharedHEVC(key, files: files, on: volume) ? files : nil
            }
        }
    }
}

extension RemuxPlan {
    package func cachedWorkingFiles(tools: Tools?) throws -> [WorkingFileKind: FileStamp] {
        try request.cachedWorkingFiles(includingMuxWith: tools, using: self)
    }

    public func discardVideoWorkingFiles(tools: Tools) throws {
        guard preparesVideo else {
            // Raw HEVC for MP4 is kept in a verified MKV outside the RPU workspace.
            guard rawVideoForMP4 != nil, let file = try cachedWorkingFiles(tools: tools)[.muxMKV] else { return }
            try FileManager.default.removeItem(atPath: file.path)
            return
        }
        let (kind, _) = try RemuxRPUJob.operation(self)
        let root = request.options.tempDirectory, input = request.asset.url
        let folder = try TemporaryStorage.operationDirectory(input, kind: kind, root: root)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let workspace = try TaskWorkspace(input: input, kind: kind, root: root, runner: ToolRunner(), log: { _ in })
        try workspace.discardVideoWorkingFiles()
    }
}
