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
///
/// Threading: lifecycle state is touched only from @MainActor methods, one lifecycle task at a time.
/// Server delegate callbacks arrive on the server queue and hop to main in order.
final class Engine: StreamServerDelegate {
    let server: StreamServer
    private let capturer: Capturer
    private let pipeline: Pipeline
    private let input = InputInjector()  // touched on the server queue only

    @MainActor private var display: TMVirtualDisplay?
    @MainActor private var lifecycleTask: Task<Void, Never>?
    @MainActor private var shuttingDown = false
    @MainActor private var requestedSize: (Int, Int) = (1920, 1200)
    @MainActor private(set) var quality: Quality = .motion
    @MainActor private(set) var textSize: TextSize = .normal

    /// UI hooks, always called on the main actor.
    var onStatus: ((String) -> Void)?
    var onViewers: ((Int) -> Void)?
    var onPort: ((UInt16) -> Void)?
    var onQuality: ((Quality) -> Void)?
    var onTextSize: ((TextSize) -> Void)?

    init(webRoot: URL, pin: String) {
        let server = StreamServer(webRoot: webRoot, pin: pin)
        let capturer = Capturer()
        let pipeline = Pipeline(queue: capturer.videoQueue, server: server, jpeg: JPEGEncoder())
        self.server = server
        self.capturer = capturer
        self.pipeline = pipeline

        server.delegate = self
        server.onPortReady = { [weak self] port in
            DispatchQueue.main.async { self?.onPort?(port) }
        }
        capturer.onVideo = { buffer, _ in pipeline.video(buffer) }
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
        capturer.onStop = { [weak self] error in
            guard let self else { return }
            self.pipeline.setEncoder(nil, active: false)
            self.onStatus?("Capture stopped: \(error.localizedDescription). Reconnect the car to restart.")
        }
    }

    func start() { server.start() }

