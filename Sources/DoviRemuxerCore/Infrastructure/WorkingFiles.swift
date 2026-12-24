import Foundation

public enum WorkingFileKind: String, CaseIterable, Codable, Sendable {
    case baseHEVC = "base_hevc", hybridHEVC = "hybrid_hevc", felLayers = "fel_layers", muxMKV = "mux_mkv"
    case prores, finalRPU = "final_rpu", generatedRPU = "generated_rpu"
    public var title: String {
        switch self {
        case .baseHEVC: localized("Base HEVC")
        case .hybridHEVC: localized("Hybrid HEVC")
        case .felLayers: localized("BL + EL")
        case .muxMKV: localized("Mux MKV")
        case .prores: localized("ProRes")
        case .finalRPU: localized("Final RPU")
        case .generatedRPU: localized("Generated RPU")
        }
    }
    public var suffix: String {
        switch self { case .baseHEVC: "Base"; case .hybridHEVC: "Hybrid"; case .felLayers: "FEL"; case .muxMKV: "Mux"; case .prores: "ProRes"; case .finalRPU: "Final"; case .generatedRPU: "Generated" }
    }
    public var fileExtension: String {
        switch self { case .baseHEVC, .hybridHEVC, .felLayers: "hevc"; case .muxMKV: "mkv"; case .prores: "mov"; case .finalRPU, .generatedRPU: "bin" }
    }
    public var retained: Bool { self == .prores || self == .finalRPU || self == .generatedRPU }
}

public struct WorkingFileDestination: Codable, Hashable, Sendable {
    public var location = ArtifactLocation.temp
    public var customDirectory = ""
    public init(location: ArtifactLocation = .temp, customDirectory: String = "") {
        self.location = location; self.customDirectory = customDirectory
    }
}

public struct WorkingFiles: Codable, Hashable, Sendable {
    public var baseHEVC = WorkingFileDestination()
    public var hybridHEVC = WorkingFileDestination()
    public var felLayers = WorkingFileDestination()
    public var muxMKV = WorkingFileDestination()
    public var prores = WorkingFileDestination()
    public var finalRPU = WorkingFileDestination(location: .output)
    public var generatedRPU = WorkingFileDestination(location: .output)
    public init() {}
    public subscript(_ kind: WorkingFileKind) -> WorkingFileDestination {
        get { switch kind { case .baseHEVC: baseHEVC; case .hybridHEVC: hybridHEVC; case .felLayers: felLayers; case .muxMKV: muxMKV; case .prores: prores; case .finalRPU: finalRPU; case .generatedRPU: generatedRPU } }
        set { switch kind { case .baseHEVC: baseHEVC = newValue; case .hybridHEVC: hybridHEVC = newValue; case .felLayers: felLayers = newValue; case .muxMKV: muxMKV = newValue; case .prores: prores = newValue; case .finalRPU: finalRPU = newValue; case .generatedRPU: generatedRPU = newValue } }
    }
    public func validate(defaults: Bool = false) throws {
        for kind in WorkingFileKind.allCases {
            let value = self[kind]
            if value.location == .custom {
                guard !defaults else { throw DoviRemuxerError(localized("Default working file locations cannot use Custom.")) }
                guard !value.customDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DoviRemuxerError(localized("Choose a directory for \(kind.title)."))
                }
            }
        }
    }
    public func directory(_ kind: WorkingFileKind, source: URL, output: URL?, temp: URL) throws -> URL {
        try self[kind].location.directory(source: source, output: output, temp: temp, custom: self[kind].customDirectory)
    }
}

/// Describes a completed artifact without depending on files from earlier stages still existing.
public struct WorkingFileMetadata: Codable, Sendable {
    public var profile: Int?
    public var frames: Int?
    public var automaticShift: Int?
    public var baseProfile: Int?
    public var l5: L5Configuration?
    public var fps: String?
    public var unchangedBaseRPU: Bool
    // The unchanged RPU has a full extraction receipt for this Base.
    // First presentation time in Base's timeline for a prepared Hybrid mux input.
    var baseVideoStart: Double?
    var usesBaseTimestamps: Bool?
    // HDR signalled by the HEVC headers of a checked or normalized video artifact.
    var bitstreamHDR: DolbyVisionHDR?
    var appliedHEVCColorFilter: String?
    public init(profile: Int? = nil, frames: Int? = nil, automaticShift: Int? = nil, baseProfile: Int? = nil, l5: L5Configuration? = nil, fps: String? = nil,
                unchangedBaseRPU: Bool = false) {
        self.profile = profile; self.frames = frames; self.automaticShift = automaticShift; self.baseProfile = baseProfile; self.l5 = l5; self.fps = fps
        self.unchangedBaseRPU = unchangedBaseRPU
    }
}
public struct WorkingFileCandidate: Sendable {
    public let kind: WorkingFileKind
    public let files: [FileStamp]
    public let verified: Bool
    public let owned: Bool
    public let metadata: WorkingFileMetadata
    public var url: URL { URL(fileURLWithPath: files[0].path) }
}

