// SPDX-License-Identifier: AGPL-3.0-only
//! The `directory` role (`docs/DIRECTORY.md`, CONTACTS §7, D-171; experimental): names that resolve, by exact match
//! only, to the signed record of an address invite.
//!
//! The directory is not trusted for the key: every record is signed by the endpoint key it names
//! (`ed25519-dalek` `verify_strict`, no cryptography of our own), so the server can refuse or answer stale but cannot
//! forge. What the server enforces is who may change what: only a record's key changes or deletes it, a name of
//! another key (or held for one) is `taken`, every change carries a higher `seq`, a new name costs a proof of work and
//! counts against the client's daily cap, and lookups are limited per client in memory only (D-161): a number of free
//! lookups, then a light proof of work per lookup (many people share one IPv4 address behind a mobile carrier), then a
//! hard ceiling. Every lookup answer, a hit, a miss or a refusal, is sent after the same minimum time, a hit and a miss
//! with bodies of the same size, and nothing about a request (the name, the key, the address) is logged (D-160).

use std::net::IpAddr;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use antenna_proto::dir_profile as prof;
use antenna_proto::directory::{
    self as dir, DeleteRequest, DirInfo, DirLimits, LookupHit, LookupMiss, LookupPow, PowInfo,
    PutRequest, SignedRecord,
};
use antenna_proto::request as card;
use ed25519_dalek::{Signature, VerifyingKey};

use crate::catalog::CatalogFile;
use crate::error::{Error, Result, code};
use crate::limits::{Clock, RateLimiter, day, directory_client};
use crate::pow::{self, PowState, Refusal};
use crate::qr_records::QrRecords;
use crate::store::{DirWrite, Store};
use crate::wire::OkResp;

/// How the role runs.
#[derive(Debug, Clone)]
pub struct Options {
    /// The most names with a record; beyond it a new name is `busy` (the server does not fall over; an update of an
    /// existing name still works).
    pub max_names: u64,
    /// Every lookup is answered no sooner than this after it arrived, a hit, a miss and a refusal alike, so the time
    /// does not tell them apart.
    pub lookup_floor: Duration,
    /// Lookups per client per minute without a proof of work ([`dir::LOOKUPS_FREE_PER_MINUTE`]).
    pub lookups_free_minute: u32,
    /// Lookups per client per hour without a proof of work ([`dir::LOOKUPS_FREE_PER_HOUR`]).
    pub lookups_free_hour: u32,
    /// Lookups per client per hour of any kind ([`dir::LOOKUPS_MAX_PER_HOUR`]).
    pub lookups_max_hour: u32,
    /// The most short QR code records held in memory at once (PROTOCOL §29.9); beyond it a new one is `busy`.
    pub max_qr_records: usize,
    /// The agent catalog's file (`docs/DIRECTORY.md` §10, experimental); `None`: an empty catalog.
    pub catalog: Option<std::path::PathBuf>,
    /// The most names with a profile (D-207, at most [`prof::MAX_SIGNED_PROFILE`] bytes each); beyond it a new one is
    /// `busy` (a profile already there can still change).
    pub max_profiles: u64,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            max_names: 10_000_000,
            lookup_floor: Duration::from_millis(20),
            lookups_free_minute: dir::LOOKUPS_FREE_PER_MINUTE,
            lookups_free_hour: dir::LOOKUPS_FREE_PER_HOUR,
            lookups_max_hour: dir::LOOKUPS_MAX_PER_HOUR,
            max_qr_records: 200_000,
            catalog: None,
            max_profiles: 1_000_000,
        }
    }
}

/// The per-client limits, in memory only. A client is [`directory_client`]: an IPv4 address, or the /56 of an IPv6
/// address (the mailbox's IPv6 prefix), so a network routed a /48 counts as 256 clients, not as 65,536 /64s.
struct Rates {
    free_min: RateLimiter,
    free_hour: RateLimiter,
    max_hour: RateLimiter,
    create_day: RateLimiter,
    profile_hour: RateLimiter,
}

/// The answer to a lookup: a padded body of [`dir::LOOKUP_BODY`] bytes either way.
#[derive(Debug)]
pub enum Lookup {
    /// HTTP 200 with a [`LookupHit`].
    Hit(Vec<u8>),
    /// HTTP 404 with a [`LookupMiss`].
    Miss(Vec<u8>),
}

