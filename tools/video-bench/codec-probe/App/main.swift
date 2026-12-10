// SPDX-License-Identifier: AGPL-3.0-only
// The codec probe as an iPhone app (device tests need a host app; this is smaller): on launch it runs the frame
// scaler check and the codecs, prints the "PROBE" lines for `devicectl … process launch --console`, and exits. No
// camera, no sound, no network. Built, signed, installed, run and removed by tools/video-bench/codec-probe.sh.
import Foundation
import UIKit

func say(_ line: String) {
  print(line)
  fflush(stdout)
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
  var window: UIWindow?

  func application(
    _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    window = UIWindow(frame: UIScreen.main.bounds)
    window?.rootViewController = UIViewController()
    window?.makeKeyAndVisible()
    Task.detached {
      var code: Int32 = 0
      do {
        say("PROBE stage start")
        let clip = try unwrap(Bundle.main.url(forResource: "clip", withExtension: "mp4"), "clip.mp4")
        let probe = CodecProbe(log: say)
        let frames = try await probe.loadClip(clip)
        say("PROBE stage clip \(frames.count) frames")
        if AntennaScalerCheck(frames[min(40, frames.count - 1)]) != 0 { code = 1 }
        say("PROBE stage scaler done")
        try await probe.runCodecs(clip: clip)
      } catch {
        say("PROBE error \(error)")
        code = 2
      }
      say("PROBE done \(code)")
      exit(code)
    }
    return true
  }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
