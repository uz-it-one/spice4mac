import Foundation
import Combine
import AppKit
import AVFoundation
import Accelerate
import ConnectionCore
import EngineIPC
import IOSurface

/// Returns a shared surface to the engine when the last frame referring to it goes away, so
/// whoever holds a frame (the view, a GPU command buffer, the current-frame subject) keeps
/// the engine from overwriting it.
final class SurfaceLease: @unchecked Sendable {
    private let release: () -> Void
    init(_ release: @escaping () -> Void) { self.release = release }
    deinit { release() }
}

/// One remote frame: the whole surface, either in a shared IOSurface written by the engine
/// (drawn without copying) or in memory.
public struct RemoteFrame: @unchecked Sendable {
    public let width, height, stride: Int
    public let generation: UInt64
    /// Region changed since the previously delivered frame; the frame always holds the whole surface.
    public let dirty: PixelRect
    /// Shared surface holding the frame; nil for frames held in memory.
    public let surface: IOSurface?
    let lease: SurfaceLease?
    private let bytes: Data?

    public init(width: Int, height: Int, stride: Int, pixels: Data, generation: UInt64, dirty: PixelRect? = nil) {
        self.width = width; self.height = height; self.stride = stride; self.generation = generation
        self.dirty = dirty ?? .full(width: width, height: height)
        bytes = pixels; surface = nil; lease = nil
    }

    init(surface: IOSurface, width: Int, height: Int, lease: SurfaceLease, generation: UInt64, dirty: PixelRect) {
        self.width = width; self.height = height; stride = surface.bytesPerRow; self.generation = generation
        self.dirty = dirty; self.surface = surface; self.lease = lease; bytes = nil
    }

    /// The whole frame as bytes (`stride` per row). Copies out of a shared surface, so it is
    /// meant for screenshots and checks rather than for drawing.
    public var pixels: Data {
        if let bytes { return bytes }
        guard let surface else { return Data() }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return Data(bytes: surface.baseAddress, count: stride * height)
    }
}

public enum SessionState: String, Sendable {
    case idle = "Idle", connecting = "Connecting", negotiating = "Negotiating", migrating = "Migrating"
    case ready = "Ready", disconnected = "Disconnected", failed = "Failed"
    public var isConnecting: Bool { self == .connecting || self == .negotiating }
}
public struct RemoteCursor: Sendable {
    public let width, height, hotX, hotY: Int
    public let pixels: Data
    public let hidden: Bool
}

@MainActor
public final class NativeSession: ObservableObject {
    @Published public var fitToWindow = true
    @Published public var fullScreen = false
    @Published public private(set) var state = SessionState.idle
    @Published public private(set) var error: String?
    public let frames = CurrentValueSubject<RemoteFrame?, Never>(nil)
    public internal(set) var frame: RemoteFrame? {
        get { frames.value }
        set { frames.send(newValue) }
    }
    @Published public private(set) var cursor: RemoteCursor?
    @Published public private(set) var connected = false
    @Published public private(set) var agentConnected = false
    @Published public private(set) var serverMouse = false
    @Published public private(set) var audioError: String?
    var epoch = UUID()
    /// The engine serving the current session, if any.
    private var engine: EngineClient?
    /// An engine still shutting down; the next session waits for its process to exit.
    private var retiring: EngineClient?
    private var waitingConfiguration: (EngineConfiguration, UUID, Bool)?
    private var options: ConnectionOptions?
    private var clipboardTimer: Timer?
    private var pasteboardChange = NSPasteboard.general.changeCount
    private var audioEngine: AVAudioEngine?
    private var audioPlayer: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?
    private var queuedAudio = 0
    private var audioEpoch = UUID()
    private var resizeTask: Task<Void, Never>?
    private var requestedSize: CGSize?
    public init() {}
    /// spice-gtk version of the bundled engine, recorded in Info.plist at packaging time.
    public var backendVersion: String { Bundle.main.object(forInfoDictionaryKey: "SpiceBackendVersion") as? String ?? "unknown" }

