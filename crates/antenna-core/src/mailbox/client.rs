// SPDX-License-Identifier: AGPL-3.0-only
//! The client of the mailbox API (`docs/MAILBOX.md` §4.6), written against the specification rather than the server's
//! code: HTTP with CBOR bodies, capabilities only in the body, every answer size-capped and parsed strictly.
//!
//! A server is named by its text form ([`MbxServer::to_spec`]): the URL, and for a self-signed server its pins after
//! `#pin-sha256=`. Which servers the daemon talks to is [`url_allowed`]: `https://` only, and for a server a contact
//! announced, no IP literal of this machine or its local network (a contact must not make the daemon post to a service
//! on the owner's network). Plain `http://` to a loopback address exists only for the test servers of the integration
//! tests, behind the debug-only `antennad --test-mailbox-http` (D-144, like the local relay of D-36). TLS is
//! [`super::tls`]: TLS 1.3 and `X25519MLKEM768` only, the pins of a self-signed server or else the platform's WebPKI
//! check; a server that fails it is not used ([`Fail::Tls`], `mailbox_tls`, D-148). No proxy from the environment and
//! no redirects.

use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{Arc, Mutex as StdMutex, PoisonError},
    time::Duration,
};

use antenna_proto::{
    control::{MailboxFailure, code},
    mailbox::{MbxServer, Pin},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use super::tls;
use crate::error::{Error, Result};

/// Mailbox protocol version of the requests.
const V: u64 = 1;
/// The largest answer read from a server: a `get` answer holds at most 4 MiB of blobs (D-143 item 5), and the CBOR
/// framing around them is small.
const MAX_ANSWER: usize = 5 * 1024 * 1024;
/// The largest error or small answer.
const MAX_SMALL: usize = 64 * 1024;
/// Connecting to a server: MAILBOX §4.9's "the first one that answers within 5 s".
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// Any request but a long poll.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
/// HTTP clients kept for distinct pin sets (each has its own connection pool); contacts' announcements cannot grow
/// the daemon's memory past this.
const MAX_PINNED: usize = 32;
/// How long a server's word on quiet frames (MAILBOX §4.11) is kept before `info` is asked again.
const QUIET_RECHECK: Duration = Duration::from_secs(600);

/// Where a server URL came from: the owner's own settings, or a contact's announcement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Origin {
    /// `antenna mailbox on --server …`.
    Own,
    /// A contact's `mbx-cap`.
    Contact,
}

/// The URL of a server's text form, without its pins.
pub(crate) fn base(spec: &str) -> &str {
    spec.split('#').next().unwrap_or(spec)
}

/// The daemon talks to this server: the format of MAILBOX §4.4 ([`MbxServer::from_spec`]), `https`, and for a
/// contact's server no IP literal that is loopback, private, link-local, unique-local, unspecified or multicast.
/// `http_loopback` (test builds only) also allows `http://` without pins to a loopback IP literal.
pub(crate) fn url_allowed(spec: &str, origin: Origin, http_loopback: bool) -> bool {
    let Some(server) = MbxServer::from_spec(spec) else {
        return false;
    };
    let url = server.url.as_str();
    let (https, rest) = match url.strip_prefix("https://") {
        Some(r) => (true, r),
        None => (false, url.strip_prefix("http://").unwrap_or_default()),
    };
    let authority = rest.split('/').next().unwrap_or_default();
    let ip = host_ip(authority);
    if !https {
        return http_loopback && server.pin.is_none() && ip.is_some_and(|ip| ip.is_loopback());
    }
    match (origin, ip) {
        (Origin::Contact, Some(ip)) => !local_ip(&ip),
        _ => true,
    }
}

/// The IP literal of an authority (`192.0.2.1:443`, `[2001:db8::1]:8443`), if it is one.
fn host_ip(authority: &str) -> Option<IpAddr> {
    if let Some(v6) = authority.strip_prefix('[') {
        return v6.split(']').next()?.parse().ok();
    }
    let host = match authority.rsplit_once(':') {
        Some((h, port)) if port.chars().all(|c| c.is_ascii_digit()) => h,
        _ => authority,
    };
    host.parse().ok()
}

fn local_ip(ip: &IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_unspecified()
                || v4.is_multicast()
                || v4.is_broadcast()
                // 100.64.0.0/10, carrier-grade NAT and tailnets
                || (v4.octets()[0] == 100 && (v4.octets()[1] & 0xc0) == 64)
        }
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80
                || v6
                    .to_ipv4_mapped()
                    .is_some_and(|v4| local_ip(&IpAddr::V4(v4)))
        }
    }
}