/// The directory service.
pub struct Directory {
    store: Arc<Mutex<Store>>,
    pow: Mutex<PowState>,
    rates: Mutex<Rates>,
    clock: Arc<dyn Clock>,
    options: Options,
    qr: QrRecords,
    catalog: CatalogFile,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Verifies `sig` by `key` over `msg` with `verify_strict` (no weak keys, canonical signatures only).
fn verify(key: &[u8; 32], msg: &[u8], sig: &[u8; 64]) -> Result<()> {
    let key = VerifyingKey::from_bytes(key)
        .map_err(|_| Error::new(code::BAD_SIGNATURE, "not an Ed25519 key"))?;
    key.verify_strict(msg, &Signature::from_bytes(sig))
        .map_err(|_| Error::new(code::BAD_SIGNATURE, "signature does not verify"))
}

/// Why a proof was refused, for the log.
fn refusal(r: Refusal) -> &'static str {
    match r {
        Refusal::Stale => "stale challenge",
        Refusal::Weak => "too few zero bits",
        Refusal::Replayed => "proof already used",
    }
}

/// The canonical name of a path segment, or `bad_request`.
fn path_name(segment: &str) -> Result<String> {
    dir::normalize_name(segment).map_err(|e| Error::bad(format!("name: {e}")))
}

impl Directory {
    /// A directory over `store` (shared with the mailbox), with its own proof-of-work key.
    pub fn new(
        store: Arc<Mutex<Store>>,
        pow_key: [u8; 32],
        pow_bits: u32,
        clock: Arc<dyn Clock>,
        options: Options,
    ) -> Self {
        Self {
            store,
            pow: Mutex::new(PowState::labeled(pow_key, pow_bits, pow::DIRECTORY_LABEL)),
            rates: Mutex::new(Rates {
                free_min: RateLimiter::new(u64::from(options.lookups_free_minute), 60),
                free_hour: RateLimiter::new(u64::from(options.lookups_free_hour), 3600),
                max_hour: RateLimiter::new(u64::from(options.lookups_max_hour), 3600),
                create_day: RateLimiter::new(u64::from(dir::CREATES_PER_DAY), 86_400),
                profile_hour: RateLimiter::new(u64::from(prof::WRITES_PER_HOUR), 3600),
            }),
            clock,
            qr: QrRecords::new(options.max_qr_records),
            catalog: CatalogFile::new(options.catalog.clone()),
            options,
        }
    }

    fn now(&self) -> u64 {
        self.clock.now_s()
    }

    fn rate(
        &self,
        pick: impl FnOnce(&mut Rates) -> &mut RateLimiter,
        key: &[u8],
        what: &str,
    ) -> Result<()> {
        let now = self.now();
        let mut rates = lock(&self.rates);
        pick(&mut rates)
            .hit(key, now)
            .map_err(|secs| Error::rate_limited(what, secs))
    }

    /// GET `/dir/v1/catalog`: the agent catalog as JSON, from memory (the file is read again only when it changed).
    pub fn catalog(&self) -> Vec<u8> {
        self.catalog.body()
    }

    /// GET `/dir/v1/info`.
    pub fn info(&self) -> DirInfo {
        let (challenge, valid_s, bits) = {
            let pow = lock(&self.pow);
            let (c, v) = pow.current(self.now());
            (c, v, pow.bits())
        };
        DirInfo {
            v: vec![dir::RECORD_VERSION],
            pow: PowInfo {
                bits,
                lookup_bits: dir::LOOKUP_POW_BITS,
                challenge,
                valid_s,
            },
            limits: DirLimits {
                lookups_free_minute: self.options.lookups_free_minute,
                lookups_free_hour: self.options.lookups_free_hour,
                lookups_max_hour: self.options.lookups_max_hour,
                creates_day: dir::CREATES_PER_DAY,
                hold_days: dir::HOLD_S / 86_400,
            },
        }
    }

    /// GET `/dir/v1/name/<name>`: exact match only. `proof` is the [`dir::LOOKUP_POW_HEADER`] header, needed past
    /// the client's free lookups. Every answer, the refusals included, is sent no sooner than the floor; a hit and a
    /// miss have the same size.
    pub async fn lookup(&self, ip: IpAddr, segment: &str, proof: Option<&str>) -> Result<Lookup> {
        let floor = tokio::time::Instant::now() + self.options.lookup_floor;
        let answer = self.lookup_now(ip, segment, proof);
        tokio::time::sleep_until(floor).await;
        answer
    }

