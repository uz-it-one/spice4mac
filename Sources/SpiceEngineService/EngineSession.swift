import Foundation
import IOSurface
import CSpiceBridge
import EngineIPC

/// One SPICE session inside the sandboxed engine process.
///
/// Bridge callbacks arrive on the protocol thread with borrowed buffers; events are handed to
/// `outbox`, a serial queue that owns delivery, so the app sees them in protocol order.
/// Frames go through a ring of IOSurfaces shared with the app: each frame is written into a
/// surface the app has released (only the region that surface is missing), and the app reads
/// it in place. When every surface is held, the change is remembered and the bridge is asked
/// to present again as soon as one comes back.
final class EngineSession: NSObject, EngineCommands, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let outbox = DispatchQueue(label: "org.spice4mac.engine.outbox")
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var started = false
    private var stopReply: (() -> Void)?
    // Protocol thread only.
    private var announced: (x: Int, y: Int, w: Int, h: Int)?
    // Guarded by `lock`: the surface ring (written on the protocol thread, released from XPC).
    private struct Slot { let surface: IOSurface; var held = false; var stale: Box? = nil }
    private var ring: [Slot] = [], ringGeneration: UInt32 = 0, width = 0, height = 0
    /// Changes no surface received because all were held.
    private var missed: Box?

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
    func release(generation: UInt32, index: Int32) {
        lock.lock()
        guard generation == ringGeneration, ring.indices.contains(Int(index)) else { lock.unlock(); return }
        ring[Int(index)].held = false
        let pending = missed, h = handle
        lock.unlock()
        if let pending, let h { sf_refresh(h, Int32(pending.x0), Int32(pending.y0), Int32(pending.x1 - pending.x0), Int32(pending.y1 - pending.y0)) }
    }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { terminateEngine() }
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
            lock.lock(); ring = []; width = 0; height = 0; missed = nil; lock.unlock()
            outbox.async { self.events?.cleared() }
        case Int(SF_DESTROYED):
            Unmanaged.passUnretained(self).release()
            finish()
        default: break
        }
    }

    /// Writes the borrowed frame into a free shared surface and presents it.
    private func frame(width w: Int, height h: Int, stride: Int, bytes: UnsafePointer<UInt8>?, size: Int) {
        guard let bytes, EngineValidation.surface(width: w, height: h), stride >= w * 4, size >= stride * h else { return }
        let full = Box(x0: 0, y0: 0, x1: w, y1: h)
        var dirty = announced.map { Box(x0: $0.x, y0: $0.y, x1: $0.x + $0.w, y1: $0.y + $0.h).clamped(to: full) } ?? full
        announced = nil
        if dirty.isEmpty { dirty = full }
        lock.lock()
        if w != width || h != height || ring.isEmpty {
            let surfaces = (0..<EngineLimits.surfacesPerRing).compactMap { _ in
                IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: EngineLimits.surfacePixelFormat])
            }
            guard surfaces.count == EngineLimits.surfacesPerRing else {
                lock.unlock()
                outbox.async { self.events?.failure("Unable to allocate display surfaces.") }
                return
            }
            ringGeneration &+= 1; width = w; height = h; missed = nil
            ring = surfaces.map { Slot(surface: $0, stale: full) }
            let generation = ringGeneration
            outbox.async { self.events?.surfaces(generation: generation, width: Int32(w), height: Int32(h), surfaces: surfaces) }
        }
        if let previous = missed { dirty = dirty.union(previous); missed = nil }
        guard let index = ring.firstIndex(where: { !$0.held }) else {
            // Every surface is on screen or queued: remember the change for the next release.
            missed = dirty
            for i in ring.indices { ring[i].stale = ring[i].stale.map { $0.union(dirty) } ?? dirty }
            lock.unlock()
            return
        }
        let region = (ring[index].stale.map { $0.union(dirty) } ?? dirty).clamped(to: full)
        let surface = ring[index].surface
        surface.lock(options: [], seed: nil)
        let base = surface.baseAddress, rowBytes = surface.bytesPerRow, length = (region.x1 - region.x0) * 4
        for y in region.y0..<region.y1 { memcpy(base + y * rowBytes + region.x0 * 4, bytes + y * stride + region.x0 * 4, length) }
        surface.unlock(options: [], seed: nil)
        ring[index].held = true; ring[index].stale = nil
        for i in ring.indices where i != index { ring[i].stale = ring[i].stale.map { $0.union(dirty) } ?? dirty }
        let generation = ringGeneration
        lock.unlock()
        let d = dirty
        outbox.async {
            self.events?.present(generation: generation, index: Int32(index), x: Int32(d.x0), y: Int32(d.y0), w: Int32(d.x1 - d.x0), h: Int32(d.y1 - d.y0))
        }
    }
}

/// Half-open pixel box [x0, x1) × [y0, y1).
private struct Box {
    var x0, y0, x1, y1: Int
    var isEmpty: Bool { x1 <= x0 || y1 <= y0 }
    func union(_ o: Box) -> Box { isEmpty ? o : o.isEmpty ? self : Box(x0: min(x0, o.x0), y0: min(y0, o.y0), x1: max(x1, o.x1), y1: max(y1, o.y1)) }
    func clamped(to b: Box) -> Box { Box(x0: max(x0, b.x0), y0: max(y0, b.y0), x1: min(x1, b.x1), y1: min(y1, b.y1)) }
}

private let engineCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, Int32, UnsafePointer<UInt8>?, Int) -> Void = { context, event, a, b, c, d, bytes, size in
    guard let context else { return }
    Unmanaged<EngineSession>.fromOpaque(context).takeUnretainedValue().handle(event: event, a, b, c, d, bytes, size)
}
