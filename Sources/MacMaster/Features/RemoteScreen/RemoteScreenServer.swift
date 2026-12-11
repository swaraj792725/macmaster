import Foundation
import Network
import CryptoKit

/// Tiny HTTP + WebSocket server for Remote Screen. Foundation / Network / CryptoKit only, so it can be tested on its own.
///
/// Security model: nothing listens until `start`. Only private, link-local and loopback peers are accepted. A viewer
/// must send the PIN, may be asked to be approved on this Mac, and only one viewer is served at a time.
final class RemoteScreenServer: @unchecked Sendable {
    struct Config {
        var port: UInt16 = 7480
        var pin: String = "000000"
        var askApproval = true
        var allowControl: @Sendable () -> Bool = { false }
    }

    enum Phase { case http, unauth, pending, active }

    final class Conn {
        let id = UUID()
        let nw: NWConnection
        let ip: String
        var phase: Phase = .http
        var buffer = Data()
        var isWebSocket = false
        var lastRx = Date()
        var timeout: DispatchWorkItem?
        private let lock = NSLock()
        private var _inflight = 0
        var inflight: Int { lock.lock(); defer { lock.unlock() }; return _inflight }
        func add(_ d: Int) { lock.lock(); _inflight += d; lock.unlock() }
        init(_ nw: NWConnection, ip: String) { self.nw = nw; self.ip = ip }
    }

    // Callbacks (invoked on the server queue).
    var onListenerState: (@Sendable (_ ready: Bool, _ error: String?) -> Void)?
    /// (ip, active) of the current viewer, or nil.
    var onViewer: (@Sendable (_ ip: String?, _ active: Bool) -> Void)?
    var onRequestApproval: (@Sendable (_ ip: String, _ reply: @escaping @Sendable (Bool) -> Void) -> Void)?
    var onCancelApproval: (@Sendable () -> Void)?
    var onActive: (@Sendable (_ active: Bool) -> Void)?
    var onInput: (@Sendable ([String: Any]) -> Void)?
    var onActivity: (@Sendable () -> Void)?
    var onLatency: (@Sendable (Double) -> Void)?
    var onLockout: (@Sendable (Date?) -> Void)?
    var onFrameSent: (@Sendable (_ seconds: Double, _ bytes: Int) -> Void)?

    private let queue = DispatchQueue(label: "mm.remote.server")
    private var config = Config()
    private var listener: NWListener?
    private var conns: [UUID: Conn] = [:]
    private var viewer: Conn?
    private var failures = 0
    private var lockedUntil: Date?
    private var pingTimer: DispatchSourceTimer?

    // Counters for stats (read from any queue).
    private let statLock = NSLock()
    private var _frames = 0, _bytes = 0
    func takeCounters() -> (frames: Int, bytes: Int) {
        statLock.lock(); defer { statLock.unlock() }
        let r = (_frames, _bytes); _frames = 0; _bytes = 0; return r
    }

    static let maxConnections = 8
    static let maxFailures = 5
    static let lockSeconds: TimeInterval = 60

    // MARK: Lifecycle