    /// Whether this lookup is one of the client's free ones (and counts it if so). The minute is asked first, so a
    /// burst refused by the minute does not use up the hour.
    fn free_lookup(&self, key: &[u8]) -> bool {
        let now = self.now();
        let mut rates = lock(&self.rates);
        rates.free_min.hit(key, now).is_ok() && rates.free_hour.hit(key, now).is_ok()
    }

    fn lookup_now(&self, ip: IpAddr, segment: &str, proof: Option<&str>) -> Result<Lookup> {
        let name = self.count_lookup(ip, segment, proof)?;
        let signed = lock(&self.store).dir_signed(&name)?;
        // Both bodies are built either way, so the work after the store does not differ either
        let miss = LookupMiss::encode_padded().map_err(|e| Error::internal("cbor", e))?;
        let answer = match signed {
            Some(bytes) => {
                let s = SignedRecord::decode(&bytes).map_err(|e| Error::internal("db", e))?;
                Lookup::Hit(LookupHit::encode_padded(&s).map_err(|e| Error::internal("cbor", e))?)
            }
            None => Lookup::Miss(miss),
        };
        Ok(answer)
    }

    /// The limits of a lookup (a name's record or its card): a free lookup or a valid proof, then the ceiling. Returns
    /// the canonical name.
    ///
    /// The ceiling counts every lookup that is answered, free or paid: a proof of work buys more lookups, never an
    /// enumeration. It does not count a lookup refused for want of a valid proof: the ceiling is shared by everyone
    /// behind one prefix, and such a refusal costs the sender nothing, so counting it would let a stranger use up
    /// that network's lookups. A proof is spent only once the ceiling admits it.
    fn count_lookup(&self, ip: IpAddr, segment: &str, proof: Option<&str>) -> Result<String> {
        let key = directory_client(ip);
        let name = path_name(segment)?;
        if self.free_lookup(&key) {
            self.rate(|r| &mut r.max_hour, &key, "lookups per hour")?;
            return Ok(name);
        }
        let header = proof.ok_or_else(|| {
            Error::new(
                code::POW_REQUIRED,
                "past the free lookups a lookup needs a proof of work",
            )
        })?;
        let p = LookupPow::from_header(header)
            .map_err(|_| Error::new(code::POW_INVALID, "malformed lookup proof"))?;
        let req = dir::lookup_pow_req(&p.salt, &name);
        // Lock order: the proof's state, then the rates (nothing takes them the other way round)
        let mut pow = lock(&self.pow);
        let verified = pow
            .verify_as(
                pow::LOOKUP_LABEL,
                dir::LOOKUP_POW_BITS,
                self.now(),
                &p.challenge,
                &req,
                p.nonce,
            )
            .map_err(|r| Error::new(code::POW_INVALID, refusal(r)))?;
        self.rate(|r| &mut r.max_hour, &key, "lookups per hour")?;
        pow.spend(verified)
            .map_err(|r| Error::new(code::POW_INVALID, refusal(r)))?;
        Ok(name)
    }

    /// GET `/dir/v1/card/<name>` (PROTOCOL §29.8, D-190): the name's address card, counted as a lookup with the same
    /// free lookups, proof of work and ceiling, after the same floor; a hit and a miss are [`card::CARD_BODY`] bytes
    /// each.
    pub async fn card_lookup(
        &self,
        ip: IpAddr,
        segment: &str,
        proof: Option<&str>,
    ) -> Result<Lookup> {
        let floor = tokio::time::Instant::now() + self.options.lookup_floor;
        let answer = self.card_lookup_now(ip, segment, proof);
        tokio::time::sleep_until(floor).await;
        answer
    }

    fn card_lookup_now(&self, ip: IpAddr, segment: &str, proof: Option<&str>) -> Result<Lookup> {
        let name = self.count_lookup(ip, segment, proof)?;
        let found = lock(&self.store).dir_card(&name)?;
        let miss = card::CardMiss::encode_padded().map_err(|e| Error::internal("cbor", e))?;
        Ok(match found {
            Some((_, bytes)) => {
                let s = card::SignedCard::decode(&bytes).map_err(|e| Error::internal("db", e))?;
                Lookup::Hit(
                    card::CardHit::encode_padded(&s).map_err(|e| Error::internal("cbor", e))?,
                )
            }
            None => Lookup::Miss(miss),
        })
    }

