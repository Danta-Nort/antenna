// SPDX-License-Identifier: AGPL-3.0-only
//! The directory client (CONTACTS §7, `docs/DIRECTORY.md`; D-171, experimental): lookups, publishing and removing
//! the owner's `@name`, over the mailbox's HTTPS stack (TLS 1.3 with `X25519MLKEM768` only, pins, D-148). The
//! directory is not trusted for keys: every record is checked here (its signature by the endpoint key it names, the
//! name), and a key found through it starts `unverified`.

use std::time::Duration;

use antenna_proto::catalog::{Catalog, MAX_CATALOG};
use antenna_proto::dir_profile::{self, DirProfile, ProfileHit, SignedProfile};
use antenna_proto::request::{AddressCard, CardHit, SignedCard};
use antenna_proto::{
    control::code,
    directory::{
        self, DeleteRequest, DirInfo, DirRecord, LOOKUP_BODY, LOOKUP_POW_HEADER, LOOKUP_SALT,
        LookupHit, LookupPow, Pow, PutRequest, SignedRecord, label,
    },
    short_invite,
};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};

use crate::{
    crypto,
    error::{Error, Result},
    mailbox::client::{Client, Origin, url_allowed},
};

/// The built-in directory (self-hosted nodes point elsewhere with `antennad --directory <url>`).
/// The built-in directory: the same server as the built-in mailbox (D-162, one default server), where the front
/// routes the name to `antenna-server` by SNI. `edge.antennachat.org` is the call relay's own name: HTTPS there is the
/// front's, not the server's.
pub const DEFAULT_DIRECTORY: &str = "https://sync.antennachat.com/dir/v1/";
const TIMEOUT: Duration = Duration::from_secs(15);
/// A short QR code is published while the person waits for the code on screen, and resolved while the scanner waits:
/// shorter than a name's change (the inviter falls back to the whole link when it runs out).
const QR_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_ANSWER: usize = 4096;
/// A profile's answer is padded to [`dir_profile::PROFILE_BODY`] bytes (D-207).
const MAX_PROFILE_ANSWER: usize = dir_profile::PROFILE_BODY;
/// The most proof-of-work bits the client works for; a directory asking for more is refused.
const POW_MAX_BITS: u32 = 24;

/// The server part of a directory URL (`https://host/` for `https://host/dir/v1/`): the mailbox client's spec.
fn server_spec(dir: &str) -> String {
    let (url, pins) = match dir.split_once('#') {
        Some((u, p)) => (u, Some(p)),
        None => (dir, None),
    };
    let base = url
        .strip_suffix(directory::DIR_API.trim_start_matches('/'))
        .unwrap_or(url);
    let base = if base.ends_with('/') {
        base.to_string()
    } else {
        format!("{base}/")
    };
    match pins {
        Some(p) => format!("{base}#{p}"),
        None => base,
    }
}

/// Whether the daemon may use this directory URL (`https`, or `http` to loopback in test builds).
pub fn directory_allowed(dir: &str, http_loopback: bool) -> bool {
    url_allowed(&server_spec(dir), Origin::Own, http_loopback)
}

fn unreachable(why: impl std::fmt::Display) -> Error {
    Error::new(
        code::DIRECTORY_UNREACHABLE,
        format!("the directory could not be reached or refused: {why}; try again later"),
    )
}

/// The server answered, so the network is fine, but it has no directory: a 404 that is not a lookup's padded
/// `unknown` (a server without the `directory` role routes `/dir/v1/…` nowhere).
fn not_served() -> Error {
    Error::new(
        code::DIRECTORY_NOT_SERVED,
        "this server does not run a username directory",
    )
}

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