/// Small JSON records live in App data. Discovery reads directory entries and file attributes.
/// The recipe describes original inputs and settings, never the mtime of a disposable intermediate.
public struct WorkingFileStore: Sendable {
    private struct Record: Codable {
        let source: FileStamp
        let kind: WorkingFileKind
        let recipe: String
        let files: [FileStamp]
        let owned: Bool
        let metadata: WorkingFileMetadata
        let l5: FileStamp?
    }
    public let source: URL
    public let output: URL
    public let temp: URL
    public let options: WorkingFiles
    public let folder: URL
    public init(source: URL, output: URL, temp: URL, options: WorkingFiles) throws {
        self.source = source; self.output = output; self.temp = temp; self.options = options
        folder = try TemporaryStorage.operationDirectory(source, kind: "working-files", root: temp)
    }
    public func directory(_ kind: WorkingFileKind) throws -> URL {
        try options.directory(kind, source: source, output: output, temp: folder)
    }
    public func path(_ kind: WorkingFileKind, recipe: String, component: String? = nil) throws -> URL {
        try directory(kind).appendingPathComponent(filename(kind, recipe: recipe, component: component))
    }
    private func filename(_ kind: WorkingFileKind, recipe: String? = nil, component: String? = nil) throws -> String {
        var suffix = kind.suffix
        if let component { suffix += "." + component }
        if let recipe { suffix += "-" + recipe.prefix(16) }
        return try TemporaryStorage.internalName(MediaName.derivedName(source, suffix: suffix + "." + kind.fileExtension))
    }
    private func recordDirectory(create: Bool = true) throws -> URL {
        try AppDataStorage.directory(source: source, kind: "working-files", recovery: true, create: create)
    }
    private func index(_ kind: WorkingFileKind, recipe: String, path: String) throws -> URL {
        try recordDirectory().appendingPathComponent(kind.rawValue + "-" + recipe + "-" + FileStamp.hash(path).prefix(16) + ".json")
    }
    public func remember(_ kind: WorkingFileKind, recipe: String, files: [URL], owned: Bool, metadata: WorkingFileMetadata = .init()) throws {
        try remember(kind, recipe: recipe, files: files.map(FileStamp.init), owned: owned, metadata: metadata)
    }
    public func remember(_ kind: WorkingFileKind, recipe: String, files: [FileStamp], owned: Bool, metadata: WorkingFileMetadata = .init()) throws {
        guard !files.isEmpty else { return }
        let lease = try TemporarySourceLease(input: source, root: temp)
        defer { withExtendedLifetime(lease) {} }
        try TemporaryStorage.prepare(temp)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var metadata = metadata
        var l5: FileStamp?
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        if let value = metadata.l5, let data = try? encoder.encode(value), data.count > 65_536 {
            let file = folder.appendingPathComponent("L5-" + FileStamp.hash(String(decoding: data, as: UTF8.self)) + ".json")
            if !FileManager.default.fileExists(atPath: file.path) { try data.write(to: file, options: .atomic) }
            l5 = try FileStamp(file); metadata.l5 = nil
        }
        guard files.allSatisfy({ (try? FileStamp(URL(fileURLWithPath: $0.path))) == $0 }) else {
            throw DoviRemuxerError(localized("Working file changed before reuse."))
        }
        let record = try Record(source: FileStamp(source), kind: kind, recipe: recipe, files: files, owned: owned, metadata: metadata, l5: l5)
        try encoder.encode(record).write(to: index(kind, recipe: recipe, path: files[0].path), options: .atomic)
    }
    /// Status previews can omit the potentially large L5 frame mapping.
    public func candidates(_ kind: WorkingFileKind, recipe: String, loadL5: Bool = true) throws -> [WorkingFileCandidate] {
        let lease = try AppDataStorage.lease(source)
        defer { withExtendedLifetime(lease) {} }
        let stamp = try FileStamp(source), manager = FileManager.default
        let indexes = (try? manager.contentsOfDirectory(at: recordDirectory(create: false), includingPropertiesForKeys: nil)) ?? []
        var found: [WorkingFileCandidate] = [], known = Set<String>()
        for index in indexes where index.pathExtension == "json" && index.lastPathComponent.hasPrefix(kind.rawValue + "-") {
            guard let data = try? Data(contentsOf: index), let record = try? JSONDecoder().decode(Record.self, from: data) else { continue }
            guard record.kind == kind, record.files.count == (kind == .felLayers ? 2 : 1) else { continue }
            known.formUnion(record.files.map(\.path))
            guard record.source == stamp, record.recipe == recipe,
                  record.files.allSatisfy({ (try? FileStamp(URL(fileURLWithPath: $0.path))) == $0 }) else { continue }
            var metadata = record.metadata
            if !loadL5 { metadata.l5 = nil }
            else if let l5 = record.l5, (try? FileStamp(URL(fileURLWithPath: l5.path))) == l5,
               let value = try? L5Configuration(data: Data(contentsOf: URL(fileURLWithPath: l5.path))) {
                metadata.l5 = value
            }
            found.append(WorkingFileCandidate(kind: kind, files: record.files, verified: true, owned: record.owned, metadata: metadata))
        }
        var seen = Set(found.flatMap { $0.files.map(\.path) }); let directories = [try directory(kind), folder, source.deletingLastPathComponent(), output]
        // Custom destinations from previous runs are found through App data records.
        var visited = Set<String>()
        for directory in directories where visited.insert(directory.resolvingSymlinksInPath().path).inserted {
            if kind == .felLayers {
                for hashed in [true, false] {
                    let pair = try ["BL", "EL"].map { component in
                        directory.appendingPathComponent(try filename(kind, recipe: hashed ? recipe : nil, component: component))
                    }
                    if let stamps = try? pair.map(FileStamp.init), stamps.allSatisfy({ !known.contains($0.path) && !seen.contains($0.path) }) {
                        found.append(WorkingFileCandidate(kind: kind, files: stamps, verified: false, owned: false, metadata: .init()))
                        seen.formUnion(stamps.map(\.path))
                    }
                }
                continue
            }
            let plain = try filename(kind)
            let exact = try filename(kind, recipe: recipe)
            for name in [plain, exact] {
                let file = directory.appendingPathComponent(name)
                guard seen.insert(file.resolvingSymlinksInPath().path).inserted else { continue }
                guard let current = try? FileStamp(file), !known.contains(current.path) else { continue }
                found.append(WorkingFileCandidate(kind: kind, files: [current], verified: false, owned: false, metadata: .init()))
            }
        }
        let selected = try directory(kind).resolvingSymlinksInPath().path
        return found.sorted { a, b in
            if a.verified != b.verified { return a.verified }
            let left = a.url.deletingLastPathComponent().resolvingSymlinksInPath().path == selected
            let right = b.url.deletingLastPathComponent().resolvingSymlinksInPath().path == selected
            return left != right ? left : a.url.path < b.url.path
        }
    }
}

