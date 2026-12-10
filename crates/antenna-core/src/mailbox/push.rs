// SPDX-License-Identifier: AGPL-3.0-only
//! Wakes through a push gateway (`docs/MAILBOX.md` §6, stage M3; experimental, D-163): the device's side.
//!
//! The app hands the core its push token (`push_register`); the core asks the gateway for a push with a code to that
//! token (`verify`), the app hands the code back when the push arrives (`push_code`), and the core takes handles with
//! it and puts one on each of its mailboxes as the push target (`/mbx/v1/push`). Each mailbox gets its own handle, so
//! the mailbox servers cannot tell two mailboxes of one device apart by their targets. Spare handles wait in the
//! settings for the mailboxes of the next epochs; when they run out and the code has expired, the core asks for a new
//! code. A target is refreshed two weeks before its handle expires, and every target is replaced when the token
//! changes.
//!
//! An Android phone without Google services registers its UnifiedPush endpoint the same way (platform `up`, D-169,
//! experimental): the token is the endpoint URL its distributor gave the app, and the app's Web Push keys go with it
//! to the gateway, which encrypts every push for them (RFC 8291) and seals them into the handles.
//!
//! An iPhone also hands its PushKit VoIP token (D-209, experimental): the gateway seals it into handles beside the
//! APNs token, and the core puts such a handle only on the mailboxes of contacts whose call would ring here (not
//! blocked, not limited, trust level 2 and above, as `calls::ring::decide`): a call from them is a VoIP push and rings
//! CallKit at once; a call from anyone else wakes the phone as a message does, and the notification extension shows
//! the missed call. iOS requires every VoIP push to be reported as a call, so a contact who could never ring must
//! never cause one. When the contact's level or trust changes, the mailbox's target is replaced at the next pass.
//!
//! The token, the keys, the code and the handles are kept only in the node's encrypted database and are never logged.
//! A mailbox on a server that cannot wake through this gateway (its `info` does not list it) gets no target.

use std::{
    collections::HashMap,
    sync::{Arc, PoisonError},
};

use antenna_proto::control::{PushKeys, PushStatus};
use data_encoding::{BASE64URL_NOPAD, HEXLOWER};
use serde::{Deserialize, Serialize};

use super::{client, db};
use crate::{
    error::{Error, Result},
    node::Session,
    now_ms,
};

/// The settings' key in the node's `meta` table.
pub const META_KEY: &str = "push";
/// A target is replaced this many days before its handle expires.
const REFRESH_DAYS: u64 = 14;
/// Handles asked for beyond what the mailboxes need now, for the next epochs' mailboxes.
const SPARE: u64 = 8;
/// The most handles one call asks for (MAILBOX §6.3).
const HANDLES_MAX: u64 = 64;
/// A new code is asked for at most this often while the last one has not come back.
const VERIFY_EVERY_MS: u64 = 6 * 3600 * 1000;
/// The platforms the core registers: Apple's production service and its sandbox (development builds), and UnifiedPush
/// (D-169).
pub const PLATFORMS: [&str; 3] = ["apns", "apns-sandbox", UP];
/// UnifiedPush: the token is the endpoint URL, and the app's Web Push keys are required.
const UP: &str = "up";
/// The longest endpoint URL (MAILBOX §6.3).
const ENDPOINT_MAX: usize = 512;

fn today() -> u64 {
    now_ms() / 86_400_000
}

/// The device's registration, in `meta` (inside the encrypted database).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct PushSettings {
    /// `apns`, `apns-sandbox` or `up`.
    pub platform: String,
    /// The device token, lower-case hex; for `up`, the endpoint URL.
    pub token: String,
    /// The app's Web Push keys (base64url without padding), for `up` only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keys: Option<PushKeys>,
    /// The app's bundle id.
    pub app: String,
    /// The gateway in its text form (with the pins of a self-signed own server): where the core calls it.
    pub gateway: String,
    /// The code of the verification push, base64url, and the day it arrived (the gateway takes it that day and the
    /// next).
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub code_day: u64,
    /// When the last `verify` was sent (ms).
    #[serde(default)]
    pub verify_ms: u64,
    /// Spare handles (hex) and the day they expire after.
    #[serde(default)]
    pub pool: Vec<(String, u64)>,
    /// `verifying`, `on`, `failing`, `gone`.
    #[serde(default)]
    pub state: String,
    /// The PushKit VoIP token, lower-case hex (D-209); only for the APNs platforms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voip: Option<String>,
    /// Spare handles that carry the VoIP token too (hex) and the day they expire after.
    #[serde(default)]
    pub voip_pool: Vec<(String, u64)>,
    /// The gateway takes VoIP tokens (its `info` says `voip`); `None`: not asked since this registration.
    #[serde(default)]
    pub gateway_voip: Option<bool>,
    /// The last refusal while `failing` or `gone`.
    #[serde(default)]
    pub error: Option<String>,
}

