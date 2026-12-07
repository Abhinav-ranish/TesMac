import Foundation
import CoreMedia
import VideoToolbox

/// Hardware H.264 encoder tuned for low latency: no B-frames, real-time, keyframe on demand.
/// Not thread-safe: call `encode`, `requestKeyframe` and `invalidate` from one serial queue.
final class H264Encoder {
    struct Frame {
        let avccSample: Data  // length-prefixed NAL units, as MP4 stores them
        let isKey: Bool
        let avcC: Data?
    }

    let width: Int
    let height: Int
    let fps: Int

    private var session: VTCompressionSession?
    private var forceKey = true
    private var lastPTS: CMTime?

    init?(width: Int, height: Int, fps: Int, bitrate: Int) {
        self.width = width
        self.height = height
        self.fps = fps

        let lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var made: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: lowLatency as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        if status != noErr || made == nil {
            NSLog("TesMac: low-latency encoder unavailable (\(status)), using default")
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        }
        guard status == noErr, let session = made else {
            NSLog("TesMac: VTCompressionSessionCreate failed \(status)")
            return nil
        }
        self.session = session

        func set(_ key: CFString, _ value: CFTypeRef) {
            let s = VTSessionSetProperty(session, key: key, value: value)
            if s != noErr { NSLog("TesMac: encoder property \(key) rejected (\(s))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) != noErr {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        }
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        let preparation = VTCompressionSessionPrepareToEncodeFrames(session)
        guard preparation == noErr else {
            NSLog("TesMac: encoder preparation failed \(preparation)")
            VTCompressionSessionInvalidate(session)
            self.session = nil
            return nil
        }
    }

    deinit { invalidate() }

    func requestKeyframe() {
        forceKey = true
    }

    /// `completion` runs on a VideoToolbox thread with the encoded frame, or nil if it was dropped.
    func encode(_ pixelBuffer: CVPixelBuffer, completion: @escaping (Frame?) -> Void) {
        guard let session else { return }
        // VideoToolbox needs strictly increasing timestamps; repeated idle frames reuse old buffers.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let pts: CMTime
        if let lastPTS, CMTimeCompare(now, lastPTS) <= 0 {
            pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1_000_000_000))
        } else {
            pts = now
        }
        lastPTS = pts

        let key = forceKey
        forceKey = false
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: props, infoFlagsOut: nil
        ) { status, flags, sampleBuffer in
            guard status == noErr, !flags.contains(.frameDropped), let sampleBuffer else {
                completion(nil)
                return
            }
            completion(H264Encoder.makeFrame(sampleBuffer))
        }
        if status != noErr {
            NSLog("TesMac: encode failed \(status)")
            if key { forceKey = true }
            completion(nil)
        }
    }

    private static func makeFrame(_ sb: CMSampleBuffer) -> Frame? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copied == noErr else { return nil }

        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        var avcC: Data?
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb),
           let atoms = CMFormatDescriptionGetExtension(
               fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
            avcC = atoms["avcC"] as? Data
        }
        return Frame(avccSample: data, isKey: isKey, avcC: avcC)
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}
