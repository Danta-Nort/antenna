// SPDX-License-Identifier: AGPL-3.0-only
//! The quotas and rate limits of MAILBOX §4.7, and the clock they run on.
//!
//! Rate limits are fixed windows counted in memory by key (an address prefix or a write ID); nothing is written to disk
//! and no window outlives its period, so the server keeps no log of who asked what (§8.1, Q-M5 a).

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::wire::InfoLimits;

/// Seconds since the Unix epoch, from a clock the tests can move.
pub trait Clock: Send + Sync {
    /// The current Unix time in seconds.
    fn now_s(&self) -> u64;
}

/// The system clock.
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_s(&self) -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0)
    }
}

/// A clock that only moves when told to (tests of expiry, idle deletion and challenge windows).
#[derive(Clone)]
pub struct ManualClock(Arc<AtomicU64>);

impl ManualClock {
    /// A clock standing at `now_s`.
    pub fn new(now_s: u64) -> Self {
        Self(Arc::new(AtomicU64::new(now_s)))
    }

    /// Moves the clock forward.
    pub fn advance(&self, secs: u64) {
        self.0.fetch_add(secs, Ordering::SeqCst);
    }
}

impl Clock for ManualClock {
    fn now_s(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
}

/// The Unix day of `now_s`.
pub fn day(now_s: u64) -> u64 {
    now_s / 86_400
}

/// The last day a blob written at `now_s` is kept (its `exp_day`, MAILBOX §4.6: "the Unix day after which the blob is
/// deleted"). The store keeps days, not arrival times (§8.1), so the day of the write counts as the first of the
/// `ttl_days`: a blob written in the first second of a day lives exactly `ttl_days` days, one written later less.
pub fn exp_day(now_s: u64, ttl_days: u64) -> u64 {
    day(now_s).saturating_add(ttl_days.max(1) - 1)
}

/// How long the expiry sweep may sleep at `now_s`: `every`, but never past the start of the next day, so a blob whose
/// last day ended is deleted within a second of it, not up to `every` later.
pub fn gc_delay(now_s: u64, every: std::time::Duration) -> std::time::Duration {
    let to_midnight = 86_400 - now_s % 86_400 + 1;
    every.min(std::time::Duration::from_secs(to_midnight))
}

/// The longest a blob is kept, in days, whatever the configuration says: a blob that nobody fetched is deleted within
/// this (MAILBOX §4.7, Q-M3 a, D-160).
pub const MAX_TTL_DAYS: u64 = 30;

/// The server's quotas and rate limits. The defaults are those of MAILBOX §4.7.
#[derive(Debug, Clone)]
pub struct Limits {
    /// Blob bytes (413 above).
    pub blob_max: u64,
    /// Blobs per mailbox (507 above).
    pub box_blobs: u64,
    /// Bytes per mailbox (507 above).
    pub box_bytes: u64,
    /// Blob lifetime in days, at most [`MAX_TTL_DAYS`]: a blob written on day `D` is kept through day
    /// `D + ttl_days - 1` and is gone when day `D + ttl_days` begins, so it never outlives `ttl_days` days.
    pub ttl_days: u64,
    /// Days without a read before a mailbox is deleted.
    pub idle_days: u64,
    /// Long-poll seconds (at most 30).
    pub wait_max: u64,
    /// Blobs in one `get` response (at most 256).
    pub get_max: u64,
    /// Mailboxes in one `get` (at most 64).
    pub get_boxes: u64,
    /// Bytes of blobs in one `get` response; beyond it the response says `more` (keeps a response within memory
    /// however many large blobs wait; at least one blob is always returned).
    pub get_bytes: u64,
    /// Total bytes of stored blobs: at the threshold, writes and creations answer `busy` (§4.7 "Server storage").
    pub store_bytes: u64,
    /// Mailbox creations per address prefix per minute.
    pub create_per_min: u64,
    /// Mailbox creations per address prefix per day.
    pub create_per_day: u64,
    /// Writes per mailbox per minute.
    pub put_per_box_min: u64,
    /// Writes per address prefix per minute.
    pub put_per_prefix_min: u64,
    /// Reads per address prefix per minute.
    pub get_per_prefix_min: u64,
    /// Concurrent long polls per address prefix ([`prefix`]).
    pub polls_per_prefix: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            blob_max: 98_304,
            // Files through the mailbox (D-187): a few of up to 25 MiB (356 pieces of 81,969 bytes each) while the
            // phone sleeps, besides its messages
            box_blobs: 2000,
            box_bytes: 128 * 1024 * 1024,
            ttl_days: 30,
            idle_days: 60,
            wait_max: 30,
            get_max: 256,
            get_boxes: 64,
            get_bytes: 4 * 1024 * 1024,
            store_bytes: 1024 * 1024 * 1024,
            create_per_min: 10,
            create_per_day: 200,
            put_per_box_min: 600,
            put_per_prefix_min: 3000,
            get_per_prefix_min: 600,
            polls_per_prefix: 64,
        }
    }
}

