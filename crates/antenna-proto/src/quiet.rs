// SPDX-License-Identifier: Apache-2.0
//! Quiet frames (`docs/PROTOCOL.md` §35, `docs/MAILBOX.md` §4.11, D-231; experimental): an end-to-end frame between two
//! linked nodes that goes through the receiver's mailbox server **without being stored**. The server holds it in memory
//! for a reader with an open long poll on that mailbox, at most [`HOLD_S`] seconds, and drops it otherwise; no wake,
//! no push, no log. The first kind is "typing" ([`FEATURE_TYPING`]); a later live text (`live/1`) is meant to ride the
//! same path with its own body.
//!
//! The frame is sealed under a key only the two nodes hold (MAILBOX §4.5's construction with its own labels, from the
//! epoch's `kbox`), never through the link's ratchet: a frame the server drops must not move a ratchet. The plaintext
//! is padded to one bucket of 256 bytes, so every quiet frame on the wire is [`FRAME_LEN`] bytes long.

use serde::{Deserialize, Serialize};

/// Node feature: the node takes quiet `typing` frames through its mailbox and shows them (D-231). A frame goes only to
/// a node that lists it; everyone else gets nothing.
pub const FEATURE_TYPING: &str = "typing/1";

/// The role a mailbox server names in `info.roles` when it relays quiet frames (`POST /mbx/v1/qput`, MAILBOX §4.11). A
/// client sends `qput` and asks for quiet frames in `get` only from a server that names it: an older server refuses
/// both (`not_found`, `bad_request`), so an older server simply carries no quiet frames.
pub const ROLE_QUIET: &str = "quiet";

/// Domain separation labels of quiet frames (the `x/…` family, D-57).
pub mod label {
    /// The per-frame key from `kbox` and the frame's salt (MAILBOX §4.5's blob key has its own label).
    pub const FRAME_KEY: &[u8] = b"x/mbx/v1/quiet-key";
    /// The associated data of the frame's AEAD (`‖ link_id ‖ u32be(e)`).
    pub const FRAME_AAD: &[u8] = b"x/mbx/v1/quiet";
    /// A live stream's key from the epoch's `kbox` and the stream ID (PROTOCOL §36, D-232).
    pub const LIVE_KEY: &[u8] = b"x/live/1/key";
    /// The associated data of a live piece (`‖ link_id ‖ u32be(e) ‖ id`).
    pub const LIVE_AAD: &[u8] = b"x/live/1/piece";
    /// The salt of a live stream's final message, from the stream ID.
    pub const LIVE_FINAL_SALT: &[u8] = b"x/live/1/final-salt";
}

/// Node feature: the node takes live streams (`live/1`, PROTOCOL §36, D-232): a reply shown while it is written, in
/// quiet frames through the mailbox, closed by an ordinary final message. Only to a node that lists it; everyone else
/// gets "typing" ([`FEATURE_TYPING`]) or nothing.
pub const FEATURE_LIVE: &str = "live/1";

/// A sender puts one live frame every this many milliseconds while a stream is open, an empty one when there is
/// nothing new, so the rhythm says nothing about the writing (at most 4 frames a second).
pub const LIVE_STEP_MS: u64 = 250;
/// The most text bytes one live frame carries (UTF-8, cut at a character boundary): what fits the 256-byte bucket.
pub const LIVE_TEXT_MAX: usize = 128;
/// A stream lasts at most this long; then the sender aborts it (`cancelled`) and the receiver forgets it.
pub const LIVE_MAX_MS: u64 = 10 * 60 * 1000;
/// The sender aborts a stream nobody appended to for this long (a program that died).
pub const LIVE_IDLE_MS: u64 = 2 * 60 * 1000;
/// The receiver stops the cursor after this long without a frame (the bubble stays for the final message).
pub const LIVE_QUIET_MS: u64 = 30 * 1000;
/// The receiver asks for a resync at most this often per stream.
pub const LIVE_RESYNC_EVERY_MS: u64 = 2_000;

