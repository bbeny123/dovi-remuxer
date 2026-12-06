import Foundation

/// Additional allocation, excluding files already present on the volume.
public struct DiskBytes: Hashable, Sendable {
    public var minimum: Double
    public var estimated: Double
    public init(minimum: Double = 0, estimated: Double) {
        self.minimum = max(0, minimum); self.estimated = max(self.minimum, estimated.isFinite ? estimated : 0)
    }
    public static func exact(_ bytes: Int64) -> Self { Self(minimum: Double(bytes), estimated: Double(bytes)) }
}

public struct DiskAllocation: Hashable, Sendable {
    public let name: String
    public let directory: URL
    public let bytes: DiskBytes
    public let start: Int
    public let end: Int?
    public init(_ name: String, directory: URL, bytes: DiskBytes, start: Int, end: Int? = nil) {
        self.name = name; self.directory = directory; self.bytes = bytes; self.start = start; self.end = end
    }
    public func delayed(by offset: Int) -> Self { Self(name, directory: directory, bytes: bytes, start: start + offset, end: end.map { $0 + offset }) }
}

public struct DiskCapacity: Sendable {
    public let volume: String
    public let available: Int64
    public init(volume: String, available: Int64) { self.volume = volume; self.available = available }
    public static func read(_ directory: URL) throws -> Self {
        var url = directory.standardizedFileURL
        try TemporaryStorage.requireMountedVolume(url)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey, .volumeAvailableCapacityKey])
        guard let available = values.volumeAvailableCapacity else { throw DoviRemuxerError(localized("Available disk space is unknown.")) }
        return Self(volume: values.volumeUUIDString ?? values.volume?.path ?? url.path, available: Int64(available))
    }
}

public struct DiskSpaceReport: Sendable {
    public enum Severity: Int, Sendable { case none, warning, error }
    public let demand: DiskBytes
    public let available: Int64
    public let files: [String]
    public var severity: Severity {
        if demand.minimum > Double(available) { return .error }
        if demand.estimated + 5_000_000_000 > Double(available) { return .warning }
        return .none
    }
    public var message: String {
        let required = ByteCountFormatter.string(fromByteCount: Int64(min(demand.estimated, Double(Int64.max / 2))), countStyle: .decimal)
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .decimal)
        return localized("Peak additional space on this volume: ") + required + localized("; available: ") + free + ".\n"
            + (demand.minimum == demand.estimated ? "" : localized("Estimate from existing file sizes and metadata; analysis and stream selection may reduce it. ProRes size varies with profile, encoder and content.\n"))
            + files.joined(separator: ", ") + localized(". Shared destinations are counted together. Existing files are excluded; ProRes and final outputs remain. This does not block Run.")
    }
}

public enum DiskSpace {
    /// A file remains live through its consumer's stage; end is the first stage after removal.
    public static func reports(_ allocations: [DiskAllocation], capacities: [URL: DiskCapacity]) -> [URL: DiskSpaceReport] {
        var volumes: [String: [DiskAllocation]] = [:]
        for file in allocations {
            if let volume = capacities[file.directory]?.volume { volumes[volume, default: []].append(file) }
        }
        var peaks: [String: (demand: DiskBytes, files: [String])] = [:]
        for (volume, files) in volumes {
            var changes: [Int: (minimum: Double, estimated: Double)] = [:]
            for file in files {
                if let end = file.end, end <= file.start { continue }
                changes[file.start, default: (0, 0)].minimum += file.bytes.minimum
                changes[file.start, default: (0, 0)].estimated += file.bytes.estimated
                if let end = file.end {
                    changes[end, default: (0, 0)].minimum -= file.bytes.minimum
                    changes[end, default: (0, 0)].estimated -= file.bytes.estimated
                }
            }
            var minimum = 0.0, estimated = 0.0, liveMinimum = 0.0, liveEstimated = 0.0
            for (_, change) in changes.sorted(by: { $0.key < $1.key }) {
                liveMinimum += change.minimum
                liveEstimated += change.estimated
                minimum = max(minimum, liveMinimum)
                estimated = max(estimated, liveEstimated)
            }
            if estimated >= 1_000_000_000 {
                peaks[volume] = (DiskBytes(minimum: minimum, estimated: estimated), Set(files.map(\.name)).sorted())
            }
        }
        return capacities.compactMapValues { capacity in
            guard let peak = peaks[capacity.volume] else { return nil }
            return DiskSpaceReport(demand: peak.demand, available: capacity.available, files: peak.files)
        }
    }
    public static func inputSize(_ sources: [URL]) -> Double {
        Set(sources.map { $0.resolvingSymlinksInPath() }).reduce(0) { $0 + Double((try? FileStamp($1).size) ?? 0) }
    }
    public static func videoSize(_ source: URL, asset: MediaAsset?, sample: Double?) -> DiskBytes {
        let size = inputSize([source])
        let fraction: Double
        if let sample, let duration = asset?.duration, duration > 0 { fraction = min(1, (sample + 10) / duration) }
        else { fraction = 1 }
        return DiskBytes(estimated: size * fraction)
    }
    public static func muxSize(_ sources: [URL], assets: [MediaAsset], sample: Double?) -> DiskBytes {
        guard let sample else { return DiskBytes(estimated: inputSize(sources) * 1.01) }
        let bytes = Set(sources).reduce(0.0) { total, source in
            total + videoSize(source, asset: assets.first { $0.url == source }, sample: sample).estimated
        }
        return DiskBytes(estimated: bytes * 1.01)
    }
    public static func proresSize(_ source: URL, asset: MediaAsset?, fps: String, profile: Int) -> DiskBytes {
        if let video = asset?.tracks.first(where: { $0.kind == .video }), let width = video.width, let height = video.height,
           let duration = asset?.duration, duration > 0 {
            let rate = (try? MediaTime.fps(fps.isEmpty ? video.frameRate ?? "" : fps)) ?? MediaTime.defaultFPS
            let mbps = [45.0, 102, 147, 220, 330, 500][min(5, max(0, profile))]
            return DiskBytes(estimated: mbps * 1_000_000 / 8 * Double(width) * Double(height) / (1920 * 1080) * rate / 29.97 * duration * 1.5)
        }
        return DiskBytes(estimated: inputSize([source]) * 25)
    }
}
