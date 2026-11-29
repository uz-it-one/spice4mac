import Foundation
import EngineIPC
import IOSurface

/// What the app learns from the protocol engine, after validation. Internal so tests can
/// drive `NativeSession` without an engine process.
enum EngineEvent: Sendable {
    case state(String)
    case failure(String)
    case cursor(RemoteCursor)
    case agent(Bool)
    case serverMouse(Bool)
    case cleared
    case clipboard(String)
    case audioStart(rate: Int, channels: Int)
    case audioData(Data)
    case audioStop
}

/// The app's end of one engine connection (one session, one engine process).
@MainActor
final class EngineClient {
    private let connection: NSXPCConnection
    private let receiver: EngineReceiver
    private var retiring = false
    private var retired: (() -> Void)?

    init(owner: NativeSession, epoch: UUID, clipboard: Bool) {
        connection = NSXPCConnection(serviceName: engineServiceName)
        receiver = EngineReceiver(owner: owner, epoch: epoch, clipboard: clipboard)
        connection.remoteObjectInterface = EngineInterfaces.commands()
        connection.exportedInterface = EngineInterfaces.events()
        connection.exportedObject = receiver
        let receiver = self.receiver
        // The engine exits when its session ends, so an interruption is how a retiring engine
        // reports that it is gone; for an active one it means the engine crashed or was killed.
        connection.interruptionHandler = { [weak self] in Task { @MainActor in self?.ended() } }
        connection.invalidationHandler = { [weak self] in Task { @MainActor in self?.ended() } }
        receiver.misbehaved = { [weak self] in Task { @MainActor in self?.connection.invalidate() } }
        // Leases end on whichever thread drops the last frame; the proxy is thread-safe.
        receiver.releaseSurface = { [weak connection] generation, index in
            (connection?.remoteObjectProxy as? EngineCommands)?.release(generation: generation, index: index)
        }
        connection.resume()
    }

    var commands: EngineCommands? {
        guard !retiring else { return nil }
        return connection.remoteObjectProxyWithErrorHandler { _ in } as? EngineCommands
    }

    func start(_ configuration: EngineConfiguration) { commands?.start(configuration) }

    /// Stops the session and calls `completion` once the engine process has exited (or after
    /// a timeout), so the next session always gets a fresh process.
    func retire(_ completion: @escaping () -> Void) {
        guard !retiring else { return }
        let proxy = commands
        retiring = true; retired = completion
        receiver.detach()
        proxy?.stop(reply: {})
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.connection.invalidate()
        }
    }

    private func ended() {
        if retiring {
            let completion = retired; retired = nil
            connection.invalidate()
            completion?()
        } else {
            retiring = true
            receiver.deliver(.failure("The protocol engine stopped unexpectedly."))
            connection.invalidate()
        }
    }
}

/// Receives engine events on the connection's queue, validates them (including the shared
/// surfaces' layout) and forwards results to the main actor in arrival order.
final class EngineReceiver: NSObject, EngineEvents, @unchecked Sendable {
    private weak var owner: NativeSession?
    private let epoch: UUID
    private let clipboardEnabled: Bool
    var misbehaved: (() -> Void)?
    var releaseSurface: ((UInt32, Int32) -> Void)?
    private let lock = NSLock()
    private var detached = false
    private var events = RateLimiter(perSecond: EngineLimits.eventsPerSecond)
    private var clipboardUpdates = RateLimiter(perSecond: EngineLimits.clipboardUpdatesPerSecond)
    private var audioChannels = 0
    private var audioPending = 0
    // The engine's current ring of shared surfaces.
    private var ring: [IOSurface] = [], ringGeneration: UInt32 = 0, width = 0, height = 0
    private var pending: RemoteFrame?
    private var scheduled = false
    private var count: UInt64 = UInt64.random(in: 1...(UInt64.max / 2))

    init(owner: NativeSession, epoch: UUID, clipboard: Bool) {
        self.owner = owner; self.epoch = epoch; self.clipboardEnabled = clipboard
    }

    func detach() { lock.lock(); detached = true; lock.unlock() }

