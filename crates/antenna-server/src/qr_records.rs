// SPDX-License-Identifier: AGPL-3.0-only
//! Short QR code records (`docs/DIRECTORY.md` §8, PROTOCOL §29.9, D-192; experimental): a part of the `directory`
//! role. A record names a `qr` invite's endpoint key, relay and expiry; it lives under its ID `F`, the truncated
//! SHA-256 of its own bytes, for at most [`short_invite::MAX_LIFETIME_S`], **in memory only**.
//!
//! The server checks what it can and holds nothing secret: the ID must be the hash of the record (so nobody can put
//! another record under someone's ID, and nobody can choose an ID), the record must be signed by the key it names
//! (`verify_strict`), and it must expire within half an hour. The scanner checks the ID and the signature again; the
//! server could refuse or forget a record, never change one unnoticed. Records, IDs and addresses are never logged
//! and never written to disk: a restart forgets every record (a code shown at that moment needs renewing).

use std::collections::HashMap;
use std::sync::Mutex;

use antenna_proto::short_invite::{self, ID_LEN, QrRecord, SignedQrRecord};
use sha2::{Digest, Sha256};

use crate::error::{Error, Result, code};
use crate::limits::RateLimiter;

/// Records published per client per hour (a `qr` invite lives 10 minutes and renews while its screen is open; many
/// people share one IPv4 address behind a mobile carrier).
pub const PUTS_PER_HOUR: u64 = 120;
/// Lookups per client per minute (the IDs are 128 bits: the limit is against load, not enumeration).
pub const GETS_PER_MINUTE: u64 = 60;
/// Lookups per client per hour.
pub const GETS_PER_HOUR: u64 = 600;

/// The record ID of a record's exact bytes: `SHA-256("x/qr/v1/id" ‖ record)[..16]`.
pub fn record_id(record: &[u8]) -> [u8; ID_LEN] {
    let h = Sha256::digest(short_invite::id_input(record));
    let mut id = [0u8; ID_LEN];
    id.copy_from_slice(&h[..ID_LEN]);
    id
}

struct Held {
    signed: Vec<u8>,
    expires: u64,
}

struct Rates {
    put_hour: RateLimiter,
    get_minute: RateLimiter,
    get_hour: RateLimiter,
}

/// The records in memory, with their limits.
pub(crate) struct QrRecords {
    map: Mutex<HashMap<[u8; ID_LEN], Held>>,
    rates: Mutex<Rates>,
    max: usize,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn path_id(segment: &str) -> Result<[u8; ID_LEN]> {
    short_invite::parse_id(segment).ok_or_else(|| Error::bad("id: 26 base32 characters"))
}

impl QrRecords {
    pub(crate) fn new(max: usize) -> Self {
        Self {
            map: Mutex::new(HashMap::new()),
            rates: Mutex::new(Rates {
                put_hour: RateLimiter::new(PUTS_PER_HOUR, 3600),
                get_minute: RateLimiter::new(GETS_PER_MINUTE, 60),
                get_hour: RateLimiter::new(GETS_PER_HOUR, 3600),
            }),
            max,
        }
    }