/// How a server answered a request that did not succeed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Fail {
    /// 404 `unknown`: no such mailbox or a wrong capability (the server does not say which).
    Unknown,
    /// 409 `exists`.
    Exists,
    /// 403 `pow_required` / `pow_invalid`.
    Pow,
    /// 507 `quota`: the mailbox is full.
    Quota,
    /// Another refusal (`bad_request`, `too_large`, `rate_limited`, `busy`, …), or an answer this client cannot read.
    Refused(String),
    /// The server failed the TLS check: its certificate matches neither its pins nor a trusted authority for its
    /// name, or it offers no TLS 1.3 with `X25519MLKEM768` (D-148). Nothing was sent to it.
    Tls(String),
    /// The network or a timeout.
    Network(String),
}

impl Fail {
    /// For logs and the owner's status: the code only, never a capability or a blob.
    pub(crate) fn code(&self) -> String {
        match self {
            Fail::Unknown => "unknown".into(),
            Fail::Exists => "exists".into(),
            Fail::Pow => "pow".into(),
            Fail::Quota => "quota".into(),
            Fail::Refused(c) => c.clone(),
            Fail::Tls(_) => code::MAILBOX_TLS.into(),
            Fail::Network(_) => "network".into(),
        }
    }

    fn from_reqwest(e: reqwest::Error) -> Self {
        // Without the URL: the error goes to the log, and the URL says which server
        let e = e.without_url();
        if tls::is_tls_failure(&e) {
            Fail::Tls(e.to_string())
        } else {
            Fail::Network(e.to_string())
        }
    }
}

impl From<Fail> for Error {
    fn from(f: Fail) -> Self {
        match f {
            Fail::Tls(m) => Error::new(
                code::MAILBOX_TLS,
                format!("mailbox server failed the TLS check, not used: {m}"),
            ),
            Fail::Network(m) => Error::network(format!("mailbox server: {m}")),
            other => Error::network(format!("mailbox server refused: {}", other.code())),
        }
    }
}

type Answer<T> = std::result::Result<T, Fail>;

/// `GET info`, the parts the client uses (other fields are ignored: a newer server may add some).
#[derive(Debug, Deserialize)]
pub(crate) struct Info {
    /// Protocol versions.
    pub v: Vec<u64>,
    /// Roles.
    pub roles: Vec<String>,
    /// The proof of work.
    pub pow: InfoPow,
    /// The push gateways the server wakes devices through (D-163); absent from servers before it.
    #[serde(default)]
    pub gateways: Vec<String>,
}

/// `info.pow`.
#[derive(Debug, Deserialize)]
pub(crate) struct InfoPow {
    /// Difficulty.
    pub bits: u32,
    /// The current challenge.
    #[serde(with = "serde_bytes")]
    pub challenge: Vec<u8>,
}

#[derive(Serialize)]
struct CreateBody<'a> {
    v: u64,
    #[serde(with = "serde_bytes")]
    rid: &'a [u8],
    #[serde(with = "serde_bytes")]
    wid: &'a [u8],
    /// A request inbox (D-190); absent for an ordinary mailbox, so an older server sees the body it knows.
    #[serde(skip_serializing_if = "Option::is_none")]
    inbox: Option<bool>,
}

#[derive(Serialize)]
struct Pow<'a> {
    #[serde(with = "serde_bytes")]
    challenge: &'a [u8],
    nonce: u64,
}

#[derive(Serialize)]
struct CreateReq<'a> {
    #[serde(with = "serde_bytes")]
    req: &'a [u8],
    pow: Pow<'a>,
}

#[derive(Serialize)]
struct PutReq<'a> {
    v: u64,
    #[serde(with = "serde_bytes")]
    wcap: &'a [u8],
    #[serde(with = "serde_bytes")]
    blob: &'a [u8],
    notify: bool,
    /// A call rings (D-209): absent when false, so every other `put` is the same bytes a server before it takes.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    call: bool,
}

#[derive(Serialize)]
struct GetBox<'a> {
    #[serde(with = "serde_bytes")]
    rcap: &'a [u8],
    after: u64,
}

#[derive(Serialize)]
struct GetReq<'a> {
    v: u64,
    boxes: Vec<GetBox<'a>>,
    max: u64,
    wait: u64,
    /// The quiet frames held for these mailboxes too (MAILBOX §4.11, D-231): only to a server that names the role,
    /// absent otherwise (a server before it refuses the field).
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    quiet: bool,
}

/// `push-target` (MAILBOX §4.6).
#[derive(Serialize)]
struct PushTarget<'a> {
    gateway: &'a str,
    #[serde(with = "serde_bytes")]
    handle: &'a [u8],
}

