import Foundation
import IOSurface

/// Limits shared by the engine and the app. They match the bridge's own bounds, so a
/// well-behaved engine never trips them; the app enforces them again because the engine
/// handles untrusted server input and may be compromised.
public enum EngineLimits {
    public static let maxSurfaceSide = 8192
    public static let maxSurfacePixels = 8192 * 8192
    public static let maxCursorSide = 512
    public static let maxClipboardBytes = 1_048_576
    public static let maxAudioChunkBytes = 1_048_576
    public static let maxMessageCharacters = 256
    public static let clipboardUpdatesPerSecond = 4
    /// Frames are flow-controlled separately; this bounds everything else.
    public static let eventsPerSecond = 10_000
    /// Surfaces per ring: one on screen, one queued for the GPU, one being written.
    public static let surfacesPerRing = 3
    public static let maxSurfacesPerRing = 4
    /// IOSurface pixel format 'BGRA'.
    public static let surfacePixelFormat: OSType = 0x4247_5241
}

public enum EngineValidation {
    /// States the engine may announce; failures arrive through `failure(_:)` instead.
    public static let states: Set<String> = ["Connecting", "Negotiating", "Migrating", "Ready", "Disconnected"]

    public static func state(_ name: String) -> String? { states.contains(name) ? name : nil }

    /// A failure message safe to show: control characters removed, length bounded.
    public static func message(_ text: String) -> String {
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        let bounded = cleaned.prefix(EngineLimits.maxMessageCharacters)
        return bounded.isEmpty ? "The protocol engine reported an error." : String(bounded)
    }

    public static func surface(width: Int, height: Int) -> Bool {
        (1...EngineLimits.maxSurfaceSide).contains(width) && (1...EngineLimits.maxSurfaceSide).contains(height)
            && width * height <= EngineLimits.maxSurfacePixels
    }

    /// A frame region must lie inside its surface and carry exactly its pixels.
    public static func frame(width: Int, height: Int, x: Int, y: Int, w: Int, h: Int, byteCount: Int) -> Bool {
        guard surface(width: width, height: height), x >= 0, y >= 0, w >= 1, h >= 1,
              x <= width - w, y <= height - h else { return false }
        return byteCount == w * h * 4
    }

    /// A shared surface must match its ring's size and layout, so the app's reads stay in bounds.
    public static func sharedSurface(width: Int, height: Int, pixelFormat: OSType, bytesPerElement: Int, bytesPerRow: Int, allocationSize: Int) -> Bool {
        surface(width: width, height: height) && pixelFormat == EngineLimits.surfacePixelFormat && bytesPerElement == 4
            && bytesPerRow >= width * 4 && bytesPerRow <= width * 4 + 4096 && allocationSize >= bytesPerRow * height
    }

    public static func cursor(width: Int, height: Int, hotX: Int, hotY: Int, byteCount: Int) -> Bool {
        if width == 0 { return height == 0 && byteCount == 0 }
        guard (1...EngineLimits.maxCursorSide).contains(width), (1...EngineLimits.maxCursorSide).contains(height) else { return false }
        return (0..<width).contains(hotX) && (0..<height).contains(hotY) && byteCount == width * height * 4
    }

    public static func clipboard(_ data: Data) -> String? {
        guard data.count <= EngineLimits.maxClipboardBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func audioFormat(rate: Int, channels: Int) -> Bool {
        (8000...192_000).contains(rate) && (1...2).contains(channels)
    }

    public static func audioChunk(byteCount: Int, channels: Int) -> Bool {
        byteCount > 0 && byteCount <= EngineLimits.maxAudioChunkBytes && byteCount % (2 * max(channels, 1)) == 0
    }
}

/// Fixed one-second window counter.
public struct RateLimiter: Sendable {
    public let limit: Int
    private var windowStart: TimeInterval = -.infinity
    private var count = 0
    public init(perSecond limit: Int) { self.limit = limit }
    public mutating func allow(now: TimeInterval) -> Bool {
        if now - windowStart >= 1 { windowStart = now; count = 0 }
        count += 1
        return count <= limit
    }
}
