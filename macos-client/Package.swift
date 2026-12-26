// swift-tools-version: 5.10
import Foundation
import PackageDescription

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path
let tailrtcRoot = "\(repoRoot)/tailrtc"
let mbedtls = "\(tailrtcRoot)/.deps/mbedtls-min"

// FakeHost streams a synthetic picture through the real TailRTC host engine, so the client can be
// tested without Screen Recording permission. It needs ./tailrtc/scripts/build_mbedtls_min.sh.
let hasHostEngine = FileManager.default.fileExists(atPath: "\(mbedtls)/lib/libmbedtls.a")

var targets: [Target] = [
    .binaryTarget(
        name: "WebRTC",
        url: "https://github.com/stasel/WebRTC/releases/download/158.0.0/WebRTC-M158.xcframework.zip",
        checksum: "dd26ba28fb9c8dbc82f4be3085e8d112a4e2a4e654e1786a9977a748c24c4912"
    ),
    .target(name: "TailRemoteKit"),
    .target(name: "WebRTCAudioDevice", dependencies: ["WebRTC"]),
    .target(name: "CursorControl"),
    .executableTarget(name: "TailRemoteViewer", dependencies: ["CursorControl", "WebRTCAudioDevice", "TailRemoteKit", "WebRTC"]),
    .testTarget(name: "TailRemoteKitTests", dependencies: ["TailRemoteKit"]),
]

if hasHostEngine {
    targets += [
        .target(
            name: "CTailRTC",
            cSettings: [.unsafeFlags([
                "-Wno-shorten-64-to-32",
                "-I\(tailrtcRoot)/include", "-I\(tailrtcRoot)/src", "-I\(mbedtls)/include",
            ])],
            linkerSettings: [
                .unsafeFlags([
                    "\(mbedtls)/lib/libmbedtls.a", "\(mbedtls)/lib/libmbedx509.a", "\(mbedtls)/lib/libmbedcrypto.a",
                ]),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(name: "FakeHost", dependencies: ["CTailRTC"]),
        .testTarget(name: "EndToEndTests", dependencies: ["TailRemoteViewer", "TailRemoteKit", "FakeHost"]),
    ]
}

let package = Package(name: "TailRemoteViewer", platforms: [.macOS(.v14)], targets: targets)
