// SPDX-License-Identifier: AGPL-3.0-only
//! The `push` role (MAILBOX §6, stage M3; D-163, experimental): wakes a phone through Apple's push service, or an
//! Android phone without Google services through its UnifiedPush distributor (D-169, experimental), when a message
//! waits in one of its mailboxes, and carries nothing else.
//!
//! - **No token database.** A device registers its token once (`verify`: a push with a code proves the token is the
//!   caller's; `handles`: a batch of handles for that code) and gets handles: its push target sealed for this gateway
//!   alone ([`keys`]). A mailbox keeps one handle as its push target and hands it back to `wake`. A copy of the
//!   mailbox store gives handles only; this gateway's disk holds only its keys.
//! - **Each party sees little** (§6.1): a mailbox server sees an opaque handle, different for every mailbox; the
//!   gateway sees a token in passing and when it was woken, never a mailbox, a contact or a message; Apple sees that
//!   Antenna was woken, with a constant payload ([`apns::WAKE_BODY`]); a UnifiedPush distributor, a constant one byte
//!   ([`up::WAKE_PLAINTEXT`]) it cannot read (RFC 8291).
//! - **Wakes are counted in memory by a hash of the token**: at most one push per device every 2 s (more are merged
//!   into one that follows when the 2 s are over) and at most [`DAY_MAX`] a day (§6.4). Nothing about a device is
//!   written anywhere, logs included.
//!
//! - **A call rings with a VoIP push** (D-209, experimental): a device may seal its PushKit VoIP token into its handles
//!   beside its alert token; a mailbox `put` that says `call` then wakes it with `apns-push-type: voip` to the topic
//!   `<app>.voip` ([`apns::CALL_BODY`], as constant as the wake's), so iOS hands it to the app, which rings CallKit at
//!   once. A handle without a VoIP token, or a `call` from a mailbox whose device chose not to ring for that contact,
//!   is the usual wake. Its merging and daily limit are counted apart from the alert wakes, so a message never delays
//!   a call.
//! - **A VoIP token is sealed on the device's word** (red team RT-SRV-2): only the alert token is proven by its code,
//!   because a VoIP push must ring CallKit on the phone (iOS 13+) and so cannot carry one. Whoever learns another
//!   phone's VoIP token can seal it beside their own proven alert token. So the VoIP pushes are counted per pair of
//!   VoIP token and alert token, at most [`VOIP_DAY_MAX`] a day, and per VoIP token across all its pairs, at most
//!   [`VOIP_TOTAL_DAY_MAX`] (a reinstall gives a stranger another alert token, and with it another pair). Over either, a
//!   call is the usual wake of the alert token: a stranger can make the phone's own calls arrive as plain wakes for the
//!   rest of the day, the behaviour before D-209, but cannot ring it more than that.
//!
//! APNs and UnifiedPush are served, never FCM (the owner's rule: no Google or Meta services in the product). UnifiedPush
//! is off unless the operator turns it on ([`Options::up`]): it makes the gateway post to URLs devices name.

pub mod apns;
pub mod keys;
pub mod up;
pub mod wire;

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use serde_bytes::ByteBuf;

use crate::error::{Error, Result, code};
use crate::limits::{Clock, RateLimiter, day, prefix};
use crate::pow::{PowState, Refusal, sha256};
use crate::wire::{InfoPow, OkResp};
use keys::{HANDLE_DAYS, Keys};
use wire::{APNS, APNS_SANDBOX, Device, HandlesResp, PushInfo, Target, UP, VERSION};

/// At most one push per device in this time; more are merged (§6.4).
pub const COLLAPSE: Duration = Duration::from_secs(2);
/// At most this many pushes per device per day (§6.4).
pub const DAY_MAX: u64 = 2000;
/// At most this many VoIP pushes a day for one pair of VoIP token and alert token (RT-SRV-2); over it, a call is the
/// usual wake. One ring is one push (both mailbox copies merge within [`COLLAPSE`]), so a phone rings for this many
/// calls a day from the handles it sealed itself, whatever others sealed beside their own tokens.
pub const VOIP_DAY_MAX: u64 = 50;
/// At most this many VoIP pushes a day to one VoIP token, whatever alert tokens it was sealed beside (RT-SRV-2).
pub const VOIP_TOTAL_DAY_MAX: u64 = 200;