#[derive(Serialize)]
struct PushReq<'a> {
    v: u64,
    #[serde(with = "serde_bytes")]
    rcap: &'a [u8],
    target: Option<PushTarget<'a>>,
}

/// `GET /push/v1/info`, the parts the client uses.
#[derive(Debug, Deserialize)]
pub(crate) struct GatewayInfo {
    /// Protocol versions.
    pub v: Vec<u64>,
    /// The platforms it wakes.
    pub platforms: Vec<String>,
    /// The proof of work of `verify`.
    pub pow: InfoPow,
    /// It takes a VoIP token in `handles` (D-209); absent from gateways before it.
    #[serde(default)]
    pub voip: bool,
}

/// `webpush-keys` (MAILBOX §6.3): the app's Web Push keys of a UnifiedPush registration (D-169).
#[derive(Serialize)]
pub(crate) struct WebPushKeys<'a> {
    #[serde(with = "serde_bytes")]
    pub p256dh: &'a [u8],
    #[serde(with = "serde_bytes")]
    pub auth: &'a [u8],
}

/// The body of `verify` (MAILBOX §6.3), whose bytes the proof of work covers.
#[derive(Serialize)]
pub(crate) struct VerifyBody<'a> {
    pub v: u64,
    pub p: &'a str,
    pub t: &'a str,
    /// Only for `up`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub k: Option<WebPushKeys<'a>>,
    pub app: &'a str,
    /// Random, so a second registration in the proof's window is a new request (D-163).
    #[serde(with = "serde_bytes")]
    pub r: &'a [u8],
}

#[derive(Serialize)]
struct VerifyReq<'a> {
    #[serde(with = "serde_bytes")]
    req: &'a [u8],
    pow: Pow<'a>,
}

#[derive(Serialize)]
struct HandlesReq<'a> {
    v: u64,
    p: &'a str,
    t: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    k: Option<&'a WebPushKeys<'a>>,
    app: &'a str,
    #[serde(with = "serde_bytes")]
    code: &'a [u8],
    count: u64,
    /// The PushKit VoIP token sealed into these handles too (D-209).
    #[serde(skip_serializing_if = "Option::is_none")]
    voip: Option<&'a str>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct HandlesResp {
    handles: Vec<serde_bytes::ByteBuf>,
    exp: u64,
}

#[derive(Serialize)]
struct CapReq<'a> {
    v: u64,
    #[serde(with = "serde_bytes")]
    rcap: &'a [u8],
}

#[derive(Serialize)]
struct AckReq<'a> {
    v: u64,
    #[serde(with = "serde_bytes")]
    rcap: &'a [u8],
    through: u64,
}

/// One blob of a `get` answer.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Item {
    /// The mailbox counter.
    pub seq: u64,
    /// The blob.
    #[serde(with = "serde_bytes")]
    pub blob: Vec<u8>,
}

/// One mailbox of a `get` answer.
#[derive(Debug, Deserialize)]
#[serde(untagged)]
pub(crate) enum BoxAnswer {
    /// The mailbox exists.
    Items {
        /// Position in the request.
        i: u64,
        /// Blobs, ascending `seq`.
        items: Vec<Item>,
        /// More wait after these.
        more: bool,
        /// Quiet frames held for this mailbox (MAILBOX §4.11, D-231), only when asked for: never acknowledged.
        #[serde(default)]
        quiet: Vec<serde_bytes::ByteBuf>,
    },
    /// No such mailbox.
    Gone {
        /// Position in the request.
        i: u64,
        /// `true`.
        gone: bool,
    },
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct GetResp {
    boxes: Vec<BoxAnswer>,
}

#[derive(Debug, Deserialize)]
struct ErrorResp {
    error: String,
}

/// The HTTP client of the mailbox API, one per session.
pub(crate) struct Client {
    /// Servers without pins: the platform's WebPKI check. Replaced by [`Client::fresh_connections`].
    webpki: StdMutex<reqwest::Client>,
    /// Servers with pins, one client per pin set.
    pinned: StdMutex<HashMap<Vec<Pin>, reqwest::Client>>,
    /// The servers whose last request failed, by URL, with the code (`mailbox_status`).
    failing: StdMutex<HashMap<String, String>>,
    /// TESTS ONLY (debug builds, `antennad --test-mailbox-via`): plain `http://` requests go to this loopback
    /// address instead of the URL's, a proxy that plays this node's network.
    via: Option<String>,
    /// Which servers relay quiet frames (`info.roles` names `quiet`, MAILBOX §4.11), by URL, and since when this is
    /// known.
    quiet: StdMutex<HashMap<String, (bool, std::time::Instant)>>,
}

fn http_client(
    verifier: Arc<dyn rustls::client::danger::ServerCertVerifier>,
) -> Result<reqwest::Client> {
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls::client_config(verifier)?)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(CONNECT_TIMEOUT)
        .pool_idle_timeout(Duration::from_secs(90))
        .user_agent("antenna")
        .build()
        .map_err(|e| Error::internal(format!("mailbox http client: {e}")))
}

