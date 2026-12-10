// SPDX-License-Identifier: AGPL-3.0-only
//! Live streams (`live/1`, PROTOCOL §36, CONTROL §53, D-232; experimental): a reply shown while it is written, in quiet
//! frames through the contact's mailbox server (MAILBOX §4.11), closed by an ordinary final message.
//!
//! - **The frame.** A [`LivePiece`] (open, delta, snapshot, abort) sealed with ChaCha20-Poly1305 under a key from the
//!   epoch's `kbox` and the stream ID (HKDF-SHA256, `x/live/1/key`), the frame's number in the nonce and the stream ID
//!   in the associated data; that goes inside a quiet frame, which is one 256-byte bucket sealed again under `kbox`.
//!   No new primitive: HKDF and the AEAD of SPEC §14, as the mailbox's own layers.
//! - **The sender** ([`Out`]) runs every piece through the secret scanner with what came before
//!   ([`policy::SecretStream`]: the context plus the held tail, at least 48 bytes), so only text the scanner released
//!   is ever framed, and a secret aborts the stream (`blocked`). It puts exactly one frame per step (250 ms), an empty
//!   delta when nothing is new, at most [`LIVE_TEXT_MAX`] bytes in one: the size and the rhythm say nothing.
//! - **The receiver** ([`In`]) keeps the text in memory only, takes a frame whose `off` meets its text, asks the
//!   sender to resend from where it is when one does not (`live_resync`), and forgets the stream on its final message
//!   (recognised by the salt [`final_salt`]), on an abort, or after 10 minutes.
//!
//! The rules here are pure functions over explicit times; the link ([`crate::node::LinkShared`]) drives them.

use antenna_proto::{
    LinkId,
    quiet::{
        AbortReason, LIVE_IDLE_MS, LIVE_MAX_MS, LIVE_RESYNC_EVERY_MS, LIVE_TEXT_MAX, LivePiece,
        label,
    },
};
use chacha20poly1305::{
    ChaCha20Poly1305, KeyInit, Nonce,
    aead::{Aead, Payload},
};

use crate::{crypto, policy};

/// The longest text a stream shows: the final message's limit.
pub(crate) const MAX_TEXT: usize = crate::stream::MAX_STREAM_TEXT;

fn key(kbox: &[u8; 32], id: &[u8; 16]) -> crypto::Secret32 {
    crypto::hkdf32(id, kbox, &[label::LIVE_KEY])
}

fn nonce(seq: u32) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&u64::from(seq).to_be_bytes());
    n
}

fn aad(link: &LinkId, epoch: u32, id: &[u8; 16]) -> Vec<u8> {
    [
        label::LIVE_AAD,
        &link.0[..],
        &epoch.to_be_bytes()[..],
        &id[..],
    ]
    .concat()
}

/// Seals one piece of the stream `id` as frame `seq`, for the mailbox epoch `epoch` whose payload key is `kbox`.
pub(crate) fn seal_piece(
    kbox: &[u8; 32],
    link: &LinkId,
    epoch: u32,
    id: &[u8; 16],
    seq: u32,
    piece: &LivePiece,
) -> Vec<u8> {
    let k = key(kbox, id);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let pt = antenna_proto::to_cbor(piece).expect("a live piece encodes");
    cipher
        .encrypt(
            &Nonce::from(nonce(seq)),
            Payload {
                msg: &pt,
                aad: &aad(link, epoch, id),
            },
        )
        .expect("ChaCha20-Poly1305 encrypts any length below 256 GiB")
}

/// Opens frame `seq` of the stream `id`; `None` for anything else (another key, number, stream, link or epoch).
pub(crate) fn open_piece(
    kbox: &[u8; 32],
    link: &LinkId,
    epoch: u32,
    id: &[u8; 16],
    seq: u32,
    ct: &[u8],
) -> Option<LivePiece> {
    let k = key(kbox, id);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let pt = cipher
        .decrypt(
            &Nonce::from(nonce(seq)),
            Payload {
                msg: ct,
                aad: &aad(link, epoch, id),
            },
        )
        .ok()?;
    antenna_proto::from_cbor(&pt).ok()
}

