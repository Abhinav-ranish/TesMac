import Foundation
import Network

/// One car browser connected over WebSocket.
final class Client {
    let id = UUID()
    let connection: NWConnection
    let host: String
    var authed = false
    var wantsJPEG = false
    var audioOn = false
    var needsKeyframe = true
    var sentInit = false
    /// Bytes handed to the socket and not yet confirmed sent. Used to drop video when the link backs up.
    var pendingBytes = 0
    var parser = WebSocket.Parser()

    init(connection: NWConnection, host: String) {
        self.connection = connection
        self.host = host
    }
}

protocol StreamServerDelegate: AnyObject {
    /// Called on the server queue after a client authenticates.
    func serverClientJoined(_ client: Client)
    /// Called on the server queue for every JSON control message from an authenticated client.
    func server(_ client: Client, sent message: [String: Any])
    /// Called on the server queue whenever the authenticated client set changes.
    func serverClientsChanged(count: Int)
}

/// Single-port HTTP/1.1 + WebSocket server on Network.framework.
/// Serves the car page from `webRoot` and upgrades `/ws` to a WebSocket.
final class StreamServer {
    let queue = DispatchQueue(label: "tesmac.server", qos: .userInteractive)
    weak var delegate: StreamServerDelegate?
    private(set) var port: UInt16 = 0
    var pin: String

    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]
    private var failures: [String: (count: Int, until: Date)] = [:]
    private let webRoot: URL
    private let preferredPorts: [UInt16]
    var onPortReady: ((UInt16) -> Void)?

    /// Video frames are dropped for a client whose unsent backlog exceeds this.
    private let maxBacklog = 2_000_000

    init(webRoot: URL, pin: String, ports: [UInt16] = [80, 8899, 8900]) {
        self.webRoot = webRoot
        self.pin = pin
        self.preferredPorts = ports
    }

    func start() { queue.async { self.listen(index: 0) } }

    func stop() {
        queue.async {
            let listener = self.listener
            self.listener = nil
            listener?.newConnectionHandler = nil
            listener?.stateUpdateHandler = nil
            listener?.cancel()
            let clients = Array(self.clients.values)
            self.clients.removeAll()
            for client in clients {
                client.connection.stateUpdateHandler = nil
                client.connection.cancel()
            }
            self.port = 0
            self.publishCount()
        }
    }

    private func listen(index: Int) {
        guard index < preferredPorts.count else {
            NSLog("TesMac: no free port in \(preferredPorts)")
            return
        }
        let p = preferredPorts[index]
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
            }
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: p) ?? .any)
            l.newConnectionHandler = { [weak self, weak l] conn in
                guard let self, let l, self.listener === l else { conn.cancel(); return }
                self.accept(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listener === l else { return }
                let failure: NWError
                switch state {
                case .ready:
                    guard let bound = l.port?.rawValue else { return }
                    self.port = bound
                    NSLog("TesMac: listening on port \(bound)")
                    self.onPortReady?(bound)
                    return
                case .failed(let error):
                    failure = error
                case .waiting(.posix(let code)) where code == .EADDRINUSE || code == .EACCES:
                    failure = .posix(code)
                default:
                    return
                }
                NSLog("TesMac: port \(p) failed: \(failure)")
                self.listener = nil
                l.newConnectionHandler = nil
                l.stateUpdateHandler = nil
                l.cancel()
                self.listen(index: index + 1)
            }
            listener = l
            l.start(queue: queue)
        } catch {
            NSLog("TesMac: cannot listen on \(p): \(error)")
            listen(index: index + 1)
        }
    }

    // MARK: HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if error != nil || (done && data == nil) { conn.cancel(); return }
            if buf.count > 32_768 { conn.cancel(); return }
            guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
                self.readRequest(conn, buffer: buf)
                return
            }
            let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
            self.handle(head: head, conn: conn)
        }
    }

    private func handle(head: String, conn: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, parts[0] == "GET" else {
            respond(conn, status: "405 Method Not Allowed", type: "text/plain", body: Data("method not allowed".utf8))
            return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let path = String(parts[1].split(separator: "?", maxSplits: 1).first ?? "/")

        if path == "/ws" {
            guard headers["upgrade"]?.lowercased() == "websocket", let key = headers["sec-websocket-key"] else {
                respond(conn, status: "400 Bad Request", type: "text/plain", body: Data("expected websocket".utf8))
                return
            }
            // Only the page this server served may open the socket.
            if let origin = headers["origin"] {
                guard let host = headers["host"],
                      let expected = URLComponents(string: "http://\(host)"),
                      let actual = URLComponents(string: origin),
                      actual.scheme?.lowercased() == "http",
                      let expectedHost = expected.host?.lowercased(),
                      actual.host?.lowercased() == expectedHost,
                      (actual.port ?? 80) == (expected.port ?? 80) else {
                    respond(conn, status: "403 Forbidden", type: "text/plain", body: Data("bad origin".utf8))
                    return
                }
            }
            upgrade(conn, key: key)
            return
        }

        let files: [String: (String, String)] = [
            "/": ("index.html", "text/html; charset=utf-8"),
            "/index.html": ("index.html", "text/html; charset=utf-8"),
            "/app.js": ("app.js", "application/javascript; charset=utf-8"),
            "/style.css": ("style.css", "text/css; charset=utf-8"),
        ]
        guard let (name, type) = files[path],
              let body = try? Data(contentsOf: webRoot.appendingPathComponent(name)) else {
            respond(conn, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8))
            return
        }
        respond(conn, status: "200 OK", type: type, body: body)
    }

    private func respond(_ conn: NWConnection, status: String, type: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: WebSocket

    private func upgrade(_ conn: NWConnection, key: String) {
        let resp = "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(WebSocket.acceptKey(for: key))\r\n\r\n"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
        let host: String
        if case let .hostPort(h, _) = conn.endpoint { host = "\(h)" } else { host = "?" }
        let client = Client(connection: conn, host: host)
        clients[client.id] = client
        conn.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .failed, .cancelled:
                client.connection.stateUpdateHandler = nil
                self.drop(client)
                client.connection.cancel()
            default:
                break
            }
        }
        readFrames(client)
        // Unauthenticated sockets get 20 seconds to send the PIN.
        queue.asyncAfter(deadline: .now() + 20) { [weak client] in
            guard let client, !client.authed else { return }
            client.connection.cancel()
        }
    }

    private func readFrames(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    for msg in try client.parser.feed(data) { self.handle(msg, from: client) }
                } catch {
                    client.connection.cancel()
                    return
                }
            }
            if error != nil || done { client.connection.cancel(); return }
            self.readFrames(client)
        }
    }

    private func handle(_ msg: WebSocket.Message, from client: Client) {
        switch msg.opcode {
        case .ping:
            rawSend(client, WebSocket.frame(.pong, msg.payload))
        case .close:
            rawSend(client, WebSocket.frame(.close, Data()))
            client.connection.cancel()
        case .text:
            guard let obj = try? JSONSerialization.jsonObject(with: msg.payload) as? [String: Any],
                  let t = obj["t"] as? String else { return }
            if !client.authed {
                guard t == "auth" else { return }
                authenticate(client, obj)
                return
            }
            delegate?.server(client, sent: obj)
        default:
            break
        }
    }

    private func authenticate(_ client: Client, _ obj: [String: Any]) {
        let now = Date()
        if let f = failures[client.host], f.count >= 5, f.until > now {
            sendJSON(client, ["t": "auth", "ok": false, "error": "Too many wrong PINs. Wait a minute."])
            return
        }
        guard (obj["pin"] as? String) == pin else {
            let prev = failures[client.host]?.count ?? 0
            failures[client.host] = (prev + 1, now.addingTimeInterval(60))
            sendJSON(client, ["t": "auth", "ok": false, "error": "Wrong PIN"])
            return
        }
        failures[client.host] = nil
        client.authed = true
        publishCount()  // before the delegate, so the engine sees a viewer when it starts capture
        delegate?.serverClientJoined(client)
        delegate?.server(client, sent: obj)  // carries viewport size + capabilities
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        if client.authed { publishCount() }
    }

    var authedCount: Int { clients.values.filter { $0.authed }.count }

    /// Safe to read from any thread (the UI and engine use it).
    var liveViewers: Int { countLock.lock(); defer { countLock.unlock() }; return _liveViewers }
    private var _liveViewers = 0
    private let countLock = NSLock()
    private func publishCount() {
        let n = authedCount
        countLock.lock(); _liveViewers = n; countLock.unlock()
        delegate?.serverClientsChanged(count: n)
    }
    var authedClients: [Client] { clients.values.filter { $0.authed } }

    // MARK: Sending (call on `queue`)

    private func rawSend(_ client: Client, _ data: Data) {
        client.pendingBytes += data.count
        client.connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.queue.async { client.pendingBytes -= data.count }
        })
    }

    func sendJSON(_ client: Client, _ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        rawSend(client, WebSocket.frame(.text, data))
    }

    func broadcastJSON(_ obj: [String: Any]) {
        for c in authedClients { sendJSON(c, obj) }
    }

    /// Message tags for binary frames: first byte of the payload.
    enum Tag: UInt8 { case initSegment = 1, mediaSegment = 2, jpeg = 3, audio = 4 }

    private func binary(_ tag: Tag, _ payload: Data) -> Data {
        var d = Data([tag.rawValue])
        d.append(payload)
        return WebSocket.frame(.binary, d)
    }

    /// Sends an fMP4 media segment to every H.264 client. Returns true if some client needs a keyframe.
    func broadcastVideo(initSegment: Data?, segment: Data, isKey: Bool) -> Bool {
        var wantKey = false
        let frame = binary(.mediaSegment, segment)
        for c in authedClients where !c.wantsJPEG {
            if c.pendingBytes > maxBacklog {
                // Link is backed up: skip until it drains, then resume at a keyframe
                // (requested by the needsKeyframe branch once the backlog clears).
                c.needsKeyframe = true
                continue
            }
            if c.needsKeyframe {
                guard isKey else { wantKey = true; continue }
                if !c.sentInit {
                    guard let initSegment else { wantKey = true; continue }
                    rawSend(c, binary(.initSegment, initSegment))
                    c.sentInit = true
                }
                c.needsKeyframe = false
            }
            rawSend(c, frame)
        }
        return wantKey
    }

    /// The stream format changed (new resolution or encoder): every client needs a new init segment.
    func resetVideo() {
        for c in clients.values {
            c.sentInit = false
            c.needsKeyframe = true
        }
    }

    private var h264Available = true

    /// When the Mac cannot encode H.264, every car is moved to JPEG frames.
    func setH264Available(_ available: Bool) {
        h264Available = available
        if !available { for client in authedClients { applyH264Availability(to: client) } }
    }

    func applyH264Availability(to client: Client) {
        guard !h264Available, !client.wantsJPEG else { return }
        client.wantsJPEG = true
        sendJSON(client, ["t": "jpeg-required"])
    }

    var hasJPEGClients: Bool { authedClients.contains { $0.wantsJPEG } }
    var hasH264Clients: Bool { authedClients.contains { !$0.wantsJPEG } }
    var hasAudioClients: Bool { authedClients.contains { $0.audioOn } }

    func broadcastJPEG(_ jpeg: Data) {
        let frame = binary(.jpeg, jpeg)
        for c in authedClients where c.wantsJPEG && c.pendingBytes < maxBacklog {
            rawSend(c, frame)
        }
    }

    func broadcastAudio(_ pcm: Data) {
        let frame = binary(.audio, pcm)
        for c in authedClients where c.audioOn && c.pendingBytes < maxBacklog {
            rawSend(c, frame)
        }
    }
}
