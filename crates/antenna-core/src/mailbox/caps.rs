// SPDX-License-Identifier: AGPL-3.0-only
//! The capabilities of a mailbox epoch (`docs/MAILBOX.md` §4.2), the outer layer of a blob (§4.5) and the client's
//! proof of work on `create` (§5.2).
//!
//! Only HKDF-SHA256, SHA-256 and ChaCha20-Poly1305 from the crates of SPEC §14 (`crypto::hkdf32`, `crypto::sha256`,
//! `chacha20poly1305`), each with its own domain separation label: no new construction. The per-blob key comes from a
//! random salt, so the zero nonce is never reused under one key without a counter at the sender (the technique of
//! `xfile/0` files, D-F-2, and of streams, PROTOCOL §20).

use antenna_proto::{
    LinkId,
    mailbox::{BLOB_OVERHEAD, BLOB_VERSION, label},
};
use chacha20poly1305::{
    ChaCha20Poly1305, KeyInit, Nonce,
    aead::{Aead, Payload},
};

use crate::crypto::{self, Secret32};

/// What the writer of an epoch knows (the contact, from the announcement's `ws`): the write capability per server
/// and the payload key.
pub(crate) struct WriteKeys {
    /// `wcap_i` per server position.
    pub wcaps: Vec<Secret32>,
    /// `kbox`.
    pub kbox: Secret32,
}

/// What the reader of an epoch knows (the side that created the mailboxes, from its random `bs`).
pub(crate) struct ReadKeys {
    /// `ws`, the seed the announcement carries.
    pub ws: Secret32,
    /// `rcap_i` per server position.
    pub rcaps: Vec<Secret32>,
    /// The writer's keys, derived from `ws` like the contact derives them.
    pub write: WriteKeys,
}

fn e32(epoch: u32) -> [u8; 4] {
    epoch.to_be_bytes()
}

/// The writer's keys of epoch `epoch` for `servers` positions (§4.2).
pub(crate) fn write_keys(ws: &[u8; 32], link: &LinkId, epoch: u32, servers: usize) -> WriteKeys {
    let e = e32(epoch);
    let wcaps = (0..servers)
        .map(|i| {
            let i = [u8::try_from(i).unwrap_or(u8::MAX)];
            crypto::hkdf32(label::SALT, ws, &[label::WRITE_CAP, &link.0, &e, &i])
        })
        .collect();
    let kbox = crypto::hkdf32(label::SALT, ws, &[label::PAYLOAD_KEY, &link.0, &e]);
    WriteKeys { wcaps, kbox }
}

/// The reader's keys of epoch `epoch` for `servers` positions, from the epoch's secret `bs` (§4.2).
pub(crate) fn read_keys(bs: &[u8; 32], link: &LinkId, epoch: u32, servers: usize) -> ReadKeys {
    let e = e32(epoch);
    let ws = crypto::hkdf32(label::SALT, bs, &[label::WRITE_SEED, &link.0, &e]);
    let rcaps = (0..servers)
        .map(|i| {
            let i = [u8::try_from(i).unwrap_or(u8::MAX)];
            crypto::hkdf32(label::SALT, bs, &[label::READ_CAP, &link.0, &e, &i])
        })
        .collect();
    let write = write_keys(&ws, link, epoch, servers);
    ReadKeys { ws, rcaps, write }
}

/// `rid = H("x/mbx/v1/read-id" ‖ rcap)`: what the server stores for the read capability.
pub(crate) fn read_id(rcap: &[u8; 32]) -> [u8; 32] {
    crypto::sha256(&[label::READ_ID, rcap])
}

/// `wid = H("x/mbx/v1/write-id" ‖ wcap)`: what the server stores for the write capability.
pub(crate) fn write_id(wcap: &[u8; 32]) -> [u8; 32] {
    crypto::sha256(&[label::WRITE_ID, wcap])
}

fn aad(link: &LinkId, epoch: u32) -> Vec<u8> {
    [label::BLOB_AAD, &link.0[..], &e32(epoch)[..]].concat()
}

fn blob_key(kbox: &[u8; 32], salt: &[u8; 32]) -> Secret32 {
    crypto::hkdf32(salt, kbox, &[label::BLOB_KEY])
}

/// `blob = u8(1) ‖ salt ‖ Seal(k, 0¹², aad, ct)` (§4.5): `ct` is a routing blob's padded `e2e-frame`, without the
/// link ID and without anything of the libsignal header in the clear.
pub(crate) fn seal(kbox: &[u8; 32], link: &LinkId, epoch: u32, ct: &[u8]) -> Vec<u8> {
    let salt = crypto::random::<32>();
    let k = blob_key(kbox, &salt);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let aad = aad(link, epoch);
    let sealed = cipher
        .encrypt(&Nonce::from([0u8; 12]), Payload { msg: ct, aad: &aad })
        .expect("ChaCha20-Poly1305 encrypts any length below 256 GiB");
    let mut out = Vec::with_capacity(BLOB_OVERHEAD + ct.len());
    out.push(BLOB_VERSION);
    out.extend_from_slice(&salt);
    out.extend_from_slice(&sealed);
    out
}