impl Client {
    /// A client with the mailbox's TLS settings ([`tls`]); `via` is the test switch of [`Client::via`].
    pub(crate) fn new(via: Option<String>) -> Result<Self> {
        Ok(Self {
            webpki: StdMutex::new(http_client(tls::webpki()?)?),
            pinned: StdMutex::new(HashMap::new()),
            failing: StdMutex::new(HashMap::new()),
            via: via.filter(|_| cfg!(debug_assertions)),
            quiet: StdMutex::new(HashMap::new()),
        })
    }

    /// Every later request opens a new connection: the kept-alive ones are dropped once their requests end. After a
    /// change of network the pooled connections belong to the old path and hang without a word until their request
    /// times out (a socket of a vanished interface hears no reset), so a read or a call step sent on one waits up to
    /// [`REQUEST_TIMEOUT`] and more for nothing.
    pub(crate) fn fresh_connections(&self) -> Result<()> {
        let fresh = http_client(tls::webpki()?)?;
        *self.webpki.lock().unwrap_or_else(PoisonError::into_inner) = fresh;
        self.pinned
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        Ok(())
    }

    /// The URL a request goes to: the server's, or with the test switch the proxy's address in place of a plain
    /// `http://` server's.
    fn routed(&self, url: String) -> String {
        let Some(via) = &self.via else { return url };
        let Some(rest) = url.strip_prefix("http://") else {
            return url;
        };
        let path = rest.find('/').map_or("/", |i| &rest[i..]);
        format!("http://{via}{path}")
    }

    /// The HTTP client and the URL for a server's text form: pins choose a client that checks them, no pins the
    /// WebPKI one.
    fn route(&self, spec: &str) -> Answer<(reqwest::Client, String)> {
        let server =
            MbxServer::from_spec(spec).ok_or_else(|| Fail::Refused("bad_server".into()))?;
        let Some(pins) = server.pin else {
            let http = self
                .webpki
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .clone();
            return Ok((http, self.routed(server.url)));
        };
        let mut map = self.pinned.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(c) = map.get(&pins) {
            return Ok((c.clone(), server.url));
        }
        let c = http_client(Arc::new(tls::PinVerifier::new(pins.clone())))
            .map_err(|e| Fail::Refused(e.message))?;
        if map.len() >= MAX_PINNED {
            map.clear();
        }
        map.insert(pins, c.clone());
        Ok((c, server.url))
    }

    /// The HTTP client (the mailbox's TLS 1.3 with `X25519MLKEM768` and pins, D-148) and the base URL for a server's
    /// text form: the directory client uses the same stack (CONTACTS §7.3).
    pub(crate) fn http_for(&self, spec: &str) -> Answer<(reqwest::Client, String)> {
        self.route(spec)
    }

    /// Remembers how the server answered, for the owner's status: a failure with its code until the next answer.
    fn note<T>(&self, spec: &str, a: &Answer<T>) {
        let mut map = self.failing.lock().unwrap_or_else(PoisonError::into_inner);
        match a {
            // `unknown` and `exists` are answers about one mailbox, not about the server
            Ok(_) | Err(Fail::Unknown | Fail::Exists) => {
                map.remove(base(spec));
            }
            Err(f) => {
                map.insert(base(spec).to_string(), f.code());
            }
        }
    }

    /// The servers whose last request failed (`mailbox_status`).
    pub(crate) fn failing(&self) -> Vec<MailboxFailure> {
        let map = self.failing.lock().unwrap_or_else(PoisonError::into_inner);
        let mut out: Vec<MailboxFailure> = map
            .iter()
            .map(|(server, code)| MailboxFailure {
                server: server.clone(),
                code: code.clone(),
            })
            .collect();
        out.sort_by(|a, b| a.server.cmp(&b.server));
        out
    }

    async fn read_capped(resp: reqwest::Response, max: usize) -> Answer<Vec<u8>> {
        let mut resp = resp;
        if resp.content_length().is_some_and(|l| l > max as u64) {
            return Err(Fail::Refused("answer_too_large".into()));
        }
        let mut out = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(Fail::from_reqwest)? {
            if out.len() + chunk.len() > max {
                return Err(Fail::Refused("answer_too_large".into()));
            }
            out.extend_from_slice(&chunk);
        }
        Ok(out)
    }

