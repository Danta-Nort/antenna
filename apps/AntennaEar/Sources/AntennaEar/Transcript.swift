// SPDX-License-Identifier: AGPL-3.0-only
// The words of one take as a recogniser reports them: unsettled ("volatile") words that may still change, replaced
// as it hears more, and settled phrases, appended. The settled ones are the transcript.
import Foundation

/// One result of an engine.
public struct EarResult: Sendable, Equatable {
  public var text: String
  /// Settled: it will not change any more.
  public var settled: Bool
  /// 0…1; an engine without a confidence says 1.
  public var confidence: Double

  public init(text: String, settled: Bool, confidence: Double = 1) {
    self.text = text
    self.settled = settled
    self.confidence = confidence
  }
}

/// What the window is told: a settled phrase, or the newest unsettled words.
public struct EarWords: Sendable, Equatable {
  public var text: String
  public var settled: Bool
  public var confidence: Double
  public var lang: String
}

/// The settled transcript of a take.
public struct EarTranscript: Sendable, Equatable {
  public var text: String
  public var lang: String
  /// The settled words' confidence, weighted by their length.
  public var confidence: Double
}

public struct TranscriptBuilder: Sendable {
  public let lang: String
  public private(set) var settled: [EarResult] = []
  public private(set) var volatile: String = ""

  public init(lang: String) { self.lang = lang }

  /// Takes a result; returns what to tell the window, or `nil` when it changes nothing. A settled result with no
  /// letters or digits is dropped (measured: the dictation model settles an empty Russian "yes" at silent gaps).
  public mutating func apply(_ r: EarResult) -> EarWords? {
    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let c = min(1, max(0, r.confidence.isFinite ? r.confidence : 0))
    if r.settled {
      volatile = ""
      guard text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
      settled.append(EarResult(text: text, settled: true, confidence: c))
      return EarWords(text: text, settled: true, confidence: c, lang: lang)
    }
    if text == volatile { return nil }
    volatile = text
    return EarWords(text: text, settled: false, confidence: c, lang: lang)
  }

  /// The settled words, or `nil` when none were settled.
  public var transcript: EarTranscript? {
    guard !settled.isEmpty else { return nil }
    let text = settled.map(\.text).joined(separator: " ")
    let n = settled.reduce(0) { $0 + $1.text.count }
    let sum = settled.reduce(0.0) { $0 + $1.confidence * Double($1.text.count) }
    return EarTranscript(text: text, lang: lang, confidence: n == 0 ? 0 : sum / Double(n))
  }

  /// Forget everything (a cancel: LIVE-TRANSCRIPT §5).
  public mutating func clear() {
    settled = []
    volatile = ""
  }
}
