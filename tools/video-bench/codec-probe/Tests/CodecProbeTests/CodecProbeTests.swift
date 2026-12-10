// SPDX-License-Identifier: AGPL-3.0-only
// The codec probe on a Mac (`swift test -c release`): Sources/Probe and the frame scaler check (an iPhone runs the same
// through App/, see tools/video-bench/codec-probe.sh).
import Probe
import ScalerCheck
import XCTest

final class CodecProbeTests: XCTestCase {
  var clip: URL { Bundle.module.url(forResource: "clip", withExtension: "mp4")! }

  func testH264LowLatencyAgainstHevc() async throws {
    try await CodecProbe(log: { print($0) }).runCodecs(clip: clip)
  }

  /// The plugin's AntennaFrameScaler on this computer's GPU against the renderer's CPU path (scaler_check.m).
  func testFrameScalerMatchesTheCpuPath() async throws {
    let frames = try await CodecProbe(log: { print($0) }).loadClip(clip)
    XCTAssertEqual(AntennaScalerCheck(frames[40]), 0)
  }
}
