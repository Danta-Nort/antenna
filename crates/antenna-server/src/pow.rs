// SPDX-License-Identifier: AGPL-3.0-only
//! The stateless proof of work on `create` (MAILBOX §5.2) and the server's hashes of capabilities (§4.2).
//!
//! ```text
//! challenge = HMAC(K_P, "x/mbx/v1/pow-challenge" ‖ u64be(⌊unix_s / 600⌋))
//! digest    = H("x/mbx/v1/pow" ‖ challenge ‖ H(req) ‖ u64be(nonce))
//! accepted  ⇔ challenge is the current or the previous one ∧ leading zero bits of digest ≥ bits
//!             ∧ the pair (challenge, H(req)) has not been seen before
//! ```
//!
//! The directory's proof of work on creating a name (`docs/DIRECTORY.md`, D-171) is the same construction with its own
//! label, `x/dir/v1/pow`, in place of `x/mbx/v1/pow`, and its own key: a proof made for one never counts for the other.
//!
//! A bug here is a denial of service of the server, never a leak: the proof is a price on creating mailboxes, not data
//! protection (§5.2). Only SHA-256 and HMAC-SHA256 from `sha2` and `hmac` (SPEC §14).

use std::collections::HashMap;

use hmac::{Hmac, KeyInit, Mac};
use sha2::{Digest, Sha256};

/// The length of a challenge window in seconds.
pub const WINDOW_S: u64 = 600;

/// The lowest difficulty the server accepts: MAILBOX §5.2's default. The operator may only raise it (up to
/// [`MAX_BITS`]), so no setting makes creating mailboxes cheaper than the specification says.
pub const MIN_BITS: u32 = 18;

/// The highest difficulty the server accepts (§5.2: "under load the operator raises it up to 24"; a margin above).
pub const MAX_BITS: u32 = 28;

/// SHA-256 over the concatenation of the parts.
pub fn sha256(parts: &[&[u8]]) -> [u8; 32] {
    let mut h = Sha256::new();
    for p in parts {
        h.update(p);
    }
    h.finalize().into()
}

fn hmac(key: &[u8; 32], parts: &[&[u8]]) -> [u8; 32] {
    let mut m =
        <Hmac<Sha256> as KeyInit>::new_from_slice(key).expect("HMAC accepts any key length");
    for p in parts {
        m.update(p);
    }
    m.finalize().into_bytes().into()
}

/// `rid = H("x/mbx/v1/read-id" ‖ rcap)`: the only form in which the server keeps a read capability.
pub fn read_id(rcap: &[u8; 32]) -> [u8; 32] {
    sha256(&[b"x/mbx/v1/read-id", rcap])
}

/// `wid = H("x/mbx/v1/write-id" ‖ wcap)`: the only form in which the server keeps a write capability.
pub fn write_id(wcap: &[u8; 32]) -> [u8; 32] {
    sha256(&[b"x/mbx/v1/write-id", wcap])
}

/// The label of the mailbox's proof of work (MAILBOX §5.2).
pub const MAILBOX_LABEL: &[u8] = antenna_proto::mailbox::label::POW;

/// The label of the directory's proof of work (D-171).
pub const DIRECTORY_LABEL: &[u8] = antenna_proto::directory::label::POW;

/// The label of the directory's lighter proof of work on a lookup past the free ones (D-171).
pub const LOOKUP_LABEL: &[u8] = antenna_proto::directory::label::LOOKUP_POW;

/// The digest of a proof for `req` (the transmitted bytes of `create-body`).
pub fn digest(challenge: &[u8; 32], req: &[u8], nonce: u64) -> [u8; 32] {
    let req_hash = sha256(&[req]);
    digest_with_hash(MAILBOX_LABEL, challenge, &req_hash, nonce)
}

fn digest_with_hash(
    label: &[u8],
    challenge: &[u8; 32],
    req_hash: &[u8; 32],
    nonce: u64,
) -> [u8; 32] {
    sha256(&[label, challenge, req_hash, &nonce.to_be_bytes()])
}

/// The number of leading zero bits of `d`.
pub fn leading_zero_bits(d: &[u8; 32]) -> u32 {
    let mut n = 0;
    for b in d {
        if *b == 0 {
            n += 8;
        } else {
            n += b.leading_zeros();
            break;
        }
    }
    n
}

/// Finds a nonce for `req` under `challenge` (what a client does; the server's tests and future clients use it).
pub fn solve(challenge: &[u8; 32], req: &[u8], bits: u32) -> u64 {
    solve_labeled(MAILBOX_LABEL, challenge, req, bits)
}

