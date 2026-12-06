import Foundation

public struct TopsubsIndex: Codable, Sendable {
    public struct Image: Codable, Identifiable, Equatable, Sendable {
        public var id: Int
        public var file: String
        public var milliseconds: Int64
        public init(id: Int, file: String, milliseconds: Int64) { self.id = id; self.file = file; self.milliseconds = milliseconds }
    }
    public static let filename = "topsubs.json"
    public let kind: String
    public let source: String
    public private(set) var images: [Image]
    public init(source: String, images: [Image]) { kind = "dovi-remuxer-topsubs"; self.source = source; self.images = images }

    public static func read(_ folder: URL) throws -> TopsubsIndex {
        var imageFolder = folder
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(filename).path) {
            let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && FileManager.default.fileExists(atPath: $0.appendingPathComponent(filename).path) }
            guard children.count == 1, let child = children.first else { throw DoviRemuxerError(localized("Choose a TopSubs image folder containing topsubs.json.")) }
            imageFolder = child
        }
        var index = try JSONDecoder().decode(Self.self, from: Data(contentsOf: imageFolder.appendingPathComponent(filename)))
        if imageFolder != folder {
            index.images = index.images.map { Image(id: $0.id, file: imageFolder.lastPathComponent + "/" + $0.file, milliseconds: $0.milliseconds) }
        }
        guard index.kind == "dovi-remuxer-topsubs", Set(index.images.map(\.id)).count == index.images.count,
              index.images.map(\.milliseconds) == index.images.map(\.milliseconds).sorted() else {
            throw DoviRemuxerError(localized("Not a Dovi Remuxer TopSubs folder."))
        }
        let root = folder.resolvingSymlinksInPath().path + "/"
        for image in index.images {
            let url = folder.appendingPathComponent(image.file).resolvingSymlinksInPath()
            guard image.id >= 0, image.id < Int.max, image.milliseconds >= 0, image.milliseconds < Int64.max, !image.file.hasPrefix("/"), url.path.hasPrefix(root), url.pathExtension.lowercased() == "png",
                  FileManager.default.fileExists(atPath: url.path) else { throw DoviRemuxerError(localized("Invalid or missing TopSubs image: \(image.file)")) }
        }
        return index
    }
    public func data() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
