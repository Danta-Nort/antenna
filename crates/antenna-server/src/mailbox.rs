// SPDX-License-Identifier: AGPL-3.0-only
//! The `mailbox` role: the handlers of MAILBOX §4.6 over the store, the proof of work and the rate limits, independent
//! of HTTP (the HTTP layer only routes bytes here).
//!
//! The server never learns who writes or reads: a write is authorized only by the write capability, a read by the
//! read capability, and both are hashed before any lookup (§4.2). A missing mailbox and a wrong capability give the
//! same answer (`unknown`, or `gone` inside a `get`). The one exception is public by design: a write to the address of
//! a request inbox that went is answered `gone` (its write capability is in its name's card for anyone to read), so an
//! adder fetches the card again.

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use serde_bytes::ByteBuf;
use tokio::sync::Notify;

use crate::error::{Error, Result, code};
use crate::limits::{Clock, Limits, RateLimiter, day, exp_day, prefix};
use crate::pow::{self, PowState, Refusal};
use crate::quiet::Hub;
use crate::store::{PutQuota, ReadWindow, Store};
use crate::wake::Waker;
use crate::wire::{
    self, BoxResp, Created, CreatedResp, GetResp, InfoPow, OkResp, ServerInfo, Stored, StoredResp,
};
use antenna_proto::quiet::{QPUT_MAX, ROLE_QUIET};

struct Rates {
    create_min: RateLimiter,
    create_day: RateLimiter,
    put_box: RateLimiter,
    put_prefix: RateLimiter,
    get_prefix: RateLimiter,
    /// Request inbox writes per client prefix (D-190), in memory only.
    inbox_prefix: RateLimiter,
    /// Quiet frames per mailbox per second (MAILBOX §4.11, D-231).
    quiet_box: RateLimiter,
}

impl Rates {
    fn new(l: &Limits) -> Self {
        Self {
            create_min: RateLimiter::new(l.create_per_min, 60),
            create_day: RateLimiter::new(l.create_per_day, 86_400),
            put_box: RateLimiter::new(l.put_per_box_min, 60),
            put_prefix: RateLimiter::new(l.put_per_prefix_min, 60),
            get_prefix: RateLimiter::new(l.get_per_prefix_min, 60),
            inbox_prefix: RateLimiter::new(antenna_proto::request::INBOX_PUTS_PER_MIN, 60),
            quiet_box: RateLimiter::new(antenna_proto::quiet::PUT_PER_BOX_S, 1),
        }
    }
}

/// What the `info` answer says about the other roles of this server.
#[derive(Debug, Clone, Default)]
pub struct Announce {
    /// The relay URL, when the `relay` role is on.
    pub relay: Option<String>,
    /// The operator's privacy policy URL.
    pub policy: Option<String>,
    /// The `push` role runs on this server (D-163).
    pub push: bool,
    /// The `directory` role runs on this server (D-171).
    pub directory: bool,
}

/// The mailbox service.
pub struct Mailbox {
    store: Arc<Mutex<Store>>,
    pow: Mutex<PowState>,
    rates: Mutex<Rates>,
    /// Open long polls by address prefix ([`crate::limits::prefix`]): one client cannot spread over the addresses of
    /// its network to hold more.
    polls: Mutex<HashMap<Vec<u8>, u64>>,
    limits: Limits,
    clock: Arc<dyn Clock>,
    arrivals: Notify,
    announce: Announce,
    /// Wakes the devices of mailboxes with a push target (D-163); unset, nothing is woken.
    waker: OnceLock<Arc<Waker>>,
    /// Quiet frames held in memory for their readers (MAILBOX §4.11, D-231): never in the store.
    quiet: Mutex<Hub>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The answer to a refused proof of work.
fn pow_refused(r: Refusal) -> Error {
    let why = match r {
        Refusal::Stale => "stale challenge",
        Refusal::Weak => "too few zero bits",
        Refusal::Replayed => "proof already used",
    };
    Error::new(code::POW_INVALID, why)
}

/// Stops a poll's mailboxes from taking quiet frames when the poll ends, however it ends: they are held
/// [`antenna_proto::quiet::HOLD_S`] more seconds for the reader's next poll.
struct Listening<'a> {
    hub: &'a Mutex<Hub>,
    rids: Vec<[u8; 32]>,
    clock: &'a dyn Clock,
}

