import Foundation
import IOSurface

/// Bundle identifier (and XPC service name) of the sandboxed protocol engine embedded in
/// `Spice4Mac.app/Contents/XPCServices`.
public let engineServiceName = "org.spice4mac.client.engine"

/// App → engine. One connection drives one SPICE session; the engine process exits when the
/// session stops or the connection closes, so no state outlives a session.
@objc public protocol EngineCommands {
    func start(_ configuration: EngineConfiguration)
    func key(_ code: UInt32, pressed: Bool)
    func pointer(x: Int32, y: Int32, buttons: Int32, relative: Bool)
    func button(_ button: Int32, pressed: Bool, buttons: Int32)
    func releaseKeys()
    func resolution(width: Int32, height: Int32)
    func clipboard(_ text: Data)
    /// Hands surface `index` of ring `generation` back to the engine once the app no longer reads it.
    func release(generation: UInt32, index: Int32)
    /// Disconnects gracefully. `reply` runs once the session is torn down; the engine then exits.
    func stop(reply: @escaping () -> Void)
}

/// Engine → app. The engine parses untrusted server data, so the app re-validates every
/// value with `EngineValidation` and treats the engine as potentially compromised.
@objc public protocol EngineEvents {
    func state(_ name: String)
    func failure(_ message: String)
    /// A new ring of shared BGRA surfaces for a width×height display, replacing any earlier ring.
    /// The engine writes a surface only while the app does not hold it, so frames need no copy.
    func surfaces(generation: UInt32, width: Int32, height: Int32, surfaces: [IOSurface])
    /// Surface `index` now holds the whole current frame; (x, y, w, h) changed since the
    /// previously presented one. The app owns that surface until it calls `release`.
    func present(generation: UInt32, index: Int32, x: Int32, y: Int32, w: Int32, h: Int32)
    /// The display surface went away (guest mode change); the session stays connected.
    func cleared()
    /// RGBA cursor image; width 0 hides the cursor.
    func cursor(width: Int32, height: Int32, hotX: Int32, hotY: Int32, pixels: Data)
    func agent(_ connected: Bool)
    func mouseMode(server: Bool)
    func clipboard(_ text: Data)
    func audioStart(rate: Int32, channels: Int32)
    /// Interleaved little-endian signed 16-bit PCM.
    func audioData(_ samples: Data)
    func audioStop()
}

public enum EngineInterfaces {
    public static func commands() -> NSXPCInterface { NSXPCInterface(with: EngineCommands.self) }
    public static func events() -> NSXPCInterface {
        let interface = NSXPCInterface(with: EngineEvents.self)
        interface.setClasses(NSSet(array: [NSArray.self, IOSurface.self]) as! Set<AnyHashable>, for: #selector(EngineEvents.surfaces(generation:width:height:surfaces:)), argumentIndex: 3, ofReply: false)
        return interface
    }
}

/// Session parameters sent to the engine. CA material travels as PEM text so the sandboxed
/// engine never needs to read user files; the ticket is held only for the session's start.
@objc(SFEngineConfiguration)
public final class EngineConfiguration: NSObject, NSSecureCoding {
    public static var supportsSecureCoding: Bool { true }
    public let host: String
    public let port: String?, tlsPort: String?, password: String?, caPEM: String?, subject: String?, proxy: String?
    public let insecure: Bool, clipboard: Bool, audio: Bool

    public init(host: String, port: String?, tlsPort: String?, password: String?, caPEM: String?,
                subject: String?, proxy: String?, insecure: Bool, clipboard: Bool, audio: Bool) {
        self.host = host; self.port = port; self.tlsPort = tlsPort; self.password = password; self.caPEM = caPEM
        self.subject = subject; self.proxy = proxy; self.insecure = insecure; self.clipboard = clipboard; self.audio = audio
    }

    private static let stringKeys = ["port", "tlsPort", "password", "caPEM", "subject", "proxy"]

    public func encode(with coder: NSCoder) {
        coder.encode(host as NSString, forKey: "host")
        for (key, value) in zip(Self.stringKeys, [port, tlsPort, password, caPEM, subject, proxy]) {
            if let value { coder.encode(value as NSString, forKey: key) }
        }
        coder.encode(insecure, forKey: "insecure"); coder.encode(clipboard, forKey: "clipboard"); coder.encode(audio, forKey: "audio")
    }

    public init?(coder: NSCoder) {
        guard let host = coder.decodeObject(of: NSString.self, forKey: "host") as String? else { return nil }
        let strings = Self.stringKeys.map { coder.decodeObject(of: NSString.self, forKey: $0) as String? }
        self.host = host
        (port, tlsPort, password, caPEM, subject, proxy) = (strings[0], strings[1], strings[2], strings[3], strings[4], strings[5])
        insecure = coder.decodeBool(forKey: "insecure"); clipboard = coder.decodeBool(forKey: "clipboard"); audio = coder.decodeBool(forKey: "audio")
    }
}