/// [`solve`] for the proof of work with `label` ([`MAILBOX_LABEL`] or [`DIRECTORY_LABEL`]).
pub fn solve_labeled(label: &[u8], challenge: &[u8; 32], req: &[u8], bits: u32) -> u64 {
    let req_hash = sha256(&[req]);
    let mut nonce = 0u64;
    while leading_zero_bits(&digest_with_hash(label, challenge, &req_hash, nonce)) < bits {
        nonce = nonce.wrapping_add(1);
    }
    nonce
}

/// Why a proof was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// The challenge is neither the current nor the previous window's.
    Stale,
    /// The digest has too few leading zero bits.
    Weak,
    /// This challenge was already spent on this very request.
    Replayed,
}

/// The proof-of-work state: the key `K_P`, the difficulty and the spent pairs of the current and previous window.
pub struct PowState {
    key: [u8; 32],
    bits: u32,
    label: &'static [u8],
    /// Spent `H(req)` per window index; only the current and the previous window are kept.
    spent: HashMap<u64, std::collections::HashSet<[u8; 32]>>,
}

impl PowState {
    /// A new state with a fresh random key. The key lives only in memory: a restart invalidates outstanding
    /// challenges, and a client fetches `info` again (the challenge is stateless by design, §5.2).
    pub fn new(key: [u8; 32], bits: u32) -> Self {
        Self::labeled(key, bits, MAILBOX_LABEL)
    }

    /// A state whose digests use `label` ([`MAILBOX_LABEL`] or [`DIRECTORY_LABEL`]).
    pub fn labeled(key: [u8; 32], bits: u32, label: &'static [u8]) -> Self {
        Self {
            key,
            bits: bits.clamp(MIN_BITS, MAX_BITS),
            label,
            spent: HashMap::new(),
        }
    }

    /// The difficulty in effect.
    pub fn bits(&self) -> u32 {
        self.bits
    }

    /// The challenge of window `w`.
    pub fn challenge_for(&self, w: u64) -> [u8; 32] {
        hmac(&self.key, &[b"x/mbx/v1/pow-challenge", &w.to_be_bytes()])
    }

    /// The current challenge at `now_s` and how many seconds it is still accepted (to the end of the next window).
    pub fn current(&self, now_s: u64) -> ([u8; 32], u64) {
        let w = now_s / WINDOW_S;
        let valid_until = w.saturating_add(2).saturating_mul(WINDOW_S);
        (self.challenge_for(w), valid_until.saturating_sub(now_s))
    }

    /// Checks a proof for `req` at `now_s` and, if it is accepted, marks the pair spent.
    pub fn check(
        &mut self,
        now_s: u64,
        challenge: &[u8; 32],
        req: &[u8],
        nonce: u64,
    ) -> Result<(), Refusal> {
        self.check_as(self.label, self.bits, now_s, challenge, req, nonce)
    }

    /// [`Self::check`] for another proof under the same key and challenge: its own `label` and difficulty `bits`
    /// (the directory's lookup proof, lighter than a new name's). The spent pairs are shared.
    pub fn check_as(
        &mut self,
        label: &[u8],
        bits: u32,
        now_s: u64,
        challenge: &[u8; 32],
        req: &[u8],
        nonce: u64,
    ) -> Result<(), Refusal> {
        let proof = self.verify_as(label, bits, now_s, challenge, req, nonce)?;
        self.spend(proof)
    }

    /// Checks a proof as [`Self::check_as`] does, a spent one included, but does not spend it: the caller decides
    /// whether the request is admitted (a shared rate limit counts only requests that did their work) and then
    /// calls [`Self::spend`] under the same borrow, so a proof is spent at most once.
    pub fn verify_as(
        &mut self,
        label: &[u8],
        bits: u32,
        now_s: u64,
        challenge: &[u8; 32],
        req: &[u8],
        nonce: u64,
    ) -> Result<Verified, Refusal> {
        let w = now_s / WINDOW_S;
        self.spent.retain(|k, _| k.saturating_add(1) >= w);
        // Compare against both accepted windows; the challenge is not secret, so plain comparison is fine.
        let window = [w, w.saturating_sub(1)]
            .into_iter()
            .find(|cw| self.challenge_for(*cw) == *challenge)
            .ok_or(Refusal::Stale)?;
        let req_hash = sha256(&[req]);
        if leading_zero_bits(&digest_with_hash(label, challenge, &req_hash, nonce)) < bits {
            return Err(Refusal::Weak);
        }
        if self
            .spent
            .get(&window)
            .is_some_and(|s| s.contains(&req_hash))
        {
            return Err(Refusal::Replayed);
        }
        Ok(Verified { window, req_hash })
    }

