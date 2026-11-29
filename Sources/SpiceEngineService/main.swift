import Foundation
import EngineIPC

/// Entry point of `org.spice4mac.client.engine.xpc`. The service runs under App Sandbox with
/// only the network-client entitlement: it parses untrusted SPICE server data, so it gets no
/// access to user files, Keychain items, the pasteboard or devices. One process serves one
/// session; it exits when that session stops or the app's connection goes away.
final class EngineListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: EngineSession?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // A second connection would share this process with the first session's state.
        guard session == nil else { return false }
        let session = EngineSession(connection: connection)
        self.session = session
        connection.exportedInterface = EngineInterfaces.commands()
        connection.exportedObject = session
        connection.remoteObjectInterface = EngineInterfaces.events()
        connection.invalidationHandler = { terminateEngine() }
        connection.interruptionHandler = { terminateEngine() }
        connection.resume()
        return true
    }
}

/// Ends the engine without running atexit handlers. OpenSSL's exit-time cleanup walks
/// per-thread state of spice-gtk's coroutine threads (which used it for ticket encryption)
/// after they are gone; ASan reports that as an invalid read. Nothing needs flushing here.
func terminateEngine() -> Never { _exit(0) }

let delegate = EngineListener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
