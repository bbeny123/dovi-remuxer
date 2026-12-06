import Foundation

let applicationResources: Bundle = {
    let name = "DoviRemuxer_DoviRemuxerCore"
    let url = Bundle.main.url(forResource: name, withExtension: "bundle")
        ?? Bundle.main.bundleURL.appendingPathComponent(name + ".bundle", isDirectory: true)
    guard let bundle = Bundle(url: url) else {
        fatalError("Missing resource bundle at \(url.path)")
    }
    return bundle
}()

/// Uses the shared resource bundle for GUI, logs and errors, including native interpolation.
public func localized(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: applicationResources)
}