    /// PUT `/dir/v1/card/<name>` (D-190): the card of a name that has a record, signed by that record's key, with a
    /// `seq` higher than the stored card's and a fresh `created`. No proof of work: only the name's key can sign
    /// one, and it has paid for the name.
    pub fn card_put(&self, segment: &str, body: &[u8]) -> Result<OkResp> {
        let name = path_name(segment)?;
        let signed =
            card::SignedCard::decode(body).map_err(|e| Error::bad(format!("card: {e}")))?;
        let c = signed
            .card()
            .map_err(|e| Error::bad(format!("card: {e}")))?;
        if c.name != name {
            return Err(Error::bad("the card names another name than the path"));
        }
        let now = self.now();
        if c.created > now.saturating_add(dir::MAX_CLOCK_SKEW_S)
            || c.created < now.saturating_sub(dir::PUT_MAX_AGE_S)
        {
            return Err(Error::bad("created: not within a day of the server's time"));
        }
        if i64::try_from(c.seq).is_err() {
            return Err(Error::bad("seq: at most 2^63 - 1"));
        }
        let mut store = lock(&self.store);
        let rec = store
            .dir_by_name(&name)?
            .ok_or_else(|| Error::new(code::UNKNOWN, "no such name"))?;
        verify(&rec.endpoint, &signed.signing_bytes(), &signed.sig)?;
        if let Some((seq, _)) = store.dir_card(&name)?
            && c.seq <= seq
        {
            return Err(Error::new(code::STALE, "seq not higher"));
        }
        store.dir_card_put(&name, c.seq, body)?;
        Ok(OkResp { ok: true })
    }

    /// GET `/dir/v1/profile/<name>` (D-207): the name's public profile, counted as a lookup with the same free
    /// lookups, proof of work and ceiling, after the same floor; a hit and a miss are [`prof::PROFILE_BODY`] bytes each,
    /// so the answer does not say whether the person shows a profile, a picture or nothing.
    pub async fn profile_lookup(
        &self,
        ip: IpAddr,
        segment: &str,
        proof: Option<&str>,
    ) -> Result<Lookup> {
        let floor = tokio::time::Instant::now() + self.options.lookup_floor;
        let answer = self.profile_lookup_now(ip, segment, proof);
        tokio::time::sleep_until(floor).await;
        answer
    }

    fn profile_lookup_now(&self, ip: IpAddr, segment: &str, proof: Option<&str>) -> Result<Lookup> {
        let name = self.count_lookup(ip, segment, proof)?;
        let found = lock(&self.store).dir_profile(&name)?;
        let miss = prof::ProfileMiss::encode_padded().map_err(|e| Error::internal("cbor", e))?;
        Ok(match found {
            Some((_, Some(bytes))) => {
                let s =
                    prof::SignedProfile::decode(&bytes).map_err(|e| Error::internal("db", e))?;
                Lookup::Hit(
                    prof::ProfileHit::encode_padded(&s).map_err(|e| Error::internal("cbor", e))?,
                )
            }
            _ => Lookup::Miss(miss),
        })
    }

