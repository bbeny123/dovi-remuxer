import Foundation
import Synchronization

public enum EditorJSON {
    private static let results = Mutex(LRUCache<FileStamp, Result<URL?, Error>>(capacity: 32))

    public static func validate(_ file: URL) throws {
        _ = try sourceRPU(in: file)
    }

    static func sourceRPU(in file: URL) throws -> URL? {
        do {
            let stamp = try FileStamp(file)
            if let cached = results.withLock({ $0[stamp] }) { return try cached.get() }
            let result = Result<URL?, Error> {
                guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                    throw DoviRemuxerError(localized("JSON must be an object."))
                }
                let source = try sourceRPU(in: object)
                guard try FileStamp(file) == stamp else { throw DoviRemuxerError(localized("Editor JSON changed while reading. Choose the file again.")) }
                return source
            }
            results.withLock { $0[stamp] = result }
            return try result.get()
        } catch { throw DoviRemuxerError(localized("Invalid editor JSON") + ": " + error.localizedDescription) }
    }

    static func sourceRPU(in object: [String: Any]) throws -> URL? {
        guard let source = object["source_rpu"] as? String else { return nil }
        guard source.hasPrefix("/") else { throw DoviRemuxerError(localized("source_rpu requires an absolute path.")) }
        return URL(fileURLWithPath: source)
    }
}