/// What the app registers (`push_register`).
#[derive(Debug)]
pub(crate) struct PushDevice {
    /// `apns`, `apns-sandbox` or `up`.
    pub platform: String,
    /// The device token, or the UnifiedPush endpoint.
    pub token: String,
    /// The bundle id or package.
    pub app: String,
    /// The Web Push keys, for `up`.
    pub keys: Option<PushKeys>,
    /// The PushKit VoIP token (hex), APNs only (D-209).
    pub voip: Option<String>,
}

impl PushSettings {
    /// The Web Push keys as bytes, for the gateway: `None` for the platforms without them.
    fn web_push_keys(&self) -> Result<Option<(Vec<u8>, Vec<u8>)>> {
        let Some(k) = &self.keys else {
            return Ok(None);
        };
        let (_, p256dh) = parse_key("p256dh", &k.p256dh, 65)?;
        let (_, auth) = parse_key("auth", &k.auth, 16)?;
        Ok(Some((p256dh, auth)))
    }

    /// The gateway's URL as the mailbox servers know it: without the pins.
    fn gateway_url(&self) -> &str {
        client::base(&self.gateway)
    }

    fn code_valid(&self) -> Option<[u8; 16]> {
        if self.code_day.saturating_add(1) < today() {
            return None;
        }
        let c = BASE64URL_NOPAD
            .decode(self.code.as_deref()?.as_bytes())
            .ok()?;
        <[u8; 16]>::try_from(c.as_slice()).ok()
    }
}

/// The code as the push carried it: base64url, with or without padding, 16 bytes.
fn parse_code(code: &str) -> Result<String> {
    let c = code.trim().trim_end_matches('=');
    let bytes = BASE64URL_NOPAD
        .decode(c.as_bytes())
        .map_err(|_| Error::bad_request("code: base64url"))?;
    if bytes.len() != 16 {
        return Err(Error::bad_request("code: 16 bytes"));
    }
    Ok(BASE64URL_NOPAD.encode(&bytes))
}

/// One key as the app gave it: base64url, with or without padding, of exactly `len` bytes; returned without padding.
fn parse_key(what: &str, v: &str, len: usize) -> Result<(String, Vec<u8>)> {
    let bytes = BASE64URL_NOPAD
        .decode(v.trim().trim_end_matches('=').as_bytes())
        .ok()
        .filter(|b| b.len() == len)
        .ok_or_else(|| Error::bad_request(format!("keys.{what}: base64url of {len} bytes")))?;
    Ok((BASE64URL_NOPAD.encode(&bytes), bytes))
}

/// The Web Push keys of a UnifiedPush registration (required there, refused elsewhere), normalized: `p256dh` an
/// uncompressed P-256 point (65 bytes, `0x04` first; the gateway checks it is on the curve), `auth` 16 bytes.
fn check_keys(platform: &str, keys: Option<PushKeys>) -> Result<Option<PushKeys>> {
    match (platform, keys) {
        (UP, Some(k)) => {
            let (p256dh, point) = parse_key("p256dh", &k.p256dh, 65)?;
            if point.first() != Some(&0x04) {
                return Err(Error::bad_request(
                    "keys.p256dh: an uncompressed P-256 point",
                ));
            }
            let (auth, _) = parse_key("auth", &k.auth, 16)?;
            Ok(Some(PushKeys { p256dh, auth }))
        }
        (UP, None) => Err(Error::bad_request(
            "keys: UnifiedPush needs the app's p256dh and auth",
        )),
        (_, Some(_)) => Err(Error::bad_request("keys: only for platform up")),
        (_, None) => Ok(None),
    }
}

