import Foundation
import CoreMedia
import CGVirtualDisplayBridge

enum Quality: String, CaseIterable, Identifiable {
    case motion, detail
    var id: String { rawValue }
    var fps: Int { self == .motion ? 60 : 30 }
    var bitrate: Int { self == .motion ? 8_000_000 : 12_000_000 }
    var label: String { self == .motion ? "Motion (60 fps)" : "Detail (sharp text)" }
}

enum TextSize: String, CaseIterable, Identifiable {
    case normal, large, larger
    var id: String { rawValue }
    /// Virtual display resolution relative to the car's screen pixels. Lower = bigger text.
    var scale: Double { switch self { case .normal: 1.0; case .large: 0.8; case .larger: 0.67 } }
    var label: String { switch self { case .normal: "Normal"; case .large: "Large"; case .larger: "Larger" } }
}

/// Owns the virtual display, capture, encoders and server, and wires them together.
/// Lifecycle state is only touched from @MainActor methods; delegate callbacks arrive on the server queue.
final class Engine: StreamServerDelegate {
    let server: StreamServer
    private let capturer = Capturer()
    private let jpeg = JPEGEncoder()
    private let input = InputInjector()

    private var display: TMVirtualDisplay?
    private let pipeline = Pipeline()
    private var teardownWork: DispatchWorkItem?
    private var reconfigureTask: Task<Void, Never>?
    private var requestedSize: (Int, Int) = (1920, 1200)

    private(set) var quality: Quality = .motion
    private(set) var textSize: TextSize = .normal

    @MainActor func setQuality(_ q: Quality) {
        guard q != quality else { return }
        quality = q
        onQuality?(q)
        scheduleReconfigure()
    }

    @MainActor func setTextSize(_ t: TextSize) {
        guard t != textSize else { return }
        textSize = t
        onTextSize?(t)
        scheduleReconfigure()
    }

    /// UI hooks, always called on the main actor.
    var onStatus: ((String) -> Void)?
    var onViewers: ((Int) -> Void)?
    var onPort: ((UInt16) -> Void)?
    var onQuality: ((Quality) -> Void)?
    var onTextSize: ((TextSize) -> Void)?

    init(webRoot: URL, pin: String) {
        server = StreamServer(webRoot: webRoot, pin: pin)
        server.delegate = self
        server.onPortReady = { [weak self] port in
            Task { @MainActor in self?.onPort?(port) }
        }
        let pipeline = self.pipeline
        let server = self.server
        let jpeg = self.jpeg
        capturer.onVideo = { pixelBuffer, pts in
            pipeline.video(pixelBuffer, pts: pts, server: server, jpeg: jpeg)
        }
        capturer.onAudio = { pcm, rate in
            server.queue.async {
                guard server.hasAudioClients else { return }
                var payload = Data()
                var r = UInt32(rate).littleEndian
                withUnsafeBytes(of: &r) { payload.append(contentsOf: $0) }
                payload.append(pcm)
                server.broadcastAudio(payload)
            }
        }
        capturer.onStop = { [weak self] _ in
            Task { @MainActor in self?.onStatus?("Capture stopped. Reconnect the car to restart.") }
        }
    }

    func start() { server.start() }

    @MainActor func shutdown() async {
        reconfigureTask?.cancel()
        await capturer.stop()
        pipeline.setEncoder(nil)
        display = nil
        server.stop()
    }

    // MARK: StreamServerDelegate (server queue)

    func serverClientJoined(_ client: Client) {}

