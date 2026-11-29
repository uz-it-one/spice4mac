import Foundation
import CSpiceBridge
import EngineIPC

/// One SPICE session inside the sandboxed engine process.
///
/// Bridge callbacks arrive on the protocol thread with borrowed buffers. Each one is copied
/// and handed to `outbox`, a serial queue that owns all event delivery, so the app sees events
/// in protocol order. Frames are coalesced into a shadow surface: at most
/// `EngineLimits.framesInFlight` regions are unacknowledged, and changes made meanwhile are
/// merged into the next region sent.
final class EngineSession: NSObject, EngineCommands, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let outbox = DispatchQueue(label: "org.spice4mac.engine.outbox")
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var started = false
    private var stopReply: (() -> Void)?
    // Protocol thread only.
    private var announced: (x: Int, y: Int, w: Int, h: Int)?
    // Outbox only.
    private var shadow = [UInt8](), width = 0, height = 0
    private var pending: (x0: Int, y0: Int, x1: Int, y1: Int)?
    private var inFlight = 0

    init(connection: NSXPCConnection) { self.connection = connection }

    private var events: EngineEvents? { connection.remoteObjectProxy as? EngineEvents }

    // MARK: Commands (XPC queue)

    func start(_ configuration: EngineConfiguration) {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let strings = [configuration.host, configuration.port, configuration.tlsPort, configuration.password,
                       nil, configuration.caPEM, configuration.subject, configuration.proxy].map { $0.flatMap { strdup($0) } }
        defer {
            // The bridge keeps (and wipes on teardown) its own copy of the ticket.
            if let ticket = strings[3] { memset(ticket, 0, strlen(ticket)) }
            strings.forEach { free($0) }
        }
        func ptr(_ i: Int) -> UnsafePointer<CChar>? { strings[i].map { UnsafePointer($0) } }
        var config = SFConfig(host: ptr(0), port: ptr(1), tls_port: ptr(2), password: ptr(3), ca_file: nil, ca_pem: ptr(5),
                              subject: ptr(6), proxy: ptr(7), insecure: configuration.insecure ? 1 : 0,
                              clipboard: configuration.clipboard ? 1 : 0, audio: configuration.audio ? 1 : 0)
        handle = sf_session_create(&config, engineCallback, Unmanaged.passRetained(self).toOpaque())
    }

    private func withHandle(_ body: (OpaquePointer) -> Void) {
        lock.lock(); let h = handle; lock.unlock()
        if let h { body(h) }
    }
    func key(_ code: UInt32, pressed: Bool) { withHandle { sf_key($0, code, pressed ? 1 : 0) } }
    func pointer(x: Int32, y: Int32, buttons: Int32, relative: Bool) { withHandle { sf_pointer($0, x, y, buttons, relative ? 1 : 0) } }
    func button(_ button: Int32, pressed: Bool, buttons: Int32) { withHandle { sf_button($0, button, pressed ? 1 : 0, buttons) } }
    func releaseKeys() { withHandle { sf_release_keys($0) } }
    func resolution(width: Int32, height: Int32) { withHandle { sf_resolution($0, width, height) } }
    func clipboard(_ text: Data) {
        guard text.count <= EngineLimits.maxClipboardBytes else { return }
        withHandle { h in text.withUnsafeBytes { sf_clipboard(h, $0.bindMemory(to: UInt8.self).baseAddress, text.count) } }
    }

    func stop(reply: @escaping () -> Void) {
        lock.lock()
        let h = handle; handle = nil; stopReply = reply
        lock.unlock()
        if let h { sf_session_destroy(h) } else { finish() }
    }

    /// Runs after the bridge reported SF_DESTROYED (or when no session was started).
    private func finish() {
        outbox.async { [self] in
            lock.lock(); let reply = stopReply; stopReply = nil; lock.unlock()
            reply?()
            // Leave time for the reply to be delivered, then end the process: one session per process.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(0) }
        }
    }

    // MARK: Bridge events (protocol thread)

    fileprivate func handle(event: Int32, _ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32, _ bytes: UnsafePointer<UInt8>?, _ size: Int) {
        let data = { bytes.map { Data(bytes: $0, count: size) } ?? Data() }
        switch Int(event) {
        case Int(SF_DIRTY):
            announced = (Int(a), Int(b), Int(c), Int(d))
        case Int(SF_FRAME):
            frame(width: Int(a), height: Int(b), stride: Int(c), bytes: bytes, size: size)
        case Int(SF_STATE):
            let text = String(decoding: data(), as: UTF8.self)
            outbox.async { self.events?.state(text) }
        case Int(SF_ERROR):
            let text = String(decoding: data(), as: UTF8.self)
            outbox.async { self.events?.failure(text) }
        case Int(SF_CURSOR):
            let pixels = data()
            outbox.async { self.events?.cursor(width: a, height: b, hotX: c, hotY: d, pixels: pixels) }
        case Int(SF_AGENT): outbox.async { self.events?.agent(a != 0) }
        case Int(SF_MOUSE): outbox.async { self.events?.mouseMode(server: a != 0) }
        case Int(SF_CLIPBOARD):
            let text = data()
            outbox.async { self.events?.clipboard(text) }
        case Int(SF_AUDIO_START): outbox.async { self.events?.audioStart(rate: a, channels: b) }
        case Int(SF_AUDIO_DATA):
            let samples = data()
            outbox.async { self.events?.audioData(samples) }
        case Int(SF_AUDIO_STOP): outbox.async { self.events?.audioStop() }
        case Int(SF_CLEAR):
            announced = nil
            outbox.async { [self] in
                shadow = []; width = 0; height = 0; pending = nil
                events?.cleared()
            }
        case Int(SF_DESTROYED):
            Unmanaged.passUnretained(self).release()
            finish()
        default: break
        }
    }

    /// Copies the announced region out of the borrowed frame and merges it into the shadow.
    private func frame(width w: Int, height h: Int, stride: Int, bytes: UnsafePointer<UInt8>?, size: Int) {
        guard let bytes, EngineValidation.surface(width: w, height: h), stride >= w * 4, size >= stride * h else { return }
        var rect = announced ?? (0, 0, w, h)
        announced = nil
        let x0 = max(0, min(rect.x, w)), y0 = max(0, min(rect.y, h))
        rect = (x0, y0, max(0, min(rect.x + rect.w, w) - x0), max(0, min(rect.y + rect.h, h) - y0))
        if rect.w == 0 || rect.h == 0 { rect = (0, 0, w, h) }
        let row = rect.w * 4
        var region = Data(count: row * rect.h)
        region.withUnsafeMutableBytes { dst in
            for y in 0..<rect.h { memcpy(dst.baseAddress! + y * row, bytes + (rect.y + y) * stride + rect.x * 4, row) }
        }
        let r = rect
        outbox.async { [self] in
            if width != w || height != h {
                shadow = [UInt8](repeating: 0, count: w * h * 4); width = w; height = h
                pending = (0, 0, w, h)
            }
            shadow.withUnsafeMutableBytes { dst in
                region.withUnsafeBytes { src in
                    for y in 0..<r.h { memcpy(dst.baseAddress! + ((r.y + y) * w + r.x) * 4, src.baseAddress! + y * row, row) }
                }
            }
            let merged = pending.map { (min($0.x0, r.x), min($0.y0, r.y), max($0.x1, r.x + r.w), max($0.y1, r.y + r.h)) }
            pending = merged ?? (r.x, r.y, r.x + r.w, r.y + r.h)
            sendPending()
        }
    }

    /// Outbox only.
    private func sendPending() {
        guard inFlight < EngineLimits.framesInFlight, let p = pending, width > 0, let events else { return }
        pending = nil
        let w = p.x1 - p.x0, h = p.y1 - p.y0, row = w * 4
        var pixels = Data(count: row * h)
        pixels.withUnsafeMutableBytes { dst in
            shadow.withUnsafeBytes { src in
                for y in 0..<h { memcpy(dst.baseAddress! + y * row, src.baseAddress! + ((p.y0 + y) * width + p.x0) * 4, row) }
            }
        }
        inFlight += 1
        events.frame(width: Int32(width), height: Int32(height), x: Int32(p.x0), y: Int32(p.y0), w: Int32(w), h: Int32(h), pixels: pixels) { [weak self] in
            guard let self else { return }
            self.outbox.async { self.inFlight -= 1; self.sendPending() }
        }
    }
}

private let engineCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, Int32, UnsafePointer<UInt8>?, Int) -> Void = { context, event, a, b, c, d, bytes, size in
    guard let context else { return }
    Unmanaged<EngineSession>.fromOpaque(context).takeUnretainedValue().handle(event: event, a, b, c, d, bytes, size)
}