/// How the role is set up.
#[derive(Debug, Clone)]
pub struct Options {
    /// Apple's push service; `None` serves neither `apns` nor `apns-sandbox`.
    pub apns: Option<apns::Options>,
    /// UnifiedPush (`up`, D-169); `None` does not serve it. Without either, the role answers `info` and refuses the
    /// rest.
    pub up: Option<up::Options>,
    /// The apps it wakes, by bundle id (the APNs topic) or Android package; others are refused.
    pub apps: Vec<String>,
}

/// What a push is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Push {
    /// A wake for messages waiting (§6.4).
    Wake,
    /// The verification push with its code (§6.3).
    Code([u8; 16]),
    /// A call rings (D-209): a VoIP push to the device's PushKit token.
    Call,
}

/// The answer to a wake.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Woken {
    /// Sent, or merged into a push that is sent within 2 s.
    Ok,
    /// The target is no longer valid (Apple's 410, a token of the other environment, a UnifiedPush endpoint the
    /// distributor answers 404 or 410 for, an expired handle): the mailbox removes it (§6.3).
    Gone,
    /// Over the device's daily limit, the push service asks to slow down, or too many posts to the device are in
    /// flight.
    RateLimited,
    /// Not a handle of this gateway (forged, damaged, another gateway's, or its key was dropped).
    Unknown,
    /// The push service could not be reached or refused for another reason.
    Failed,
}

struct DeviceRate {
    /// The last push sent.
    last: Option<Instant>,
    /// A merged push waits for the 2 s to end.
    pending: bool,
    /// The day of `count`.
    day: u64,
    count: u64,
}

struct Rates {
    verify: RateLimiter,
    handles: RateLimiter,
    wake: RateLimiter,
}

/// The gateway.
pub struct Gateway {
    keys: Mutex<Keys>,
    apns: Option<apns::Apns>,
    up: Option<up::UnifiedPush>,
    apps: Vec<String>,
    pow: Mutex<PowState>,
    rates: Mutex<Rates>,
    devices: Mutex<HashMap<[u8; 32], DeviceRate>>,
    clock: Arc<dyn Clock>,
}

/// Whether a push may go now.
enum Admit {
    /// Merged into the push that already waits for the 2 s to end.
    Merged,
    /// Over the daily limit.
    Over,
    /// Send now (counted).
    Now,
    /// Send when this time is over (counted then).
    Later(Duration),
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The key the gateway counts a device's wakes by: a hash of its platform and token, never the token (§6.3).
fn device_key(p: &str, t: &str) -> [u8; 32] {
    let lp = |s: &str| u32::try_from(s.len()).unwrap_or(u32::MAX).to_be_bytes();
    sha256(&[
        b"x/push/v1/device",
        &lp(p),
        p.as_bytes(),
        &lp(t),
        t.as_bytes(),
    ])
}

/// The key VoIP pushes are counted by (RT-SRV-2): a hash of the platform, the VoIP token and the alert token sealed
/// beside it, never a token.
fn voip_key(p: &str, voip: &str, alert: &str) -> [u8; 32] {
    let lp = |s: &str| u32::try_from(s.len()).unwrap_or(u32::MAX).to_be_bytes();
    sha256(&[
        b"x/push/v1/voip",
        &lp(p),
        p.as_bytes(),
        &lp(voip),
        voip.as_bytes(),
        &lp(alert),
        alert.as_bytes(),
    ])
}

/// The count of `key` today.
fn rate(devices: &mut HashMap<[u8; 32], DeviceRate>, key: [u8; 32], today: u64) -> &mut DeviceRate {
    let d = devices.entry(key).or_insert(DeviceRate {
        last: None,
        pending: false,
        day: today,
        count: 0,
    });
    if d.day != today {
        d.day = today;
        d.count = 0;
    }
    d
}

/// Counts a push for the device `key` (at most one every [`COLLAPSE`], at most `max` a day).
fn admit(
    devices: &mut HashMap<[u8; 32], DeviceRate>,
    key: [u8; 32],
    today: u64,
    max: u64,
) -> Admit {
    let now = Instant::now();
    let d = rate(devices, key, today);
    if d.pending {
        return Admit::Merged;
    }
    if d.count >= max {
        return Admit::Over;
    }
    match d.last.map(|l| now.saturating_duration_since(l)) {
        Some(since) if since < COLLAPSE => {
            d.pending = true;
            Admit::Later(COLLAPSE.saturating_sub(since))
        }
        _ => {
            d.last = Some(now);
            d.count += 1;
            Admit::Now
        }
    }
}

impl Gateway {
    /// The gateway with its keys at `keys_file` (or in memory) and the proof-of-work key `pow_key`.
    pub fn new(
        opts: &Options,
        keys_file: Option<&std::path::Path>,
        pow_key: [u8; 32],
        pow_bits: u32,
        clock: Arc<dyn Clock>,
    ) -> Result<Self> {
        let apns = opts.apns.as_ref().map(apns::Apns::new).transpose()?;
        let up = opts.up.as_ref().map(up::UnifiedPush::new).transpose()?;
        for app in &opts.apps {
            wire::check_app(app)?;
        }
        let today = day(clock.now_s());
        Ok(Self {
            keys: Mutex::new(Keys::load(keys_file, today)?),
            apns,
            up,
            apps: opts.apps.clone(),
            pow: Mutex::new(PowState::new(pow_key, pow_bits)),
            rates: Mutex::new(Rates {
                verify: RateLimiter::new(10, 60),
                handles: RateLimiter::new(30, 60),
                wake: RateLimiter::new(1200, 60),
            }),
            devices: Mutex::new(HashMap::new()),
            clock,
        })
    }