    /// Marks a proof from [`Self::verify_as`] spent; `Replayed` when it already is.
    pub fn spend(&mut self, proof: Verified) -> Result<(), Refusal> {
        if !self
            .spent
            .entry(proof.window)
            .or_default()
            .insert(proof.req_hash)
        {
            return Err(Refusal::Replayed);
        }
        Ok(())
    }
}

/// A proof that [`PowState::verify_as`] accepted and that is not spent yet.
#[derive(Debug)]
pub struct Verified {
    window: u64,
    req_hash: [u8; 32],
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zero_bits_are_counted_across_bytes() {
        let mut d = [0xffu8; 32];
        assert_eq!(leading_zero_bits(&d), 0);
        d[0] = 0;
        d[1] = 0x1f;
        assert_eq!(leading_zero_bits(&d), 11);
        assert_eq!(leading_zero_bits(&[0u8; 32]), 256);
    }

    #[test]
    fn a_solved_proof_is_accepted_once_and_only_for_its_request() {
        let mut pow = PowState::new([7u8; 32], MIN_BITS);
        let now = 1_800_000_000;
        let (ch, valid) = pow.current(now);
        assert!(valid > WINDOW_S);
        let nonce = solve(&ch, b"request one", MIN_BITS);
        // The key, time and requests are fixed, so this is deterministic, not a 2^-18 chance per run.
        assert_eq!(
            pow.check(now, &ch, b"request two", nonce),
            Err(Refusal::Weak)
        );
        assert_eq!(pow.check(now, &ch, b"request one", nonce), Ok(()));
        assert_eq!(
            pow.check(now, &ch, b"request one", nonce),
            Err(Refusal::Replayed)
        );
    }

    #[test]
    fn a_verified_proof_is_spent_only_when_spent_and_only_once() {
        let mut pow = PowState::new([8u8; 32], MIN_BITS);
        let now = 1_800_000_000;
        let (ch, _) = pow.current(now);
        let nonce = solve(&ch, b"r", MIN_BITS);
        // Verified but not admitted: still usable
        assert!(
            pow.verify_as(MAILBOX_LABEL, MIN_BITS, now, &ch, b"r", nonce)
                .is_ok()
        );
        let proof = pow
            .verify_as(MAILBOX_LABEL, MIN_BITS, now, &ch, b"r", nonce)
            .expect("still unspent");
        assert_eq!(pow.spend(proof), Ok(()));
        assert_eq!(
            pow.verify_as(MAILBOX_LABEL, MIN_BITS, now, &ch, b"r", nonce)
                .map(|_| ()),
            Err(Refusal::Replayed)
        );
        assert_eq!(pow.check(now, &ch, b"r", nonce), Err(Refusal::Replayed));
    }

    #[test]
    fn the_previous_window_is_accepted_and_the_one_before_is_stale() {
        let mut pow = PowState::new([9u8; 32], MIN_BITS);
        let now = 1_800_000_000;
        let (ch, _) = pow.current(now);
        let nonce = solve(&ch, b"r", MIN_BITS);
        assert_eq!(
            pow.check(now + 2 * WINDOW_S, &ch, b"r", nonce),
            Err(Refusal::Stale)
        );
        assert_eq!(pow.check(now + WINDOW_S, &ch, b"r", nonce), Ok(()));
    }

    #[test]
    fn a_proof_for_one_label_does_not_count_for_the_other() {
        let key = [5u8; 32];
        let now = 1_800_000_000;
        let mut dir = PowState::labeled(key, MIN_BITS, DIRECTORY_LABEL);
        let mut mbx = PowState::new(key, MIN_BITS);
        let (ch, _) = dir.current(now);
        let nonce = solve(&ch, b"r", MIN_BITS);
        // Same key, time and request: only the label differs, and the mailbox's proof is too weak for the directory.
        assert_eq!(dir.check(now, &ch, b"r", nonce), Err(Refusal::Weak));
        assert_eq!(mbx.check(now, &ch, b"r", nonce), Ok(()));
        let nonce = solve_labeled(DIRECTORY_LABEL, &ch, b"r", MIN_BITS);
        assert_eq!(dir.check(now, &ch, b"r", nonce), Ok(()));
    }

    #[test]
    fn the_difficulty_is_never_below_the_specification() {
        assert_eq!(PowState::new([0u8; 32], 1).bits(), MIN_BITS);
        assert_eq!(PowState::new([0u8; 32], 99).bits(), MAX_BITS);
    }

    #[test]
    fn capability_hashes_are_domain_separated() {
        let cap = [3u8; 32];
        assert_ne!(read_id(&cap), write_id(&cap));
        assert_ne!(read_id(&cap), cap);
    }
}