    async fn post<R: DeserializeOwned>(
        &self,
        spec: &str,
        op: &str,
        body: Vec<u8>,
        timeout: Duration,
        max: usize,
    ) -> Answer<R> {
        let a = self.post_inner(spec, op, body, timeout, max).await;
        self.note(spec, &a);
        a
    }

    async fn post_inner<R: DeserializeOwned>(
        &self,
        spec: &str,
        op: &str,
        body: Vec<u8>,
        timeout: Duration,
        max: usize,
    ) -> Answer<R> {
        let (http, base) = self.route(spec)?;
        let resp = http
            .post(format!("{base}mbx/v1/{op}"))
            .header("content-type", "application/cbor")
            .timeout(timeout)
            .body(body)
            .send()
            .await
            .map_err(|e| self.failed(e))?;
        Self::answer(resp, max).await
    }

    /// A request failed. One that timed out most likely ran on a connection whose path is gone (a change of network:
    /// no reset ever comes), and the other kept-alive connections went the same way: the next requests open new ones
    /// instead of hanging on them for their whole timeout.
    fn failed(&self, e: reqwest::Error) -> Fail {
        if e.is_timeout()
            && let Err(f) = self.fresh_connections()
        {
            tracing::debug!("mailbox: {f}");
        }
        Fail::from_reqwest(e)
    }

    async fn answer<R: DeserializeOwned>(resp: reqwest::Response, max: usize) -> Answer<R> {
        let status = resp.status();
        let bytes =
            Self::read_capped(resp, if status.is_success() { max } else { MAX_SMALL }).await?;
        if status.is_success() {
            return antenna_proto::from_cbor(&bytes)
                .map_err(|_| Fail::Refused("bad_answer".into()));
        }
        let code = antenna_proto::from_cbor::<ErrorResp>(&bytes)
            .map(|e| e.error)
            .unwrap_or_else(|_| format!("http_{}", status.as_u16()));
        Err(match code.as_str() {
            "unknown" => Fail::Unknown,
            "exists" => Fail::Exists,
            "gone" => Fail::Refused("gone".into()),
            "pow_required" | "pow_invalid" => Fail::Pow,
            "quota" => Fail::Quota,
            _ => Fail::Refused(code.chars().take(32).collect()),
        })
    }

    /// `GET info`.
    pub(crate) async fn info(&self, spec: &str) -> Answer<Info> {
        let a = self.info_inner(spec).await;
        self.note(spec, &a);
        a
    }

    async fn info_inner(&self, spec: &str) -> Answer<Info> {
        let (http, base) = self.route(spec)?;
        let resp = http
            .get(format!("{base}mbx/v1/info"))
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(Fail::from_reqwest)?;
        let info: Info = Self::answer(resp, MAX_SMALL).await?;
        if !info.v.contains(&V) || !info.roles.iter().any(|r| r == "mailbox") {
            return Err(Fail::Refused("no_mailbox_v1".into()));
        }
        Ok(info)
    }

    /// Whether the server relays quiet frames (MAILBOX §4.11, D-231): its `info` names the role. Asked again every 10
    /// minutes (a minute after a failed `info`), so an updated server is used without a restart.
    pub(crate) async fn takes_quiet(&self, spec: &str) -> bool {
        let known = self
            .quiet
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(spec)
            .copied();
        if let Some((yes, at)) = known
            && at.elapsed() < QUIET_RECHECK
        {
            return yes;
        }
        let (yes, at) = match self.info(spec).await {
            Ok(info) => (
                info.roles
                    .iter()
                    .any(|r| r == antenna_proto::quiet::ROLE_QUIET),
                std::time::Instant::now(),
            ),
            // Asked again in a minute rather than ten
            Err(_) => (
                false,
                std::time::Instant::now()
                    .checked_sub(QUIET_RECHECK - Duration::from_secs(60))
                    .unwrap_or_else(std::time::Instant::now),
            ),
        };
        let mut map = self.quiet.lock().unwrap_or_else(PoisonError::into_inner);
        if map.len() > 64 {
            map.clear();
        }
        map.insert(spec.to_string(), (yes, at));
        yes
    }