/// `H(label ‖ challenge ‖ H(req) ‖ u64be(nonce))` with `bits` leading zero bits (MAILBOX §5.2 with the directory's
/// labels). CPU-bound: called off the async threads.
fn solve(lbl: &[u8], challenge: &[u8; 32], req: &[u8], bits: u32) -> Option<u64> {
    if bits > POW_MAX_BITS {
        return None;
    }
    let req_hash = crypto::sha256(&[req]);
    (0..u64::MAX).find(|nonce| {
        let d = crypto::sha256(&[lbl, challenge, &req_hash, &nonce.to_be_bytes()]);
        leading_zero_bits(&d) >= bits
    })
}

/// A record checked as the client must (CONTACTS §7.2): the signature by the endpoint key the record names
/// (`verify_strict`), the name equal to the one looked up, the fields within their rules.
pub fn check_record(signed: &SignedRecord, name: &str) -> Result<DirRecord> {
    let rec = signed
        .record()
        .map_err(|_| unreachable("a malformed record"))?;
    rec.check().map_err(|_| unreachable("a malformed record"))?;
    let key = VerifyingKey::from_bytes(&rec.endpoint).map_err(|_| unreachable("a bad key"))?;
    let sig = ed25519_dalek::Signature::from_bytes(&signed.sig);
    key.verify_strict(&signed.signing_bytes(), &sig)
        .map_err(|_| unreachable("a record not signed by the key it names"))?;
    if rec.name != name {
        return Err(unreachable("a record for another name"));
    }
    Ok(rec)
}

/// A card checked as the client must (PROTOCOL §29.8): signed by the endpoint key of the name's record (already
/// checked by [`check_record`]), for the name looked up, its prekeys' sizes; libsignal checks the prekeys' signatures
/// by the card's identity when it starts the session.
pub fn check_card(signed: &SignedCard, rec: &DirRecord) -> Result<AddressCard> {
    let card = signed.card().map_err(|_| unreachable("a malformed card"))?;
    let key = VerifyingKey::from_bytes(&rec.endpoint).map_err(|_| unreachable("a bad key"))?;
    key.verify_strict(
        &signed.signing_bytes(),
        &ed25519_dalek::Signature::from_bytes(&signed.sig),
    )
    .map_err(|_| unreachable("a card not signed by the name's key"))?;
    if card.name != rec.name {
        return Err(unreachable("a card for another name"));
    }
    Ok(card)
}

/// A profile checked as the client must (D-207): signed by the endpoint key of the name's record (already checked by
/// [`check_record`]), for the name looked up, its fields within their rules. What it says stays the person's own word.
pub fn check_profile(signed: &SignedProfile, rec: &DirRecord) -> Result<DirProfile> {
    let p = signed
        .profile()
        .map_err(|_| unreachable("a malformed profile"))?;
    let key = VerifyingKey::from_bytes(&rec.endpoint).map_err(|_| unreachable("a bad key"))?;
    key.verify_strict(
        &signed.signing_bytes(),
        &ed25519_dalek::Signature::from_bytes(&signed.sig),
    )
    .map_err(|_| unreachable("a profile not signed by the name's key"))?;
    if p.name != rec.name {
        return Err(unreachable("a profile for another name"));
    }
    Ok(p)
}

/// What a directory answered to a change.
#[derive(Debug)]
pub enum PutError {
    /// Someone else has the name (or it is held for another key).
    Taken,
    /// Another refusal or the network.
    Other(Error),
}

/// A directory.
pub(crate) struct Directory {
    http: reqwest::Client,
    base: String,
}

impl Directory {
    /// A client for the directory at `dir` (`https://host/dir/v1/`, optionally with the mailbox's `#pins`).
    pub(crate) fn new(client: &Client, dir: &str) -> Result<Self> {
        let (http, base) = client
            .http_for(&server_spec(dir))
            .map_err(|f| unreachable(f.code()))?;
        let base = format!("{base}{}", directory::DIR_API.trim_start_matches('/'));
        Ok(Self { http, base })
    }

    async fn read(resp: reqwest::Response) -> Result<(u16, Vec<u8>)> {
        Self::read_capped(resp, MAX_ANSWER).await
    }