/// The first byte of a quiet frame.
pub const FRAME_VERSION: u8 = 1;
/// The padded plaintext: one bucket of SPEC §7.
pub const BUCKET: usize = crate::padding::MIN_BUCKET;
/// A quiet frame on the wire: version, salt, the padded plaintext, the tag (1 + 32 + 256 + 16).
pub const FRAME_LEN: usize = 1 + 32 + BUCKET + 16;
/// The most bytes a server takes in one `qput` (exactly [`FRAME_LEN`] now; room for nothing else).
pub const QPUT_MAX: usize = FRAME_LEN;
/// Seconds a server holds a quiet frame for a reader that polls the mailbox; then it is dropped.
pub const HOLD_S: u64 = 5;
/// Quiet frames a server holds per mailbox at once; an older one is dropped for a newer one.
pub const HOLD_PER_BOX: usize = 8;
/// Quiet frames a server takes per mailbox per second (the rest are refused `rate_limited`).
pub const PUT_PER_BOX_S: u64 = 8;

/// A sender writes at most one typing frame per this many milliseconds to one contact.
pub const TYPING_EVERY_MS: u64 = 5_000;
/// A receiver turns typing off by itself after this many milliseconds without a new frame.
pub const TYPING_OFF_AFTER_MS: u64 = 15_000;
/// A frame whose `ts` is further than this from the receiver's clock is dropped (a replay by the server, a clock gone
/// wrong).
pub const MAX_SKEW_MS: u64 = 120_000;

/// The plaintext of a quiet frame, before padding: CBOR, strict.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuietFrame {
    /// The sender's clock, Unix milliseconds. Strictly increasing per link at the receiver: an older or equal one is a
    /// replay and is dropped.
    pub ts: u64,
    /// What the frame says.
    pub body: QuietBody,
}

/// What a quiet frame says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum QuietBody {
    /// The sender's person (or program) is writing to this contact (`on`) or stopped (`off`).
    Typing {
        /// On or off.
        on: bool,
    },
    /// One frame of a live stream (`live/1`, PROTOCOL §36): a [`LivePiece`] sealed under the stream's key, `seq` in
    /// the nonce and `id` in the associated data. Only to a node that lists [`FEATURE_LIVE`].
    Live {
        /// The stream (and its final message's) ID: 16 random bytes.
        #[serde(with = "serde_bytes")]
        id: [u8; 16],
        /// The frame's number in the stream, from 0, strictly increasing.
        seq: u32,
        /// `ChaCha20-Poly1305(key, u32be(0) ‖ u64be(seq), aad, CBOR(live-piece))`.
        #[serde(with = "serde_bytes")]
        ct: Vec<u8>,
    },
    /// The receiver of a live stream lost frames: please resend its text from byte `have` (PROTOCOL §36). Goes the
    /// other way, into the stream sender's mailbox.
    LiveResync {
        /// The stream.
        #[serde(with = "serde_bytes")]
        id: [u8; 16],
        /// The bytes of the stream's text the receiver has, in order.
        have: u64,
    },
}

/// What one live frame says (the plaintext under the stream's key, PROTOCOL §36). Text is the stream's released text
/// from byte `off`; an empty `delta` is the step's frame when nothing is new.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum LivePiece {
    /// The stream begins.
    Open {},
    /// New text at byte `off` of the stream's text.
    Delta {
        /// Where `text` starts.
        off: u64,
        /// At most [`LIVE_TEXT_MAX`] bytes; empty: nothing new.
        text: String,
    },
    /// Text resent after a resync, at byte `off`.
    Snapshot {
        /// Where `text` starts.
        off: u64,
        /// At most [`LIVE_TEXT_MAX`] bytes.
        text: String,
    },
    /// The stream ends without a final message, or its final message waits for its owner.
    Abort {
        /// `blocked`: the sender's check held it (erase it, say so); `cancelled`: the writer gave up (erase it).
        reason: AbortReason,
    },
}

/// Why a live stream was aborted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AbortReason {
    /// The sender's secret scanner (or the final message's policy) held it.
    Blocked,
    /// The writer gave up, the stream ran too long, or a newer stream replaced it.
    Cancelled,
}