    func start(_ cfg: Config) {
        queue.async { [self] in
            guard listener == nil else { return }
            config = cfg
            failures = 0; lockedUntil = nil
            guard let port = NWEndpoint.Port(rawValue: cfg.port) else {
                onListenerState?(false, "Invalid port."); return
            }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let l = try? NWListener(using: params, on: port) else {
                onListenerState?(false, "Could not listen on port \(cfg.port)."); return
            }
            l.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready: self.onListenerState?(true, nil)
                case .failed(let e):
                    self.onListenerState?(false, "Port \(cfg.port) unavailable (\(e.localizedDescription)).")
                    self.queue.async { self.shutdown() }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            listener = l
            l.start(queue: queue)
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 2, repeating: 2)
            t.setEventHandler { [weak self] in self?.pingViewer() }
            t.resume(); pingTimer = t
        }
    }

    func stop() { queue.async { [self] in shutdown() } }

    private func shutdown() {
        listener?.cancel(); listener = nil
        pingTimer?.cancel(); pingTimer = nil
        let wasActive = viewer?.phase == .active
        for c in conns.values { c.timeout?.cancel(); c.nw.cancel() }
        conns.removeAll(); viewer = nil
        if wasActive { onActive?(false) }
        onViewer?(nil, false)
    }

    // MARK: Accept

    private func accept(_ nw: NWConnection) {
        guard conns.count < Self.maxConnections, case let .hostPort(host, _) = nw.endpoint,
              Net.isAllowed(host) else { nw.cancel(); return }
        let c = Conn(nw, ip: Net.display(host))
        conns[c.id] = c
        nw.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .failed, .cancelled: self.drop(c)
            default: break
            }
        }
        nw.start(queue: queue)
        arm(c, seconds: 10)
        receive(c)
    }

    private func arm(_ c: Conn, seconds: TimeInterval) {
        c.timeout?.cancel()
        let w = DispatchWorkItem { [weak self, weak c] in if let c { self?.close(c) } }
        c.timeout = w
        queue.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func receive(_ c: Conn) {
        c.nw.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak c] data, _, done, err in
            guard let self, let c, self.conns[c.id] != nil else { return }
            if let data, !data.isEmpty {
                c.lastRx = Date()
                c.buffer.append(data)
                self.process(c)
            }
            if done || err != nil { self.drop(c); return }
            if self.conns[c.id] != nil { self.receive(c) }
        }
    }

    private func drop(_ c: Conn) {
        guard conns.removeValue(forKey: c.id) != nil else { return }
        c.timeout?.cancel()
        c.nw.cancel()
        if viewer === c {
            let wasActive = c.phase == .active
            let wasPending = c.phase == .pending
            viewer = nil
            if wasPending { onCancelApproval?() }
            if wasActive { onActive?(false) }
            onViewer?(nil, false)
        }
    }

    private func close(_ c: Conn, code: UInt16 = 1000) {
        if c.isWebSocket {
            var p = Data([UInt8(code >> 8), UInt8(code & 0xff)])
            p.insert(contentsOf: [0x88, UInt8(p.count)], at: 0)
            c.nw.send(content: p, completion: .contentProcessed { [weak self] _ in self?.queue.async { self?.drop(c) } })
            // Safety net in case the send never completes.
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.drop(c) }
        } else {
            drop(c)
        }
    }

    // MARK: HTTP

    private func process(_ c: Conn) {
        if c.phase == .http { processHTTP(c) } else { processFrames(c) }
    }

    private func processHTTP(_ c: Conn) {
        let term = Data("\r\n\r\n".utf8)
        guard let r = c.buffer.range(of: term) else {
            if c.buffer.count > 16 * 1024 { drop(c) }
            return
        }
        let head = String(decoding: c.buffer[c.buffer.startIndex..<r.lowerBound], as: UTF8.self)
        c.buffer.removeSubrange(c.buffer.startIndex..<r.upperBound)
        var lines = head.components(separatedBy: "\r\n")
        let reqLine = lines.removeFirst().split(separator: " ")
        var h: [String: String] = [:]
        for l in lines {
            if let i = l.firstIndex(of: ":") {
                h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard reqLine.count >= 2, reqLine[0] == "GET" else {
            respond(c, status: "405 Method Not Allowed", type: "text/plain", body: Data("Method not allowed".utf8)); return
        }
        let path = String(reqLine[1]).split(separator: "?").first.map(String.init) ?? "/"

        if path == "/ws", h["upgrade"]?.lowercased() == "websocket", let key = h["sec-websocket-key"] {
            // Reject cross-site WebSocket hijacking: Origin (if sent) must match Host.
            if let origin = h["origin"] {
                let oh = URL(string: origin).flatMap { u -> String? in
                    guard let host = u.host else { return nil }
                    return u.port.map { "\(host):\($0)" } ?? host
                }
                if oh == nil || oh != h["host"] {
                    respond(c, status: "403 Forbidden", type: "text/plain", body: Data("Forbidden".utf8)); return
                }
            }
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            c.nw.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
            c.isWebSocket = true; c.phase = .unauth
            arm(c, seconds: 45)   // must authenticate within this time
            if !c.buffer.isEmpty { processFrames(c) }
        } else if path == "/" || path == "/index.html" {
            respond(c, status: "200 OK", type: "text/html; charset=utf-8", body: Data(RemoteScreenViewerPage.html.utf8))
        } else {
            respond(c, status: "404 Not Found", type: "text/plain", body: Data("Not found".utf8))
        }
    }

    private func respond(_ c: Conn, status: String, type: String, body: Data) {
        let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src ws: wss:; img-src blob: data:"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: \(csp)\r\nConnection: close\r\n\r\n"
        var d = Data(head.utf8); d.append(body)
        c.nw.send(content: d, completion: .contentProcessed { [weak self] _ in self?.queue.async { self?.drop(c) } })
    }

    // MARK: WebSocket frames

    private func processFrames(_ c: Conn) {
        while conns[c.id] != nil {
            let b = c.buffer
            guard b.count >= 2 else { return }
            let s = b.startIndex
            let fin = b[s] & 0x80 != 0, op = b[s] & 0x0f
            let masked = b[s + 1] & 0x80 != 0
            var len = Int(b[s + 1] & 0x7f), off = 2
            if len == 126 {
                guard b.count >= 4 else { return }
                len = Int(b[s + 2]) << 8 | Int(b[s + 3]); off = 4
            } else if len == 127 {
                guard b.count >= 10 else { return }
                var l: UInt64 = 0
                for i in 0..<8 { l = l << 8 | UInt64(b[s + 2 + i]) }
                guard l <= 1 << 20 else { close(c, code: 1009); return }
                len = Int(l); off = 10
            }
            guard masked, fin, len <= 1 << 20 else { close(c, code: 1002); return }
            guard b.count >= off + 4 + len else { return }
            let mask = [b[s + off], b[s + off + 1], b[s + off + 2], b[s + off + 3]]
            var payload = Data(count: len)
            for i in 0..<len { payload[i] = b[s + off + 4 + i] ^ mask[i & 3] }
            c.buffer.removeSubrange(s..<(s + off + 4 + len))
            switch op {
            case 1: handleText(c, payload)
            case 8: close(c)
            case 9: sendRaw(c, opcode: 0x0a, payload: payload)
            case 0, 2, 10: break
            default: close(c, code: 1003)
            }
        }
    }

    private func sendRaw(_ c: Conn, opcode: UInt8, payload: Data, completion: (@Sendable (Double) -> Void)? = nil) {
        var f = Data([0x80 | opcode])
        let n = payload.count
        if n < 126 { f.append(UInt8(n)) }
        else if n < 65536 { f.append(126); f.append(UInt8(n >> 8)); f.append(UInt8(n & 0xff)) }
        else { f.append(127); for i in (0..<8).reversed() { f.append(UInt8((n >> (8 * i)) & 0xff)) } }
        f.append(payload)
        let t0 = Date()
        c.nw.send(content: f, completion: .contentProcessed { _ in completion?(Date().timeIntervalSince(t0)) })
    }

    private func sendJSON(_ c: Conn, _ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        sendRaw(c, opcode: 1, payload: d)
    }

    // MARK: Session logic

    private func handleText(_ c: Conn, _ data: Data) {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let t = m["t"] as? String else { return }
        switch c.phase {
        case .unauth:
            guard t == "auth" else { return }
            authenticate(c, pin: m["pin"] as? String ?? "")
        case .pending, .http:
            return
        case .active:
            guard viewer === c else { return }
            switch t {
            case "pong":
                if let ts = m["ts"] as? Double { onLatency?(max(0, Date().timeIntervalSince1970 * 1000 - ts)) }
            case "act": onActivity?()
            case "echo": sendJSON(c, ["t": "echo", "ts": m["ts"] ?? 0])
            case "mm", "md", "mu", "sc", "k", "txt": onActivity?(); onInput?(m)
            default: break
            }
        }
    }

    private func authenticate(_ c: Conn, pin: String) {
        if let until = lockedUntil, until > Date() {
            sendJSON(c, ["t": "locked", "secs": Int(until.timeIntervalSinceNow.rounded(.up))])
            close(c); return
        }
        if lockedUntil != nil { lockedUntil = nil; onLockout?(nil) }
        // Compare every byte so timing does not leak how many digits matched.
        let a = Array(pin.utf8), p = Array(config.pin.utf8)
        var diff = a.count ^ p.count
        for i in 0..<min(a.count, p.count) { diff |= Int(a[i] ^ p[i]) }
        guard diff == 0 else {
            failures += 1
            if failures >= Self.maxFailures {
                failures = 0
                let until = Date().addingTimeInterval(Self.lockSeconds)
                lockedUntil = until; onLockout?(until)
                sendJSON(c, ["t": "locked", "secs": Int(Self.lockSeconds)])
            } else {
                sendJSON(c, ["t": "auth", "ok": false, "left": Self.maxFailures - failures])
            }
            close(c); return
        }
        failures = 0
        if viewer != nil { sendJSON(c, ["t": "busy"]); close(c); return }
        viewer = c; c.phase = .pending
        c.timeout?.cancel()
        onViewer?(c.ip, false)
        guard config.askApproval, let ask = onRequestApproval else { activate(c); return }
        sendJSON(c, ["t": "wait"])
        ask(c.ip) { [weak self, weak c] ok in
            self?.queue.async {
                guard let self, let c, self.viewer === c, c.phase == .pending else { return }
                if ok { self.activate(c) } else { self.sendJSON(c, ["t": "denied"]); self.close(c) }
            }
        }
    }

    private func activate(_ c: Conn) {
        c.phase = .active
        sendJSON(c, ["t": "auth", "ok": true, "ctl": config.allowControl()])
        onViewer?(c.ip, true)
        onActive?(true)
    }

    private func pingViewer() {
        guard let c = viewer, c.phase == .active else { return }
        if Date().timeIntervalSince(c.lastRx) > 20 { close(c); return }
        sendJSON(c, ["t": "ping", "ts": Date().timeIntervalSince1970 * 1000])
    }

    /// Tell the viewer why it is being disconnected, then close.
    func kickViewer(reason: String) {
        queue.async { [self] in
            guard let c = viewer else { return }
            sendJSON(c, ["t": "bye", "reason": reason]); close(c)
        }
    }

    /// Reports input capability changes to the active viewer.
    func announceControl(_ on: Bool) {
        queue.async { [self] in if let c = viewer, c.phase == .active { sendJSON(c, ["t": "ctl", "on": on]) } }
    }

    // MARK: Frames (callable from any queue except the server queue)

    /// True when the viewer can take another frame right now (cheap check so callers can skip encoding).
    func canSendFrame() -> Bool {
        queue.sync { if let c = viewer, c.phase == .active { return c.inflight < 2 } else { return false } }
    }

    /// Sends one JPEG. Dropped (returns false) when the socket is backed up.
    @discardableResult
    func sendFrame(_ jpeg: Data) -> Bool {
        queue.sync {
            guard let c = viewer, c.phase == .active, c.inflight < 2 else { return false }
            c.add(1)
            let n = jpeg.count
            sendRaw(c, opcode: 2, payload: jpeg) { [weak self] secs in
                c.add(-1)
                guard let self else { return }
                self.statLock.lock(); self._frames += 1; self._bytes += n; self.statLock.unlock()
                self.onFrameSent?(secs, n)
            }
            return true
        }
    }
}

/// Address helpers shared by the server and the UI.
enum Net {
    static func isPrivateV4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }

    static func isAllowed(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a): return isPrivateV4(Array(a.rawValue))
        case .ipv6(let a):
            let b = Array(a.rawValue)
            guard b.count == 16 else { return false }
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }          // ::1
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return true }                       // fe80::/10
            if b[0] & 0xfe == 0xfc { return true }                                       // fc00::/7
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return isPrivateV4(Array(b[12..<16])) }
            return false
        default: return false
        }
    }

    static func display(_ host: NWEndpoint.Host) -> String {
        var s = "\(host)"
        if let i = s.firstIndex(of: "%") { s = String(s[..<i]) }
        return s
    }
}