    async fn read_capped(resp: reqwest::Response, cap: usize) -> Result<(u16, Vec<u8>)> {
        let status = resp.status().as_u16();
        let mut resp = resp;
        let mut out = Vec::new();
        while let Some(chunk) = resp
            .chunk()
            .await
            .map_err(|e| unreachable(e.without_url()))?
        {
            if out.len() + chunk.len() > cap {
                return Err(unreachable("an answer too large"));
            }
            out.extend_from_slice(&chunk);
        }
        Ok((status, out))
    }

    fn error_code(bytes: &[u8]) -> String {
        #[derive(serde::Deserialize)]
        struct E {
            error: String,
        }
        // A lookup's 404 is padded: read the error field and ignore the padding
        #[derive(serde::Deserialize)]
        struct EPad {
            error: String,
            #[allow(dead_code, reason = "the padding is read and dropped")]
            #[serde(with = "serde_bytes")]
            pad: Vec<u8>,
        }
        antenna_proto::from_cbor::<E>(bytes)
            .map(|e| e.error)
            .or_else(|_| antenna_proto::from_cbor::<EPad>(bytes).map(|e| e.error))
            .unwrap_or_default()
            .chars()
            .take(32)
            .collect()
    }

    /// `GET info`.
    pub async fn info(&self) -> Result<DirInfo> {
        let resp = self
            .http
            .get(format!("{}info", self.base))
            .timeout(TIMEOUT)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        if status == 404 {
            return Err(not_served());
        }
        if status != 200 {
            return Err(unreachable(format!("info {status}")));
        }
        antenna_proto::from_cbor(&bytes).map_err(|_| unreachable("a bad info"))
    }

    /// `GET catalog` (`docs/DIRECTORY.md` §10): the agent catalog, checked. A server that serves none (an older one, or
    /// one without the role: a plain 404) has an empty catalog.
    pub async fn catalog(&self) -> Result<Catalog> {
        let resp = self
            .http
            .get(format!("{}catalog", self.base))
            .timeout(TIMEOUT)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read_capped(resp, MAX_CATALOG).await?;
        match status {
            200 => Catalog::from_json(&bytes).map_err(|_| unreachable("a bad catalog")),
            404 => Ok(Catalog::empty()),
            other => Err(unreachable(format!("catalog {other}"))),
        }
    }

    /// Looks a name up (exact match). `None`: no such name. Past the free lookups the directory wants a light proof
    /// of work: one retry with it. A 429 is "try later".
    pub async fn lookup(&self, name: &str) -> Result<Option<SignedRecord>> {
        let mut header: Option<String> = None;
        for _ in 0..2 {
            let mut req = self
                .http
                .get(format!("{}name/{name}", self.base))
                .timeout(TIMEOUT);
            if let Some(h) = &header {
                req = req.header(LOOKUP_POW_HEADER, h);
            }
            let resp = req.send().await.map_err(|e| unreachable(e.without_url()))?;
            let (status, bytes) = Self::read(resp).await?;
            match status {
                200 => {
                    if bytes.len() != LOOKUP_BODY {
                        return Err(unreachable("an unpadded answer"));
                    }
                    let hit: LookupHit = antenna_proto::from_cbor(&bytes)
                        .map_err(|_| unreachable("a bad answer"))?;
                    return Ok(Some(hit.signed));
                }
                429 => {
                    return Err(Error::new(
                        code::RATE_LIMITED,
                        "too many lookups from this network now; try again later",
                    ));
                }
                _ => {}
            }
            let err = Self::error_code(&bytes);
            match err.as_str() {
                "unknown" => return Ok(None),
                "pow_required" | "pow_invalid" if header.is_none() => {
                    header = Some(self.lookup_proof(name).await?);
                }
                _ if status == 404 => return Err(not_served()),
                other => return Err(unreachable(format!("lookup {status} {other}"))),
            }
        }
        Err(unreachable("the lookup proof was refused"))
    }