/// The salt of the stream's final message: `HKDF-SHA256(salt = id, ikm = id, info = "x/live/1/final-salt" ‖ link)`.
/// The ID travels only inside the frames, so the salt stays unpredictable to anyone but the two nodes (PROTOCOL §12).
pub(crate) fn final_salt(link: &LinkId, id: &[u8; 16]) -> [u8; 32] {
    *crypto::hkdf32(id, id, &[label::LIVE_FINAL_SALT, &link.0])
}

/// What became of an appended piece.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Append {
    /// Taken: what the scanner released goes out in the next frames.
    Streaming,
    /// A secret: the stream is aborted (`blocked`), nothing more of it is shown.
    Blocked(Vec<&'static str>),
    /// The text is at its limit: the rest is not shown (the final message carries it).
    Full,
    /// The stream has ended.
    Closed,
}

/// The sender's side of one stream.
pub(crate) struct Out {
    /// The stream ID.
    pub(crate) id: [u8; 16],
    seq: u32,
    /// Everything the scanner released, in order.
    released: String,
    /// How much of `released` went out in frames.
    sent: usize,
    /// Bytes below this go out again as snapshots (after a resync).
    resend_until: usize,
    scanner: policy::SecretStream,
    taken: usize,
    opened: bool,
    abort: Option<AbortReason>,
    done: bool,
    started_ms: u64,
    last_append_ms: u64,
}

impl Out {
    /// A new stream at `now` (ms).
    pub(crate) fn new(id: [u8; 16], now: u64) -> Self {
        Self {
            id,
            seq: 0,
            released: String::new(),
            sent: 0,
            resend_until: 0,
            scanner: policy::SecretStream::new(),
            taken: 0,
            opened: false,
            abort: None,
            done: false,
            started_ms: now,
            last_append_ms: now,
        }
    }

    /// The next piece of the text.
    pub(crate) fn append(&mut self, text: &str, now: u64) -> Append {
        if self.done || self.abort.is_some() {
            return Append::Closed;
        }
        self.last_append_ms = now;
        if self.taken + text.len() > MAX_TEXT {
            return Append::Full;
        }
        self.taken += text.len();
        let step = self.scanner.push(text);
        if !step.findings.is_empty() {
            self.abort = Some(AbortReason::Blocked);
            return Append::Blocked(step.findings);
        }
        self.released.push_str(&step.release);
        Append::Streaming
    }

    /// The receiver has `have` bytes: what it lacks goes out again (as snapshots) from there.
    pub(crate) fn resync(&mut self, have: u64) {
        let have = usize::try_from(have).unwrap_or(usize::MAX).min(self.sent);
        let have = policy::floor_boundary(&self.released, have);
        if have < self.sent {
            self.resend_until = self.resend_until.max(self.sent);
            self.sent = have;
        }
    }

    /// End the stream without a final message (`reason`): one abort frame goes, then nothing.
    pub(crate) fn abort(&mut self, reason: AbortReason) {
        if !self.done && self.abort.is_none() {
            self.abort = Some(reason);
        }
    }

    /// The final message went: nothing more goes.
    pub(crate) fn finish(&mut self) {
        self.done = true;
    }

    /// Ended (final, or its abort frame went).
    pub(crate) fn done(&self) -> bool {
        self.done
    }

    /// An abort is due or went.
    pub(crate) fn aborted(&self) -> bool {
        self.abort.is_some() || self.done
    }

    /// The frame of this step: exactly one while the stream runs (an empty delta when nothing is new), `None` once it
    /// ended. The stream aborts itself (`cancelled`) past [`LIVE_MAX_MS`], and after [`LIVE_IDLE_MS`] without a piece.
    pub(crate) fn tick(&mut self, now: u64) -> Option<(u32, LivePiece)> {
        if self.done {
            return None;
        }
        if self.abort.is_none()
            && (now.saturating_sub(self.started_ms) > LIVE_MAX_MS
                || now.saturating_sub(self.last_append_ms) > LIVE_IDLE_MS)
        {
            self.abort = Some(AbortReason::Cancelled);
        }
        let piece = if !self.opened {
            self.opened = true;
            LivePiece::Open {}
        } else if let Some(reason) = self.abort {
            self.done = true;
            LivePiece::Abort { reason }
        } else {
            let end = policy::floor_boundary(
                &self.released,
                (self.sent + LIVE_TEXT_MAX).min(self.released.len()),
            );
            let off = self.sent as u64;
            let text = self.released[self.sent..end].to_string();
            let snapshot = self.sent < self.resend_until;
            self.sent = end;
            if snapshot {
                LivePiece::Snapshot { off, text }
            } else {
                LivePiece::Delta { off, text }
            }
        };
        let seq = self.seq;
        self.seq = self.seq.saturating_add(1);
        Some((seq, piece))
    }
}