    fn platforms(&self) -> Vec<String> {
        let mut out = Vec::new();
        if self.apns.is_some() {
            out.extend([APNS.into(), APNS_SANDBOX.into()]);
        }
        if self.up.is_some() {
            out.push(UP.into());
        }
        out
    }

    /// The device can be woken here: a platform and an app this gateway serves, and for UnifiedPush an endpoint it
    /// may post to (https on port 443 to a name or a public address, D-169).
    fn served(&self, dev: &Device) -> Result<()> {
        if !self.platforms().contains(&dev.p) {
            return Err(Error::bad("p: this gateway does not serve the platform"));
        }
        if !self.apps.contains(&dev.app) {
            return Err(Error::bad("app: this gateway does not serve the app"));
        }
        if dev.p == UP && !self.up.as_ref().is_some_and(|u| u.allowed(&dev.t)) {
            return Err(Error::bad(
                "t: the endpoint must be https:// on port 443 to a public address",
            ));
        }
        Ok(())
    }

    fn rate(
        &self,
        pick: impl FnOnce(&mut Rates) -> &mut RateLimiter,
        ip: IpAddr,
        what: &str,
    ) -> Result<()> {
        let now = self.clock.now_s();
        let mut rates = lock(&self.rates);
        pick(&mut rates)
            .hit(&prefix(ip), now)
            .map_err(|secs| Error::rate_limited(what, secs))
    }

    /// GET `/push/v1/info`.
    pub fn info(&self) -> PushInfo {
        let now = self.clock.now_s();
        let (challenge, valid_s, bits) = {
            let pow = lock(&self.pow);
            let (c, v) = pow.current(now);
            (c, v, pow.bits())
        };
        PushInfo {
            v: vec![VERSION],
            platforms: self.platforms(),
            apps: self.apps.clone(),
            pow: InfoPow {
                bits,
                challenge: ByteBuf::from(challenge.to_vec()),
                valid_s,
            },
            voip: self.apns.is_some(),
        }
    }