extension WorkingFiles {
    enum CodingKeys: String, CodingKey {
        case baseHEVC = "base_hevc", hybridHEVC = "hybrid_hevc", felLayers = "fel_layers", muxMKV = "mux_mkv"
        case prores, finalRPU = "final_rpu", generatedRPU = "generated_rpu"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseHEVC = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .baseHEVC) ?? baseHEVC
        hybridHEVC = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .hybridHEVC) ?? hybridHEVC
        felLayers = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .felLayers) ?? felLayers
        muxMKV = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .muxMKV) ?? muxMKV
        prores = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .prores) ?? prores
        finalRPU = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .finalRPU) ?? finalRPU
        generatedRPU = try c.decodeIfPresent(WorkingFileDestination.self, forKey: .generatedRPU) ?? generatedRPU
    }
}

extension WorkingFileDestination {
    enum CodingKeys: String, CodingKey { case location, customDirectory = "custom_directory" }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        location = try c.decodeIfPresent(ArtifactLocation.self, forKey: .location) ?? location
        customDirectory = try c.decodeIfPresent(String.self, forKey: .customDirectory) ?? customDirectory
    }
}


extension RPUService {
    func reusableWorkingFile(_ kind: WorkingFileKind, recipe: String, in store: WorkingFileStore, runner: ToolRunner,
                             log: @escaping LogSink) throws -> WorkingFileCandidate? {
        try store.candidates(kind, recipe: recipe).first { try reusableWorkingFile($0, runner: runner, log: log) }
    }
    func reusableWorkingFile(_ candidate: WorkingFileCandidate, runner: ToolRunner, log: @escaping LogSink) throws -> Bool {
        if candidate.verified { return true }
        do {
            switch candidate.kind {
            case .finalRPU, .generatedRPU:
                _ = try summary(candidate.url, runner: runner, log: log)
            case .baseHEVC, .felLayers:
                for file in candidate.files {
                    guard try videoDetails(URL(fileURLWithPath: file.path), runner: runner, log: log).codec == "hevc" else { return false }
                }
            case .hybridHEVC, .muxMKV:
                let video = try videoDetails(candidate.url, runner: runner, log: log)
                guard video.codec == "hevc" else { return false }
                if video.dvProfile == nil {
                    let rpu = try validationRPU(candidate.url, runner: runner, log: log)
                    _ = try summary(rpu, runner: runner, log: log)
                }
            default: return false
            }
            return true
        } catch {
            if error is CancellationError { throw error }
            try runner.checkCancellation()
            log(LogEvent(job: candidate.url.lastPathComponent, stage: candidate.kind.title, source: candidate.url, level: .warning,
                         message: localized("Ignoring an unreadable working file: ") + candidate.url.path))
            return false
        }
    }
}
