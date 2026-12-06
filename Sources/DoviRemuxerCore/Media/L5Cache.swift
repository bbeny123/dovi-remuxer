import Foundation

/// Session results contain paths and L5 values, never decoded full-resolution images.
final class L5Cache: @unchecked Sendable {
    private struct Seek: Hashable {
        let source: FileStamp
        let seconds: Double
        let toneMap: HDRToneMap
        let temp: URL
    }
    private struct Detection: Hashable {
        let source: FileStamp
        let settings: L5DetectionSettings
    }
    private let lock = NSLock()
    private var seeks = LRUCache<Seek, Double>(capacity: 512)
    private var detections = LRUCache<Detection, L5Detection>(capacity: 64)

    func seek(source: FileStamp, seconds: Double, toneMap: HDRToneMap, temp: URL) -> Double {
        lock.withLock { seeks[Seek(source: source, seconds: seconds, toneMap: toneMap, temp: temp.standardizedFileURL)] ?? seconds }
    }
    func remember(_ frame: CapturedFrame, source: FileStamp, seek: Double, toneMap: HDRToneMap, temp: URL) {
        let displayedTime = (frame.seconds * frame.video.fps).rounded() / frame.video.fps
        lock.withLock {
            for time in [frame.seconds, displayedTime] {
                seeks[Seek(source: source, seconds: time, toneMap: toneMap, temp: temp.standardizedFileURL)] = seek
            }
        }
    }
    func detection(source: FileStamp, settings: L5DetectionSettings) -> L5Detection? {
        let result = lock.withLock { detections[Detection(source: source, settings: settings)] }
        guard let result, result.samples.allSatisfy({ $0.frame?.isCurrent == true }) else { return nil }
        return result
    }
    func remember(_ result: L5Detection, source: FileStamp, settings: L5DetectionSettings) {
        // A failed capture may be transient; let the next Detect retry missing samples.
        guard result.samples.allSatisfy({ $0.frame != nil }) else { return }
        lock.withLock { detections[Detection(source: source, settings: settings)] = result }
    }
}