/// Opens a blob of this mailbox (§4.5); `None` for anything else: too short, another version, another link or epoch,
/// a planted or damaged blob (the server does not know `kbox`).
pub(crate) fn open(kbox: &[u8; 32], link: &LinkId, epoch: u32, blob: &[u8]) -> Option<Vec<u8>> {
    if blob.len() < BLOB_OVERHEAD || blob[0] != BLOB_VERSION {
        return None;
    }
    let salt: [u8; 32] = blob[1..33].try_into().ok()?;
    let k = blob_key(kbox, &salt);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let aad = aad(link, epoch);
    cipher
        .decrypt(
            &Nonce::from([0u8; 12]),
            Payload {
                msg: &blob[33..],
                aad: &aad,
            },
        )
        .ok()
}

/// A quiet frame (MAILBOX §4.11, D-231): `u8(1) ‖ salt ‖ Seal(k, 0¹², aad, pt)` with `k = HKDF(salt, kbox,
/// "x/mbx/v1/quiet-key")` and `aad = "x/mbx/v1/quiet" ‖ link_id ‖ u32be(e)`: the construction of [`seal`] under its own
/// labels, so a quiet frame never opens as a mailbox blob or the other way round. `pt` is one padded bucket, so the
/// frame is always [`antenna_proto::quiet::FRAME_LEN`] bytes.
pub(crate) fn seal_quiet(kbox: &[u8; 32], link: &LinkId, epoch: u32, pt: &[u8]) -> Vec<u8> {
    use antenna_proto::quiet::{FRAME_VERSION, label as q};
    let salt = crypto::random::<32>();
    let k = crypto::hkdf32(&salt, kbox, &[q::FRAME_KEY]);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let aad = [q::FRAME_AAD, &link.0[..], &e32(epoch)[..]].concat();
    let sealed = cipher
        .encrypt(&Nonce::from([0u8; 12]), Payload { msg: pt, aad: &aad })
        .expect("ChaCha20-Poly1305 encrypts any length below 256 GiB");
    let mut out = Vec::with_capacity(BLOB_OVERHEAD + pt.len());
    out.push(FRAME_VERSION);
    out.extend_from_slice(&salt);
    out.extend_from_slice(&sealed);
    out
}

/// Opens a quiet frame of this mailbox; `None` for anything else (another size, version, link, epoch or key, a planted
/// frame: the server does not know `kbox`).
pub(crate) fn open_quiet(
    kbox: &[u8; 32],
    link: &LinkId,
    epoch: u32,
    frame: &[u8],
) -> Option<Vec<u8>> {
    use antenna_proto::quiet::{FRAME_LEN, FRAME_VERSION, label as q};
    if frame.len() != FRAME_LEN || frame[0] != FRAME_VERSION {
        return None;
    }
    let salt: [u8; 32] = frame[1..33].try_into().ok()?;
    let k = crypto::hkdf32(&salt, kbox, &[q::FRAME_KEY]);
    let cipher = ChaCha20Poly1305::new_from_slice(k.as_slice()).expect("32-byte key");
    let aad = [q::FRAME_AAD, &link.0[..], &e32(epoch)[..]].concat();
    cipher
        .decrypt(
            &Nonce::from([0u8; 12]),
            Payload {
                msg: &frame[33..],
                aad: &aad,
            },
        )
        .ok()
}

/// The highest difficulty the client works for: the server's own ceiling (MAILBOX §5.2; `antenna-server`
/// `pow::MAX_BITS`). A server asking for more is refused rather than given minutes of CPU.
pub(crate) const POW_MAX_BITS: u32 = 28;