    /// The name's address card (PROTOCOL §29.8, D-190), counted as a lookup. `None`: no card, or a directory that
    /// serves none (an older server answers an unknown path with a plain 404): the adder then pairs live.
    pub async fn card(&self, name: &str) -> Result<Option<SignedCard>> {
        let mut header: Option<String> = None;
        for _ in 0..2 {
            let mut req = self
                .http
                .get(format!("{}card/{name}", self.base))
                .timeout(TIMEOUT);
            if let Some(h) = &header {
                req = req.header(LOOKUP_POW_HEADER, h);
            }
            let resp = req.send().await.map_err(|e| unreachable(e.without_url()))?;
            let (status, bytes) = Self::read(resp).await?;
            match status {
                200 => {
                    let hit =
                        CardHit::decode(&bytes).map_err(|_| unreachable("a bad card answer"))?;
                    return Ok(Some(hit.signed));
                }
                429 => {
                    return Err(Error::new(
                        code::RATE_LIMITED,
                        "too many lookups from this network now; try again later",
                    ));
                }
                _ => {}
            }
            match Self::error_code(&bytes).as_str() {
                "pow_required" | "pow_invalid" if header.is_none() => {
                    header = Some(self.lookup_proof(name).await?);
                }
                _ if status == 404 => return Ok(None),
                other => return Err(unreachable(format!("card {status} {other}"))),
            }
        }
        Err(unreachable("the lookup proof was refused"))
    }

