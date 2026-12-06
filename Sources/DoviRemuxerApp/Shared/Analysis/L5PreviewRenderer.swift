import CoreImage
import ImageIO
import DoviRemuxerCore

/// Serial rendering drops superseded slider requests before doing full-frame work.
actor L5PreviewRenderer {
    private let context = CIContext()
    private var original: (url: URL, image: CGImage)?
    private struct Key: Hashable { let url: URL; let shadows: Double }
    // A decoded 4K frame uses about 32 MB; keep only three recent previews.
    private var previews = LRUCache<Key, CGImage>(capacity: 3)

    func image(_ url: URL, shadows: Double) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = Key(url: url, shadows: shadows)
        if let cached = previews[key] { return cached }
        let image: CGImage
        if let original, original.url == url { image = original.image }
        else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let bitmap = CGContext(data: nil, width: decoded.width, height: decoded.height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: decoded.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            // ImageIO can discard its decode cache; retain actual pixels for scrolling and sample switches.
            bitmap.draw(decoded, in: CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
            guard let rendered = bitmap.makeImage() else { return nil }
            image = rendered; original = (url, image)
        }
        let output: CGImage
        if shadows > 0 {
            let input = CIImage(cgImage: image)
            let adjusted = input.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / (1 + shadows / 25)])
            guard let rendered = context.createCGImage(adjusted, from: input.extent) else { return nil }
            output = rendered
        } else { output = image }
        guard !Task.isCancelled else { return nil }
        previews[key] = output
        return output
    }
}