    /// PUT `/dir/v1/profile/<name>` (D-207): the profile of a name that has a record, signed by that record's key,
    /// with a `seq` higher than the stored profile's (a deleted one's included) and a `created` within the last day
    /// and not before the record's own. No proof of work, as for a record's update: only the name's key signs one,
    /// and it paid for the name; writes are limited per client and the number of profiles is bounded.
    pub fn profile_put(&self, ip: IpAddr, segment: &str, body: &[u8]) -> Result<OkResp> {
        let name = path_name(segment)?;
        let signed =
            prof::SignedProfile::decode(body).map_err(|e| Error::bad(format!("profile: {e}")))?;
        let p = signed
            .profile()
            .map_err(|e| Error::bad(format!("profile: {e}")))?;
        if p.name != name {
            return Err(Error::bad("the profile names another name than the path"));
        }
        let now = self.now();
        if p.created > now.saturating_add(dir::MAX_CLOCK_SKEW_S)
            || p.created < now.saturating_sub(dir::PUT_MAX_AGE_S)
        {
            return Err(Error::bad("created: not within a day of the server's time"));
        }
        if i64::try_from(p.seq).is_err() {
            return Err(Error::bad("seq: at most 2^63 - 1"));
        }
        let mut store = lock(&self.store);
        let rec = store
            .dir_by_name(&name)?
            .ok_or_else(|| Error::new(code::UNKNOWN, "no such name"))?;
        verify(&rec.endpoint, &signed.signing_bytes(), &signed.sig)?;
        // A profile signed before the name's current record is older than the name as it is now: after a name was
        // removed and taken again by its key, the old profile (public, anyone may hold its bytes) does not come back
        let rec_created = store
            .dir_signed(&name)?
            .and_then(|b| SignedRecord::decode(&b).ok())
            .and_then(|s| s.record().ok())
            .map_or(0, |r| r.created);
        if p.created < rec_created {
            return Err(Error::new(code::STALE, "signed before the name's record"));
        }
        let current = store.dir_profile(&name)?;
        if let Some((seq, _)) = &current
            && p.seq <= *seq
        {
            return Err(Error::new(code::STALE, "seq not higher"));
        }
        let new = !matches!(current, Some((_, Some(_))));
        if new && store.dir_profile_count()? >= self.options.max_profiles {
            return Err(Error::new(
                code::BUSY,
                "the directory holds no more profiles",
            ));
        }
        self.rate(
            |r| &mut r.profile_hour,
            &directory_client(ip),
            "profile writes per hour",
        )?;
        store.dir_profile_put(&name, p.seq, Some(body))?;
        Ok(OkResp { ok: true })
    }

    /// DELETE `/dir/v1/profile/<name>` (D-207): the name's key takes its profile down. The body is a
    /// [`dir::DeleteRequest`] signed over [`prof::delete_signing_bytes`] by the record's key, with a `seq` higher
    /// than the stored profile's; the `seq` stays (no bytes) while the record does, so the old profile cannot be put
    /// back. A name with no profile answers `ok` all the same.
    pub fn profile_delete(&self, ip: IpAddr, segment: &str, body: &[u8]) -> Result<OkResp> {
        let name = path_name(segment)?;
        let req = DeleteRequest::decode(body).map_err(|e| Error::bad(format!("delete: {e}")))?;
        if i64::try_from(req.seq).is_err() {
            return Err(Error::bad("seq: at most 2^63 - 1"));
        }
        let mut store = lock(&self.store);
        let rec = store
            .dir_by_name(&name)?
            .ok_or_else(|| Error::new(code::UNKNOWN, "no such name"))?;
        verify(
            &rec.endpoint,
            &prof::delete_signing_bytes(&name, req.seq),
            &req.sig,
        )?;
        if let Some((seq, _)) = store.dir_profile(&name)?
            && req.seq <= seq
        {
            return Err(Error::new(code::STALE, "seq not higher"));
        }
        self.rate(
            |r| &mut r.profile_hour,
            &directory_client(ip),
            "profile writes per hour",
        )?;
        store.dir_profile_put(&name, req.seq, None)?;
        Ok(OkResp { ok: true })
    }