    /// POST `/push/v1/verify`: a push with today's code to the token, so only its device can ask for handles (§6.3).
    /// The proof of work keeps a stranger from making the gateway push to tokens in bulk.
    pub async fn verify(&self, ip: IpAddr, body: &[u8]) -> Result<OkResp> {
        let req: wire::VerifyReq = crate::wire::decode(body)?;
        let dev = crate::wire::decode::<wire::VerifyBody>(&req.req)?.check()?;
        self.served(&dev)?;
        let proof = req
            .pow
            .ok_or_else(|| Error::new(code::POW_REQUIRED, "verify needs a proof of work"))?;
        let challenge = crate::wire::bytes32(&proof.challenge, "challenge")?;
        let now = self.clock.now_s();
        let checked = lock(&self.pow).check(now, &challenge, &req.req, proof.nonce);
        checked.map_err(|r| {
            Error::new(
                code::POW_INVALID,
                match r {
                    Refusal::Stale => "stale challenge",
                    Refusal::Weak => "too few zero bits",
                    Refusal::Replayed => "proof already used",
                },
            )
        })?;
        self.rate(|r| &mut r.verify, ip, "verify per prefix")?;
        // A name that resolves to an address on the gateway's own networks is refused before anything is posted; the
        // post vets it again at connection time (D-169)
        if let (UP, Some(up)) = (dev.p.as_str(), &self.up)
            && !up.vet(&dev.t).await
        {
            return Err(Error::bad("t: the endpoint's host is not a public address"));
        }
        let code = lock(&self.keys).code(&dev.p, &dev.t, day(now));
        match self.send(&dev, Push::Code(code)).await {
            Woken::Ok => Ok(OkResp { ok: true }),
            Woken::Gone => Err(Error::new(code::GONE, "the push service refused the token")),
            Woken::RateLimited => Err(Error::rate_limited("the push service", 60)),
            Woken::Unknown | Woken::Failed => {
                Err(Error::new(code::PUSH_FAILED, "the push service failed"))
            }
        }
    }

    /// POST `/push/v1/handles`: `count` handles for a device whose code is valid (today's or yesterday's).
    pub fn handles(&self, ip: IpAddr, body: &[u8]) -> Result<HandlesResp> {
        let req: wire::HandlesReq = crate::wire::decode(body)?;
        let wire::Handles {
            dev,
            code,
            count,
            voip,
        } = req.check()?;
        self.served(&dev)?;
        self.rate(|r| &mut r.handles, ip, "handles per prefix")?;
        let today = day(self.clock.now_s());
        let keys = lock(&self.keys);
        if !keys.code_valid(&dev.p, &dev.t, &code, today) {
            return Err(Error::new(code::FORBIDDEN, "wrong or expired code"));
        }
        let exp = today.saturating_add(HANDLE_DAYS);
        let target = Target {
            p: dev.p,
            t: dev.t,
            k: dev.k,
            app: dev.app,
            exp,
            v: voip,
        };
        let handles = (0..count)
            .map(|_| keys.seal(&target).map(ByteBuf::from))
            .collect::<Result<Vec<_>>>()?;
        Ok(HandlesResp { handles, exp })
    }

    /// POST `/push/v1/wake`, from a mailbox server that keeps the handle.
    pub async fn wake_http(self: &Arc<Self>, ip: IpAddr, body: &[u8]) -> Result<OkResp> {
        let req: wire::WakeReq = crate::wire::decode(body)?;
        req.check()?;
        self.rate(|r| &mut r.wake, ip, "wake per prefix")?;
        match self.wake(&req.handle, req.call).await {
            Woken::Ok => Ok(OkResp { ok: true }),
            Woken::Gone => Err(Error::new(code::GONE, "the push target is gone")),
            Woken::RateLimited => Err(Error::rate_limited("wakes of this device", 60)),
            Woken::Unknown => Err(Error::unknown()),
            Woken::Failed => Err(Error::new(code::PUSH_FAILED, "the push service failed")),
        }
    }

