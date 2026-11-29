import XCTest
@testable import EngineIPC

final class EngineIPCTests: XCTestCase {
    func testConfigurationRoundTripsThroughSecureCoding() throws {
        let original = EngineConfiguration(host: "vm.example", port: nil, tlsPort: "5901", password: "ticket", caPEM: "-----BEGIN CERTIFICATE-----",
                                           subject: "CN=vm", proxy: "http://proxy:3128", insecure: false, clipboard: true, audio: false)
        let data = try NSKeyedArchiver.archivedData(withRootObject: original, requiringSecureCoding: true)
        let decoded = try XCTUnwrap(NSKeyedUnarchiver.unarchivedObject(ofClass: EngineConfiguration.self, from: data))
        XCTAssertEqual(decoded.host, "vm.example"); XCTAssertNil(decoded.port); XCTAssertEqual(decoded.tlsPort, "5901")
        XCTAssertEqual(decoded.password, "ticket"); XCTAssertEqual(decoded.caPEM, "-----BEGIN CERTIFICATE-----")
        XCTAssertEqual(decoded.subject, "CN=vm"); XCTAssertEqual(decoded.proxy, "http://proxy:3128")
        XCTAssertFalse(decoded.insecure); XCTAssertTrue(decoded.clipboard); XCTAssertFalse(decoded.audio)
    }

    func testStatesAreAnAllowList() {
        XCTAssertEqual(EngineValidation.state("Ready"), "Ready")
        XCTAssertNil(EngineValidation.state("Failed"), "Failures arrive through failure(_:)")
        XCTAssertNil(EngineValidation.state("ready"))
        XCTAssertNil(EngineValidation.state(""))
    }

    func testMessagesAreSanitisedAndBounded() {
        XCTAssertEqual(EngineValidation.message("TLS\u{1b}[31m failed\n"), "TLS[31m failed")
        XCTAssertEqual(EngineValidation.message(String(repeating: "x", count: 10_000)).count, EngineLimits.maxMessageCharacters)
        XCTAssertFalse(EngineValidation.message("\u{7}").isEmpty)
    }

    func testFrameRegionMustLieInsideItsSurface() {
        XCTAssertTrue(EngineValidation.frame(width: 64, height: 32, x: 0, y: 0, w: 64, h: 32, byteCount: 64 * 32 * 4))
        XCTAssertTrue(EngineValidation.frame(width: 64, height: 32, x: 60, y: 30, w: 4, h: 2, byteCount: 32))
        XCTAssertFalse(EngineValidation.frame(width: 64, height: 32, x: 61, y: 30, w: 4, h: 2, byteCount: 32), "past the right edge")
        XCTAssertFalse(EngineValidation.frame(width: 64, height: 32, x: -1, y: 0, w: 4, h: 2, byteCount: 32))
        XCTAssertFalse(EngineValidation.frame(width: 64, height: 32, x: 0, y: 0, w: 4, h: 2, byteCount: 31), "byte count mismatch")
        XCTAssertFalse(EngineValidation.frame(width: 64, height: 32, x: 0, y: 0, w: 0, h: 2, byteCount: 0))
        XCTAssertFalse(EngineValidation.frame(width: 8193, height: 1, x: 0, y: 0, w: 1, h: 1, byteCount: 4))
        XCTAssertFalse(EngineValidation.frame(width: 64, height: 32, x: Int.max - 2, y: 0, w: 4, h: 1, byteCount: 16), "no overflow")
    }

    func testCursorBounds() {
        XCTAssertTrue(EngineValidation.cursor(width: 0, height: 0, hotX: 0, hotY: 0, byteCount: 0), "hidden cursor")
        XCTAssertTrue(EngineValidation.cursor(width: 32, height: 32, hotX: 31, hotY: 0, byteCount: 32 * 32 * 4))
        XCTAssertFalse(EngineValidation.cursor(width: 32, height: 32, hotX: 32, hotY: 0, byteCount: 32 * 32 * 4))
        XCTAssertFalse(EngineValidation.cursor(width: 513, height: 1, hotX: 0, hotY: 0, byteCount: 513 * 4))
        XCTAssertFalse(EngineValidation.cursor(width: 2, height: 2, hotX: 0, hotY: 0, byteCount: 15))
    }

    func testClipboardMustBeBoundedUTF8() {
        XCTAssertEqual(EngineValidation.clipboard(Data("héllo".utf8)), "héllo")
        XCTAssertNil(EngineValidation.clipboard(Data([0xff, 0xfe])))
        XCTAssertNil(EngineValidation.clipboard(Data(count: EngineLimits.maxClipboardBytes + 1)))
    }

    func testAudioBounds() {
        XCTAssertTrue(EngineValidation.audioFormat(rate: 48000, channels: 2))
        XCTAssertFalse(EngineValidation.audioFormat(rate: 48000, channels: 3))
        XCTAssertFalse(EngineValidation.audioFormat(rate: 7999, channels: 1))
        XCTAssertTrue(EngineValidation.audioChunk(byteCount: 3840, channels: 2))
        XCTAssertFalse(EngineValidation.audioChunk(byteCount: 3842, channels: 2), "partial frame")
        XCTAssertFalse(EngineValidation.audioChunk(byteCount: 0, channels: 2))
    }

    func testRateLimiterUsesOneSecondWindows() {
        var limiter = RateLimiter(perSecond: 2)
        XCTAssertTrue(limiter.allow(now: 10)); XCTAssertTrue(limiter.allow(now: 10.5)); XCTAssertFalse(limiter.allow(now: 10.9))
        XCTAssertTrue(limiter.allow(now: 11.0))
    }
}
