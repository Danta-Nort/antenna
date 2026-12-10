// SPDX-License-Identifier: AGPL-3.0-only
//! Drives `PowState::check` with arbitrary time, challenge, request and nonce, several calls in a row on one state.
//! Properties: no panic (time near `u64::MAX` included); an accepted proof really has the zero bits the state asks
//! for; the same (challenge, request) pair is never accepted twice.
#![no_main]

use antenna_server::pow::{self, PowState, Refusal};
use arbitrary::Arbitrary;
use libfuzzer_sys::fuzz_target;

#[derive(Arbitrary, Debug)]
struct Input {
    key: [u8; 32],
    bits: u32,
    calls: Vec<Call>,
}

#[derive(Arbitrary, Debug)]
struct Call {
    now_s: u64,
    /// Use the genuine challenge of the window `now_s / WINDOW_S` shifted by `window_shift`, instead of `challenge`.
    genuine: bool,
    window_shift: i8,
    challenge: [u8; 32],
    req: Vec<u8>,
    nonce: u64,
}

fuzz_target!(|input: Input| {
    let mut state = PowState::new(input.key, input.bits);
    let bits = state.bits();
    assert!((pow::MIN_BITS..=pow::MAX_BITS).contains(&bits));
    let mut accepted: Vec<([u8; 32], Vec<u8>)> = Vec::new();
    for c in input.calls.iter().take(16) {
        let challenge = if c.genuine {
            let w = (c.now_s / pow::WINDOW_S).wrapping_add_signed(i64::from(c.window_shift));
            state.challenge_for(w)
        } else {
            c.challenge
        };
        let _ = state.current(c.now_s);
        match state.check(c.now_s, &challenge, &c.req, c.nonce) {
            Ok(()) => {
                let d = pow::digest(&challenge, &c.req, c.nonce);
                assert!(pow::leading_zero_bits(&d) >= bits);
                assert!(
                    !accepted
                        .iter()
                        .any(|(ch, r)| *ch == challenge && *r == c.req)
                );
                accepted.push((challenge, c.req.clone()));
            }
            Err(Refusal::Stale | Refusal::Weak | Refusal::Replayed) => {}
        }
    }
});