    /// Publishes the address card of `card.name`, signed by the name's key. `Ok(false)`: this directory serves no
    /// cards (an older server), so people add this name live as before.
    pub async fn card_put(&self, key: &SigningKey, card: &AddressCard) -> Result<bool> {
        let bytes = card.encode().map_err(|_| Error::internal("card"))?;
        let sig = key
            .sign(&antenna_proto::request::card_signing_bytes(&bytes))
            .to_bytes();
        let body = SignedCard { card: bytes, sig }
            .encode()
            .map_err(|_| Error::internal("card"))?;
        let resp = self
            .http
            .put(format!("{}card/{}", self.base, card.name))
            .header("content-type", "application/cbor")
            .timeout(TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) => Ok(true),
            (404, "not_found") | (405, _) => Ok(false),
            (s, c) => Err(unreachable(format!("card {s} {c}"))),
        }
    }

    /// The name's public profile (D-207), counted as a lookup. `None`: no profile, or a directory that serves none
    /// (an older server answers an unknown path with a plain 404): the person then shows as their `@name`.
    pub async fn profile(&self, name: &str) -> Result<Option<SignedProfile>> {
        let mut header: Option<String> = None;
        for _ in 0..2 {
            let mut req = self
                .http
                .get(format!("{}profile/{name}", self.base))
                .timeout(TIMEOUT);
            if let Some(h) = &header {
                req = req.header(LOOKUP_POW_HEADER, h);
            }
            let resp = req.send().await.map_err(|e| unreachable(e.without_url()))?;
            let (status, bytes) = Self::read_capped(resp, MAX_PROFILE_ANSWER).await?;
            match status {
                200 => {
                    let hit = ProfileHit::decode(&bytes)
                        .map_err(|_| unreachable("a bad profile answer"))?;
                    return Ok(Some(hit.signed));
                }
                429 => {
                    return Err(Error::new(
                        code::RATE_LIMITED,
                        "too many lookups from this network now; try again later",
                    ));
                }
                _ => {}
            }
            match Self::error_code(&bytes).as_str() {
                "pow_required" | "pow_invalid" if header.is_none() => {
                    header = Some(self.lookup_proof(name).await?);
                }
                _ if status == 404 => return Ok(None),
                other => return Err(unreachable(format!("profile {status} {other}"))),
            }
        }
        Err(unreachable("the lookup proof was refused"))
    }

    /// Publishes the profile of `p.name`, signed by the name's key. `Ok(false)`: this directory serves no profiles
    /// (an older server).
    pub async fn profile_put(&self, key: &SigningKey, p: &DirProfile) -> Result<bool> {
        let bytes = p.encode().map_err(|_| Error::internal("profile"))?;
        let sig = key
            .sign(&dir_profile::profile_signing_bytes(&bytes))
            .to_bytes();
        let body = SignedProfile {
            profile: bytes,
            sig,
        }
        .encode()
        .map_err(|_| Error::internal("profile"))?;
        let resp = self
            .http
            .put(format!("{}profile/{}", self.base, p.name))
            .header("content-type", "application/cbor")
            .timeout(TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) => Ok(true),
            (404, "not_found") | (405, _) => Ok(false),
            (s, c) => Err(unreachable(format!("profile {s} {c}"))),
        }
    }

    /// Takes the profile of `name` down (`seq` higher than the published one's). `Ok(false)`: this directory serves
    /// no profiles, so there is none to take down.
    pub async fn profile_delete(&self, key: &SigningKey, name: &str, seq: u64) -> Result<bool> {
        let sig = key
            .sign(&dir_profile::delete_signing_bytes(name, seq))
            .to_bytes();
        let body = DeleteRequest { seq, sig }
            .encode()
            .map_err(|_| Error::internal("delete"))?;
        let resp = self
            .http
            .delete(format!("{}profile/{name}", self.base))
            .header("content-type", "application/cbor")
            .timeout(TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) => Ok(true),
            // The name is not in the directory (any more): nothing of it is shown there
            (_, "unknown") => Ok(true),
            (404, "not_found") | (405, _) => Ok(false),
            (s, c) => Err(unreachable(format!("profile delete {s} {c}"))),
        }
    }

    async fn lookup_proof(&self, name: &str) -> Result<String> {
        let info = self.info().await?;
        let salt = crypto::random::<LOOKUP_SALT>();
        let challenge = info.pow.challenge;
        let bits = info.pow.lookup_bits;
        let req = directory::lookup_pow_req(&salt, name);
        let nonce =
            tokio::task::spawn_blocking(move || solve(label::LOOKUP_POW, &challenge, &req, bits))
                .await
                .map_err(|e| Error::internal(e.to_string()))?
                .ok_or_else(|| unreachable("a proof of work too hard"))?;
        LookupPow {
            challenge,
            nonce,
            salt,
        }
        .to_header()
        .map_err(|_| Error::internal("lookup proof"))
    }

    /// Publishes a record signed by `key` (its endpoint key). A creation needs a proof of work: tried without one
    /// first (an update), then with one.
    pub async fn put(
        &self,
        key: &SigningKey,
        rec: &DirRecord,
    ) -> std::result::Result<(), PutError> {
        let record = rec
            .encode()
            .map_err(|_| PutError::Other(Error::internal("record")))?;
        let sig = key
            .sign(&directory::record_signing_bytes(&record))
            .to_bytes();
        let req = SignedRecord { record, sig }
            .encode()
            .map_err(|_| PutError::Other(Error::internal("record")))?;
        let mut pow: Option<Pow> = None;
        for _ in 0..2 {
            let body = PutRequest {
                req: req.clone(),
                pow,
            }
            .encode()
            .map_err(|_| PutError::Other(Error::internal("record")))?;
            let resp = self
                .http
                .put(format!("{}name/{}", self.base, rec.name))
                .header("content-type", "application/cbor")
                .timeout(TIMEOUT)
                .body(body)
                .send()
                .await
                .map_err(|e| PutError::Other(unreachable(e.without_url())))?;
            let (status, bytes) = Self::read(resp).await.map_err(PutError::Other)?;
            if status == 200 {
                return Ok(());
            }
            match Self::error_code(&bytes).as_str() {
                "taken" => return Err(PutError::Taken),
                "pow_required" | "pow_invalid" if pow.is_none() => {
                    let info = self.info().await.map_err(PutError::Other)?;
                    let (challenge, bits, r) = (info.pow.challenge, info.pow.bits, req.clone());
                    let nonce = tokio::task::spawn_blocking(move || {
                        solve(label::POW, &challenge, &r, bits)
                    })
                    .await
                    .map_err(|e| PutError::Other(Error::internal(e.to_string())))?
                    .ok_or_else(|| PutError::Other(unreachable("a proof of work too hard")))?;
                    pow = Some(Pow { challenge, nonce });
                }
                _ if status == 404 => return Err(PutError::Other(not_served())),
                other => {
                    return Err(PutError::Other(unreachable(format!(
                        "publish {status} {other}"
                    ))));
                }
            }
        }
        Err(PutError::Other(unreachable(
            "the proof of work was refused",
        )))
    }

    /// `PUT qr/<F>`: publishes a short QR code's signed record (PROTOCOL §29.9).
    pub async fn qr_put(&self, id: &[u8; short_invite::ID_LEN], body: Vec<u8>) -> Result<()> {
        let resp = self
            .http
            .put(format!(
                "{}{}{}",
                self.base,
                short_invite::QR_ROUTE,
                short_invite::id_text(id)
            ))
            .header("content-type", "application/cbor")
            .timeout(QR_TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) => Ok(()),
            (429, _) => Err(Error::new(
                code::RATE_LIMITED,
                "too many QR codes from this network now; try again later",
            )),
            (404, _) => Err(not_served()),
            (s, c) => Err(unreachable(format!("qr publish {s} {c}"))),
        }
    }

    /// `GET qr/<F>`: a short QR code's signed record as the directory answered it (unchecked: the caller checks it
    /// against `F`), or `None` when it has none.
    pub async fn qr_get(&self, id: &[u8; short_invite::ID_LEN]) -> Result<Option<Vec<u8>>> {
        let resp = self
            .http
            .get(format!(
                "{}{}{}",
                self.base,
                short_invite::QR_ROUTE,
                short_invite::id_text(id)
            ))
            .timeout(QR_TIMEOUT)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) => Ok(Some(bytes)),
            (404, "unknown") => Ok(None),
            (404, _) => Err(not_served()),
            (429, _) => Err(Error::new(
                code::RATE_LIMITED,
                "too many QR codes looked up from this network now; try again later",
            )),
            (s, c) => Err(unreachable(format!("qr lookup {s} {c}"))),
        }
    }

    /// Removes the name (the directory holds it for this key for 14 days).
    pub async fn delete(&self, key: &SigningKey, name: &str, seq: u64) -> Result<()> {
        let sig = key
            .sign(&directory::delete_signing_bytes(name, seq))
            .to_bytes();
        let body = DeleteRequest { seq, sig }
            .encode()
            .map_err(|_| Error::internal("delete"))?;
        let resp = self
            .http
            .delete(format!("{}name/{name}", self.base))
            .header("content-type", "application/cbor")
            .timeout(TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(|e| unreachable(e.without_url()))?;
        let (status, bytes) = Self::read(resp).await?;
        match (status, Self::error_code(&bytes).as_str()) {
            (200, _) | (_, "unknown") => Ok(()),
            (404, _) => Err(not_served()),
            (s, c) => Err(unreachable(format!("remove {s} {c}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn signed_by(signer: &SigningKey, endpoint: [u8; 32], name: &str) -> SignedRecord {
        let rec = DirRecord {
            v: directory::RECORD_VERSION,
            name: name.into(),
            endpoint,
            secret: [2; 32],
            relay: "https://relay.example.com/".into(),
            seq: 1,
            created: 1_800_000_000,
        };
        let record = rec.encode().unwrap();
        let sig = signer
            .sign(&directory::record_signing_bytes(&record))
            .to_bytes();
        SignedRecord { record, sig }
    }

    /// CONTACTS §7.2: a record counts only when the endpoint key it names signed it, for the name looked up.
    #[test]
    fn a_record_for_another_endpoint_or_name_is_refused() {
        let k = SigningKey::from_bytes(&[7; 32]);
        let other = SigningKey::from_bytes(&[8; 32]);
        let own = k.verifying_key().to_bytes();
        assert!(check_record(&signed_by(&k, own, "alice_01"), "alice_01").is_ok());
        // Signed by one key, naming another key's endpoint
        let e = check_record(&signed_by(&other, own, "alice_01"), "alice_01").unwrap_err();
        assert_eq!(e.code, code::DIRECTORY_UNREACHABLE);
        // A record of another name answered for this one
        assert!(check_record(&signed_by(&k, own, "alice_02"), "alice_01").is_err());
        // A flipped bit in the signature
        let mut s = signed_by(&k, own, "alice_01");
        s.sig[3] ^= 1;
        assert!(check_record(&s, "alice_01").is_err());
    }

    /// D-207: a profile counts only when the key of the record already checked signed it, for that record's name.
    #[test]
    fn a_profile_of_another_key_or_name_is_refused() {
        let k = SigningKey::from_bytes(&[7; 32]);
        let other = SigningKey::from_bytes(&[8; 32]);
        let rec = signed_by(&k, k.verifying_key().to_bytes(), "alice_01")
            .record()
            .unwrap();
        let profile = |name: &str| DirProfile {
            v: dir_profile::VERSION,
            name: name.into(),
            display: Some("Alice".into()),
            kind: dir_profile::KIND_PERSON.into(),
            drawn: Some("set1/fox".into()),
            picture: None,
            seq: 1,
            created: 1_800_000_000,
        };
        let sign = |by: &SigningKey, p: &DirProfile| {
            let profile = p.encode().unwrap();
            let sig = by
                .sign(&dir_profile::profile_signing_bytes(&profile))
                .to_bytes();
            SignedProfile { profile, sig }
        };
        assert_eq!(
            check_profile(&sign(&k, &profile("alice_01")), &rec).unwrap(),
            profile("alice_01")
        );
        let e = check_profile(&sign(&other, &profile("alice_01")), &rec).unwrap_err();
        assert_eq!(e.code, code::DIRECTORY_UNREACHABLE);
        assert!(check_profile(&sign(&k, &profile("alice_02")), &rec).is_err());
        // The record's own signature over the same bytes does not stand for a profile
        let p = profile("alice_01").encode().unwrap();
        let sig = k.sign(&directory::record_signing_bytes(&p)).to_bytes();
        assert!(check_profile(&SignedProfile { profile: p, sig }, &rec).is_err());
    }

    /// D-162: one default server. The directory's built-in server is the app's built-in mailbox server (2026-12-01:
    /// the directory pointed at the call relay's name, where the front answers HTTPS itself, and no `@name` worked).
    #[test]
    fn the_default_directory_is_on_the_default_mailbox_server() {
        let dart = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../apps/antenna_desktop/lib/state/mailbox.dart"
        ))
        .expect("the app's mailbox defaults");
        let line = dart
            .lines()
            .find(|l| l.starts_with("const defaultMailboxServer = '"))
            .expect("defaultMailboxServer");
        let app = line
            .trim_start_matches("const defaultMailboxServer = '")
            .trim_end_matches("';");
        assert_eq!(server_spec(DEFAULT_DIRECTORY), app);
    }

    #[test]
    fn the_server_spec_drops_the_api_path_and_keeps_pins() {
        assert_eq!(
            server_spec(DEFAULT_DIRECTORY),
            "https://sync.antennachat.com/"
        );
        assert_eq!(
            server_spec("http://127.0.0.1:9/dir/v1/"),
            "http://127.0.0.1:9/"
        );
        assert_eq!(
            server_spec("https://d.example/dir/v1/#pin-sha256=x"),
            "https://d.example/#pin-sha256=x"
        );
        assert!(directory_allowed(DEFAULT_DIRECTORY, false));
        assert!(!directory_allowed("http://198.51.100.1/dir/v1/", true));
        assert!(directory_allowed("http://127.0.0.1:9/dir/v1/", true));
    }
}