impl Limits {
    /// Clamps the protocol maxima of §4.6 (`wait_max` ≤ 30, `get_max` ≤ 256, `get_boxes` ≤ 64) and the blob lifetime
    /// (≤ [`MAX_TTL_DAYS`]), and keeps every count at least 1.
    pub fn normalized(mut self) -> Self {
        self.wait_max = self.wait_max.min(30);
        self.ttl_days = self.ttl_days.min(MAX_TTL_DAYS);
        self.get_max = self.get_max.clamp(1, 256);
        self.get_boxes = self.get_boxes.clamp(1, 64);
        for v in [
            &mut self.blob_max,
            &mut self.box_blobs,
            &mut self.box_bytes,
            &mut self.ttl_days,
            &mut self.idle_days,
            &mut self.get_bytes,
            &mut self.create_per_min,
            &mut self.create_per_day,
            &mut self.put_per_box_min,
            &mut self.put_per_prefix_min,
            &mut self.get_per_prefix_min,
            &mut self.polls_per_prefix,
        ] {
            *v = (*v).max(1);
        }
        self
    }

    /// The limits as announced in `info`.
    pub fn info(&self) -> InfoLimits {
        InfoLimits {
            blob_max: self.blob_max,
            box_blobs: self.box_blobs,
            box_bytes: self.box_bytes,
            ttl_days: self.ttl_days,
            idle_days: self.idle_days,
            wait_max: self.wait_max,
            get_max: self.get_max,
            get_boxes: self.get_boxes,
        }
    }
}

/// The address prefix limits are counted by: /24 for IPv4, /56 for IPv6 (§4.7); an IPv4-mapped IPv6 address counts
/// as IPv4.
pub fn prefix(ip: IpAddr) -> Vec<u8> {
    match ip {
        IpAddr::V4(v4) => prefix_v4(v4.octets()),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => prefix_v4(v4.octets()),
            None => {
                let o = v6.octets();
                let mut p = vec![6u8];
                p.extend_from_slice(&o[..7]);
                p
            }
        },
    }
}

fn prefix_v4(o: [u8; 4]) -> Vec<u8> {
    vec![4, o[0], o[1], o[2]]
}

/// The client the directory's and the QR records' limits count by: the whole IPv4 address (a carrier NAT's /24 holds
/// many unrelated people, and past the free lookups each pays its own light proof of work), and the /56 of an IPv6
/// address, as [`prefix`] does, so a network routed a /48 is 256 clients, not 65,536 /64s; an IPv4-mapped IPv6
/// address counts as IPv4.
pub fn directory_client(ip: IpAddr) -> Vec<u8> {
    let v4 = |o: [u8; 4]| vec![4, o[0], o[1], o[2], o[3]];
    match ip {
        IpAddr::V4(a) => v4(a.octets()),
        IpAddr::V6(a) => match a.to_ipv4_mapped() {
            Some(m) => v4(m.octets()),
            None => prefix(ip),
        },
    }
}

/// Fixed-window counters by key.
pub struct RateLimiter {
    period_s: u64,
    limit: u64,
    windows: HashMap<Vec<u8>, (u64, u64)>,
}

impl RateLimiter {
    /// A limiter of `limit` events per `period_s` seconds per key.
    pub fn new(limit: u64, period_s: u64) -> Self {
        Self {
            period_s: period_s.max(1),
            limit,
            windows: HashMap::new(),
        }
    }

