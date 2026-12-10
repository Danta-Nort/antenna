// SPDX-License-Identifier: Apache-2.0
//! A phone's PIN and a password slot (`docs/CONTROL.md` §39, D-170, experimental): the wire types and the PIN's shape.
//! The slots themselves, the attempt counter and its waits are the daemon's.
//!
//! A PIN is four to six ASCII digits. A password is at least eight bytes (`init` refuses a shorter one), so a
//! `password` field that holds four to six digits can only be a PIN: on a node with a PIN slot the daemon checks it as
//! the PIN, through the slot and its attempt counter, wherever it would check the password.

use serde::{Deserialize, Serialize};

/// The fewest digits of a PIN.
pub const PIN_MIN: usize = 4;
/// The most digits of a PIN.
pub const PIN_MAX: usize = 6;

/// Whether `s` has the shape of a PIN: [`PIN_MIN`] to [`PIN_MAX`] ASCII digits.
pub fn is_pin(s: &str) -> bool {
    (PIN_MIN..=PIN_MAX).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_digit())
}

/// `pin_status` reply: how this node opens. Answered without a session, locked or not, and before `init`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PinStatus {
    /// This node can have a PIN: the app gave the core its device secret (a phone). Never on a computer.
    pub available: bool,
    /// A PIN opens this node.
    pub pin: bool,
    /// A password added in a slot of its own opens this node too (`password_set`).
    pub password: bool,
    /// Wrong PINs in a row so far.
    #[serde(default)]
    pub failures: u32,
    /// The next PIN is taken only after this many ms (too many wrong ones).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_ms: Option<u64>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pin_is_four_to_six_ascii_digits() {
        assert!(is_pin("0000"));
        assert!(is_pin("12345"));
        assert!(is_pin("123456"));
        for s in [
            "",
            "123",
            "1234567",
            "12345a",
            "\u{661}\u{662}\u{663}\u{664}\u{665}\u{666}",
            "12 456",
            "+12345",
            "-12345",
        ] {
            assert!(!is_pin(s), "{s:?}");
        }
        // A password is at least 8 bytes: never the shape of a PIN.
        assert!(!is_pin("12345678"));
    }
}
