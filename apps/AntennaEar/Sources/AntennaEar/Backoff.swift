// SPDX-License-Identifier: AGPL-3.0-only
// Retrying a recogniser that stopped (LIVE-TRANSCRIPT §2, measured): with Siri & Dictation off the classic recogniser
// ends at once with an error although it says it can run on the device, and retrying at once looped 47,000 times in
// four minutes. A retry waits longer each time and stops after a few: then the take simply has no words.
import Foundation

public struct Backoff: Sendable {
  public let base: Duration
  public let factor: Double
  public let cap: Duration
  public let maxAttempts: Int
  public private(set) var attempts = 0

  public init(base: Duration = .milliseconds(250), factor: Double = 2, cap: Duration = .seconds(4), maxAttempts: Int = 3) {
    self.base = base
    self.factor = factor
    self.cap = cap
    self.maxAttempts = maxAttempts
  }

  /// The wait before the next attempt, or `nil`: give up for this take.
  public mutating func next() -> Duration? {
    guard attempts < maxAttempts else { return nil }
    let wait = base * pow(factor, Double(attempts))
    attempts += 1
    return min(wait, cap)
  }

  /// A result came: the recogniser works, the next failure starts from the shortest wait again.
  public mutating func reset() { attempts = 0 }
}
