// SPDX-License-Identifier: AGPL-3.0-only
//! A call's 4 emoji (PROTOCOL §26.10, D-186; experimental): what both people compare on their call screens, as
//! Telegram shows 4 emoji from its call key. They come from the two DTLS certificate fingerprints of the call's SDPs
//! (the offer's and the answer's), so both screens show the same 4 exactly when each device talks DTLS with the
//! certificate of the other one, and differ when anyone in the middle swapped a certificate.
//!
//! No new cryptography: BLAKE3 in derive-key mode with a context of its own, over the call's ID and the two
//! fingerprints (sorted, each length-prefixed); each of the first 4 bytes picks one of the 256 emoji of
//! [`CALL_EMOJI`], so the 4 carry 32 bits, as Telegram's call emoji carry about 33. A check for people's eyes on top of
//! the link's authentication of the SDP (§26), not a replacement for it.

use antenna_proto::call_emoji::CALL_EMOJI;

use crate::crypto;

/// BLAKE3 `derive_key` context of a call's emoji.
pub const EMOJI_CONTEXT: &str = "x 2026-12-01 call-emoji v2";

/// The 4 emoji of call `id` from the offer's and the answer's normalized fingerprints
/// ([`antenna_proto::call::sdp_fingerprint`]), in either order.
pub(crate) fn from_fingerprints(id: &[u8; 16], a: &str, b: &str) -> Vec<String> {
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    let mut data = Vec::with_capacity(16 + 8 + lo.len() + hi.len());
    data.extend_from_slice(id);
    data.extend_from_slice(&crypto::lp(lo.as_bytes()));
    data.extend_from_slice(&crypto::lp(hi.as_bytes()));
    let h = crypto::blake3_dk(EMOJI_CONTEXT, &data);
    h[..4]
        .iter()
        .map(|&b| CALL_EMOJI[usize::from(b)].to_string())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use antenna_proto::call::sdp_fingerprint;

    fn call_emoji(id: &[u8; 16], offer_sdp: &str, answer_sdp: &str) -> Option<Vec<String>> {
        Some(from_fingerprints(
            id,
            &sdp_fingerprint(offer_sdp)?,
            &sdp_fingerprint(answer_sdp)?,
        ))
    }

    const ID: [u8; 16] = [0x11; 16];
    const FP_A: &str = "sha-256 AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89";
    const FP_B: &str = "sha-256 10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FE";

    #[test]
    fn fixed_vector_and_both_sides_agree() {
        let offer = format!(
            "v=0\r\na=fingerprint:{}\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n",
            FP_A.to_lowercase()
        );
        let answer = format!("v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=fingerprint:{FP_B}\r\n");
        let caller = call_emoji(&ID, &offer, &answer).expect("both SDPs name a fingerprint");
        assert_eq!(caller.len(), 4);
        // Wine glass, telescope, taco, fish (the same from the `blake3` Python package and the table)
        assert_eq!(caller.concat(), "\u{1F377}\u{1F52D}\u{1F32E}\u{1F41F}");
        // The callee reads the same two SDPs (and the order of the fingerprints does not matter)
        assert_eq!(from_fingerprints(&ID, FP_B, FP_A), caller);
    }

    #[test]
    fn a_certificate_in_the_middle_changes_them() {
        // A side in the middle: each device sees the middle's fingerprint instead of the other device's
        const FP_M: &str = "sha-256 10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FE:10:32:54:76:98:BA:DC:FF";
        let real = from_fingerprints(&ID, FP_A, FP_B);
        assert_ne!(from_fingerprints(&ID, FP_A, FP_M), real);
        // Another call with the same certificates shows others
        assert_ne!(from_fingerprints(&[0x12; 16], FP_A, FP_B), real);
        assert_eq!(
            call_emoji(&ID, "v=0\r\n", "v=0\r\na=fingerprint:sha-256 AB\r\n"),
            None
        );
    }
}