    /// `PUT qr/<F>`. `verify` checks the signature by the record's key.
    pub(crate) fn put(
        &self,
        client: &[u8],
        now: u64,
        segment: &str,
        body: &[u8],
        verify: impl FnOnce(&[u8; 32], &[u8], &[u8; 64]) -> Result<()>,
    ) -> Result<()> {
        let id = path_id(segment)?;
        let signed =
            SignedQrRecord::decode(body).map_err(|e| Error::bad(format!("signed-qr: {e}")))?;
        if record_id(&signed.record) != id {
            return Err(Error::bad("the id is not the record's"));
        }
        let rec =
            QrRecord::decode(&signed.record).map_err(|e| Error::bad(format!("qr-record: {e}")))?;
        verify(
            &rec.endpoint,
            &short_invite::record_signing_bytes(&signed.record),
            &signed.sig,
        )?;
        if rec.expires <= now || rec.expires > now.saturating_add(short_invite::MAX_LIFETIME_S) {
            return Err(Error::bad("expires: not within the next half hour"));
        }
        {
            let mut rates = lock(&self.rates);
            rates
                .put_hour
                .hit(client, now)
                .map_err(|s| Error::rate_limited("qr records per hour", s))?;
        }
        let mut map = lock(&self.map);
        // The same record again (a retry) changes nothing; a full store refuses new ones, never drops live ones
        if !map.contains_key(&id) && map.len() >= self.max {
            map.retain(|_, h| h.expires > now);
            if map.len() >= self.max {
                return Err(Error::new(code::BUSY, "too many qr records"));
            }
        }
        map.insert(
            id,
            Held {
                signed: body.to_vec(),
                expires: rec.expires,
            },
        );
        Ok(())
    }

    /// `GET qr/<F>`: the signed record as published, or `unknown` (none, or expired).
    pub(crate) fn get(&self, client: &[u8], now: u64, segment: &str) -> Result<Vec<u8>> {
        {
            let mut rates = lock(&self.rates);
            rates
                .get_minute
                .hit(client, now)
                .map_err(|s| Error::rate_limited("qr lookups per minute", s))?;
            rates
                .get_hour
                .hit(client, now)
                .map_err(|s| Error::rate_limited("qr lookups per hour", s))?;
        }
        let id = path_id(segment)?;
        let map = lock(&self.map);
        match map.get(&id) {
            Some(h) if h.expires > now => Ok(h.signed.clone()),
            _ => Err(Error::new(code::UNKNOWN, "no such qr record")),
        }
    }

    /// Forgets expired records and ended windows; returns how many records went.
    pub(crate) fn gc(&self, now: u64) -> u64 {
        {
            let mut rates = lock(&self.rates);
            rates.put_hour.sweep(now);
            rates.get_minute.sweep(now);
            rates.get_hour.sweep(now);
        }
        let mut map = lock(&self.map);
        let before = map.len();
        map.retain(|_, h| h.expires > now);
        (before - map.len()) as u64
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        lock(&self.map).len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok_sig(_: &[u8; 32], _: &[u8], _: &[u8; 64]) -> Result<()> {
        Ok(())
    }

    fn body(expires: u64, seed: u8) -> (Vec<u8>, String) {
        let rec = QrRecord {
            v: 1,
            endpoint: [seed; 32],
            relay: "https://relay.example.com./".into(),
            expires,
        }
        .encode()
        .unwrap();
        let id = short_invite::id_text(&record_id(&rec));
        (
            SignedQrRecord {
                record: rec,
                sig: [0; 64],
            }
            .encode()
            .unwrap(),
            id,
        )
    }

    /// The store is bounded: past `max` a new record is `busy` until expired ones are swept, and expired records are
    /// never served.
    #[test]
    fn the_store_is_bounded_and_forgets_expired_records() {
        let q = QrRecords::new(2);
        let c = [4, 1, 2, 3, 4];
        for s in 0..2 {
            let (b, id) = body(1_000 + 60, s);
            q.put(&c, 1_000, &id, &b, ok_sig).unwrap();
        }
        let (b, id) = body(1_000 + 600, 9);
        assert_eq!(
            q.put(&c, 1_000, &id, &b, ok_sig).unwrap_err().code,
            code::BUSY
        );
        // A minute later the first two expired: room again, and they are not served
        q.put(&c, 1_061, &id, &b, ok_sig).unwrap();
        assert_eq!(q.len(), 1);
        let (_, old) = body(1_000 + 60, 0);
        assert_eq!(q.get(&c, 1_061, &old).unwrap_err().code, code::UNKNOWN);
        assert_eq!(q.gc(1_000 + 601), 1);
    }
}
