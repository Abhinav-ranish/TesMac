import Foundation
import CoreMedia
import AudioToolbox
import ScreenCaptureKit

enum CaptureError: Error, LocalizedError {
    case displayNotFound
    var errorDescription: String? { "The virtual display did not appear in ScreenCaptureKit." }
}

/// Captures one display (video) plus system audio with ScreenCaptureKit.
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let videoQueue = DispatchQueue(label: "tesmac.video", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "tesmac.audio", qos: .userInteractive)

    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    /// Interleaved little-endian Int16 PCM plus its sample rate.
    var onAudio: ((Data, Int) -> Void)?
    var onStop: ((Error?) -> Void)?

    private var stream: SCStream?

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int) async throws {
        var display: SCDisplay?
        // A new virtual display takes a moment to show up in the shareable content list.
        for _ in 0..<40 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            display = content.displays.first { $0.displayID == displayID }
            if display != nil { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let display else { throw CaptureError.displayNotFound }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 6
        config.showsCursor = true
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: rawStatus) == .complete,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onVideo?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        case .audio:
            if let (pcm, rate) = Capturer.interleavedInt16(sampleBuffer) { onAudio?(pcm, rate) }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("TesMac: capture stopped: \(error)")
        self.stream = nil
        onStop?(error)
    }

    /// ScreenCaptureKit delivers Float32, usually non-interleaved. Converts to stereo Int16 LE.
    static func interleavedInt16(_ sb: CMSampleBuffer) -> (Data, Int)? {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return nil }
        let channels = Int(asbd.mChannelsPerFrame)
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0

        var out = Data(count: frames * 2 * MemoryLayout<Int16>.size)
        do {
            try sb.withAudioBufferList { list, _ in
                out.withUnsafeMutableBytes { raw in
                    let dst = raw.bindMemory(to: Int16.self)
                    func sample(_ ch: Int, _ i: Int) -> Float {
                        let c = min(ch, channels - 1)
                        if planar {
                            guard c < list.count, let p = list[c].mData else { return 0 }
                            return p.assumingMemoryBound(to: Float.self)[i]
                        } else {
                            guard let p = list[0].mData else { return 0 }
                            return p.assumingMemoryBound(to: Float.self)[i * channels + c]
                        }
                    }
                    for i in 0..<frames {
                        for ch in 0..<2 {
                            let v = max(-1, min(1, sample(ch, i)))
                            dst[i * 2 + ch] = Int16(v * 32_767).littleEndian
                        }
                    }
                }
            }
        } catch {
            return nil
        }
        return (out, Int(asbd.mSampleRate))
    }
}