/// The token in the form the gateway takes: an APNs token in lower-case hex; a UnifiedPush endpoint as given.
fn normalized_token(platform: &str, token: &str) -> String {
    let t = token.trim();
    if platform == UP {
        t.to_owned()
    } else {
        t.to_ascii_lowercase()
    }
}

/// The VoIP token as the gateway takes it (D-209): APNs only, hex, lower-cased; an empty one is none.
fn check_voip(platform: &str, voip: Option<String>) -> Result<Option<String>> {
    let Some(v) = voip
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| !v.is_empty())
    else {
        return Ok(None);
    };
    if platform == UP {
        return Err(Error::bad_request("voip: only for apns and apns-sandbox"));
    }
    if v.len() > 200 || !v.len().is_multiple_of(2) || !v.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(Error::bad_request("voip: the PushKit token in hex"));
    }
    Ok(Some(v))
}

/// A call from this contact would ring here (PROTOCOL §26.9, `calls::ring::decide` for a fresh, live ring): its
/// mailboxes may wake the phone with a VoIP push (D-209). Blocked and limited contacts and trust level 1 never ring.
pub(crate) fn rings_here(level: antenna_proto::closeness::Closeness, trust: u8) -> bool {
    use antenna_proto::closeness::Closeness;
    trust >= 2 && !matches!(level, Closeness::Blocked | Closeness::Limited)
}

fn check_device(platform: &str, token: &str, app: &str, http_loopback: bool) -> Result<()> {
    if !PLATFORMS.contains(&platform) {
        return Err(Error::bad_request("platform: apns, apns-sandbox or up"));
    }
    if platform == UP {
        // The endpoint's shape; whether the gateway may post to it is the gateway's to decide (D-169)
        let scheme_ok =
            token.starts_with("https://") || (http_loopback && token.starts_with("http://"));
        if !scheme_ok || token.len() > ENDPOINT_MAX || !token.bytes().all(|c| c.is_ascii_graphic())
        {
            return Err(Error::bad_request(
                "token: the UnifiedPush endpoint, an https:// URL of at most 512 bytes",
            ));
        }
    } else if token.is_empty()
        || token.len() > 200
        || !token.len().is_multiple_of(2)
        || !token.chars().all(|c| c.is_ascii_hexdigit())
    {
        return Err(Error::bad_request("token: the device token in hex"));
    }
    if app.is_empty()
        || app.len() > 255
        || !app
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
    {
        return Err(Error::bad_request("app: the bundle id or package"));
    }
    Ok(())
}

