// SPDX-License-Identifier: AGPL-3.0-only
//! Short QR codes (PROTOCOL §29.9, D-192; experimental): a `qr` invite as `https://antenna.contact/#<T>.<F>`.
//!
//! The inviter derives the invite's secret from a 16-byte token `t`, publishes a record (its endpoint key `E_A`, relay
//! and expiry), signed by `E_A`, to the directory under `F = SHA-256("x/qr/v1/id" ‖ record)[..16]`, and shows
//! `t` and `F`. The scanner fetches the record by `F`, recomputes `F` over the bytes it got and compares in constant
//! time, verifies the signature, and only then pairs with `(E_A, s = HKDF(t), relay)` exactly as with a whole link.
//! A record that does not match is refused (`qr_mismatch`), a missing one is `qr_expired`, and a directory that cannot
//! be reached is `qr_unreachable`: there is no fall back to pairing without the check, because without the
//! record there is no key to pair with. Built only from SHA-256, HKDF-SHA256 and Ed25519 (`verify_strict`).

use antenna_proto::{
    control::code,
    invite::InviteLink,
    short_invite::{self, ID_LEN, QrRecord, SignedQrRecord, TOKEN_LEN, label},
};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};

use crate::{
    crypto::{self, Secret32},
    error::{Error, Result},
    node::Session,
};

/// The invite secret `s` of a short QR code: `HKDF(salt = "x/qr/v1/secret-salt", ikm = t, info =
/// "x/qr/v1/invite-secret", L = 32)`. A fresh 128-bit `t` makes `s` as unpredictable to anyone without the code as
/// a random `s`, and pairing uses it unchanged (§7).
pub fn invite_secret(token: &[u8; TOKEN_LEN]) -> Secret32 {
    crypto::hkdf32(label::SECRET_SALT, token, &[label::SECRET_INFO])
}

/// `F`: the first 16 bytes of `SHA-256("x/qr/v1/id" ‖ record)` over the record's exact bytes.
pub fn record_id(record: &[u8]) -> [u8; ID_LEN] {
    let h = crypto::sha256(&[label::ID, record]);
    let mut id = [0u8; ID_LEN];
    id.copy_from_slice(&h[..ID_LEN]);
    id
}

/// The signed record of an invite whose endpoint key is the seed `ek`, and its ID.
pub fn sign_record(ek: &[u8; 32], rec: &QrRecord) -> Result<(SignedQrRecord, [u8; ID_LEN])> {
    let record = rec
        .encode()
        .map_err(|e| Error::bad_request(format!("qr record: {e}")))?;
    let key = SigningKey::from_bytes(ek);
    if key.verifying_key().to_bytes() != rec.endpoint {
        return Err(Error::internal("qr record: not this invite's key"));
    }
    let sig = key
        .sign(&short_invite::record_signing_bytes(&record))
        .to_bytes();
    let id = record_id(&record);
    Ok((SignedQrRecord { record, sig }, id))
}

fn mismatch(what: &str) -> Error {
    Error::new(
        code::QR_MISMATCH,
        format!(
            "this QR code could not be verified ({what}); nothing was added. Ask for the code again"
        ),
    )
}

/// Checks what the directory answered for `id`, in this order, each failing closed: the answer decodes; the hash of the
/// record's exact bytes equals `id` (constant time); the record decodes; the record's endpoint key signed it
/// (`verify_strict`); it has not expired (with [`short_invite::CLOCK_SKEW_S`] for the scanner's clock).
pub fn check_record(answer: &[u8], id: &[u8; ID_LEN], now_s: u64) -> Result<QrRecord> {
    let signed = SignedQrRecord::decode(answer).map_err(|_| mismatch("a malformed answer"))?;
    if !crypto::ct_eq(&record_id(&signed.record), id) {
        return Err(mismatch("the record is not the one the code names"));
    }
    let rec = QrRecord::decode(&signed.record).map_err(|_| mismatch("a malformed record"))?;
    let key = VerifyingKey::from_bytes(&rec.endpoint).map_err(|_| mismatch("a bad key"))?;
    key.verify_strict(
        &short_invite::record_signing_bytes(&signed.record),
        &ed25519_dalek::Signature::from_bytes(&signed.sig),
    )
    .map_err(|_| mismatch("a record not signed by the key it names"))?;
    if rec.expires.saturating_add(short_invite::CLOCK_SKEW_S) < now_s {
        return Err(expired());
    }
    Ok(rec)
}