impl Drop for Listening<'_> {
    fn drop(&mut self) {
        lock(self.hub).unlisten(&self.rids, self.clock.now_s());
    }
}

/// Releases a long-poll slot of an address prefix when the poll ends, however it ends.
struct PollSlot<'a> {
    polls: &'a Mutex<HashMap<Vec<u8>, u64>>,
    prefix: Vec<u8>,
}

impl Drop for PollSlot<'_> {
    fn drop(&mut self) {
        let mut polls = lock(self.polls);
        if let Some(n) = polls.get_mut(&self.prefix) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                polls.remove(&self.prefix);
            }
        }
    }
}

impl Mailbox {
    /// A mailbox service over `store`.
    pub fn new(
        store: Store,
        pow: PowState,
        limits: Limits,
        clock: Arc<dyn Clock>,
        announce: Announce,
    ) -> Self {
        let limits = limits.normalized();
        Self {
            store: Arc::new(Mutex::new(store)),
            pow: Mutex::new(pow),
            rates: Mutex::new(Rates::new(&limits)),
            polls: Mutex::new(HashMap::new()),
            limits,
            clock,
            arrivals: Notify::new(),
            announce,
            waker: OnceLock::new(),
            quiet: Mutex::new(Hub::default()),
        }
    }

    /// The store, shared with the waker (it removes a target the gateway calls gone).
    pub fn store_handle(&self) -> Arc<Mutex<Store>> {
        self.store.clone()
    }

    /// Wake devices through `waker` from now on (once).
    pub fn set_waker(&self, waker: Arc<Waker>) {
        let _ = self.waker.set(waker);
    }

    /// The limits in effect.
    pub fn limits(&self) -> &Limits {
        &self.limits
    }

    fn now(&self) -> u64 {
        self.clock.now_s()
    }

