import Foundation
import CoreImage
import CoreVideo
import ImageIO

/// Fallback path for car browsers without Media Source Extensions: scaled JPEG stills.
final class JPEGEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue = DispatchQueue(label: "tesmac.jpeg", qos: .userInitiated)
    private var busy = false
    private var lastEncode = Date.distantPast
    private let lock = NSLock()

    var maxWidth: CGFloat = 1280
    var quality: CGFloat = 0.6
    var maxFPS: Double = 15

    /// Drops the frame if the previous one is still encoding or the frame rate cap is hit.
    func encode(_ pixelBuffer: CVPixelBuffer, completion: @escaping (Data) -> Void) {
        lock.lock()
        let now = Date()
        guard !busy, now.timeIntervalSince(lastEncode) >= 1 / maxFPS else { lock.unlock(); return }
        busy = true
        lastEncode = now
        lock.unlock()

        queue.async { [self] in
            defer { lock.lock(); busy = false; lock.unlock() }
            var image = CIImage(cvPixelBuffer: pixelBuffer)
            let w = image.extent.width
            if w > maxWidth {
                let s = maxWidth / w
                image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
            let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            if let data = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: [key: quality]) {
                completion(data)
            }
        }
    }
}