    /// Runs `body` on the main actor, preserving the order of calls made from the server queue.
    private func onMain(_ body: @escaping @MainActor (Engine) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { body(self) }
        }
    }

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

    @MainActor func shutdown() async {
        shuttingDown = true
        let previous = lifecycleTask
        previous?.cancel()
        await previous?.value
        await clearDisplay()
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
            server.applyH264Availability(to: client)
            pipeline.requestKeyframe()
            onMain { $0.carConnected(width: w, height: h) }
        case "view":
            let w = (message["w"] as? NSNumber)?.intValue ?? 1920
            let h = (message["h"] as? NSNumber)?.intValue ?? 1200
            onMain { $0.carConnected(width: w, height: h) }
        case "mode":
            client.wantsJPEG = (message["jpeg"] as? Bool) == true
            client.needsKeyframe = true
            client.sentInit = false
            server.applyH264Availability(to: client)
            pipeline.requestKeyframe()
        case "audio":
            client.audioOn = (message["on"] as? Bool) == true
        case "kf":
            client.needsKeyframe = true
            client.sentInit = false
            pipeline.requestKeyframe()
        case "q":
            if let q = Quality(rawValue: message["v"] as? String ?? "") { onMain { $0.setQuality(q) } }
        case "size":
            if let ts = TextSize(rawValue: message["v"] as? String ?? "") { onMain { $0.setTextSize(ts) } }
        default:
            input.handle(message)
        }
    }

    func serverClientsChanged(count: Int) {
        if count == 0 { input.releaseAll() }
        onMain { engine in
            engine.onViewers?(count)
            if count == 0 { engine.scheduleTeardown() }
        }
    }

    // MARK: Display lifecycle (main actor)

    @MainActor private func carConnected(width: Int, height: Int) {
        requestedSize = (width, height)
        scheduleReconfigure()
    }

    @MainActor private func targetSize() -> (Int, Int) {
        let s = textSize.scale
        func even(_ v: Double) -> Int { max(2, Int(v) & ~1) }
        var w = Double(max(requestedSize.0, 1)) * s
        var h = Double(max(requestedSize.1, 1)) * s
        let fit = min(1, 2560 / w, 1600 / h)
        w *= fit; h *= fit
        return (max(even(w), 640), max(even(h), 400))
    }

    /// Replaces the pending lifecycle step. Steps never overlap: each waits for the previous one.
    @MainActor private func replaceLifecycle(after delay: UInt64, _ action: @escaping @MainActor (Engine) async -> Void) {
        guard !shuttingDown else { return }
        let previous = lifecycleTask
        previous?.cancel()
        lifecycleTask = Task { @MainActor [weak self] in
            await previous?.value
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            await action(self)
        }
    }

    @MainActor private func scheduleReconfigure() {
        guard server.liveViewers > 0 else { return }
        replaceLifecycle(after: 300_000_000) { engine in  // coalesce bursts of resize/quality messages
            guard engine.server.liveViewers > 0 else { return }
            await engine.reconfigure()
        }
    }

    /// Keeps the display a little after the last car leaves, so a quick reconnect doesn't reshuffle windows.
    @MainActor private func scheduleTeardown() {
        guard server.liveViewers == 0 else { return }
        replaceLifecycle(after: 20_000_000_000) { engine in
            guard engine.server.liveViewers == 0 else { return }
            await engine.capturer.stop()
            guard !Task.isCancelled, engine.server.liveViewers == 0 else { return }
            engine.removeDisplay()
            engine.onStatus?("Waiting for the car")
        }
    }

    @MainActor private func setInputDisplay(_ id: CGDirectDisplayID) {
        let input = self.input
        server.queue.sync {
            guard input.displayID != id else { return }
            input.releaseAll()
            input.displayID = id
        }
    }

    @MainActor private func removeDisplay() {
        pipeline.setEncoder(nil, active: false)
        setInputDisplay(0)
        display = nil
    }

    @MainActor private func clearDisplay() async {
        await capturer.stop()
        removeDisplay()
    }

    @MainActor private func reconfigure() async {
        let (requestedWidth, requestedHeight) = targetSize()
        let mode = quality
        await capturer.stop()
        pipeline.setEncoder(nil, active: false)
        guard !Task.isCancelled, server.liveViewers > 0 else { return }

        if let display {
            if display.width != UInt32(requestedWidth) || display.height != UInt32(requestedHeight) {
                _ = display.setWidth(UInt32(requestedWidth), height: UInt32(requestedHeight), refreshRate: 60)
            }
        } else {
            guard TMVirtualDisplay.isAvailable() else {
                onStatus?("This macOS version has no virtual display support.")
                return
            }
            guard let made = TMVirtualDisplay(name: "TesMac", width: UInt32(requestedWidth),
                                              height: UInt32(requestedHeight), refreshRate: 60,
                                              serial: 0x7E5A_0001) else {
                onStatus?("Could not create the virtual display.")
                return
            }
            display = made
        }

        guard let display else { return }
        // Use the mode macOS actually accepted, which may differ from the request.
        let width = Int(display.width)
        let height = Int(display.height)
        setInputDisplay(display.displayID)
        let encoder = H264Encoder(width: width, height: height, fps: mode.fps, bitrate: mode.bitrate)
        pipeline.setEncoder(encoder, active: true)

        do {
            try await capturer.start(displayID: display.displayID, width: width, height: height, fps: mode.fps)
            guard !Task.isCancelled else { return }
            if encoder == nil {
                onStatus?("H.264 unavailable. Streaming in image mode.")
            } else if width != requestedWidth || height != requestedHeight {
                onStatus?("macOS refused \(requestedWidth)x\(requestedHeight). Streaming \(width)x\(height).")
            } else {
                onStatus?("Streaming \(width)x\(height) at \(mode.fps) fps")
            }
        } catch {
            pipeline.setEncoder(nil, active: false)
            guard !Task.isCancelled else { return }
            onStatus?("Capture failed: \(error.localizedDescription). Check Screen Recording permission.")
        }
    }
}