    /// GET `/mbx/v1/info`.
    pub fn info(&self) -> ServerInfo {
        let now = self.now();
        let (challenge, valid_s, bits) = {
            let pow = lock(&self.pow);
            let (c, v) = pow.current(now);
            (c, v, pow.bits())
        };
        // Quiet frames (MAILBOX §4.11, D-231) are part of this mailbox role; a client asks for them only from a
        // server that names them
        let mut roles = vec!["mailbox".to_owned(), ROLE_QUIET.to_owned()];
        if self.announce.push {
            roles.push("push".to_owned());
        }
        if self.announce.relay.is_some() {
            roles.push("relay".to_owned());
        }
        if self.announce.directory {
            roles.push("directory".to_owned());
        }
        let gateways = self.waker.get().map(|w| w.gateways()).unwrap_or_default();
        ServerInfo {
            v: vec![wire::VERSION],
            roles,
            limits: self.limits.info(),
            pow: InfoPow {
                bits,
                challenge: ByteBuf::from(challenge.to_vec()),
                valid_s,
            },
            relay: self.announce.relay.clone(),
            policy: self.announce.policy.clone(),
            gateways,
        }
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

    /// POST `/mbx/v1/create`.
    pub fn create(&self, ip: IpAddr, body: &[u8]) -> Result<CreatedResp> {
        let req: wire::CreateReq = wire::decode(body)?;
        let create = wire::decode::<wire::CreateBody>(&req.req)?.check()?;
        let proof = req
            .pow
            .ok_or_else(|| Error::new(code::POW_REQUIRED, "create needs a proof of work"))?;
        let challenge = wire::bytes32(&proof.challenge, "challenge")?;
        let now = self.now();
        let checked = lock(&self.pow).check(now, &challenge, &req.req, proof.nonce);
        checked.map_err(pow_refused)?;
        let pfx = prefix(ip);
        self.rate(|r| &mut r.create_min, &pfx, "create per minute")?;
        self.rate(|r| &mut r.create_day, &pfx, "create per day")?;
        let full = lock(&self.store).total_bytes() >= self.limits.store_bytes;
        if full {
            return Err(Error::new(code::BUSY, "storage at the threshold"));
        }
        lock(&self.store).create_kind(
            &create.rid,
            &create.wid,
            create.push.as_ref(),
            day(now),
            create.inbox,
        )?;
        Ok(CreatedResp {
            created: Created {
                ttl_days: self.limits.ttl_days,
                idle_days: self.limits.idle_days,
            },
        })
    }

    /// POST `/mbx/v1/put`. A request inbox takes no plain `put`: only [`Self::iput`], with its proof of work.
    pub fn put(&self, ip: IpAddr, body: &[u8]) -> Result<StoredResp> {
        let req: wire::PutReq = wire::decode(body)?;
        let wid = pow::write_id(&req.check()?);
        if lock(&self.store).is_inbox(&wid)? == Some(true) {
            return Err(Error::new(
                code::POW_REQUIRED,
                "a request inbox takes writes only with a proof of work",
            ));
        }
        self.refuse_gone_inbox(&wid)?;
        self.put_checked(ip, req, false)
    }

    /// POST `/mbx/v1/iput` (PROTOCOL §29.8, D-190): a write into a request inbox, which anyone who knows its write
    /// capability may make, so every one costs a proof of work over the transmitted `put` bytes (its own label, at
    /// least the bits of a new name), counts against a per-prefix limit in memory, and fits the inbox's small quota.
    /// A capability of an ordinary mailbox is `unknown` here.
    ///
    /// The proof is checked before the limit: the limit is shared by everyone behind one prefix (a carrier NAT, an
    /// IPv6 /56), so a request without valid work (malformed, weak, stale or spent) is refused without counting, and
    /// a stranger cannot spend that network's budget for free. A proof is spent only once the limit admits it, under
    /// the same lock, so it is spent exactly once and a refused one can be sent again after the wait. Whether the
    /// inbox exists is looked up only after both, as before.
    pub fn iput(&self, ip: IpAddr, body: &[u8]) -> Result<StoredResp> {
        let req: antenna_proto::request::InboxPut = wire::decode(body)?;
        let put: wire::PutReq = wire::decode(&req.req)?;
        let wid = pow::write_id(&put.check()?);
        let now = self.now();
        {
            // Lock order: the proof's state, then the rates (nothing takes them the other way round)
            let mut pow = lock(&self.pow);
            let bits = pow.bits().max(antenna_proto::request::INBOX_POW_BITS);
            let proof = pow
                .verify_as(
                    antenna_proto::request::label::INBOX_POW,
                    bits,
                    now,
                    &req.pow.challenge,
                    &req.req,
                    req.pow.nonce,
                )
                .map_err(pow_refused)?;
            self.rate(
                |r| &mut r.inbox_prefix,
                &prefix(ip),
                "inbox writes per prefix",
            )?;
            pow.spend(proof).map_err(pow_refused)?;
        }
        self.refuse_gone_inbox(&wid)?;
        if lock(&self.store).is_inbox(&wid)? != Some(true) {
            return Err(Error::unknown());
        }
        self.put_checked(ip, put, true)
    }

    /// POST `/mbx/v1/qput` (MAILBOX §4.11, D-231): a quiet frame for a reader that polls the mailbox now, held in
    /// memory at most [`antenna_proto::quiet::HOLD_S`] seconds and dropped otherwise. Never stored, never a push, never
    /// logged; one bucket at most ([`QPUT_MAX`]). The answer is the same whether a reader took it or not, so a contact
    /// cannot learn from it whether this mailbox's owner is online. A request inbox takes none (`unknown`).
    pub fn qput(&self, ip: IpAddr, body: &[u8]) -> Result<OkResp> {
        let req: antenna_proto::quiet::QuietPut = wire::decode(body)?;
        if req.v != wire::VERSION {
            return Err(Error::bad(format!("unsupported version {}", req.v)));
        }
        let wcap: [u8; 32] = req
            .wcap
            .as_slice()
            .try_into()
            .map_err(|_| Error::bad("wcap: expected 32 bytes"))?;
        if req.blob.is_empty() {
            return Err(Error::bad("empty blob"));
        }
        if req.blob.len() > QPUT_MAX {
            return Err(Error::new(code::TOO_LARGE, "a quiet frame is one bucket"));
        }
        let wid = pow::write_id(&wcap);
        self.rate(|r| &mut r.put_prefix, &prefix(ip), "put per prefix")?;
        self.rate(|r| &mut r.quiet_box, &wid, "quiet frames per mailbox")?;
        let found = lock(&self.store).rid_of(&wid)?;
        let rid = match found {
            Some((rid, false)) => rid,
            _ => return Err(Error::unknown()),
        };
        let held = lock(&self.quiet).offer(&rid, req.blob, self.now());
        if held {
            self.arrivals.notify_waiters();
        }
        Ok(OkResp { ok: true })
    }

    /// A write to the held address of a request inbox that went: `gone` (410), so an adder with the old card fetches
    /// the name's card again (its owner's node makes a new inbox and publishes it). Older clients take it as any
    /// refusal and keep the blob, as with `unknown`.
    fn refuse_gone_inbox(&self, wid: &[u8; 32]) -> Result<()> {
        if lock(&self.store).inbox_gone(wid)? {
            return Err(Error::new(code::GONE, "the request inbox is gone"));
        }
        Ok(())
    }

    fn put_checked(&self, ip: IpAddr, req: wire::PutReq, inbox: bool) -> Result<StoredResp> {
        let wcap = req.check()?;
        if req.blob.len() as u64 > self.limits.blob_max {
            return Err(Error::new(code::TOO_LARGE, "blob over the limit"));
        }
        let wid = pow::write_id(&wcap);
        self.rate(|r| &mut r.put_prefix, &prefix(ip), "put per prefix")?;
        self.rate(|r| &mut r.put_box, &wid, "put per mailbox")?;
        let exp_day = exp_day(self.now(), self.limits.ttl_days);
        let quota = if inbox {
            PutQuota {
                box_blobs: self
                    .limits
                    .box_blobs
                    .min(antenna_proto::request::INBOX_BLOBS),
                box_bytes: self
                    .limits
                    .box_bytes
                    .min(antenna_proto::request::INBOX_BYTES),
                store_bytes: self.limits.store_bytes,
            }
        } else {
            PutQuota {
                box_blobs: self.limits.box_blobs,
                box_bytes: self.limits.box_bytes,
                store_bytes: self.limits.store_bytes,
            }
        };
        lock(&self.store).put(&wid, &req.blob, exp_day, quota)?;
        // Long polls are woken for every blob; the device only when the sender asks (`notify`, MAILBOX §6.4: what a
        // person will see) and the mailbox has a push target. The flag is not stored.
        self.arrivals.notify_waiters();
        if req.notify
            && let Some(waker) = self.waker.get()
        {
            let target = lock(&self.store).push_of(&wid)?;
            if let Some((id, target)) = target {
                // A request inbox never rings a call (D-209): only a contact's mailbox carries a `call_ring`
                waker.wake(id, target, req.call && !inbox);
            }
        }
        Ok(StoredResp {
            stored: Stored { exp_day },
        })
    }

    fn read_all(&self, boxes: &[([u8; 32], u64)], max: u64) -> Result<(GetResp, bool)> {
        let today = day(self.now());
        let mut store = lock(&self.store);
        let mut left = max;
        let mut bytes_left = self.limits.get_bytes;
        let mut any = false;
        let mut out = Vec::with_capacity(boxes.len());
        for (i, (rid, after)) in boxes.iter().enumerate() {
            let i = i as u64;
            let window = ReadWindow {
                after: *after,
                max: if bytes_left == 0 { 0 } else { left },
                max_bytes: bytes_left,
            };
            match store.read(rid, window, today)? {
                None => out.push(BoxResp::Gone { i, gone: true }),
                Some(read) => {
                    let size: u64 = read.items.iter().map(|it| it.blob.len() as u64).sum();
                    left = left.saturating_sub(read.items.len() as u64);
                    bytes_left = bytes_left.saturating_sub(size);
                    any |= !read.items.is_empty();
                    out.push(BoxResp::Items {
                        i,
                        items: read.items,
                        more: read.more,
                        quiet: vec![],
                    });
                }
            }
        }
        Ok((GetResp { boxes: out }, any))
    }

    /// POST `/mbx/v1/get`: reads one or several mailboxes; with `wait`, holds the answer until a blob arrives or the
    /// wait ends.
    pub async fn get(&self, ip: IpAddr, body: &[u8]) -> Result<GetResp> {
        let req: wire::GetReq = wire::decode(body)?;
        if req.v != wire::VERSION {
            return Err(Error::bad(format!("unsupported version {}", req.v)));
        }
        if req.boxes.is_empty() || req.boxes.len() as u64 > self.limits.get_boxes {
            return Err(Error::bad("boxes: 1 to get_boxes mailboxes"));
        }
        let boxes = req
            .boxes
            .iter()
            .map(|b| {
                Ok((
                    pow::read_id(&wire::bytes32(&b.rcap, "rcap")?),
                    b.after.unwrap_or(0),
                ))
            })
            .collect::<Result<Vec<_>>>()?;
        let quiet = req.quiet == Some(true);
        let max = req
            .max
            .unwrap_or(self.limits.get_max)
            .clamp(1, self.limits.get_max);
        let wait = req.wait.unwrap_or(0).min(self.limits.wait_max);
        self.rate(|r| &mut r.get_prefix, &prefix(ip), "get per prefix")?;
        let _slot = if wait > 0 {
            Some(self.poll_slot(ip)?)
        } else {
            None
        };
        // The mailboxes take quiet frames while this poll is open, and a moment after (MAILBOX §4.11)
        let rids: Vec<[u8; 32]> = boxes.iter().map(|(rid, _)| *rid).collect();
        let _listening = quiet.then(|| {
            lock(&self.quiet).listen(&rids, self.now());
            Listening {
                hub: &self.quiet,
                rids: rids.clone(),
                clock: self.clock.as_ref(),
            }
        });
        let deadline = tokio::time::Instant::now() + Duration::from_secs(wait);
        loop {
            // Register for the next arrival before reading, so a blob stored between the read and the wait is not
            // missed.
            let arrived = self.arrivals.notified();
            tokio::pin!(arrived);
            arrived.as_mut().enable();
            let (mut resp, any) = self.read_all(&boxes, max)?;
            let heard = quiet && self.take_quiet(&rids, &mut resp);
            if any || heard || wait == 0 || tokio::time::Instant::now() >= deadline {
                return Ok(resp);
            }
            if tokio::time::timeout_at(deadline, arrived).await.is_err() {
                let (mut resp, _) = self.read_all(&boxes, max)?;
                if quiet {
                    self.take_quiet(&rids, &mut resp);
                }
                return Ok(resp);
            }
        }
    }

    /// Puts the quiet frames held for these mailboxes into a `get` answer; whether there were any.
    fn take_quiet(&self, rids: &[[u8; 32]], resp: &mut GetResp) -> bool {
        let now = self.now();
        let mut hub = lock(&self.quiet);
        let mut any = false;
        for b in &mut resp.boxes {
            if let BoxResp::Items { i, quiet, .. } = b
                && let Some(rid) = rids.get(*i as usize)
            {
                *quiet = hub.take(rid, now).into_iter().map(ByteBuf::from).collect();
                any |= !quiet.is_empty();
            }
        }
        any
    }

    fn poll_slot(&self, ip: IpAddr) -> Result<PollSlot<'_>> {
        let prefix = crate::limits::prefix(ip);
        let mut polls = lock(&self.polls);
        let n = polls.entry(prefix.clone()).or_insert(0);
        if *n >= self.limits.polls_per_prefix {
            return Err(Error::rate_limited("concurrent long polls", 1));
        }
        *n += 1;
        Ok(PollSlot {
            polls: &self.polls,
            prefix,
        })
    }