    /// Counts one event for `key` at `now_s`; `Err(seconds)` when the key is over its limit in this window (the event
    /// is not counted then).
    pub fn hit(&mut self, key: &[u8], now_s: u64) -> Result<(), u64> {
        let w = now_s / self.period_s;
        if self.windows.len() > 100_000 {
            self.windows.retain(|_, (kw, _)| *kw == w);
        }
        let entry = self.windows.entry(key.to_vec()).or_insert((w, 0));
        if entry.0 != w {
            *entry = (w, 0);
        }
        if entry.1 >= self.limit {
            let reset = w.saturating_add(1).saturating_mul(self.period_s);
            return Err(reset.saturating_sub(now_s));
        }
        entry.1 += 1;
        Ok(())
    }

    /// Forgets windows that have ended.
    pub fn sweep(&mut self, now_s: u64) {
        let w = now_s / self.period_s;
        self.windows.retain(|_, (kw, _)| *kw == w);
    }

    /// How many keys have a window in memory.
    #[cfg(test)]
    pub(crate) fn keys(&self) -> usize {
        self.windows.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prefixes_group_by_slash_24_and_slash_56() {
        let a: IpAddr = "203.0.113.7".parse().unwrap();
        let b: IpAddr = "203.0.113.200".parse().unwrap();
        let c: IpAddr = "203.0.114.7".parse().unwrap();
        assert_eq!(prefix(a), prefix(b));
        assert_ne!(prefix(a), prefix(c));
        let mapped: IpAddr = "::ffff:203.0.113.9".parse().unwrap();
        assert_eq!(prefix(mapped), prefix(a));
        let x: IpAddr = "2001:db8:0:1200::1".parse().unwrap();
        let y: IpAddr = "2001:db8:0:12ff::2".parse().unwrap();
        let z: IpAddr = "2001:db8:0:1300::1".parse().unwrap();
        assert_eq!(prefix(x), prefix(y));
        assert_ne!(prefix(x), prefix(z));
    }

    #[test]
    fn a_directory_client_is_an_ipv4_address_or_an_ipv6_slash_56() {
        let k = |s: &str| directory_client(s.parse().unwrap());
        assert_ne!(k("203.0.113.7"), k("203.0.113.8"));
        assert_eq!(k("::ffff:203.0.113.7"), k("203.0.113.7"));
        assert_eq!(k("2001:db8:0:1200::1"), k("2001:db8:0:12ff::2"));
        assert_ne!(k("2001:db8:0:1200::1"), k("2001:db8:0:1300::1"));
        assert_eq!(
            k("2001:db8:0:1200::1"),
            prefix("2001:db8:0:1200::1".parse().unwrap())
        );
        assert_ne!(k("0.0.0.6"), k("600::"));
    }

    #[test]
    fn a_blob_never_outlives_the_ceiling_of_its_lifetime() {
        // The configuration cannot keep blobs longer than 30 days (D-160)
        let l = Limits {
            ttl_days: 365,
            ..Limits::default()
        }
        .normalized();
        assert_eq!(l.ttl_days, MAX_TTL_DAYS);
        assert_eq!(l.info().ttl_days, 30);
        // Written in the first second of day 100: the last day kept is 129, deletion when day 130 begins, 30 days on
        let start = 100 * 86_400;
        assert_eq!(exp_day(start, 30), 129);
        assert_eq!(exp_day(start + 86_399, 30), 129);
        assert_eq!(exp_day(start, 1), 100);
        assert_eq!(exp_day(start, 0), 100);
    }

    #[test]
    fn the_sweep_wakes_right_after_midnight() {
        let hour = std::time::Duration::from_secs(3600);
        assert_eq!(gc_delay(100 * 86_400 + 43_200, hour), hour);
        assert_eq!(
            gc_delay(101 * 86_400 - 1, hour),
            std::time::Duration::from_secs(2)
        );
        assert_eq!(
            gc_delay(101 * 86_400, hour),
            std::time::Duration::from_secs(3600)
        );
    }

    #[test]
    fn a_window_refuses_over_its_limit_and_resets() {
        let mut r = RateLimiter::new(2, 60);
        assert!(r.hit(b"k", 120).is_ok());
        assert!(r.hit(b"k", 130).is_ok());
        assert_eq!(r.hit(b"k", 150), Err(30));
        assert!(r.hit(b"other", 150).is_ok());
        assert!(r.hit(b"k", 180).is_ok());
    }
}