    public func connect(_ options: ConnectionOptions) {
        teardown()
        do { try options.validate() } catch { self.error = error.localizedDescription; state = .failed; return }
        // The sandboxed engine cannot read user files: CA material is passed as PEM text.
        let caPEM: String?
        do { caPEM = try Self.certificateAuthority(for: options) } catch { self.error = error.localizedDescription; state = .failed; return }
        self.options = options; self.error = nil; state = .connecting
        let configuration = EngineConfiguration(host: options.host, port: options.port.map(String.init), tlsPort: options.tlsPort.map(String.init),
                                                password: options.password, caPEM: caPEM, subject: options.certificateSubject, proxy: options.proxy,
                                                insecure: options.insecure, clipboard: options.clipboard, audio: options.audio)
        if retiring != nil { waitingConfiguration = (configuration, epoch, options.clipboard) }
        else { launch(configuration, clipboard: options.clipboard) }
        if options.clipboard {
            pasteboardChange = NSPasteboard.general.changeCount
            clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollClipboard() }
            }
        }
    }

    private func launch(_ configuration: EngineConfiguration, clipboard: Bool) {
        let client = EngineClient(owner: self, epoch: epoch, clipboard: clipboard)
        engine = client
        client.start(configuration)
    }

    /// PEM text for the session: the user's CA (inline or read from its file), else the
    /// bundled root store for TLS, else nil (plaintext).
    nonisolated static func certificateAuthority(for options: ConnectionOptions, bundled: URL? = Bundle.main.url(forResource: "ca-bundle", withExtension: "pem")) throws -> String? {
        if let pem = options.caPEM { return pem }
        if let path = options.caFile {
            guard let data = try? readLimited(file: URL(fileURLWithPath: path)), let text = String(data: data, encoding: .utf8) else {
                throw ConnectionError.invalid("Unable to read the CA certificate file.")
            }
            return text
        }
        guard !options.insecure, let bundled, let data = try? readLimited(file: bundled) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func disconnect() { teardown(); state = .idle }
    /// Releases the native session without announcing a state, so failures and reconnects
    /// do not publish a transient Idle.
    private func teardown() {
        epoch = UUID()
        resizeTask?.cancel(); resizeTask = nil; requestedSize = nil
        clipboardTimer?.invalidate(); clipboardTimer = nil
        waitingConfiguration = nil
        if let engine {
            self.engine = nil
            retiring = engine
            engine.retire { [weak self, weak engine] in
                guard let self, self.retiring === engine else { return }
                self.retiring = nil
                if let (configuration, epoch, clipboard) = self.waitingConfiguration, epoch == self.epoch {
                    self.waitingConfiguration = nil
                    self.launch(configuration, clipboard: clipboard)
                }
            }
        }
        stopAudio(); frame = nil; cursor = nil; connected = false; agentConnected = false; serverMouse = false
    }
    public func sendKey(_ code: UInt32, pressed: Bool) { engine?.commands?.key(code, pressed: pressed) }
    public func pointer(x: Int, y: Int, buttons: Int) { engine?.commands?.pointer(x: Int32(clamping: x), y: Int32(clamping: y), buttons: Int32(clamping: buttons), relative: false) }
    public func relativePointer(dx: Int, dy: Int, buttons: Int) { engine?.commands?.pointer(x: Int32(clamping: dx), y: Int32(clamping: dy), buttons: Int32(clamping: buttons), relative: true) }
    public func mouseButton(_ button: Int, pressed: Bool, buttons: Int) { engine?.commands?.button(Int32(clamping: button), pressed: pressed, buttons: Int32(clamping: buttons)) }
    public func releaseKeys() { engine?.commands?.releaseKeys() }
    public func requestResolution(width: Int, height: Int) {
        let size = CGSize(width:width,height:height)
        guard requestedSize != size else { return }
        requestedSize = size
        resizeTask?.cancel()
        resizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            self.engine?.commands?.resolution(width: Int32(clamping: width), height: Int32(clamping: height))
        }
    }
    private func pollClipboard() {
        let pasteboard = NSPasteboard.general
        guard connected, agentConnected, options?.clipboard == true, pasteboardChange != pasteboard.changeCount else { return }
        pasteboardChange = pasteboard.changeCount
        guard let engine, let text = pasteboard.string(forType: .string), let data = text.data(using: .utf8), data.count <= EngineLimits.maxClipboardBytes else { return }
        engine.commands?.clipboard(data)
    }
    func receive(_ event: EngineEvent) {
        switch event {
        case .state(let name):
            guard let next = SessionState(rawValue: name), next != state else { return }
            state = next; connected = next == .ready
            if next == .disconnected { stopAudio(); frame = nil; agentConnected = false }
        case .failure(let message):
            teardown(); error = message; state = .failed
        case .cursor(let value): cursor = value
        case .agent(let value): agentConnected = value
        case .serverMouse(let value): serverMouse = value
        case .cleared: frame = nil // A surface resize does not disconnect the session.
        case .clipboard(let text):
            if options?.clipboard == true {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                pasteboardChange = NSPasteboard.general.changeCount
            }
        case .audioStart(let rate, let channels): startAudio(rate: rate, channels: channels)
        case .audioData(let data): playAudio(data)
        case .audioStop: stopAudio()
        }
    }
    private func startAudio(rate:Int,channels:Int) {
        stopAudio()
        guard let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate),channels:AVAudioChannelCount(channels)) else { return }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player); engine.connect(player,to:engine.mainMixerNode,format:format)
        do { try engine.start(); player.play(); audioEngine = engine; audioPlayer = player; audioFormat = format; audioError = nil }
        catch { audioError = "Audio output could not start." }
    }
    private func stopAudio() { audioEpoch = UUID(); audioPlayer?.stop(); audioEngine?.stop(); audioPlayer = nil; audioEngine = nil; audioFormat = nil; queuedAudio = 0 }
    private func playAudio(_ data:Data) {
        guard let player = audioPlayer,let format = audioFormat,queuedAudio < 12 else { return }
        let channels = Int(format.channelCount), count = data.count / (2 * channels)
        guard count > 0,let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(count)),let output = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        Self.convertPCM16(data, channels: channels, frames: count, into: output)
        queuedAudio += 1; let current = audioEpoch
        player.scheduleBuffer(buffer,completionCallbackType:.dataPlayedBack) { [weak self] _ in
            Task { @MainActor in if let self,self.audioEpoch == current { self.queuedAudio = max(0,self.queuedAudio-1) } }
        }
    }

    /// Interleaved little-endian S16 → deinterleaved Float in [-1, 1), vectorised with vDSP.
    nonisolated static func convertPCM16(_ data: Data, channels: Int, frames: Int, into output: UnsafePointer<UnsafeMutablePointer<Float>>) {
        precondition(data.count >= frames * channels * 2)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var scale: Float = 1 / 32768
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                let samples = base.assumingMemoryBound(to: Int16.self)
                for channel in 0..<channels {
                    vDSP_vflt16(samples + channel, vDSP_Stride(channels), output[channel], 1, vDSP_Length(frames))
                    vDSP_vsmul(output[channel], 1, &scale, output[channel], 1, vDSP_Length(frames))
                }
            } else {
                for i in 0..<frames { for channel in 0..<channels {
                    let value = raw.loadUnaligned(fromByteOffset: (i * channels + channel) * 2, as: Int16.self)
                    output[channel][i] = Float(Int16(littleEndian: value)) * scale
                } }
            }
        }
    }
}
