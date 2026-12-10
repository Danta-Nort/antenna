// swift-tools-version: 5.9
// SPDX-License-Identifier: AGPL-3.0-only
// The codec probe (tools/video-bench/codec-probe.sh): XCTests that (1) encode a clip with VideoToolbox the way the WebRTC
// SDK sets up its H.264 and HEVC encoders, decode it and score each frame against the original, and (2) check the
// plugin's AntennaFrameScaler against the renderer's CPU path. They run on a Mac (`swift test`) and on an iPhone
// (`xcodebuild test -destination id=<udid>`). The script copies in the clip, the WebRTC SDK and the scaler's sources.
import PackageDescription

let package = Package(
    name: "CodecProbe",
    platforms: [.iOS(.v18), .macOS(.v14)],
    targets: [
        .binaryTarget(name: "WebRTC", path: "WebRTC.xcframework"),
        .target(name: "Probe"),
        .target(
            name: "ScalerCheck",
            dependencies: ["WebRTC"],
            cSettings: [.define("SCALER_CHECK_LIBRARY"), .unsafeFlags(["-fobjc-arc", "-fmodules"])],
            linkerSettings: [.linkedFramework("CoreImage"), .linkedFramework("Metal"), .linkedFramework("CoreVideo")]
        ),
        .testTarget(
            name: "CodecProbeTests",
            dependencies: ["Probe", "ScalerCheck"],
            resources: [.copy("Resources/clip.mp4")]
        ),
    ]
)