fn leading_zero_bits(d: &[u8; 32]) -> u32 {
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

/// Finds a nonce with `digest = H("x/mbx/v1/pow" ‖ challenge ‖ H(req) ‖ u64be(nonce))` having at least `bits` leading
/// zero bits (§5.2); `None` above [`POW_MAX_BITS`]. CPU-bound: run it off the async threads.
pub(crate) fn solve_pow(challenge: &[u8; 32], req: &[u8], bits: u32) -> Option<u64> {
    solve_pow_labeled(label::POW, challenge, req, bits)
}

/// [`solve_pow`] under another label: a request inbox's write (`x/mbx/v1/inbox-pow`, D-190).
pub(crate) fn solve_pow_labeled(
    lbl: &[u8],
    challenge: &[u8; 32],
    req: &[u8],
    bits: u32,
) -> Option<u64> {
    if bits > POW_MAX_BITS {
        return None;
    }
    let req_hash = crypto::sha256(&[req]);
    (0..u64::MAX).find(|nonce| {
        let d = crypto::sha256(&[lbl, challenge, &req_hash, &nonce.to_be_bytes()]);
        leading_zero_bits(&d) >= bits
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINK: LinkId = LinkId([9; 32]);

    #[test]
    fn the_writer_derives_what_the_reader_derives_and_nothing_to_read() {
        let bs = [1u8; 32];
        let r = read_keys(&bs, &LINK, 4, 3);
        let w = write_keys(&r.ws, &LINK, 4, 3);
        assert_eq!(*w.kbox, *r.write.kbox);
        for i in 0..3 {
            assert_eq!(*w.wcaps[i], *r.write.wcaps[i]);
            // Read and write capabilities differ, and so do the servers' positions (§4.2)
            assert_ne!(*r.rcaps[i], *w.wcaps[i]);
            assert_ne!(read_id(&r.rcaps[i]), write_id(&w.wcaps[i]));
        }
        assert_ne!(*r.rcaps[0], *r.rcaps[1]);
        assert_ne!(*w.wcaps[0], *w.wcaps[1]);
        // The epoch and the link are in every derivation
        let other_epoch = read_keys(&bs, &LINK, 5, 1);
        let other_link = read_keys(&bs, &LinkId([8; 32]), 4, 1);
        for o in [&other_epoch, &other_link] {
            assert_ne!(*o.ws, *r.ws);
            assert_ne!(*o.rcaps[0], *r.rcaps[0]);
            assert_ne!(*o.write.kbox, *r.write.kbox);
        }
    }

    #[test]
    fn a_blob_opens_only_with_its_mailbox_key_link_and_epoch() {
        let kbox = [3u8; 32];
        let ct = vec![0x42; 256];
        let blob = seal(&kbox, &LINK, 2, &ct);
        // The visible size is the bucket + 49 bytes (§4.5)
        assert_eq!(blob.len(), 256 + 49);
        assert_eq!(open(&kbox, &LINK, 2, &blob).as_deref(), Some(&ct[..]));
        // A fresh salt every time: two seals of the same bytes differ
        assert_ne!(seal(&kbox, &LINK, 2, &ct), blob);
        assert_eq!(open(&[4u8; 32], &LINK, 2, &blob), None);
        assert_eq!(open(&kbox, &LinkId([8; 32]), 2, &blob), None);
        assert_eq!(open(&kbox, &LINK, 3, &blob), None);
        let mut flipped = blob.clone();
        flipped[40] ^= 1;
        assert_eq!(open(&kbox, &LINK, 2, &flipped), None);
        let mut v2 = blob.clone();
        v2[0] = 2;
        assert_eq!(open(&kbox, &LINK, 2, &v2), None);
        assert_eq!(open(&kbox, &LINK, 2, &blob[..48]), None);
        // The ciphertext does not carry the plaintext's bytes in the clear
        assert!(!blob.windows(16).any(|w| w == &ct[..16]));
    }

    #[test]
    fn a_quiet_frame_is_one_size_opens_only_as_a_quiet_frame_of_its_mailbox() {
        use antenna_proto::quiet::{FRAME_LEN, QuietBody, QuietFrame};
        let kbox = [3u8; 32];
        for on in [false, true] {
            let pt = QuietFrame {
                ts: 1_800_000_000_000,
                body: QuietBody::Typing { on },
            }
            .to_padded()
            .unwrap();
            let f = seal_quiet(&kbox, &LINK, 2, &pt);
            // Constant on the wire whatever it says (D-231): one bucket of 256 + 49
            assert_eq!(f.len(), FRAME_LEN);
            assert_eq!(open_quiet(&kbox, &LINK, 2, &f).as_deref(), Some(&pt[..]));
            // Never a mailbox blob, and a blob is never a quiet frame: the labels differ
            assert_eq!(open(&kbox, &LINK, 2, &f), None);
            assert_eq!(
                open_quiet(&kbox, &LINK, 2, &seal(&kbox, &LINK, 2, &pt)),
                None
            );
            assert_eq!(open_quiet(&[4u8; 32], &LINK, 2, &f), None);
            assert_eq!(open_quiet(&kbox, &LinkId([8; 32]), 2, &f), None);
            assert_eq!(open_quiet(&kbox, &LINK, 3, &f), None);
            let mut flipped = f.clone();
            flipped[100] ^= 1;
            assert_eq!(open_quiet(&kbox, &LINK, 2, &flipped), None);
        }
    }

    #[test]
    fn the_proof_of_work_meets_its_difficulty_and_has_a_ceiling() {
        let challenge = [5u8; 32];
        let req = b"create-body";
        let nonce = solve_pow(&challenge, req, 12).unwrap();
        let d = crypto::sha256(&[
            label::POW,
            &challenge,
            &crypto::sha256(&[req]),
            &nonce.to_be_bytes(),
        ]);
        assert!(leading_zero_bits(&d) >= 12);
        assert_eq!(solve_pow(&challenge, req, POW_MAX_BITS + 1), None);
        assert_eq!(leading_zero_bits(&[0; 32]), 256);
        let mut one = [0u8; 32];
        one[1] = 0x10;
        assert_eq!(leading_zero_bits(&one), 11);
    }
}