    /// Counts an event against the rate limit; a flood means the engine is no longer trustworthy.
    private func admit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !detached else { return false }
        if events.allow(now: ProcessInfo.processInfo.systemUptime) { return true }
        detached = true
        deliverLocked(.failure("The protocol engine sent too many events and was stopped."))
        misbehaved?()
        return false
    }

    private func reject(_ what: String) {
        lock.lock(); defer { lock.unlock() }
        guard !detached else { return }
        detached = true
        deliverLocked(.failure("The protocol engine sent an invalid \(what) and was stopped."))
        misbehaved?()
    }

    /// Main-queue blocks run in submission order, so events reach the session in engine order.
    func deliver(_ event: EngineEvent) { lock.lock(); deliverLocked(event); lock.unlock() }
    private func deliverLocked(_ event: EngineEvent) {
        let epoch = self.epoch
        DispatchQueue.main.async { [weak owner] in
            MainActor.assumeIsolated {
                guard let owner, owner.epoch == epoch else { return }
                owner.receive(event)
            }
        }
    }

    func state(_ name: String) {
        guard admit() else { return }
        if let state = EngineValidation.state(name) { deliver(.state(state)) }
    }
    func failure(_ message: String) {
        guard admit() else { return }
        deliver(.failure(EngineValidation.message(message)))
    }
    func cleared() {
        guard admit() else { return }
        lock.lock(); ring = []; width = 0; height = 0; pending = nil; lock.unlock()
        deliver(.cleared)
    }
    func cursor(width: Int32, height: Int32, hotX: Int32, hotY: Int32, pixels: Data) {
        guard admit() else { return }
        guard EngineValidation.cursor(width: Int(width), height: Int(height), hotX: Int(hotX), hotY: Int(hotY), byteCount: pixels.count) else { return reject("cursor") }
        deliver(.cursor(RemoteCursor(width: Int(width), height: Int(height), hotX: Int(hotX), hotY: Int(hotY), pixels: pixels, hidden: width == 0)))
    }
    func agent(_ connected: Bool) { if admit() { deliver(.agent(connected)) } }
    func mouseMode(server: Bool) { if admit() { deliver(.serverMouse(server)) } }
    func clipboard(_ text: Data) {
        guard admit(), clipboardEnabled else { return }
        guard let string = EngineValidation.clipboard(text) else { return reject("clipboard") }
        lock.lock(); let allowed = clipboardUpdates.allow(now: ProcessInfo.processInfo.systemUptime); lock.unlock()
        if allowed { deliver(.clipboard(string)) }
    }
    func audioStart(rate: Int32, channels: Int32) {
        guard admit() else { return }
        guard EngineValidation.audioFormat(rate: Int(rate), channels: Int(channels)) else { return reject("audio format") }
        lock.lock(); audioChannels = Int(channels); lock.unlock()
        deliver(.audioStart(rate: Int(rate), channels: Int(channels)))
    }
    func audioData(_ samples: Data) {
        guard admit() else { return }
        lock.lock()
        let channels = audioChannels
        let accepted = channels > 0 && audioPending < 16
        if accepted { audioPending += 1 }
        lock.unlock()
        guard channels > 0 else { return }
        guard EngineValidation.audioChunk(byteCount: samples.count, channels: channels) else {
            if accepted { audioDone() }
            return reject("audio chunk")
        }
        guard accepted else { return }   // the player is behind: drop rather than queue
        let epoch = self.epoch
        DispatchQueue.main.async { [weak owner, weak self] in
            MainActor.assumeIsolated {
                self?.audioDone()
                guard let owner, owner.epoch == epoch else { return }
                owner.receive(.audioData(samples))
            }
        }
    }
    private func audioDone() { lock.lock(); audioPending -= 1; lock.unlock() }
    func audioStop() {
        guard admit() else { return }
        lock.lock(); audioChannels = 0; lock.unlock()
        deliver(.audioStop)
    }

    func surfaces(generation: UInt32, width: Int32, height: Int32, surfaces: [IOSurface]) {
        guard admit() else { return }
        let (w, h) = (Int(width), Int(height))
        guard (1...EngineLimits.maxSurfacesPerRing).contains(surfaces.count), surfaces.allSatisfy({
            $0.width == w && $0.height == h && EngineValidation.sharedSurface(width: w, height: h, pixelFormat: $0.pixelFormat,
                bytesPerElement: $0.bytesPerElement, bytesPerRow: $0.bytesPerRow, allocationSize: $0.allocationSize)
        }) else { return reject("display surface") }
        lock.lock(); ring = surfaces; ringGeneration = generation; self.width = w; self.height = h; pending = nil; lock.unlock()
    }

    func present(generation: UInt32, index: Int32, x: Int32, y: Int32, w: Int32, h: Int32) {
        guard admit() else { return }
        lock.lock()
        guard generation == ringGeneration, ring.indices.contains(Int(index)) else {
            lock.unlock()
            // A frame from a ring the app already replaced: hand it straight back.
            releaseSurface?(generation, index)
            return
        }
        let (sw, sh) = (width, height)
        guard EngineValidation.frame(width: sw, height: sh, x: Int(x), y: Int(y), w: Int(w), h: Int(h), byteCount: Int(w) * Int(h) * 4) else {
            lock.unlock(); return reject("frame")
        }
        let release = releaseSurface
        let lease = SurfaceLease { release?(generation, index) }
        var dirty = PixelRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
        count &+= 1
        // A frame not yet taken by the main thread is replaced (its surface returns to the
        // engine with it), so carry its region forward.
        if let previous = pending { dirty = previous.dirty.union(dirty) }
        pending = RemoteFrame(surface: ring[Int(index)], width: sw, height: sh, lease: lease, generation: count, dirty: dirty)
        let shouldSchedule = !scheduled; scheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        let epoch = self.epoch
        DispatchQueue.main.async { [weak owner, weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lock.lock(); let frame = self.pending; self.pending = nil; self.scheduled = false; self.lock.unlock()
                guard let owner, owner.epoch == epoch, let frame else { return }
                owner.frame = frame
            }
        }
    }
}
