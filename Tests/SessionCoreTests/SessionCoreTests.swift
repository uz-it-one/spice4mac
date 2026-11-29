import XCTest
import IOSurface
import Combine
import ConnectionCore
@testable import SessionCore
@testable import EngineIPC

final class SessionCoreTests: XCTestCase {
    @MainActor func testSurfaceRecreationKeepsConnection() async {
        let session = NativeSession()
        session.receive(.state("Ready"))
        session.receive(.cleared)
        XCTAssertTrue(session.connected, "A guest mode change must not reopen the sidebar and resize again")
        XCTAssertEqual(session.state,.ready)
        XCTAssertNil(session.frame)
        session.receive(.state("Disconnected"))
        XCTAssertFalse(session.connected)
    }
    @MainActor func testFramesDoNotInvalidateEntireUI() async {
        let session = NativeSession()
        var invalidations=0, frames=0
        let ui=session.objectWillChange.sink { invalidations += 1 }
        let display=session.frames.compactMap{$0}.sink { _ in frames += 1 }
        for n in 1...120 {
            session.frames.send(RemoteFrame(width:1,height:1,stride:4,pixels:Data([0,0,0,0]),generation:UInt64(n)))
        }
        XCTAssertEqual(frames,120)
        XCTAssertEqual(invalidations,0)
        withExtendedLifetime((ui,display)) {}
    }

    @MainActor func testErrorDoesNotPublishTransientIdleOrDuplicates() {
        let session = NativeSession()
        var states: [SessionState] = []
        let observer = session.$state.sink { states.append($0) }
        session.receive(.state("Connecting"))
        session.receive(.state("Connecting"))
        session.receive(.state("Bogus"))
        session.receive(.failure("TLS verification or handshake failed"))
        XCTAssertEqual(states, [.idle, .connecting, .failed])
        XCTAssertEqual(session.error, "TLS verification or handshake failed")
        withExtendedLifetime(observer) {}
    }

    func testPixelRectUnionAndClamp() {
        let a = PixelRect(x: 10, y: 10, width: 5, height: 5), b = PixelRect(x: 0, y: 12, width: 2, height: 10)
        XCTAssertEqual(a.union(b), PixelRect(x: 0, y: 10, width: 15, height: 12))
        XCTAssertEqual(PixelRect(x: 0, y: 0, width: 0, height: 0).union(a), a)
        XCTAssertEqual(PixelRect(x: -4, y: 90, width: 20, height: 20).clamped(width: 100, height: 100), PixelRect(x: 0, y: 90, width: 16, height: 10))
        XCTAssertTrue(PixelRect(x: 200, y: 0, width: 5, height: 5).clamped(width: 100, height: 100).isEmpty)
        XCTAssertEqual(RemoteFrame(width: 4, height: 3, stride: 16, pixels: Data(count: 48), generation: 1).dirty, .full(width: 4, height: 3))
    }

    func testDisplayGeometryMapsPointsInBothScaleModes() throws {
        // 1600x900 guest in a 800x600 view: letterboxed to 800x450 starting at y=75.
        var g = DisplayGeometry(bounds: CGRect(x: 0, y: 0, width: 800, height: 600), remoteWidth: 1600, remoteHeight: 900, fitToWindow: true, backingScale: 2)
        XCTAssertEqual(g.contentRect, CGRect(x: 0, y: 75, width: 800, height: 450))
        XCTAssertNil(g.remotePoint(CGPoint(x: 400, y: 50)), "Letterbox bars are outside the guest")
        let centre = try XCTUnwrap(g.remotePoint(CGPoint(x: 400, y: 300)))
        XCTAssertEqual(centre.x, 800); XCTAssertEqual(centre.y, 450)
        let corner = try XCTUnwrap(g.remotePoint(CGPoint(x: 799.9, y: 524.9)))
        XCTAssertEqual(corner.x, 1599); XCTAssertEqual(corner.y, 899)
        // Actual pixels on a Retina display: one guest pixel per device pixel.
        g.fitToWindow = false
        XCTAssertEqual(g.contentRect.size, CGSize(width: 800, height: 450))
        g.remoteWidth = 0
        XCTAssertNil(g.remotePoint(.zero))
    }

    func testPCM16ConversionMatchesScalarReference() {
        let samples: [Int16] = [0, 1, -1, 32767, -32768, 12345, -12345, 2]
        var data = Data(); for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        for (input, offset) in [(data, 0), (Data([0]) + data, 1)] {   // aligned and unaligned storage
            let bytes = input.subdata(in: offset..<input.count)
            let left = UnsafeMutablePointer<Float>.allocate(capacity: 4), right = UnsafeMutablePointer<Float>.allocate(capacity: 4)
            defer { left.deallocate(); right.deallocate() }
            let channels = [left, right]
            channels.withUnsafeBufferPointer { NativeSession.convertPCM16(bytes, channels: 2, frames: 4, into: $0.baseAddress!) }
            for i in 0..<4 {
                XCTAssertEqual(left[i], Float(samples[i * 2]) / 32768)
                XCTAssertEqual(right[i], Float(samples[i * 2 + 1]) / 32768)
            }
        }
    }