    /// PUT `/dir/v1/name/<name>`: creates or updates the record of a name.
    pub fn put(&self, ip: IpAddr, segment: &str, body: &[u8]) -> Result<OkResp> {
        let name = path_name(segment)?;
        let req = PutRequest::decode(body).map_err(|e| Error::bad(format!("put: {e}")))?;
        let signed = req
            .signed()
            .map_err(|e| Error::bad(format!("signed-record: {e}")))?;
        let record = signed
            .record()
            .map_err(|e| Error::bad(format!("record: {e}")))?;
        if record.name != name {
            return Err(Error::bad("the record names another name than the path"));
        }
        verify(&record.endpoint, &signed.signing_bytes(), &signed.sig)?;
        let now = self.now();
        if record.created > now.saturating_add(dir::MAX_CLOCK_SKEW_S)
            || record.created < now.saturating_sub(dir::PUT_MAX_AGE_S)
        {
            return Err(Error::bad("created: not within a day of the server's time"));
        }
        if i64::try_from(record.seq).is_err() {
            return Err(Error::bad("seq: at most 2^63 - 1"));
        }
        let today = day(now);
        let hold_until = day(now.saturating_add(dir::HOLD_S));
        // One lock across the reads and the write that depends on them (lock order: store, then pow, then rates)
        let mut store = lock(&self.store);
        let current = store.dir_by_name(&name)?;
        if let Some(cur) = current {
            if cur.endpoint != record.endpoint {
                return Err(Error::new(code::TAKEN, "the name has another key's record"));
            }
            if record.seq <= cur.seq {
                return Err(Error::new(code::STALE, "seq not higher"));
            }
            let w = DirWrite {
                name: &name,
                endpoint: &record.endpoint,
                seq: record.seq,
                signed: &req.req,
            };
            store.dir_put(&w, None, hold_until)?;
            return Ok(OkResp { ok: true });
        }
        if let Some(hold) = store.dir_hold(&name, today)?
            && hold.endpoint != record.endpoint
        {
            return Err(Error::new(code::TAKEN, "the name is held for another key"));
        }
        if let Some(last) = store.dir_last_seq(&record.endpoint, today)?
            && record.seq <= last
        {
            return Err(Error::new(
                code::STALE,
                "seq not higher than the key's last",
            ));
        }
        // A new name: the proof of work over the transmitted bytes of the signed record, then the client's cap
        let proof = req
            .pow
            .ok_or_else(|| Error::new(code::POW_REQUIRED, "a new name needs a proof of work"))?;
        lock(&self.pow)
            .check(now, &proof.challenge, &req.req, proof.nonce)
            .map_err(|r| Error::new(code::POW_INVALID, refusal(r)))?;
        let replaced = store.dir_by_endpoint(&record.endpoint)?;
        if replaced.is_none() && store.dir_count()? >= self.options.max_names {
            return Err(Error::new(code::BUSY, "the directory is full"));
        }
        self.rate(
            |r| &mut r.create_day,
            &directory_client(ip),
            "names per day",
        )?;
        let w = DirWrite {
            name: &name,
            endpoint: &record.endpoint,
            seq: record.seq,
            signed: &req.req,
        };
        store.dir_put(
            &w,
            replaced.as_ref().map(|(n, s)| (n.as_str(), *s)),
            hold_until,
        )?;
        Ok(OkResp { ok: true })
    }

    /// DELETE `/dir/v1/name/<name>`: removes the record; the name is held for its key for [`dir::HOLD_S`].
    pub fn delete(&self, segment: &str, body: &[u8]) -> Result<OkResp> {
        let name = path_name(segment)?;
        let req = DeleteRequest::decode(body).map_err(|e| Error::bad(format!("delete: {e}")))?;
        if i64::try_from(req.seq).is_err() {
            return Err(Error::bad("seq: at most 2^63 - 1"));
        }
        let now = self.now();
        let mut store = lock(&self.store);
        let cur = store
            .dir_by_name(&name)?
            .ok_or_else(|| Error::new(code::UNKNOWN, "no such name"))?;
        verify(
            &cur.endpoint,
            &dir::delete_signing_bytes(&name, req.seq),
            &req.sig,
        )?;
        if req.seq <= cur.seq {
            return Err(Error::new(code::STALE, "seq not higher"));
        }
        store.dir_delete(
            &name,
            &cur.endpoint,
            req.seq,
            day(now.saturating_add(dir::HOLD_S)),
        )?;
        Ok(OkResp { ok: true })
    }

    /// PUT `/dir/v1/qr/<F>`: publishes a short QR code's record (PROTOCOL §29.9): the ID is the record's hash, the
    /// record's key signed it, it expires within half an hour. Held in memory only.
    pub fn qr_put(&self, ip: IpAddr, segment: &str, body: &[u8]) -> Result<OkResp> {
        self.qr
            .put(&directory_client(ip), self.now(), segment, body, verify)?;
        Ok(OkResp { ok: true })
    }

    /// GET `/dir/v1/qr/<F>`: the signed record as published, or `unknown`.
    pub fn qr_get(&self, ip: IpAddr, segment: &str) -> Result<Vec<u8>> {
        self.qr.get(&directory_client(ip), self.now(), segment)
    }

    /// Forgets ended holds, expired short QR code records and ended rate-limit windows; returns how many holds went.
    pub fn gc(&self) -> Result<u64> {
        let now = self.now();
        self.qr.gc(now);
        {
            let mut rates = lock(&self.rates);
            rates.free_min.sweep(now);
            rates.free_hour.sweep(now);
            rates.max_hour.sweep(now);
            rates.create_day.sweep(now);
            rates.profile_hour.sweep(now);
        }
        lock(&self.store).dir_gc(day(now))
    }
}