    /// Wakes the device of `handle`: the same call whether a mailbox on this server asks in process or one elsewhere
    /// over `/push/v1/wake`. A `call` rings it with a VoIP push when the handle carries a VoIP token (D-209), and wakes
    /// it as usual otherwise, or when that VoIP token and alert token are over [`VOIP_DAY_MAX`] today (RT-SRV-2).
    pub async fn wake(self: &Arc<Self>, handle: &[u8], call: bool) -> Woken {
        let today = day(self.clock.now_s());
        let Some(target) = lock(&self.keys).open(handle) else {
            return Woken::Unknown;
        };
        if target.exp < today {
            return Woken::Gone;
        }
        let alert = Device {
            p: target.p,
            t: target.t,
            k: target.k,
            app: target.app,
        };
        if self.served(&alert).is_err() {
            return Woken::Unknown;
        }
        // A call to a device that sealed its VoIP token: the push goes to that token, counted on its own, so wakes for
        // messages never hold a call back (and a call never uses up the messages' 2 s)
        if let Some(v) = &target.v
            && call
            && matches!(alert.p.as_str(), APNS | APNS_SANDBOX)
        {
            let key = voip_key(&alert.p, v, &alert.t);
            let total = device_key(&format!("{}+voip", alert.p), v);
            let admit = {
                let mut devices = lock(&self.devices);
                let t = rate(&mut devices, total, today);
                if t.count >= VOIP_TOTAL_DAY_MAX {
                    Admit::Over
                } else {
                    let admit = admit(&mut devices, key, today, VOIP_DAY_MAX);
                    if matches!(admit, Admit::Now | Admit::Later(_)) {
                        rate(&mut devices, total, today).count += 1;
                    }
                    admit
                }
            };
            match admit {
                // Over the pair's limit: the usual wake of the alert token below
                Admit::Over => {}
                admit => {
                    let dev = Device {
                        p: alert.p.clone(),
                        t: v.clone(),
                        k: None,
                        app: alert.app.clone(),
                    };
                    return self.push(admit, key, dev, Push::Call).await;
                }
            }
        }
        let key = device_key(&alert.p, &alert.t);
        let admit = admit(&mut lock(&self.devices), key, today, DAY_MAX);
        self.push(admit, key, alert, Push::Wake).await
    }

