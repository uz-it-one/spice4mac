// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "Spice4Mac", platforms: [.macOS("26.0")], products: [
    .executable(name: "Spice4MacApp", targets: ["SpiceMacApp"]),
    .executable(name: "spice4mac", targets: ["SpiceCLI"]),
    .executable(name: "SpiceEngineService", targets: ["SpiceEngineService"])
], targets: [
    .systemLibrary(name: "SpiceGLib", pkgConfig: "spice-client-glib-2.0"),
    // The bridge handles untrusted server data, so it builds warning-free under strict flags.
    .target(name: "CSpiceBridge", dependencies: ["SpiceGLib"],
            cSettings: [.unsafeFlags(["-Wall", "-Wextra", "-Wformat=2", "-Wshorten-64-to-32", "-Werror",
                                      "-ftrivial-auto-var-init=zero", "-fstack-protector-strong"])],
            linkerSettings: [.linkedLibrary("pthread")]),
    .target(name: "ConnectionCore"),
    // Shared IPC contract between the app and the sandboxed protocol engine.
    .target(name: "EngineIPC"),
    // Runs as Spice4Mac.app/Contents/XPCServices/org.spice4mac.client.engine.xpc; the only
    // target that links the SPICE protocol stack.
    .executableTarget(name: "SpiceEngineService", dependencies: ["EngineIPC", "CSpiceBridge"]),
    .target(name: "SessionCore", dependencies: ["ConnectionCore", "EngineIPC"]),
    .executableTarget(name: "SpiceMacApp", dependencies: ["SessionCore", "ConnectionCore"]),
    .executableTarget(name: "SpiceCLI", dependencies: ["ConnectionCore"]),
    .testTarget(name: "ConnectionCoreTests", dependencies: ["ConnectionCore"]),
    .testTarget(name: "EngineIPCTests", dependencies: ["EngineIPC"]),
    .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "EngineIPC", "ConnectionCore"])
])