    func server(_ client: Client, sent message: [String: Any]) {
        guard let t = message["t"] as? String else { return }
        switch t {
        case "auth":
            client.wantsJPEG = (message["mse"] as? Bool) == false
            client.audioOn = (message["audio"] as? Bool) == true
            let w = (message["w"] as? NSNumber)?.intValue ?? 1920
            let h = (message["h"] as? NSNumber)?.intValue ?? 1200
            server.sendJSON(client, ["t": "auth", "ok": true])
            pipeline.requestKeyframe()
            Task { @MainActor in self.carConnected(width: w, height: h) }
        case "mode":
            client.wantsJPEG = (message["jpeg"] as? Bool) == true
            client.needsKeyframe = true
            client.sentInit = false
            pipeline.requestKeyframe()
        case "audio":
            client.audioOn = (message["on"] as? Bool) == true
        case "kf":
            client.needsKeyframe = true
            client.sentInit = false
            pipeline.requestKeyframe()
        case "q":
            if let q = Quality(rawValue: message["v"] as? String ?? "") {
                Task { @MainActor in self.setQuality(q) }
            }
        case "view":
            let w = (message["w"] as? NSNumber)?.intValue ?? 1920
            let h = (message["h"] as? NSNumber)?.intValue ?? 1200
            Task { @MainActor in self.carConnected(width: w, height: h) }
        case "size":
            if let ts = TextSize(rawValue: message["v"] as? String ?? "") {
                Task { @MainActor in self.setTextSize(ts) }
            }
        default:
            input.handle(message)
        }
    }

    func serverClientsChanged(count: Int) {
        if count == 0 { input.releaseAll() }
        Task { @MainActor in
            self.onViewers?(count)
            if count == 0 { self.scheduleTeardown() } else { self.teardownWork?.cancel() }
        }
    }

    // MARK: Display lifecycle

    @MainActor private func carConnected(width: Int, height: Int) {
        teardownWork?.cancel()
        requestedSize = (width, height)
        scheduleReconfigure()
    }

    @MainActor private func targetSize() -> (Int, Int) {
        let s = textSize.scale
        func even(_ v: Double) -> Int { max(2, Int(v) & ~1) }
        var w = Double(requestedSize.0) * s
        var h = Double(requestedSize.1) * s
        let maxW = 2560.0, maxH = 1600.0
        let fit = min(1, maxW / w, maxH / h)
        w *= fit; h *= fit
        return (max(even(w), 640), max(even(h), 400))
    }

    @MainActor private func scheduleReconfigure() {
        guard server.liveViewers > 0 || display != nil else { return }
        reconfigureTask?.cancel()
        reconfigureTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)  // coalesce bursts of resize/quality messages
            guard !Task.isCancelled else { return }
            await self.reconfigure()
        }
    }

    @MainActor private func reconfigure() async {
        let (w, h) = targetSize()
        let fps = quality.fps
        await capturer.stop()

        if let display {
            if display.width != UInt32(w) || display.height != UInt32(h) {
                if !display.setWidth(UInt32(w), height: UInt32(h), refreshRate: 60) {
                    onStatus?("macOS refused the \(w)x\(h) display mode.")
                }
            }
        } else {
            guard TMVirtualDisplay.isAvailable() else {
                onStatus?("This macOS version has no virtual display support.")
                return
            }
            guard let made = TMVirtualDisplay(name: "TesMac", width: UInt32(w), height: UInt32(h),
                                              refreshRate: 60, serial: 0x7E5A_0001) else {
                onStatus?("Could not create the virtual display.")
                return
            }
            display = made
        }
        guard let display else { return }
        input.displayID = display.displayID

        let encoder = H264Encoder(width: w, height: h, fps: fps, bitrate: quality.bitrate)
        pipeline.setEncoder(encoder)
        let srv = server
        srv.queue.async { srv.resetVideo() }

        do {
            try await capturer.start(displayID: display.displayID, width: w, height: h, fps: fps)
            onStatus?("Streaming \(w)x\(h) at \(fps) fps")
        } catch {
            onStatus?("Capture failed: \(error.localizedDescription). Check Screen Recording permission.")
        }
    }

    /// Keeps the display a little after the last car leaves, so a quick reconnect doesn't reshuffle windows.
    @MainActor private func scheduleTeardown() {
        teardownWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.server.liveViewers == 0 else { return }
                await self.capturer.stop()
                self.pipeline.setEncoder(nil)
                self.display = nil
                self.input.displayID = 0
                self.onStatus?("Waiting for the car")
            }
        }
        teardownWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }
}

