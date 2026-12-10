// SPDX-License-Identifier: AGPL-3.0-only
// The time left of something that expires, in words, never as a clock (the Flutter app's `expiresIn` in
// lib/state/format.dart, expires_wording_test.dart): "08:35" in the corner of a request read as the time of day.
// "Expires in 8 min", "Expires in 1 h 5 min", "Expires in 35 s", "Expired".

import Foundation

enum ExpiresWords {
    /// The words for `seconds` left.
    static func expiresIn(seconds: Int) -> String {
        guard seconds > 0 else { return tr("approvalsExpiredShort") }
        let h = seconds / 3600, m = (seconds / 60) % 60
        let time = h > 0 ? tr("durationHoursMinutes", ["h": h, "m": m])
            : seconds >= 60 ? tr("durationMinutes", ["n": seconds / 60])
            : tr("durationSeconds", ["n": seconds])
        return tr("approvalsExpiresIn", ["time": time])
    }

    /// The words for the time from now until `deadline`.
    static func expiresIn(_ deadline: Date, now: Date = .now) -> String {
        expiresIn(seconds: Int(deadline.timeIntervalSince(now).rounded(.down)))
    }
}