    /// Sends `push` to `dev` as [`admit`] allowed.
    async fn push(self: &Arc<Self>, admit: Admit, key: [u8; 32], dev: Device, push: Push) -> Woken {
        match admit {
            Admit::Merged => Woken::Ok,
            Admit::Over => Woken::RateLimited,
            Admit::Now => self.send(&dev, push).await,
            Admit::Later(wait) => {
                let me = self.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(wait).await;
                    {
                        let mut devices = lock(&me.devices);
                        if let Some(d) = devices.get_mut(&key) {
                            d.pending = false;
                            d.last = Some(Instant::now());
                            d.count += 1;
                        }
                    }
                    // A token that went in between is found by the next wake
                    let _ = me.send(&dev, push).await;
                });
                Woken::Ok
            }
        }
    }

    async fn send(&self, dev: &Device, push: Push) -> Woken {
        if dev.p == UP {
            return self.send_up(dev, push).await;
        }
        let Some(apns) = &self.apns else {
            return Woken::Unknown;
        };
        let sandbox = dev.p == APNS_SANDBOX;
        match apns.send(sandbox, &dev.app, &dev.t, push).await {
            apns::Sent::Ok => Woken::Ok,
            apns::Sent::Gone => Woken::Gone,
            apns::Sent::TooMany => Woken::RateLimited,
            apns::Sent::Failed(why) => {
                // Apple's status and reason only: never the token (D-160)
                tracing::warn!("push: apns: {why}");
                Woken::Failed
            }
        }
    }

    async fn send_up(&self, dev: &Device, push: Push) -> Woken {
        let (Some(up), Some(k)) = (&self.up, &dev.k) else {
            return Woken::Unknown;
        };
        match up.send(device_key(&dev.p, &dev.t), &dev.t, k, push).await {
            up::Posted::Ok => Woken::Ok,
            up::Posted::Gone => Woken::Gone,
            up::Posted::TooMany => Woken::RateLimited,
            up::Posted::NotPublic => {
                // A fixed word: never the endpoint or its address
                tracing::warn!("push: unifiedpush: not a public address");
                Woken::Failed
            }
            up::Posted::Failed(why) => {
                // The push server's status or a fixed word only: never the endpoint (D-169)
                tracing::warn!("push: unifiedpush: {why}");
                Woken::Failed
            }
        }
    }

    /// Rotates the sealing keys for today and forgets the counts of past days.
    pub fn gc(&self) -> Result<()> {
        let now = self.clock.now_s();
        let today = day(now);
        lock(&self.keys).rotate_and_save(today)?;
        {
            let mut rates = lock(&self.rates);
            rates.verify.sweep(now);
            rates.handles.sweep(now);
            rates.wake.sweep(now);
        }
        let instant = Instant::now();
        lock(&self.devices).retain(|_, d| {
            d.pending
                || d.day == today
                || d.last
                    .is_some_and(|l| instant.saturating_duration_since(l) < COLLAPSE)
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::limits::ManualClock;
    use aws_lc_rs::rand::SystemRandom;
    use aws_lc_rs::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};

    /// A gateway whose pushes go to the discard port: a push that is sent fails, a push that is refused is never sent.
    fn discard_gateway(dir: &std::path::Path, clock: &ManualClock) -> Arc<Gateway> {
        let doc =
            EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &SystemRandom::new())
                .unwrap();
        let path = dir.join("AuthKey.p8");
        let pem = format!(
            "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
            data_encoding::BASE64.encode(doc.as_ref())
        );
        std::fs::write(&path, pem).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let mut apns = apns::Options::apple(path, "ABCDE12345".into(), "TEAM123456".into());
        apns.production = "http://127.0.0.1:9".into();
        apns.sandbox = apns.production.clone();
        let opts = Options {
            apns: Some(apns),
            up: None,
            apps: vec!["com.example.app".into()],
        };
        Arc::new(Gateway::new(&opts, None, [1; 32], 18, Arc::new(clock.clone())).unwrap())
    }

    #[tokio::test]
    async fn a_device_is_woken_at_most_day_max_times_a_day() {
        let dir = tempfile::tempdir().unwrap();
        let clock = ManualClock::new(1_800_000_000);
        let gw = discard_gateway(dir.path(), &clock);
        let today = day(clock.now_s());
        let t = "ab".repeat(32);
        let handle = lock(&gw.keys)
            .seal(&Target {
                p: APNS.into(),
                t: t.clone(),
                k: None,
                app: "com.example.app".into(),
                exp: today + 60,
                v: None,
            })
            .unwrap();
        lock(&gw.devices).insert(
            device_key(APNS, &t),
            DeviceRate {
                last: None,
                pending: false,
                day: today,
                count: DAY_MAX,
            },
        );
        assert_eq!(gw.wake(&handle, false).await, Woken::RateLimited);
        // The next day it counts afresh
        clock.advance(86_400);
        assert_eq!(gw.wake(&handle, false).await, Woken::Failed);
        assert_eq!(
            lock(&gw.devices)
                .get(&device_key(APNS, &t))
                .map(|d| d.count),
            Some(1)
        );
    }

    /// RT-SRV-2: a VoIP token is sealed on the device's word, so a stranger who learned it can seal it beside their own
    /// proven alert token. Their handles ring that phone at most `VOIP_DAY_MAX` times a day, then only wake their own
    /// alert token; the phone's own handles still ring.
    #[tokio::test]
    async fn a_voip_token_sealed_beside_a_strangers_alert_token_rings_at_most_voip_day_max() {
        let dir = tempfile::tempdir().unwrap();
        let clock = ManualClock::new(1_800_000_000);
        let gw = discard_gateway(dir.path(), &clock);
        let today = day(clock.now_s());
        let (own, stranger, voip) = ("ab".repeat(32), "11".repeat(32), "ee".repeat(32));
        let seal = |t: &str| {
            lock(&gw.keys)
                .seal(&Target {
                    p: APNS.into(),
                    t: t.into(),
                    k: None,
                    app: "com.example.app".into(),
                    exp: today + 60,
                    v: Some(voip.clone()),
                })
                .unwrap()
        };
        let (mine, theirs) = (seal(&own), seal(&stranger));
        lock(&gw.devices).insert(
            voip_key(APNS, &voip, &stranger),
            DeviceRate {
                last: None,
                pending: false,
                day: today,
                count: VOIP_DAY_MAX,
            },
        );
        let count = |k: &[u8; 32]| lock(&gw.devices).get(k).map(|d| d.count);
        // The stranger's next call is the usual wake of the stranger's own alert token, not a ring
        assert_eq!(gw.wake(&theirs, true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &stranger)), Some(VOIP_DAY_MAX));
        assert_eq!(count(&device_key(APNS, &stranger)), Some(1));
        // The phone's own handle still rings it: counted apart, with no wake of its alert token
        assert_eq!(gw.wake(&mine, true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &own)), Some(1));
        assert_eq!(count(&device_key(APNS, &own)), None);
        // The next day the stranger's handles ring again, counted afresh
        clock.advance(86_400);
        assert_eq!(gw.wake(&theirs, true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &stranger)), Some(1));
    }

    /// RT-SRV-2: a reinstall gives a stranger another proven alert token, and so another pair; the VoIP token's total
    /// across all pairs is capped too. Over it, every handle's call is the plain wake of its own alert token.
    #[tokio::test]
    async fn two_strangers_alert_tokens_ring_one_voip_token_at_most_voip_total_day_max() {
        let dir = tempfile::tempdir().unwrap();
        let clock = ManualClock::new(1_800_000_000);
        let gw = discard_gateway(dir.path(), &clock);
        let today = day(clock.now_s());
        let voip = "ee".repeat(32);
        let (own, first, second) = ("ab".repeat(32), "11".repeat(32), "22".repeat(32));
        let seal = |t: &str| {
            lock(&gw.keys)
                .seal(&Target {
                    p: APNS.into(),
                    t: t.into(),
                    k: None,
                    app: "com.example.app".into(),
                    exp: today + 60,
                    v: Some(voip.clone()),
                })
                .unwrap()
        };
        let total = device_key(&format!("{APNS}+voip"), &voip);
        lock(&gw.devices).insert(
            total,
            DeviceRate {
                last: None,
                pending: false,
                day: today,
                count: VOIP_TOTAL_DAY_MAX - 1,
            },
        );
        let count = |k: &[u8; 32]| lock(&gw.devices).get(k).map(|d| d.count);
        // The first stranger's handle takes the last ring of the day
        assert_eq!(gw.wake(&seal(&first), true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &first)), Some(1));
        assert_eq!(count(&total), Some(VOIP_TOTAL_DAY_MAX));
        // The second stranger's pair is fresh, but the VoIP token is over its total: a plain wake of their own token
        assert_eq!(gw.wake(&seal(&second), true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &second)), None);
        assert_eq!(count(&device_key(APNS, &second)), Some(1));
        // And so is the phone's own call today (the residual: a plain wake, as before D-209)
        let mine = seal(&own);
        assert_eq!(gw.wake(&mine, true).await, Woken::Failed);
        assert_eq!(count(&device_key(APNS, &own)), Some(1));
        assert_eq!(count(&total), Some(VOIP_TOTAL_DAY_MAX));
        // The next day the phone's own call rings again
        clock.advance(86_400);
        assert_eq!(gw.wake(&mine, true).await, Woken::Failed);
        assert_eq!(count(&voip_key(APNS, &voip, &own)), Some(1));
        assert_eq!(count(&total), Some(1));
    }

    #[test]
    fn voip_pushes_are_counted_by_a_hash_of_both_tokens_never_by_a_token() {
        let (a, v) = ("ab".repeat(32), "ee".repeat(32));
        let k = voip_key(APNS, &v, &a);
        assert_ne!(voip_key(APNS, &v, &"11".repeat(32)), k);
        assert_ne!(voip_key(APNS_SANDBOX, &v, &a), k);
        let hex = data_encoding::HEXLOWER.encode(&k);
        assert!(!hex.contains(&a) && !hex.contains(&v));
    }

    #[test]
    fn devices_are_counted_by_a_hash_never_by_the_token() {
        let t = "ab".repeat(32);
        let k = device_key(APNS, &t);
        assert_ne!(device_key(APNS_SANDBOX, &t), k);
        assert!(!data_encoding::HEXLOWER.encode(&k).contains(&t));
    }
}