/// `POST /mbx/v1/qput` (MAILBOX §4.11): a quiet frame for the mailbox of `wcap`. The answer is always `{"ok": true}`
/// for a mailbox that exists, whether a reader waited or not: the sender (a contact) must not learn from it whether
/// the receiver is online.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuietPut {
    /// `1`.
    pub v: u64,
    /// The mailbox's write capability.
    #[serde(with = "serde_bytes")]
    pub wcap: Vec<u8>,
    /// The sealed frame, at most [`QPUT_MAX`] bytes.
    #[serde(with = "serde_bytes")]
    pub blob: Vec<u8>,
}

impl QuietFrame {
    /// The padded plaintext (one bucket of [`BUCKET`] bytes).
    pub fn to_padded(&self) -> Result<Vec<u8>, crate::CodecError> {
        let cbor = crate::to_cbor(self)?;
        let padded = crate::padding::pad(&cbor).map_err(|e| crate::CodecError(e.to_string()))?;
        if padded.len() != BUCKET {
            return Err(crate::CodecError(format!(
                "a quiet frame padded to {} bytes",
                padded.len()
            )));
        }
        Ok(padded)
    }

    /// From the padded plaintext: one bucket exactly, strict CBOR.
    pub fn from_padded(block: &[u8]) -> Result<Self, crate::CodecError> {
        if block.len() != BUCKET {
            return Err(crate::CodecError(format!(
                "a quiet frame of {} bytes",
                block.len()
            )));
        }
        let cbor = crate::padding::unpad(block).map_err(|e| crate::CodecError(e.to_string()))?;
        crate::from_cbor(cbor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_typing_frame_always_pads_to_one_bucket_and_parses_back() {
        for (ts, on) in [(0, false), (1_800_000_000_000, true), (u64::MAX, true)] {
            let f = QuietFrame {
                ts,
                body: QuietBody::Typing { on },
            };
            let p = f.to_padded().expect("pads");
            assert_eq!(p.len(), 256);
            assert_eq!(QuietFrame::from_padded(&p).expect("parses"), f);
        }
        assert_eq!(
            FRAME_LEN, 305,
            "the smallest mailbox blob's size (MAILBOX §4.5)"
        );
    }

    #[test]
    fn the_fullest_live_frame_still_fits_one_bucket() {
        // The longest text a frame carries, with every number at its widest and the AEAD tag
        let text = "\u{1F600}".repeat(LIVE_TEXT_MAX / 4);
        assert_eq!(text.len(), LIVE_TEXT_MAX);
        let piece = LivePiece::Snapshot {
            off: u64::MAX,
            text,
        };
        let ct_len = crate::to_cbor(&piece).expect("cbor").len() + 16;
        let f = QuietFrame {
            ts: u64::MAX,
            body: QuietBody::Live {
                id: [0xff; 16],
                seq: u32::MAX,
                ct: vec![0xab; ct_len],
            },
        };
        assert_eq!(f.to_padded().expect("fits").len(), BUCKET);
        let r = QuietFrame {
            ts: u64::MAX,
            body: QuietBody::LiveResync {
                id: [1; 16],
                have: u64::MAX,
            },
        };
        assert_eq!(QuietFrame::from_padded(&r.to_padded().unwrap()).unwrap(), r);
    }

    #[test]
    fn a_quiet_frame_is_strict() {
        let f = QuietFrame {
            ts: 7,
            body: QuietBody::Typing { on: true },
        };
        let mut p = f.to_padded().expect("pads");
        // Another bucket, a non-zero tail
        assert!(QuietFrame::from_padded(&p[..255]).is_err());
        p[255] = 1;
        assert!(QuietFrame::from_padded(&p).is_err());
        // An unknown field
        #[derive(Serialize)]
        struct Extra {
            ts: u64,
            body: QuietBody,
            more: u8,
        }
        let cbor = crate::to_cbor(&Extra {
            ts: 1,
            body: QuietBody::Typing { on: true },
            more: 1,
        })
        .expect("cbor");
        let p = crate::padding::pad(&cbor).expect("pad");
        assert!(QuietFrame::from_padded(&p).is_err());
    }
}