    /// POST `/mbx/v1/ack`.
    pub fn ack(&self, body: &[u8]) -> Result<OkResp> {
        let req: wire::AckReq = wire::decode(body)?;
        let rcap = wire::rcap_of(req.v, &req.rcap)?;
        let today = day(self.now());
        lock(&self.store).ack(&pow::read_id(&rcap), req.through, today)?;
        Ok(OkResp { ok: true })
    }

    /// POST `/mbx/v1/delete`.
    pub fn delete(&self, body: &[u8]) -> Result<OkResp> {
        let req: wire::DeleteReq = wire::decode(body)?;
        let rcap = wire::rcap_of(req.v, &req.rcap)?;
        let today = day(self.now());
        lock(&self.store).delete(&pow::read_id(&rcap), today)?;
        Ok(OkResp { ok: true })
    }

    /// POST `/mbx/v1/push`.
    pub fn push(&self, body: &[u8]) -> Result<OkResp> {
        let req: wire::PushReq = wire::decode(body)?;
        let rcap = wire::rcap_of(req.v, &req.rcap)?;
        if let Some(t) = &req.target {
            t.check()?;
        }
        lock(&self.store).set_push(&pow::read_id(&rcap), req.target.as_ref())?;
        Ok(OkResp { ok: true })
    }