    func testCertificateAuthorityIsPassedAsPEM() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("ca.pem"), bundled = folder.appendingPathComponent("bundle.pem")
        try Data("FILE".utf8).write(to: file); try Data("ROOTS".utf8).write(to: bundled)
        var tls = ConnectionOptions(host: "vm", tlsPort: 5901)
        XCTAssertEqual(try NativeSession.certificateAuthority(for: tls, bundled: bundled), "ROOTS", "TLS without a CA uses the bundled roots")
        tls.caFile = file.path
        XCTAssertEqual(try NativeSession.certificateAuthority(for: tls, bundled: bundled), "FILE")
        tls.caFile = nil; tls.caPEM = "INLINE"
        XCTAssertEqual(try NativeSession.certificateAuthority(for: tls, bundled: bundled), "INLINE")
        tls.caPEM = nil; tls.caFile = folder.appendingPathComponent("missing.pem").path
        XCTAssertThrowsError(try NativeSession.certificateAuthority(for: tls, bundled: bundled))
        let plain = ConnectionOptions(host: "vm", port: 5900, insecure: true)
        XCTAssertNil(try NativeSession.certificateAuthority(for: plain, bundled: bundled))
    }

    /// Lets main-queue deliveries from the receiver run.
    @MainActor private func settle() async { for _ in 0..<20 { try? await Task.sleep(nanoseconds: 5_000_000) } }

    private func makeSurface(width: Int, height: Int, fill: UInt8) -> IOSurface {
        let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4, .pixelFormat: EngineLimits.surfacePixelFormat])!
        surface.lock(options: [], seed: nil); memset(surface.baseAddress, Int32(fill), surface.allocationSize); surface.unlock(options: [], seed: nil)
        return surface
    }

    @MainActor func testSharedSurfacesArePresentedAndReturnedWhenReleased() async {
        let session = NativeSession()
        let receiver = EngineReceiver(owner: session, epoch: session.epoch, clipboard: false)
        var released: [String] = []
        let lock = NSLock()
        receiver.releaseSurface = { generation, index in lock.lock(); released.append("\(generation):\(index)"); lock.unlock() }
        let ring = [makeSurface(width: 4, height: 2, fill: 1), makeSurface(width: 4, height: 2, fill: 2), makeSurface(width: 4, height: 2, fill: 3)]
        receiver.surfaces(generation: 7, width: 4, height: 2, surfaces: ring)
        receiver.present(generation: 7, index: 1, x: 0, y: 0, w: 4, h: 2)
        await settle()
        XCTAssertTrue(session.frame?.surface === ring[1])
        XCTAssertEqual(session.frame?.pixels.first, 2, "pixels are read from the shared surface")
        XCTAssertEqual(session.frame?.stride, ring[1].bytesPerRow)
        XCTAssertTrue(released.isEmpty, "the current frame keeps its surface")
        receiver.present(generation: 7, index: 2, x: 1, y: 1, w: 1, h: 1)
        await settle()
        XCTAssertTrue(session.frame?.surface === ring[2])
        XCTAssertEqual(session.frame?.dirty, PixelRect(x: 1, y: 1, width: 1, height: 1))
        XCTAssertEqual(released, ["7:1"], "a replaced frame hands its surface back")
        receiver.present(generation: 6, index: 0, x: 0, y: 0, w: 4, h: 2)
        await settle()
        XCTAssertTrue(session.frame?.surface === ring[2], "frames from an older ring are not shown")
        XCTAssertEqual(released, ["7:1", "6:0"], "and are handed straight back")
        session.disconnect()
        XCTAssertEqual(released, ["7:1", "6:0", "7:2"], "dropping the current frame returns its surface")
    }

    @MainActor func testSurfacesWithTheWrongLayoutStopTheSession() async {
        let session = NativeSession()
        let receiver = EngineReceiver(owner: session, epoch: session.epoch, clipboard: false)
        var stopped = false
        receiver.misbehaved = { stopped = true }
        receiver.surfaces(generation: 1, width: 8, height: 2, surfaces: [makeSurface(width: 4, height: 2, fill: 0)])
        await settle()
        XCTAssertTrue(stopped, "a surface smaller than announced would let reads run past it")
        XCTAssertEqual(session.state, .failed)
    }

    @MainActor func testInvalidEngineFrameStopsTheSession() async {
        let session = NativeSession()
        let receiver = EngineReceiver(owner: session, epoch: session.epoch, clipboard: false)
        var stopped = false
        receiver.misbehaved = { stopped = true }
        receiver.surfaces(generation: 1, width: 4, height: 2, surfaces: [makeSurface(width: 4, height: 2, fill: 0)])
        receiver.present(generation: 1, index: 0, x: 3, y: 0, w: 2, h: 1)
        await settle()
        XCTAssertTrue(stopped)
        XCTAssertEqual(session.state, .failed)
        XCTAssertNil(session.frame)
        // Once stopped, nothing more from that engine is accepted.
        receiver.state("Ready")
        await settle()
        XCTAssertEqual(session.state, .failed)
    }
}