impl Session {
    fn push_settings(&self) -> Option<PushSettings> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.meta_get(META_KEY)
            .ok()
            .flatten()
            .and_then(|s| serde_json::from_str(&s).ok())
    }

    fn push_save(&self, s: Option<&PushSettings>) -> Result<()> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        match s {
            Some(s) => db.meta_set(
                META_KEY,
                &serde_json::to_string(s).map_err(|e| Error::internal(e.to_string()))?,
            ),
            None => db.meta_delete(META_KEY),
        }
    }

    /// The device's registration for `mailbox_status` (never the token, the code or a handle).
    pub(crate) fn push_status(&self) -> Option<PushStatus> {
        let s = self.push_settings()?;
        let links: Vec<_> = self
            .running_links()
            .iter()
            .map(|r| r.shared.link_id)
            .collect();
        let boxes = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            // The request inbox and the answer mailboxes of requests sent wake the phone too (PROTOCOL §29.8)
            let mut links = links;
            links.extend(crate::contacts::inbox::extra_ids(db.conn()));
            db::push_boxes(db.conn(), &links).unwrap_or_default()
        };
        let day = today();
        let on = boxes
            .iter()
            .filter(|b| b.push_exp.is_some_and(|e| e >= day))
            .count();
        Some(PushStatus {
            platform: s.platform.clone(),
            gateway: s.gateway_url().to_string(),
            state: if s.state.is_empty() {
                "verifying".into()
            } else {
                s.state.clone()
            },
            boxes: on as u32,
            waiting: (boxes.len() - on) as u32,
            error: s.error.clone(),
        })
    }

    /// `push_register`: the app's token (and for `up` its Web Push keys); a new code is asked for when the token, the
    /// keys, the platform, the app or the gateway changed (the app calls this at every start: the same token changes
    /// nothing).
    pub(crate) async fn push_register(
        self: &Arc<Self>,
        device: PushDevice,
        gateway: Option<String>,
    ) -> Result<antenna_proto::control::MailboxReply> {
        let PushDevice {
            platform,
            token,
            app,
            keys,
            voip,
        } = device;
        let token = normalized_token(&platform, &token);
        check_device(&platform, &token, &app, self.mbx.cfg.http_loopback)?;
        let keys = check_keys(&platform, keys)?;
        let voip = check_voip(&platform, voip)?;
        let settings = self.mbx.settings();
        if !settings.enabled {
            return Err(Error::bad_request(
                "the mailbox is off: wakes come from its servers (mailbox_set first)",
            ));
        }
        let gateway = match gateway {
            Some(g) => {
                let g = if g.contains('#') || g.ends_with('/') {
                    g
                } else {
                    format!("{g}/")
                };
                if !client::url_allowed(&g, client::Origin::Own, self.mbx.cfg.http_loopback) {
                    return Err(Error::bad_request("gateway: https://host[:port]/"));
                }
                g
            }
            None => settings
                .servers
                .first()
                .cloned()
                .ok_or_else(|| Error::bad_request("no mailbox server to wake through"))?,
        };
        let old = self.push_settings();
        // The same registration changes nothing, unless the platform called the token gone: then it is tried again
        let same = old.as_ref().is_some_and(|o| {
            o.platform == platform
                && o.token == token
                && o.keys == keys
                && o.app == app
                && o.gateway == gateway
                && o.state != "gone"
        });
        if !same {
            let fresh = PushSettings {
                platform,
                token,
                keys,
                app,
                gateway,
                state: "verifying".into(),
                voip,
                ..PushSettings::default()
            };
            {
                // The old targets carry the old token: every mailbox gets a new one
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                db::clear_push_all(db.conn())?;
            }
            self.push_save(Some(&fresh))?;
            self.push_verify(fresh).await;
        } else if let Some(mut s) = old {
            // The same device; its VoIP token arrives on its own (PushKit) and may change: the mailboxes that carry the
            // old one get new targets, with no new code (the code proves the APNs token, D-209). The gateway is asked
            // again whether it takes VoIP tokens (it may have been updated since)
            if s.voip != voip {
                s.voip = voip;
                s.voip_pool.clear();
                let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                db::clear_push_voip(db.conn())?;
            }
            s.gateway_voip = None;
            self.push_save(Some(&s))?;
            self.push_maintain().await;
        }
        self.mailbox_status()
    }

    /// `push_code`: the code of the verification push; handles go on the mailboxes now.
    pub(crate) async fn push_code(
        self: &Arc<Self>,
        code: &str,
    ) -> Result<antenna_proto::control::MailboxReply> {
        let code = parse_code(code)?;
        let Some(mut s) = self.push_settings() else {
            return Err(Error::bad_request(
                "no push registration: push_register first",
            ));
        };
        s.code = Some(code);
        s.code_day = today();
        if s.state != "on" {
            s.state = "verifying".into();
        }
        s.error = None;
        self.push_save(Some(&s))?;
        self.push_maintain().await;
        self.mailbox_status()
    }

    /// `push_off`: every target removed (best effort on the servers), the registration forgotten.
    pub(crate) async fn push_off(&self) -> Result<antenna_proto::control::MailboxReply> {
        let links: Vec<_> = self
            .running_links()
            .iter()
            .map(|r| r.shared.link_id)
            .collect();
        let boxes = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::push_boxes(db.conn(), &links)?
        };
        if let Ok(client) = self.mbx.client() {
            for b in boxes.iter().filter(|b| b.push_exp.is_some()) {
                if let Err(e) = client.push_target(&b.url, &b.rcap, None).await {
                    tracing::debug!("push: remove a target: {}", e.code());
                }
            }
        }
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::clear_push_all(db.conn())?;
        }
        self.push_save(None)?;
        self.mailbox_status()
    }

    /// Asks the gateway for a push with a code to the device.
    async fn push_verify(&self, mut s: PushSettings) {
        s.verify_ms = now_ms();
        let r = match self.mbx.client() {
            Ok(client) => {
                let r: [u8; 16] = crate::crypto::random();
                match s.web_push_keys() {
                    Ok(k) => {
                        let body = client::VerifyBody {
                            v: 1,
                            p: &s.platform,
                            t: &s.token,
                            k: k.as_ref()
                                .map(|(p256dh, auth)| client::WebPushKeys { p256dh, auth }),
                            app: &s.app,
                            r: &r,
                        };
                        client.verify(&s.gateway, &body).await.map_err(|f| f.code())
                    }
                    Err(e) => Err(e.message),
                }
            }
            Err(e) => Err(e.message),
        };
        match r {
            Ok(()) => {
                if s.state != "on" {
                    s.state = "verifying".into();
                }
                s.error = None;
            }
            Err(code) => {
                tracing::info!("push: the gateway refused to verify the device: {code}");
                s.state = if code == "gone" {
                    "gone".into()
                } else {
                    "failing".into()
                };
                s.error = Some(code);
            }
        }
        if let Err(e) = self.push_save(Some(&s)) {
            tracing::debug!("push: {e}");
        }
    }

    /// Brings the mailboxes' push targets up to date: a handle on every mailbox whose server wakes through the gateway
    /// and has none (a new epoch), or one that expires within two weeks, or one whose VoIP token no longer matches
    /// whether its contact may ring this phone (D-209); handles from the spares, or from the gateway with a code that
    /// is still valid, or else a new code asked for (at most every 6 hours).
    pub(crate) async fn push_maintain(&self) {
        let Some(mut s) = self.push_settings() else {
            return;
        };
        if !self.mbx.enabled() || s.state == "gone" {
            return;
        }
        let Ok(client) = self.mbx.client() else {
            return;
        };
        let day = today();
        let running = self.running_links();
        let links: Vec<_> = running.iter().map(|r| r.shared.link_id).collect();
        // The contacts whose call would ring here: only their mailboxes carry the VoIP token (D-209)
        let rings: Vec<_> = running
            .iter()
            .filter(|r| {
                rings_here(
                    r.shared.closeness(),
                    r.shared.trust.load(std::sync::atomic::Ordering::SeqCst),
                )
            })
            .map(|r| r.shared.link_id)
            .collect();
        drop(running);
        if s.voip.is_some() && s.gateway_voip.is_none() {
            // Asked once per registration; unreachable now, asked again at the next pass
            s.gateway_voip = client.gateway_info(&s.gateway).await.ok().map(|i| i.voip);
        }
        let voip_on = s.voip.is_some() && s.gateway_voip == Some(true);
        let boxes = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db::push_boxes(db.conn(), &links).unwrap_or_default()
        };
        // Servers that wake through this gateway: the gateway's own server, or one whose `info` lists it
        let mut wakes: HashMap<String, bool> = HashMap::new();
        let gateway = s.gateway_url().to_string();
        let mut need = Vec::new();
        for b in boxes {
            let voip = voip_on && rings.contains(&b.link);
            if b.push_voip == voip
                && b.push_exp
                    .is_some_and(|e| e >= day.saturating_add(REFRESH_DAYS))
            {
                continue;
            }
            let server = client::base(&b.url).to_string();
            let ok = match wakes.get(&server) {
                Some(ok) => *ok,
                None => {
                    let ok = server == gateway
                        || client
                            .info(&b.url)
                            .await
                            .is_ok_and(|i| i.gateways.iter().any(|g| client::base(g) == gateway));
                    wakes.insert(server, ok);
                    ok
                }
            };
            if ok {
                need.push((b, voip));
            }
        }
        s.pool
            .retain(|(_, exp)| *exp >= day.saturating_add(REFRESH_DAYS));
        s.voip_pool
            .retain(|(_, exp)| *exp >= day.saturating_add(REFRESH_DAYS));
        if need.is_empty() {
            if s.state == "verifying" && s.code.is_some()
                || s.state == "failing" && s.code_valid().is_some()
            {
                s.state = "on".into();
                s.error = None;
            }
            let _ = self.push_save(Some(&s));
            return;
        }
        let need_voip = need.iter().filter(|(_, v)| *v).count();
        let need_plain = need.len() - need_voip;
        if s.pool.len() < need_plain || s.voip_pool.len() < need_voip {
            match s.code_valid() {
                Some(code) => {
                    for voip in [false, true] {
                        let (have, want) = if voip {
                            (s.voip_pool.len(), need_voip)
                        } else {
                            (s.pool.len(), need_plain)
                        };
                        if have >= want {
                            continue;
                        }
                        let count = (want as u64 - have as u64 + SPARE).min(HANDLES_MAX);
                        let keys = s.web_push_keys().ok().flatten();
                        let k = keys
                            .as_ref()
                            .map(|(p256dh, auth)| client::WebPushKeys { p256dh, auth });
                        let token = voip.then_some(s.voip.as_deref()).flatten();
                        let answer = client
                            .handles(
                                &s.gateway,
                                (&s.platform, &s.token, k.as_ref(), &s.app),
                                &code,
                                count,
                                token,
                            )
                            .await;
                        match answer {
                            Ok((handles, exp)) => {
                                let pool = if voip { &mut s.voip_pool } else { &mut s.pool };
                                pool.extend(handles.iter().map(|h| (HEXLOWER.encode(h), exp)));
                            }
                            Err(f) => {
                                let c = f.code();
                                tracing::info!("push: the gateway gave no handles: {c}");
                                if c == "forbidden" {
                                    // The code is no longer taken: ask for a new one
                                    s.code = None;
                                }
                                s.state = "failing".into();
                                s.error = Some(c);
                                break;
                            }
                        }
                    }
                }
                None if now_ms().saturating_sub(s.verify_ms) >= VERIFY_EVERY_MS => {
                    let _ = self.push_save(Some(&s));
                    self.push_verify(s).await;
                    return;
                }
                None => {}
            }
        }
        let url = gateway.clone();
        let mut set = 0;
        for (b, voip) in need {
            let pool = if voip { &mut s.voip_pool } else { &mut s.pool };
            let Some((hex, exp)) = pool.first().cloned() else {
                continue;
            };
            let Ok(handle) = HEXLOWER.decode(hex.as_bytes()) else {
                pool.remove(0);
                continue;
            };
            match client
                .push_target(&b.url, &b.rcap, Some((&url, &handle)))
                .await
            {
                Ok(()) => {
                    pool.remove(0);
                    let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
                    let _ = db::set_push_exp(db.conn(), &b, Some(exp), voip);
                    set += 1;
                }
                // The mailbox is gone on the server: the epochs loop replaces it, and its new mailbox gets a target
                Err(client::Fail::Unknown) => {}
                Err(f) => {
                    tracing::debug!("push: set a target: {}", f.code());
                    s.state = "failing".into();
                    s.error = Some(f.code());
                }
            }
        }
        if set > 0 && s.error.is_none() {
            s.state = "on".into();
        }
        if set > 0 {
            tracing::debug!("push: {set} mailbox(es) wake this device");
        }
        if let Err(e) = self.push_save(Some(&s)) {
            tracing::debug!("push: {e}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn devices_and_codes_are_checked() {
        let check = |p: &str, t: &str, app: &str| check_device(p, t, app, false);
        assert!(check("apns", &"ab".repeat(32), "com.example.app").is_ok());
        assert!(check("apns-sandbox", &"ab".repeat(32), "com.example.app").is_ok());
        assert!(check("fcm", &"ab".repeat(32), "com.example.app").is_err());
        assert!(check("apns", "xyz", "com.example.app").is_err());
        assert!(check("apns", "abc", "com.example.app").is_err());
        assert!(check("apns", &"ab".repeat(32), "com example").is_err());
        assert!(check("up", "https://push.example.com/upX?up=1", "com.example.app").is_ok());
        assert!(check("up", "http://push.example.com/upX", "com.example.app").is_err());
        assert!(check_device("up", "http://127.0.0.1:9/upX", "com.example.app", true).is_ok());
        assert!(check("up", "https://push.example.com/a b", "com.example.app").is_err());
        let long = format!("https://push.example.com/{}", "a".repeat(500));
        assert!(check("up", &long, "com.example.app").is_err());
        assert!(check("apns", "https://push.example.com/upX", "com.example.app").is_err());
        // An endpoint keeps its case (a URL's path is case-sensitive); an APNs token is lower-cased
        assert_eq!(
            normalized_token("up", " https://p.example.com/UpX "),
            "https://p.example.com/UpX"
        );
        assert_eq!(normalized_token("apns", "ABCD"), "abcd");
        let c = BASE64URL_NOPAD.encode(&[7u8; 16]);
        assert_eq!(parse_code(&c).unwrap(), c);
        assert_eq!(parse_code(&format!("{c}==")).unwrap(), c);
        assert!(parse_code("AAAA").is_err());
        assert!(parse_code("not base64!").is_err());
    }

    #[test]
    fn web_push_keys_are_required_for_up_only_and_exact() {
        let mut point = vec![4u8; 65];
        point[1] = 9;
        let keys = |p: &[u8], a: &[u8]| PushKeys {
            p256dh: BASE64URL_NOPAD.encode(p),
            auth: BASE64URL_NOPAD.encode(a),
        };
        let k = check_keys("up", Some(keys(&point, &[1; 16])))
            .unwrap()
            .unwrap();
        assert_eq!(k.p256dh, BASE64URL_NOPAD.encode(&point));
        // Padding is forgiven and dropped
        let padded = PushKeys {
            p256dh: format!("{}=", BASE64URL_NOPAD.encode(&point)),
            auth: format!("{}==", BASE64URL_NOPAD.encode(&[1u8; 16])),
        };
        assert_eq!(check_keys("up", Some(padded)).unwrap(), Some(k.clone()));
        assert!(check_keys("up", None).is_err());
        assert!(check_keys("apns", Some(k.clone())).is_err());
        assert_eq!(check_keys("apns", None).unwrap(), None);
        assert!(check_keys("up", Some(keys(&point[..64], &[1; 16]))).is_err());
        assert!(check_keys("up", Some(keys(&point, &[1; 15]))).is_err());
        let mut compressed = point.clone();
        compressed[0] = 2;
        assert!(check_keys("up", Some(keys(&compressed, &[1; 16]))).is_err());
        let s = PushSettings {
            keys: Some(k),
            ..PushSettings::default()
        };
        let (p, a) = s.web_push_keys().unwrap().unwrap();
        assert_eq!((p, a), (point, vec![1u8; 16]));
    }

    #[test]
    fn a_voip_token_is_hex_for_apns_only_and_rings_follow_the_ring_rule() {
        use antenna_proto::closeness::Closeness;
        let t = "AB".repeat(32);
        assert_eq!(
            check_voip("apns", Some(t.clone())).unwrap(),
            Some(t.to_ascii_lowercase())
        );
        assert_eq!(check_voip("apns-sandbox", Some(" ".into())).unwrap(), None);
        assert_eq!(check_voip("apns", None).unwrap(), None);
        assert!(check_voip("up", Some(t)).is_err());
        assert!(check_voip("apns", Some("xyz".into())).is_err());
        assert!(check_voip("apns", Some("abc".into())).is_err());
        // The same rule as a fresh, live `call_ring` (calls::ring::decide): who could never ring never causes a VoIP push
        for level in [Closeness::Family, Closeness::Close, Closeness::Normal] {
            assert!(rings_here(level, 2), "{level:?}");
            assert!(!rings_here(level, 1), "{level:?} at trust 1");
        }
        assert!(!rings_here(Closeness::Limited, 5));
        assert!(!rings_here(Closeness::Blocked, 5));
    }

    #[test]
    fn a_code_is_taken_on_its_day_and_the_next() {
        let mut s = PushSettings {
            code: Some(BASE64URL_NOPAD.encode(&[1u8; 16])),
            code_day: today(),
            ..PushSettings::default()
        };
        assert!(s.code_valid().is_some());
        s.code_day = today() - 1;
        assert!(s.code_valid().is_some());
        s.code_day = today() - 2;
        assert!(s.code_valid().is_none());
    }
}