    /// Deletes expired blobs and idle mailboxes, and forgets ended rate-limit windows; returns (blobs, mailboxes)
    /// removed.
    pub fn gc(&self) -> Result<(u64, u64)> {
        let now = self.now();
        {
            let mut rates = lock(&self.rates);
            rates.create_min.sweep(now);
            rates.create_day.sweep(now);
            rates.put_box.sweep(now);
            rates.put_prefix.sweep(now);
            rates.get_prefix.sweep(now);
            rates.inbox_prefix.sweep(now);
            rates.quiet_box.sweep(now);
        }
        lock(&self.quiet).sweep(now);
        if let Some(w) = self.waker.get() {
            w.gc();
        }
        lock(&self.store).gc(day(now), self.limits.idle_days)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::limits::ManualClock;

    #[test]
    fn the_sweep_forgets_every_ended_window_the_inbox_writes_included() {
        let clock = ManualClock::new(1_800_000_000);
        let mbx = Mailbox::new(
            Store::open(None).expect("store"),
            PowState::new([1u8; 32], pow::MIN_BITS),
            Limits::default(),
            Arc::new(clock.clone()),
            Announce::default(),
        );
        let ip: IpAddr = "203.0.113.7".parse().expect("ip");
        mbx.rate(|r| &mut r.inbox_prefix, &prefix(ip), "inbox")
            .expect("first write");
        mbx.rate(|r| &mut r.put_prefix, &prefix(ip), "put")
            .expect("first put");
        clock.advance(61);
        mbx.gc().expect("gc");
        let rates = lock(&mbx.rates);
        assert_eq!(rates.put_prefix.keys(), 0);
        assert_eq!(rates.inbox_prefix.keys(), 0, "the inbox limiter is swept");
    }
}