/// Thread-safe glue between the capture queue, the encoder and the server queue.
final class Pipeline {
    private let lock = NSLock()
    private var encoder: H264Encoder?
    private var initSegment: Data?
    private var sequence: UInt32 = 0
    private var firstPTS: CMTime?
    private var lastBuffer: CVPixelBuffer?
    private var lastFrameAt = Date.distantPast
    private var idleTimer: DispatchSourceTimer?
    private weak var server: StreamServer?
    private weak var jpegRef: JPEGEncoder?

    func setEncoder(_ e: H264Encoder?) {
        lock.lock()
        encoder?.invalidate()
        encoder = e
        initSegment = nil
        firstPTS = nil
        lastBuffer = nil
        lock.unlock()
        e?.onFrame = { [weak self] frame in self?.encoded(frame, width: e?.width ?? 0, height: e?.height ?? 0) }
        if e == nil { idleTimer?.cancel(); idleTimer = nil }
    }

    func requestKeyframe() {
        lock.lock()
        let e = encoder
        let buffer = lastBuffer
        let idle = Date().timeIntervalSince(lastFrameAt) > 0.2
        lock.unlock()
        e?.requestKeyframe()
        // A still screen produces no frames, so resubmit the last image to deliver the keyframe now.
        if idle, let buffer, let e { e.encode(buffer, pts: CMClockGetTime(CMClockGetHostTimeClock())) }
    }

    func video(_ pixelBuffer: CVPixelBuffer, pts: CMTime, server: StreamServer, jpeg: JPEGEncoder) {
        lock.lock()
        let e = encoder
        lastBuffer = pixelBuffer
        lastFrameAt = Date()
        self.server = server
        jpegRef = jpeg
        if idleTimer == nil { startIdleTimer() }
        lock.unlock()

        e?.encode(pixelBuffer, pts: pts)
        if server.hasJPEGClients {
            jpeg.encode(pixelBuffer) { data in server.queue.async { server.broadcastJPEG(data) } }
        }
    }

    /// While the screen is still, repeat the last frame twice a second so the car's player
    /// never runs dry and the timeline keeps moving.
    private func startIdleTimer() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stale = Date().timeIntervalSince(self.lastFrameAt) > 0.45
            let e = self.encoder
            let buffer = self.lastBuffer
            let server = self.server
            let jpeg = self.jpegRef
            self.lock.unlock()
            guard stale, let buffer else { return }
            e?.encode(buffer, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            if let server, let jpeg, server.hasJPEGClients {
                jpeg.encode(buffer) { data in server.queue.async { server.broadcastJPEG(data) } }
            }
        }
        idleTimer = t
        t.resume()
    }

    private func encoded(_ frame: H264Encoder.Frame, width: Int, height: Int) {
        lock.lock()
        if let avcC = frame.avcC {
            let fresh = FMP4.initSegment(width: width, height: height, avcC: avcC)
            if fresh != initSegment { initSegment = fresh }
        }
        if firstPTS == nil { firstPTS = frame.pts }
        let elapsed = CMTimeSubtract(frame.pts, firstPTS!)
        let decodeTime = UInt64(max(0, CMTimeGetSeconds(elapsed)) * Double(FMP4.timescale))
        sequence &+= 1
        let fps = max(1, encoder?.fps ?? 60)
        let segment = FMP4.mediaSegment(sequence: sequence, decodeTime: decodeTime,
                                        duration: FMP4.timescale / UInt32(fps),
                                        isKey: frame.isKey, avccSample: frame.avccSample)
        let initSeg = initSegment
        let srv = server
        let codec = frame.avcC.map(FMP4.codecString)
        lock.unlock()

        guard let srv else { return }
        srv.queue.async { [weak self] in
            if frame.isKey, let codec { srv.broadcastJSON(["t": "codec", "codec": codec, "w": width, "h": height]) }
            if srv.broadcastVideo(initSegment: initSeg, segment: segment, isKey: frame.isKey) {
                self?.requestKeyframe()
            }
        }
    }
}