/// What a received frame changes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Got {
    /// Nothing to show (an empty step, a repeat, an opening).
    Nothing,
    /// New text at the end.
    Text(String),
    /// Frames were lost: ask the sender to resend from `have`.
    Gap {
        /// The bytes this side has.
        have: u64,
    },
    /// The stream ended without a final message.
    Abort(AbortReason),
}

/// The receiver's side of one stream: in memory only.
#[derive(Debug, Default)]
pub(crate) struct In {
    /// The text so far.
    pub(crate) text: String,
    last_seq: Option<u32>,
    last_resync_ms: Option<u64>,
}

impl In {
    /// Frame `seq` says `piece`.
    pub(crate) fn frame(&mut self, seq: u32, piece: LivePiece, now: u64) -> Got {
        if self.last_seq.is_some_and(|l| seq <= l) {
            return Got::Nothing;
        }
        self.last_seq = Some(seq);
        match piece {
            LivePiece::Open {} => Got::Nothing,
            LivePiece::Abort { reason } => Got::Abort(reason),
            LivePiece::Delta { off, text } | LivePiece::Snapshot { off, text } => {
                let len = self.text.len();
                let Ok(off) = usize::try_from(off) else {
                    return Got::Nothing;
                };
                if off > len {
                    if self
                        .last_resync_ms
                        .is_some_and(|t| now < t.saturating_add(LIVE_RESYNC_EVERY_MS))
                    {
                        return Got::Nothing;
                    }
                    self.last_resync_ms = Some(now);
                    return Got::Gap { have: len as u64 };
                }
                let skip = len - off;
                if skip >= text.len()
                    || !text.is_char_boundary(skip)
                    || len + text.len() - skip > MAX_TEXT
                {
                    return Got::Nothing;
                }
                let add = &text[skip..];
                self.text.push_str(add);
                Got::Text(add.to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::quiet::{FRAME_LEN, LIVE_STEP_MS, QuietBody, QuietFrame};

    const LINK: LinkId = LinkId([9; 32]);
    const ID: [u8; 16] = [7; 16];
    const T: u64 = 1_800_000_000_000;
    const KBOX: [u8; 32] = [3; 32];

    /// The text a receiver shows after taking these frames in order.
    fn shown(frames: &[(u32, LivePiece)]) -> (String, Vec<Got>) {
        let mut i = In::default();
        let got = frames
            .iter()
            .map(|(s, p)| i.frame(*s, p.clone(), T))
            .collect();
        (i.text, got)
    }

    /// The whole frame on the wire, as the link puts it.
    fn wire(seq: u32, piece: &LivePiece) -> Vec<u8> {
        let pt = QuietFrame {
            ts: T,
            body: QuietBody::Live {
                id: ID,
                seq,
                ct: seal_piece(&KBOX, &LINK, 2, &ID, seq, piece),
            },
        }
        .to_padded()
        .expect("one bucket");
        crate::mailbox::caps::seal_quiet(&KBOX, &LINK, 2, &pt)
    }

    #[test]
    fn a_secret_split_across_two_pieces_is_never_framed() {
        let mut o = Out::new(ID, T);
        assert_eq!(o.append("here it is: ghp_0123456789", T), Append::Streaming);
        let mut frames = vec![];
        for k in 0..8 {
            frames.extend(o.tick(T + k * LIVE_STEP_MS));
        }
        assert!(matches!(
            o.append("abcdefghijABCDEFGHIJ0123 and more", T + 2_000),
            Append::Blocked(f) if !f.is_empty()
        ));
        for k in 8..16 {
            frames.extend(o.tick(T + k * LIVE_STEP_MS));
        }
        assert!(o.done(), "the abort frame went");
        let (text, got) = shown(&frames);
        assert!(
            !text.contains("ghp_"),
            "no part of the token is shown: {text:?}"
        );
        assert_eq!(got.last(), Some(&Got::Abort(AbortReason::Blocked)));
        assert_eq!(o.append("x", T + 5_000), Append::Closed);
    }

    #[test]
    fn every_step_is_one_frame_of_one_size_whatever_the_pace() {
        // Nothing, a trickle, a burst far larger than a frame, multi-byte text: one frame per step, 305 bytes each
        let mut o = Out::new(ID, T);
        // (Not a run of BIP-39 words: twelve of those are a seed phrase the scanner holds the stream for)
        let burst = "xyzzy ".repeat(400);
        let paces: [&str; 6] = ["", "a", &burst, "", "\u{1F600} ünïcode ", ""];
        for (n, p) in (0u64..).zip(paces.iter().cycle().take(60)) {
            o.append(p, T + n * LIVE_STEP_MS);
            let (seq, piece) = o.tick(T + n * LIVE_STEP_MS).expect("a frame every step");
            assert_eq!(u64::from(seq), n);
            assert_eq!(wire(seq, &piece).len(), FRAME_LEN, "step {n}: {piece:?}");
        }
    }

    #[test]
    fn a_frame_opens_only_with_its_key_number_stream_and_epoch() {
        let p = LivePiece::Delta {
            off: 5,
            text: "hello".into(),
        };
        let ct = seal_piece(&KBOX, &LINK, 2, &ID, 3, &p);
        assert_eq!(open_piece(&KBOX, &LINK, 2, &ID, 3, &ct), Some(p));
        assert_eq!(
            open_piece(&KBOX, &LINK, 2, &ID, 4, &ct),
            None,
            "another number"
        );
        assert_eq!(
            open_piece(&KBOX, &LINK, 2, &[8; 16], 3, &ct),
            None,
            "another stream"
        );
        assert_eq!(
            open_piece(&KBOX, &LINK, 3, &ID, 3, &ct),
            None,
            "another epoch"
        );
        assert_eq!(
            open_piece(&[4; 32], &LINK, 2, &ID, 3, &ct),
            None,
            "another key"
        );
        assert_ne!(final_salt(&LINK, &ID), final_salt(&LINK, &[8; 16]));
        assert_ne!(final_salt(&LINK, &ID), final_salt(&LinkId([1; 32]), &ID));
    }

    #[test]
    fn lost_frames_are_asked_for_and_resent_as_snapshots() {
        let mut o = Out::new(ID, T);
        let words = "one two three four five six seven eight nine ten ".repeat(12);
        o.append(&words, T);
        o.append(" end", T);
        let mut frames = vec![];
        for k in 0..12 {
            frames.extend(o.tick(T + k * LIVE_STEP_MS));
        }
        // Frames 2 and 3 are lost on the way
        let mut i = In::default();
        let mut asked = None;
        for (s, p) in frames.iter().filter(|(s, _)| *s != 2 && *s != 3) {
            if let Got::Gap { have } = i.frame(*s, p.clone(), T) {
                asked.get_or_insert(have);
            }
        }
        let have = asked.expect("the receiver asks for what it lacks");
        assert!(i.text.len() < 200, "it stopped at the gap");
        o.resync(have);
        let mut snapshots = 0;
        for k in 12..40 {
            let (s, p) = o.tick(T + k * LIVE_STEP_MS).expect("frame");
            snapshots += usize::from(matches!(p, LivePiece::Snapshot { .. }));
            i.frame(s, p, T + 3_000);
        }
        assert!(snapshots > 0);
        assert_eq!(i.text, o.released, "whole again, in order, nothing twice");
        // A repeated or older frame changes nothing
        assert_eq!(
            i.frame(
                1,
                LivePiece::Delta {
                    off: 0,
                    text: "x".into()
                },
                T
            ),
            Got::Nothing
        );
    }

    #[test]
    fn a_stream_ends_itself_when_nobody_appends_or_it_runs_too_long() {
        let mut o = Out::new(ID, T);
        o.tick(T);
        assert!(matches!(
            o.tick(T + LIVE_IDLE_MS + 1),
            Some((
                _,
                LivePiece::Abort {
                    reason: AbortReason::Cancelled
                }
            ))
        ));
        assert_eq!(o.tick(T + LIVE_IDLE_MS + 300), None);
        let mut o = Out::new(ID, T);
        o.tick(T);
        for k in 1..(LIVE_MAX_MS / 60_000) {
            o.append("x", T + k * 60_000);
            o.tick(T + k * 60_000);
        }
        o.append("x", T + LIVE_MAX_MS + 1);
        assert!(matches!(
            o.tick(T + LIVE_MAX_MS + 1),
            Some((_, LivePiece::Abort { .. }))
        ));
    }
}