    /// `qput` (MAILBOX §4.11, D-231): a quiet frame for the mailbox of `wcap`, held for a reader that polls it or
    /// dropped. Best effort: the answer never says whether anybody took it, and a failure is not the server's state
    /// for `mailbox_status` (no [`Self::note`]).
    pub(crate) async fn qput(&self, spec: &str, wcap: &[u8; 32], blob: &[u8]) -> Answer<()> {
        let body = antenna_proto::to_cbor(&antenna_proto::quiet::QuietPut {
            v: V,
            wcap: wcap.to_vec(),
            blob: blob.to_vec(),
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post_inner(spec, "qput", body, CONNECT_TIMEOUT, MAX_SMALL)
            .await?;
        Ok(())
    }

    /// `create` with a proof of work of the server's current difficulty (§4.6, §5.2).
    pub(crate) async fn create(&self, spec: &str, rid: &[u8; 32], wid: &[u8; 32]) -> Answer<()> {
        self.create_kind(spec, rid, wid, false).await
    }

    /// `create` of a request inbox (PROTOCOL §29.8, D-190). An older server refuses the field: `bad_request`.
    pub(crate) async fn create_inbox(
        &self,
        spec: &str,
        rid: &[u8; 32],
        wid: &[u8; 32],
    ) -> Answer<()> {
        self.create_kind(spec, rid, wid, true).await
    }

    async fn create_kind(
        &self,
        spec: &str,
        rid: &[u8; 32],
        wid: &[u8; 32],
        inbox: bool,
    ) -> Answer<()> {
        let info = self.info(spec).await?;
        let challenge: [u8; 32] = info
            .pow
            .challenge
            .as_slice()
            .try_into()
            .map_err(|_| Fail::Refused("bad_answer".into()))?;
        let req = antenna_proto::to_cbor(&CreateBody {
            v: V,
            rid,
            wid,
            inbox: inbox.then_some(true),
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let bits = info.pow.bits;
        let req2 = req.clone();
        let nonce =
            tokio::task::spawn_blocking(move || super::caps::solve_pow(&challenge, &req2, bits))
                .await
                .map_err(|_| Fail::Refused("pow_task".into()))?
                .ok_or_else(|| Fail::Refused("pow_too_hard".into()))?;
        let body = antenna_proto::to_cbor(&CreateReq {
            req: &req,
            pow: Pow {
                challenge: &challenge,
                nonce,
            },
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(spec, "create", body, REQUEST_TIMEOUT, MAX_SMALL)
            .await?;
        Ok(())
    }

    /// `put` (§4.6): the answer is the blob's expiry day. `call` when the blob rings a call (D-209): a server before
    /// D-209 refuses the field before it stores anything (`bad_request`), and the blob is put again without it, so
    /// the phone is still woken as for a message.
    pub(crate) async fn put(
        &self,
        spec: &str,
        wcap: &[u8; 32],
        blob: &[u8],
        notify: bool,
        call: bool,
    ) -> Answer<()> {
        let call = call && notify;
        let r = self.put_once(spec, wcap, blob, notify, call).await;
        match r {
            Err(Fail::Refused(c)) if call && c == "bad_request" => {
                self.put_once(spec, wcap, blob, notify, false).await
            }
            r => r,
        }
    }

    async fn put_once(
        &self,
        spec: &str,
        wcap: &[u8; 32],
        blob: &[u8],
        notify: bool,
        call: bool,
    ) -> Answer<()> {
        let body = antenna_proto::to_cbor(&PutReq {
            v: V,
            wcap,
            blob,
            notify,
            call,
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(
                spec,
                "put",
                body,
                CONNECT_TIMEOUT + REQUEST_TIMEOUT,
                MAX_SMALL,
            )
            .await?;
        Ok(())
    }

    /// `iput` (D-190): a write into someone's request inbox, with a proof of work over the transmitted `put` bytes
    /// (at least [`antenna_proto::request::INBOX_POW_BITS`]); CPU-bound work off the async threads.
    pub(crate) async fn iput(
        &self,
        spec: &str,
        wcap: &[u8; 32],
        blob: &[u8],
        notify: bool,
    ) -> Answer<()> {
        let info = self.info(spec).await?;
        let challenge: [u8; 32] = info
            .pow
            .challenge
            .as_slice()
            .try_into()
            .map_err(|_| Fail::Refused("bad_answer".into()))?;
        let req = antenna_proto::to_cbor(&PutReq {
            v: V,
            wcap,
            blob,
            notify,
            call: false,
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let bits = info.pow.bits.max(antenna_proto::request::INBOX_POW_BITS);
        let req2 = req.clone();
        let nonce = tokio::task::spawn_blocking(move || {
            super::caps::solve_pow_labeled(
                antenna_proto::request::label::INBOX_POW,
                &challenge,
                &req2,
                bits,
            )
        })
        .await
        .map_err(|_| Fail::Refused("pow_task".into()))?
        .ok_or_else(|| Fail::Refused("pow_too_hard".into()))?;
        let body = antenna_proto::to_cbor(&antenna_proto::request::InboxPut {
            req,
            pow: antenna_proto::request::InboxPow { challenge, nonce },
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(
                spec,
                "iput",
                body,
                CONNECT_TIMEOUT + REQUEST_TIMEOUT,
                MAX_SMALL,
            )
            .await?;
        Ok(())
    }

    /// `get` over several mailboxes of one server, long-polling `wait` seconds. Answers in request order. `quiet`: the
    /// quiet frames held for them too (only for a server that [`Self::takes_quiet`]).
    pub(crate) async fn get(
        &self,
        spec: &str,
        boxes: &[([u8; 32], u64)],
        max: u64,
        wait: u64,
        quiet: bool,
    ) -> Answer<Vec<BoxAnswer>> {
        let body = antenna_proto::to_cbor(&GetReq {
            v: V,
            boxes: boxes
                .iter()
                .map(|(rcap, after)| GetBox {
                    rcap,
                    after: *after,
                })
                .collect(),
            max,
            wait,
            quiet,
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let r: GetResp = self
            .post(
                spec,
                "get",
                body,
                REQUEST_TIMEOUT + Duration::from_secs(wait),
                MAX_ANSWER,
            )
            .await?;
        Ok(r.boxes)
    }

    /// `ack` through `through` (§4.6, only after the blobs are committed locally, §4.8).
    pub(crate) async fn ack(&self, spec: &str, rcap: &[u8; 32], through: u64) -> Answer<()> {
        let body = antenna_proto::to_cbor(&AckReq {
            v: V,
            rcap,
            through,
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(spec, "ack", body, REQUEST_TIMEOUT, MAX_SMALL)
            .await?;
        Ok(())
    }

    /// `push` (§4.6): sets the mailbox's push target, or removes it with `None`.
    pub(crate) async fn push_target(
        &self,
        spec: &str,
        rcap: &[u8; 32],
        target: Option<(&str, &[u8])>,
    ) -> Answer<()> {
        let body = antenna_proto::to_cbor(&PushReq {
            v: V,
            rcap,
            target: target.map(|(gateway, handle)| PushTarget { gateway, handle }),
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(spec, "push", body, REQUEST_TIMEOUT, MAX_SMALL)
            .await?;
        Ok(())
    }

    /// `POST {gateway}push/v1/{op}` (MAILBOX §6.3): the gateway is named like a mailbox server (its URL, and its pins
    /// when it is a self-signed server of the owner's), and gets the same TLS check. Its refusals are about the device,
    /// not the server, so they stay out of the mailbox's `failing` list; the push state reports them.
    async fn gateway_post<R: DeserializeOwned>(
        &self,
        spec: &str,
        op: &str,
        body: Vec<u8>,
    ) -> Answer<R> {
        let (http, base) = self.route(spec)?;
        let resp = http
            .post(format!("{base}push/v1/{op}"))
            .header("content-type", "application/cbor")
            .timeout(REQUEST_TIMEOUT)
            .body(body)
            .send()
            .await
            .map_err(Fail::from_reqwest)?;
        Self::answer(resp, MAX_SMALL).await
    }

    /// `GET {gateway}push/v1/info`.
    pub(crate) async fn gateway_info(&self, spec: &str) -> Answer<GatewayInfo> {
        let (http, base) = self.route(spec)?;
        let resp = http
            .get(format!("{base}push/v1/info"))
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(Fail::from_reqwest)?;
        let info: GatewayInfo = Self::answer(resp, MAX_SMALL).await?;
        if !info.v.contains(&V) {
            return Err(Fail::Refused("no_push_v1".into()));
        }
        Ok(info)
    }

    /// `verify` with a proof of work of the gateway's difficulty: the gateway pushes a code to the device.
    pub(crate) async fn verify(&self, spec: &str, body: &VerifyBody<'_>) -> Answer<()> {
        let info = self.gateway_info(spec).await?;
        if !info.platforms.iter().any(|p| p == body.p) {
            return Err(Fail::Refused("platform".into()));
        }
        let challenge: [u8; 32] = info
            .pow
            .challenge
            .as_slice()
            .try_into()
            .map_err(|_| Fail::Refused("bad_answer".into()))?;
        let req = antenna_proto::to_cbor(body).map_err(|e| Fail::Refused(e.to_string()))?;
        let bits = info.pow.bits;
        let req2 = req.clone();
        let nonce =
            tokio::task::spawn_blocking(move || super::caps::solve_pow(&challenge, &req2, bits))
                .await
                .map_err(|_| Fail::Refused("pow_task".into()))?
                .ok_or_else(|| Fail::Refused("pow_too_hard".into()))?;
        let body = antenna_proto::to_cbor(&VerifyReq {
            req: &req,
            pow: Pow {
                challenge: &challenge,
                nonce,
            },
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self.gateway_post(spec, "verify", body).await?;
        Ok(())
    }

    /// `handles`: `count` handles for the device (platform, token, Web Push keys, app) whose code this is, and the
    /// day they expire; with `voip`, handles that carry its PushKit VoIP token too (D-209).
    pub(crate) async fn handles(
        &self,
        spec: &str,
        dev: (&str, &str, Option<&WebPushKeys<'_>>, &str),
        code: &[u8],
        count: u64,
        voip: Option<&str>,
    ) -> Answer<(Vec<Vec<u8>>, u64)> {
        let (p, t, k, app) = dev;
        let body = antenna_proto::to_cbor(&HandlesReq {
            v: V,
            p,
            t,
            k,
            app,
            code,
            count,
            voip,
        })
        .map_err(|e| Fail::Refused(e.to_string()))?;
        let r: HandlesResp = self.gateway_post(spec, "handles", body).await?;
        Ok((r.handles.into_iter().map(|h| h.into_vec()).collect(), r.exp))
    }

    /// `delete` the whole mailbox.
    pub(crate) async fn delete(&self, spec: &str, rcap: &[u8; 32]) -> Answer<()> {
        let body = antenna_proto::to_cbor(&CapReq { v: V, rcap })
            .map_err(|e| Fail::Refused(e.to_string()))?;
        let _: serde::de::IgnoredAny = self
            .post(spec, "delete", body, REQUEST_TIMEOUT, MAX_SMALL)
            .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_https_and_for_a_contact_no_address_on_this_network() {
        for (url, own, contact) in [
            ("https://mbx.example.com/", true, true),
            ("https://203.0.113.7/", true, true),
            ("https://[2001:db8::1]:8443/", true, true),
            // The owner's own server on the local network is the owner's choice; a contact's is refused
            ("https://192.168.1.10/", true, false),
            ("https://10.0.0.1:8443/", true, false),
            ("https://127.0.0.1/", true, false),
            ("https://[::1]/", true, false),
            ("https://[fd00::1]/", true, false),
            ("https://[fe80::1]/", true, false),
            ("https://[::ffff:192.168.1.1]/", true, false),
            ("https://100.101.102.103/", true, false),
            ("https://169.254.1.1/", true, false),
            // Plain HTTP never, without the test switch
            ("http://mbx.example.com/", false, false),
            ("http://127.0.0.1:4000/", false, false),
            ("ftp://mbx.example.com/", false, false),
            ("https://mbx.example.com", false, false),
        ] {
            assert_eq!(url_allowed(url, Origin::Own, false), own, "own {url}");
            assert_eq!(
                url_allowed(url, Origin::Contact, false),
                contact,
                "contact {url}"
            );
        }
    }

    #[test]
    fn a_server_with_pins_is_allowed_by_its_url_and_pins_never_go_with_plain_http() {
        let pin = data_encoding::BASE64.encode(&[7; 32]);
        let spec = format!("https://203.0.113.7:8443/#pin-sha256={pin}");
        assert!(url_allowed(&spec, Origin::Own, false));
        assert!(url_allowed(&spec, Origin::Contact, false));
        assert!(!url_allowed(
            &format!("https://10.0.0.1/#pin-sha256={pin}"),
            Origin::Contact,
            false
        ));
        assert!(!url_allowed(
            &format!("http://127.0.0.1:4000/#pin-sha256={pin}"),
            Origin::Own,
            true
        ));
        assert!(!url_allowed(
            "https://mbx.example.com/#pin-sha256=AAAA",
            Origin::Own,
            false
        ));
        assert_eq!(base(&spec), "https://203.0.113.7:8443/");
        assert_eq!(base("https://mbx.example.com/"), "https://mbx.example.com/");
    }

    #[test]
    fn the_test_switch_allows_plain_http_only_to_loopback() {
        for (url, ok) in [
            ("http://127.0.0.1:4000/", true),
            ("http://[::1]:4000/", true),
            ("http://localhost:4000/", false),
            ("http://192.0.2.1:4000/", false),
            ("http://mbx.example.com/", false),
        ] {
            assert_eq!(url_allowed(url, Origin::Contact, true), ok, "{url}");
            assert_eq!(url_allowed(url, Origin::Own, true), ok, "{url}");
        }
    }
}