fn expired() -> Error {
    Error::new(
        code::QR_EXPIRED,
        "this QR code has expired or was already used; ask for a new one",
    )
}

/// The whole invite a checked record and the code's token make.
pub fn full_invite(rec: &QrRecord, token: &[u8; TOKEN_LEN]) -> InviteLink {
    InviteLink {
        endpoint: rec.endpoint,
        secret: *invite_secret(token),
        relay: Some(rec.relay.clone()),
        direct: Vec::new(),
    }
}

impl Session {
    /// Publishes the record of a `qr` invite: its endpoint key (the seed `ek`), relay and expiry. Returns the code's
    /// text ([`short_invite::ShortLink::encode_qr`]).
    pub(crate) async fn short_publish(
        &self,
        ek: &[u8; 32],
        token: &[u8; TOKEN_LEN],
        relay: &str,
        expires_ms: u64,
    ) -> Result<String> {
        let rec = QrRecord {
            v: short_invite::RECORD_VERSION,
            endpoint: SigningKey::from_bytes(ek).verifying_key().to_bytes(),
            relay: relay.to_string(),
            expires: expires_ms.div_ceil(1000),
        };
        let (signed, id) = sign_record(ek, &rec)?;
        let body = signed
            .encode()
            .map_err(|e| Error::internal(format!("qr record: {e}")))?;
        self.directory()?.qr_put(&id, body).await?;
        Ok(short_invite::ShortLink { token: *token, id }.encode_qr())
    }

