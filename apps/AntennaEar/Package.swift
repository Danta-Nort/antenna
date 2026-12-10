// swift-tools-version: 6.0
// SPDX-License-Identifier: AGPL-3.0-only
// AntennaEar: on-device speech recognition for the voice message recorder (D-223, docs/proposals/LIVE-TRANSCRIPT.md).
// One small package so every Apple app of ours shares one fix: locale choice, retry with backoff, settled and
// unsettled words, and Apple's on-device engines behind one protocol. Unit tests run with `swift test` on a Mac.
import PackageDescription

let package = Package(
  name: "AntennaEar",
  platforms: [.iOS(.v17), .macOS(.v14)],
  products: [.library(name: "AntennaEar", targets: ["AntennaEar"])],
  targets: [
    .target(name: "AntennaEar"),
    .testTarget(name: "AntennaEarTests", dependencies: ["AntennaEar"]),
  ],
  // The Runner compiles in Swift 5 mode; the audio tap hands buffers over from its own thread
  swiftLanguageModes: [.v5]
)