/// Glue between capture, the encoder and the server. Everything here runs on the capture video
/// queue, so encode, keyframe requests and encoder replacement never race.
final class Pipeline {
    private let queue: DispatchQueue
    private let server: StreamServer
    private let jpeg: JPEGEncoder
    private var encoder: H264Encoder?
    private var format: (initSegment: Data, codec: String)?
    private var active = false
    private var generation: UInt64 = 0
    private var sequence: UInt32 = 0
    /// MP4 timeline: advances one frame duration per emitted frame and keeps running across
    /// encoder swaps, so the car's SourceBuffer never sees a gap or a jump backwards.
    private var nextDecodeTime: UInt64 = 0
    private var lastBuffer: CVPixelBuffer?
    private var lastFrameAt = DispatchTime.now()
    private var idleTimer: DispatchSourceTimer?

    init(queue: DispatchQueue, server: StreamServer, jpeg: JPEGEncoder) {
        self.queue = queue
        self.server = server
        self.jpeg = jpeg
    }

    /// Called from the engine's main-actor lifecycle. Never call it on `queue`.
    func setEncoder(_ replacement: H264Encoder?, active: Bool) {
        queue.sync {
            generation &+= 1
            idleTimer?.cancel()
            idleTimer = nil
            lastBuffer = nil
            format = nil
            encoder?.invalidate()  // safe: encoder callbacks only queue.async back here
            encoder = replacement
            self.active = active
            let available = !active || replacement != nil
            let server = self.server
            server.queue.async {
                server.resetVideo()
                server.setH264Available(available)
            }
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self, let encoder = self.encoder else { return }
            encoder.requestKeyframe()
            // A still screen produces no frames, so resubmit the last image to deliver the keyframe now.
            if let buffer = self.lastBuffer, self.idleFor(200_000_000) { self.submit(buffer) }
        }
    }

    /// ScreenCaptureKit calls this on `queue`.
    func video(_ buffer: CVPixelBuffer) {
        guard active else { return }
        lastBuffer = buffer
        lastFrameAt = .now()
        if idleTimer == nil {
            // While the screen is still, repeat the last frame twice a second so the car's player stays fed.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let current = generation
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in
                guard let self, self.generation == current,
                      self.idleFor(450_000_000), let buffer = self.lastBuffer else { return }
                self.submit(buffer)
            }
            idleTimer = timer
            timer.resume()
        }
        submit(buffer)
    }

    private func idleFor(_ nanoseconds: UInt64) -> Bool {
        DispatchTime.now().uptimeNanoseconds - lastFrameAt.uptimeNanoseconds >= nanoseconds
    }

    private func submit(_ buffer: CVPixelBuffer) {
        let current = generation
        encoder?.encode(buffer) { [weak self] frame in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.generation == current else { return }
                guard let frame else { self.encoder?.requestKeyframe(); return }
                self.encoded(frame)
            }
        }

        let server = self.server
        guard server.queue.sync(execute: { server.hasJPEGClients }) else { return }
        jpeg.encode(buffer) { [weak self] data in
            self?.queue.async { [weak self] in
                guard let self, self.generation == current else { return }
                server.queue.async { server.broadcastJPEG(data) }
            }
        }
    }

    private func encoded(_ frame: H264Encoder.Frame) {
        guard let encoder else { return }
        let width = encoder.width
        let height = encoder.height
        if let avcC = frame.avcC {
            format = (FMP4.initSegment(width: width, height: height, avcC: avcC), FMP4.codecString(avcC: avcC))
        }
        guard let format else { encoder.requestKeyframe(); return }

        let duration = FMP4.timescale / UInt32(max(encoder.fps, 1))
        sequence &+= 1
        let segment = FMP4.mediaSegment(sequence: sequence, decodeTime: nextDecodeTime, duration: duration,
                                        isKey: frame.isKey, avccSample: frame.avccSample)
        nextDecodeTime += UInt64(duration)

        let server = self.server
        server.queue.async { [weak self] in
            if frame.isKey {
                server.broadcastJSON(["t": "codec", "codec": format.codec, "w": width, "h": height])
            }
            if server.broadcastVideo(initSegment: format.initSegment, segment: segment, isKey: frame.isKey) {
                self?.requestKeyframe()
            }
        }
    }
}