    /// Resolves a short QR code to the whole invite, or refuses ([`check_record`]).
    pub(crate) async fn short_resolve(&self, link: &short_invite::ShortLink) -> Result<InviteLink> {
        // The code cannot be checked without its record: a directory out of reach is said as such, in the code's
        // own words (the app's message for a name lookup would talk about usernames)
        let fetched = match self.directory() {
            Ok(d) => d.qr_get(&link.id).await,
            Err(e) => Err(e),
        };
        let answer = match fetched {
            Ok(a) => a.ok_or_else(expired)?,
            Err(e) if e.code == code::RATE_LIMITED => return Err(e),
            Err(e) => {
                return Err(Error::new(
                    code::QR_UNREACHABLE,
                    format!(
                        "this QR code could not be checked: {} ({}); nothing was added. Check the connection and scan again",
                        e.code, e.message
                    ),
                ));
            }
        };
        let rec = check_record(&answer, &link.id, crate::now_ms() / 1000)?;
        Ok(full_invite(&rec, &link.token))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_800_000_000;

    fn record(key: &SigningKey) -> QrRecord {
        QrRecord {
            v: 1,
            endpoint: key.verifying_key().to_bytes(),
            relay: "https://relay.example.com./".into(),
            expires: NOW + 600,
        }
    }

    fn published(seed: u8) -> (Vec<u8>, [u8; ID_LEN]) {
        let ek = [seed; 32];
        let (s, id) = sign_record(&ek, &record(&SigningKey::from_bytes(&ek))).unwrap();
        (s.encode().unwrap(), id)
    }

    #[test]
    fn a_published_record_resolves_to_the_whole_invite() {
        let (answer, id) = published(7);
        let rec = check_record(&answer, &id, NOW).unwrap();
        let token = [9u8; TOKEN_LEN];
        let full = full_invite(&rec, &token);
        assert_eq!(
            full.endpoint,
            SigningKey::from_bytes(&[7; 32]).verifying_key().to_bytes()
        );
        assert_eq!(full.secret, *invite_secret(&token));
        assert_eq!(full.relay.as_deref(), Some("https://relay.example.com./"));
        // The whole link it makes parses as an ordinary invite
        assert_eq!(InviteLink::parse(&full.encode()).unwrap(), full);
    }

    /// The derivation is fixed (a test vector for other implementations, PROTOCOL appendix A.3): `s` for
    /// `t = 0x00…0f`, and `F` for the record vector of `antenna_proto::short_invite`.
    #[test]
    fn vectors() {
        let t: [u8; 16] = core::array::from_fn(|i| i as u8);
        assert_eq!(
            data_encoding::HEXLOWER.encode(&*invite_secret(&t)),
            "5f632bf8520c0ebf722621bf2356566512b08a149cbb11afc38b597e12380a02"
        );
        let rec = QrRecord {
            v: 1,
            endpoint: [0x11; 32],
            relay: "https://relay.example.com./".into(),
            expires: 1_800_000_600,
        };
        assert_eq!(
            data_encoding::HEXLOWER.encode(&record_id(&rec.encode().unwrap())),
            "4f614430649307742d0e35a4f5fd80a8"
        );
    }

    /// The directory answers a record of another invite (another key, honestly signed): its hash is not the code's
    /// fingerprint, refused.
    #[test]
    fn a_swapped_record_is_refused() {
        let (_, id) = published(7);
        let (other, _) = published(8);
        let e = check_record(&other, &id, NOW).unwrap_err();
        assert_eq!(e.code, code::QR_MISMATCH);
    }

    /// One flipped bit in the code's fingerprint: the honest record no longer matches.
    #[test]
    fn a_tampered_fingerprint_is_refused() {
        let (answer, mut id) = published(7);
        id[5] ^= 0x10;
        assert_eq!(
            check_record(&answer, &id, NOW).unwrap_err().code,
            code::QR_MISMATCH
        );
    }

    /// The record's bytes match the code but the signature does not verify (the directory cannot sign for `E_A`).
    #[test]
    fn a_record_with_a_bad_signature_is_refused() {
        let (answer, id) = published(7);
        let mut s = SignedQrRecord::decode(&answer).unwrap();
        s.sig[10] ^= 1;
        let e = check_record(&s.encode().unwrap(), &id, NOW).unwrap_err();
        assert_eq!(e.code, code::QR_MISMATCH);
        // Signed by another key than the one it names, with the code made over it
        let attacker = SigningKey::from_bytes(&[8; 32]);
        let rec = record(&SigningKey::from_bytes(&[7; 32]));
        let bytes = rec.encode().unwrap();
        let forged = SignedQrRecord {
            sig: attacker
                .sign(&short_invite::record_signing_bytes(&bytes))
                .to_bytes(),
            record: bytes.clone(),
        };
        let e = check_record(&forged.encode().unwrap(), &record_id(&bytes), NOW).unwrap_err();
        assert_eq!(e.code, code::QR_MISMATCH);
        // A key that does not hold the seed refuses to sign a record naming another endpoint
        assert!(sign_record(&[8; 32], &rec).is_err());
    }

    #[test]
    fn an_expired_record_is_refused_and_skew_is_allowed() {
        let (answer, id) = published(7);
        assert!(check_record(&answer, &id, NOW + 600 + short_invite::CLOCK_SKEW_S).is_ok());
        let e = check_record(&answer, &id, NOW + 601 + short_invite::CLOCK_SKEW_S).unwrap_err();
        assert_eq!(e.code, code::QR_EXPIRED);
    }

    #[test]
    fn garbage_answers_are_refused() {
        let (answer, id) = published(7);
        for bad in [
            Vec::new(),
            vec![0xa0],
            [answer.as_slice(), &[0]].concat(),
            answer[..answer.len() - 1].to_vec(),
        ] {
            assert_eq!(
                check_record(&bad, &id, NOW).unwrap_err().code,
                code::QR_MISMATCH
            );
        }
    }
}
