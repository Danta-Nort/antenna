// SPDX-License-Identifier: AGPL-3.0-only
//! The HTTP layer of the mailbox API (MAILBOX §4.6): TLS when configured ([`crate::tls`]), then routes `/mbx/v1/…` to
//! [`Mailbox`] (and `/dir/v1/…` to the [`Directory`], `/push/v1/…` to the gateway, when those roles run), caps every body before reading it, and turns errors into `{ "error": code }` with their status. Capabilities travel only in bodies, never in the
//! URL or headers, and nothing about a request is logged beyond the operation and the error code.

use std::collections::HashMap;
use std::convert::Infallible;
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Bytes, Incoming};
use hyper::header::{CACHE_CONTROL, CONNECTION, CONTENT_TYPE, HeaderValue, RETRY_AFTER};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;
use tokio_rustls::LazyConfigAcceptor;

use crate::directory::{Directory, Lookup};
use crate::error::{Error, Result, code};
use crate::mailbox::Mailbox;
use crate::push::Gateway;
use crate::tls::Tls;
use crate::wire::{self, ErrorResp};

/// Body cap of the small requests (`create` with the largest push target, `get` with 64 mailboxes, `ack`, `delete`,
/// `push`).
const SMALL_BODY: usize = 8 * 1024;

/// Room for the CBOR framing of `put` around the blob.
const PUT_OVERHEAD: usize = 256;

/// Open connections the server serves at once; more wait in the listen backlog.
const MAX_CONNECTIONS: usize = 1024;

/// A TLS handshake must finish within this, like the headers (slowloris).
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

/// The longest any body may take, whatever the configured sizes and rate (and an `Instant` can always add it).
pub const MAX_BODY_TIME: Duration = Duration::from_secs(3600);

/// How long each phase of a request may take and how many connections one client may hold, so that no client can
/// keep the server's [`MAX_CONNECTIONS`] slots from everyone else (MAILBOX §4.7, §15.1). Every phase is bounded: the
/// PROXY header and the TLS handshake ([`HANDSHAKE_TIMEOUT`]), the headers and the quiet time between requests
/// (`headers`), the body (`body_base` + its cap at `body_rate`), the answer (`write_stall`). Waiting for the answer is
/// not: a long poll (`get` with `wait`, at most 30 s) holds its connection while it waits.
#[derive(Debug, Clone)]
pub struct Connections {
    /// Open connections of one address prefix ([`crate::limits::prefix`], the PROXY header's address behind a front)
    /// at once; a connection over it is closed before TLS. A few phones behind one carrier NAT, each with a long poll
    /// and a few requests, stay far below the default.
    pub per_prefix: usize,
    /// The headers of a request must arrive within this, and a kept-alive connection with no next request is closed
    /// after it (hyper's header timer starts again when a connection goes idle).
    pub headers: Duration,
    /// The body of a request must arrive within `body_base` plus its cap at `body_rate`, counted from its headers;
    /// otherwise `408 timeout` and the connection is closed.
    pub body_base: Duration,
    /// The slowest upload the body deadline allows for, in bytes per second.
    pub body_rate: u64,
    /// An answer whose bytes the client stops taking for this long closes the connection.
    pub write_stall: Duration,
}

impl Default for Connections {
    fn default() -> Self {
        Self {
            // A sixteenth of the slots: a client needs 16 networks to fill them, and the front caps each address too
            per_prefix: 64,
            headers: Duration::from_secs(10),
            // 32 kbit/s: the largest `put` (about 96 KiB) gets 34 s, a small request 12 s
            body_base: Duration::from_secs(10),
            body_rate: 4096,
            write_stall: Duration::from_secs(30),
        }
    }
}

impl Connections {
    fn normalized(mut self) -> Self {
        self.per_prefix = self.per_prefix.clamp(1, MAX_CONNECTIONS);
        self.body_rate = self.body_rate.max(1);
        self
    }

    /// The time a body capped at `limit` bytes has after its headers, at most [`MAX_BODY_TIME`].
    pub fn body_time(&self, limit: usize) -> Duration {
        let limit = u64::try_from(limit).unwrap_or(u64::MAX);
        let millis = limit.saturating_mul(1000) / self.body_rate.max(1);
        self.body_base
            .saturating_add(Duration::from_millis(millis))
            .min(MAX_BODY_TIME)
    }
}

/// When a request's headers arrived and how long its body may take: carried in the request's extensions to
/// [`read_body`].
#[derive(Clone)]
struct BodyClock {
    start: tokio::time::Instant,
    timing: Arc<Connections>,
}

async fn read_body(req: Request<Incoming>, limit: usize) -> Result<Bytes> {
    let deadline = match req.extensions().get::<BodyClock>() {
        Some(c) => c.start + c.timing.body_time(limit),
        None => tokio::time::Instant::now() + Connections::default().body_time(limit),
    };
    let collect = Limited::new(req.into_body(), limit).collect();
    // A body that never comes would otherwise hold the connection, and a slot, for as long as the client likes
    let Ok(collected) = tokio::time::timeout_at(deadline, collect).await else {
        return Err(Error::new(code::TIMEOUT, "body did not arrive in time"));
    };
    match collected {
        Ok(b) => Ok(b.to_bytes()),
        Err(e)
            if e.downcast_ref::<http_body_util::LengthLimitError>()
                .is_some() =>
        {
            Err(Error::new(code::TOO_LARGE, "body over the limit"))
        }
        Err(_) => Err(Error::bad("body: read failed")),
    }
}

fn cbor(status: StatusCode, body: Vec<u8>) -> Response<Full<Bytes>> {
    let mut resp = Response::new(Full::new(Bytes::from(body)));
    *resp.status_mut() = status;
    resp.headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/cbor"));
    resp
}

fn error_response(err: &Error) -> Response<Full<Bytes>> {
    let body = wire::encode(&ErrorResp {
        error: err.code.to_owned(),
    })
    .unwrap_or_default();
    let status = StatusCode::from_u16(err.status()).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let mut resp = cbor(status, body);
    if let Some(secs) = err.retry_after {
        resp.headers_mut()
            .insert(RETRY_AFTER, HeaderValue::from(secs));
    }
    resp
}

fn ok<T: serde::Serialize>(value: Result<T>) -> Result<Response<Full<Bytes>>> {
    Ok(cbor(StatusCode::OK, wire::encode(&value?)?))
}

/// The gateway API (`/push/v1/`, MAILBOX §6.3), when this server runs the `push` role.
async fn route_push(
    gw: &Arc<Gateway>,
    peer: SocketAddr,
    op: &str,
    req: Request<Incoming>,
) -> Result<Response<Full<Bytes>>> {
    let ip = peer.ip();
    match (req.method().clone(), op) {
        (Method::GET, "info") => ok(Ok(gw.info())),
        (Method::POST, "verify") => ok(gw.verify(ip, &read_body(req, SMALL_BODY).await?).await),
        (Method::POST, "handles") => ok(gw.handles(ip, &read_body(req, SMALL_BODY).await?)),
        (Method::POST, "wake") => ok(gw.wake_http(ip, &read_body(req, SMALL_BODY).await?).await),
        (_, "info" | "verify" | "handles" | "wake") => {
            Err(Error::new(code::METHOD, "method not allowed"))
        }
        _ => Err(Error::new(code::NOT_FOUND, "no such path")),
    }
}

/// The reason phrase of both lookup answers: `200 Lookup` and `404 Lookup` are status lines of one length, so with
/// bodies of one length (and the same headers) the bytes on the wire do not say whether the name exists. Clients
/// ignore the phrase (RFC 9112 §4).
const LOOKUP_REASON: &[u8] = b"Lookup";

fn lookup_response(answer: Lookup) -> Response<Full<Bytes>> {
    let (status, body) = match answer {
        Lookup::Hit(b) => (StatusCode::OK, b),
        Lookup::Miss(b) => (StatusCode::NOT_FOUND, b),
    };
    let mut resp = cbor(status, body);
    resp.extensions_mut()
        .insert(hyper::ext::ReasonPhrase::from_static(LOOKUP_REASON));
    resp
}

/// The agent catalog (`docs/DIRECTORY.md` §10): JSON from memory, which clients may keep for five minutes.
fn catalog_response(body: Vec<u8>) -> Response<Full<Bytes>> {
    let mut resp = Response::new(Full::new(Bytes::from(body)));
    resp.headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    resp.headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("max-age=300"));
    resp
}

/// The directory API (`/dir/v1/`, D-171), when this server runs the `directory` role.
async fn route_dir(
    d: &Arc<Directory>,
    peer: SocketAddr,
    op: &str,
    req: Request<Incoming>,
) -> Result<Response<Full<Bytes>>> {
    let ip = peer.ip();
    if op == "info" {
        return match *req.method() {
            Method::GET => ok(Ok(d.info())),
            _ => Err(Error::new(code::METHOD, "method not allowed")),
        };
    }
    if op == "catalog" {
        return match *req.method() {
            Method::GET => Ok(catalog_response(d.catalog())),
            _ => Err(Error::new(code::METHOD, "method not allowed")),
        };
    }
    if let Some(id) = op.strip_prefix(antenna_proto::short_invite::QR_ROUTE) {
        return match req.method().clone() {
            Method::GET => Ok(cbor(StatusCode::OK, d.qr_get(ip, id)?)),
            Method::PUT => {
                let body = read_body(req, antenna_proto::short_invite::MAX_SIGNED).await?;
                ok(d.qr_put(ip, id, &body))
            }
            _ => Err(Error::new(code::METHOD, "method not allowed")),
        };
    }
    if let Some(name) = op.strip_prefix("card/") {
        let name = name.to_owned();
        return match req.method().clone() {
            Method::GET => {
                let proof = req
                    .headers()
                    .get(antenna_proto::directory::LOOKUP_POW_HEADER)
                    .and_then(|v| v.to_str().ok())
                    .map(str::to_owned);
                Ok(lookup_response(
                    d.card_lookup(ip, &name, proof.as_deref()).await?,
                ))
            }
            Method::PUT => {
                let body = read_body(req, antenna_proto::request::MAX_CARD_PUT).await?;
                ok(d.card_put(&name, &body))
            }
            _ => Err(Error::new(code::METHOD, "method not allowed")),
        };
    }
    if let Some(name) = op.strip_prefix("profile/") {
        let name = name.to_owned();
        return match req.method().clone() {
            Method::GET => {
                let proof = req
                    .headers()
                    .get(antenna_proto::directory::LOOKUP_POW_HEADER)
                    .and_then(|v| v.to_str().ok())
                    .map(str::to_owned);
                Ok(lookup_response(
                    d.profile_lookup(ip, &name, proof.as_deref()).await?,
                ))
            }
            Method::PUT => {
                let body = read_body(req, antenna_proto::dir_profile::MAX_SIGNED_PROFILE).await?;
                ok(d.profile_put(ip, &name, &body))
            }
            Method::DELETE => {
                let body = read_body(req, antenna_proto::directory::MAX_DELETE_BODY).await?;
                ok(d.profile_delete(ip, &name, &body))
            }
            _ => Err(Error::new(code::METHOD, "method not allowed")),
        };
    }
    let Some(name) = op.strip_prefix("name/") else {
        return Err(Error::new(code::NOT_FOUND, "no such path"));
    };
    let name = name.to_owned();
    match req.method().clone() {
        Method::GET => {
            // A header that is not text is no proof; the directory answers it as a missing one
            let proof = req
                .headers()
                .get(antenna_proto::directory::LOOKUP_POW_HEADER)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            Ok(lookup_response(
                d.lookup(ip, &name, proof.as_deref()).await?,
            ))
        }
        Method::PUT => {
            let body = read_body(req, antenna_proto::directory::MAX_PUT_BODY).await?;
            ok(d.put(ip, &name, &body))
        }
        Method::DELETE => {
            let body = read_body(req, antenna_proto::directory::MAX_DELETE_BODY).await?;
            ok(d.delete(&name, &body))
        }
        _ => Err(Error::new(code::METHOD, "method not allowed")),
    }
}

/// The roles a connection is served by.
#[derive(Clone)]
struct Roles {
    mbx: Arc<Mailbox>,
    gw: Option<Arc<Gateway>>,
    dir: Option<Arc<Directory>>,
}

async fn route(
    roles: &Roles,
    peer: SocketAddr,
    req: Request<Incoming>,
) -> Result<Response<Full<Bytes>>> {
    let mbx = &roles.mbx;
    let ip = peer.ip();
    let path = req.uri().path().to_owned();
    if let (Some(gw), Some(op)) = (&roles.gw, path.strip_prefix("/push/v1/")) {
        return route_push(gw, peer, op, req).await;
    }
    if let (Some(d), Some(op)) = (
        &roles.dir,
        path.strip_prefix(antenna_proto::directory::DIR_API),
    ) {
        return route_dir(d, peer, op, req).await;
    }
    let Some(op) = path.strip_prefix("/mbx/v1/") else {
        return Err(Error::new(code::NOT_FOUND, "no such path"));
    };
    let put_cap = usize::try_from(mbx.limits().blob_max)
        .unwrap_or(usize::MAX)
        .saturating_add(PUT_OVERHEAD);
    match (req.method().clone(), op) {
        (Method::GET, "info") => ok(Ok(mbx.info())),
        (Method::POST, "create") => ok(mbx.create(ip, &read_body(req, SMALL_BODY).await?)),
        (Method::POST, "put") => ok(mbx.put(ip, &read_body(req, put_cap).await?)),
        (Method::POST, "get") => ok(mbx.get(ip, &read_body(req, SMALL_BODY).await?).await),
        (Method::POST, "ack") => ok(mbx.ack(&read_body(req, SMALL_BODY).await?)),
        (Method::POST, "delete") => ok(mbx.delete(&read_body(req, SMALL_BODY).await?)),
        (Method::POST, "push") => ok(mbx.push(&read_body(req, SMALL_BODY).await?)),
        (Method::POST, "qput") => ok(mbx.qput(ip, &read_body(req, SMALL_BODY).await?)),
        (Method::POST, "iput") => ok(mbx.iput(
            ip,
            &read_body(req, put_cap.saturating_add(PUT_OVERHEAD)).await?,
        )),
        (_, "info" | "create" | "put" | "get" | "ack" | "delete" | "push" | "iput" | "qput") => {
            Err(Error::new(code::METHOD, "method not allowed"))
        }
        _ => Err(Error::new(code::NOT_FOUND, "no such path")),
    }
}

/// The operation a path names, for the log: one of the API's own names, never the client's text (a path is the
/// client's to choose and could carry anything).
fn op_name(path: &str) -> &'static str {
    const OPS: [&str; 9] = [
        "info", "create", "put", "get", "ack", "delete", "push", "iput", "qput",
    ];
    const PUSH: [(&str, &str); 4] = [
        ("info", "push-info"),
        ("verify", "verify"),
        ("handles", "handles"),
        ("wake", "wake"),
    ];
    if let Some(op) = path.strip_prefix("/push/v1/") {
        return PUSH
            .into_iter()
            .find(|(o, _)| *o == op)
            .map(|(_, name)| name)
            .unwrap_or("other");
    }
    // Never the name: the directory's routes are logged as two fixed words (D-160)
    if let Some(op) = path.strip_prefix(antenna_proto::directory::DIR_API) {
        return match op {
            "info" => "dir-info",
            "catalog" => "dir-catalog",
            _ if op.starts_with("name/") => "dir-name",
            _ if op.starts_with(antenna_proto::short_invite::QR_ROUTE) => "dir-qr",
            _ if op.starts_with("card/") => "dir-card",
            _ if op.starts_with("profile/") => "dir-profile",
            _ => "other",
        };
    }
    path.strip_prefix("/mbx/v1/")
        .and_then(|op| OPS.into_iter().find(|o| *o == op))
        .unwrap_or("other")
}

async fn handle(
    roles: Roles,
    peer: SocketAddr,
    mut req: Request<Incoming>,
    timing: Arc<Connections>,
) -> Response<Full<Bytes>> {
    let op = op_name(req.uri().path());
    req.extensions_mut().insert(BodyClock {
        start: tokio::time::Instant::now(),
        timing,
    });
    match route(&roles, peer, req).await {
        Ok(resp) => resp,
        Err(e) => {
            // The operation and the code only: never a capability, a blob, a token, a handle, a name, a key or the
            // peer's address (§8.1, Q-M5 a, D-160, D-163, D-171).
            if e.code == code::INTERNAL {
                tracing::warn!(op, "mailbox: {e}");
            } else {
                tracing::debug!(op, code = e.code, "mailbox: refused");
            }
            let mut resp = error_response(&e);
            if e.code == code::TIMEOUT {
                // The rest of the body may still come; nothing more is read on this connection
                resp.headers_mut()
                    .insert(CONNECTION, HeaderValue::from_static("close"));
            }
            resp
        }
    }
}

/// A connection's stream that fails a write which makes no progress for `limit`: a client that stops reading its
/// answers cannot hold the connection, and its slot, while the answer waits in a full send buffer.
struct WriteStall<S> {
    inner: S,
    limit: Duration,
    stalled: Option<Pin<Box<tokio::time::Sleep>>>,
}

impl<S> WriteStall<S> {
    fn new(inner: S, limit: Duration) -> Self {
        Self {
            inner,
            limit,
            stalled: None,
        }
    }

    /// Passes a write's result on; a pending write starts (or keeps) the stall timer and fails when it runs out.
    fn check<T>(
        &mut self,
        cx: &mut Context<'_>,
        r: Poll<std::io::Result<T>>,
    ) -> Poll<std::io::Result<T>> {
        if r.is_ready() {
            self.stalled = None;
            return r;
        }
        let limit = self.limit;
        let timer = self
            .stalled
            .get_or_insert_with(|| Box::pin(tokio::time::sleep(limit)));
        match timer.as_mut().poll(cx) {
            Poll::Ready(()) => Poll::Ready(Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "the client took no bytes of the answer",
            ))),
            Poll::Pending => Poll::Pending,
        }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for WriteStall<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for WriteStall<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_write(cx, buf);
        this.check(cx, r)
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[std::io::IoSlice<'_>],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_write_vectored(cx, bufs);
        this.check(cx, r)
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_flush(cx);
        this.check(cx, r)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_shutdown(cx);
        this.check(cx, r)
    }
}

/// The open connections of each address prefix.
struct PrefixSlots {
    cap: usize,
    open: Mutex<HashMap<Vec<u8>, usize>>,
}

/// One open connection of a prefix, given back when the connection ends, however it ends.
struct PrefixSlot {
    slots: Arc<PrefixSlots>,
    prefix: Vec<u8>,
}

impl PrefixSlots {
    /// A slot for a connection from `ip`; `None` when its prefix already holds `cap` connections.
    fn take(self: &Arc<Self>, ip: IpAddr) -> Option<PrefixSlot> {
        let prefix = crate::limits::prefix(ip);
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        let n = open.entry(prefix.clone()).or_insert(0);
        if *n >= self.cap {
            return None;
        }
        *n += 1;
        Some(PrefixSlot {
            slots: self.clone(),
            prefix,
        })
    }
}

impl Drop for PrefixSlot {
    fn drop(&mut self) {
        let mut open = self
            .slots
            .open
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(n) = open.get_mut(&self.prefix) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                open.remove(&self.prefix);
            }
        }
    }
}

async fn serve_connection<S>(io: S, roles: Roles, peer: SocketAddr, timing: Arc<Connections>)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let headers = timing.headers;
    let io = WriteStall::new(io, timing.write_stall);
    let svc = service_fn(move |req| {
        let roles = roles.clone();
        let timing = timing.clone();
        async move { Ok::<_, Infallible>(handle(roles, peer, req, timing).await) }
    });
    // A slow client cannot hold a connection by trickling headers (slowloris), nor by keeping it open and quiet
    // between requests: hyper starts the header timer again whenever the connection goes idle.
    let conn = http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(headers)
        .max_buf_size(64 * 1024)
        .serve_connection(TokioIo::new(io), svc);
    let _ = conn.await;
}

/// Finishes the TLS handshake of one connection. A TLS-ALPN-01 validation (only with ACME) gets the challenge
/// configuration and is closed after its handshake: nothing is read on it, so `None` (D-149).
async fn handshake(
    stream: tokio::net::TcpStream,
    tls: Tls,
) -> Option<tokio_rustls::server::TlsStream<tokio::net::TcpStream>> {
    let start = match LazyConfigAcceptor::new(rustls::server::Acceptor::default(), stream).await {
        Ok(start) => start,
        Err(e) => {
            tracing::debug!("mailbox: tls hello: {e}");
            return None;
        }
    };
    if let Some(challenge) = &tls.challenge
        && crate::acme::is_challenge(start.client_hello().alpn())
    {
        match start.into_stream(challenge.clone()).await {
            Ok(_) => tracing::debug!("mailbox: answered a TLS-ALPN-01 validation"),
            Err(e) => tracing::debug!("mailbox: TLS-ALPN-01 validation: {e}"),
        }
        return None;
    }
    match start.into_stream(tls.config).await {
        Ok(stream) => Some(stream),
        // A client that offers no TLS 1.3 or no X25519MLKEM768 ends here (D-148)
        Err(e) => {
            tracing::debug!("mailbox: tls handshake: {e}");
            None
        }
    }
}

/// What a connection passes before the HTTP layer.
pub struct Front {
    /// TLS of the mailbox API; `None`: plain HTTP (in-process test servers only).
    pub tls: Option<Tls>,
    /// A PROXY protocol v2 header comes first ([`crate::proxy`], D-161).
    pub proxy_protocol: bool,
    /// The `push` role's gateway API under `/push/v1/` (D-163).
    pub gateway: Option<Arc<Gateway>>,
    /// The `directory` role's API under `/dir/v1/` (D-171).
    pub directory: Option<Arc<Directory>>,
    /// The time limits of each phase and the per-prefix connection cap.
    pub connections: Connections,
}

/// The client's address: from the PROXY header when the front sends one, else the connection's own. `None`: the
/// header is missing or malformed, and the connection is closed (it is not logged with any address).
async fn client_addr(
    stream: &mut tokio::net::TcpStream,
    peer: SocketAddr,
    proxy_protocol: bool,
) -> Option<SocketAddr> {
    if !proxy_protocol {
        return Some(peer);
    }
    match crate::proxy::read(stream).await {
        Ok(addr) => Some(addr.unwrap_or(peer)),
        Err(e) => {
            tracing::debug!("mailbox: {e}");
            None
        }
    }
}

/// Serves the mailbox API on `listener`, over TLS when `front.tls` is given, until the task is aborted; aborting it
/// closes every open connection.
pub async fn serve(listener: TcpListener, front: Front, mbx: Arc<Mailbox>) {
    let Front {
        tls,
        proxy_protocol,
        gateway,
        directory,
        connections,
    } = front;
    let timing = Arc::new(connections.normalized());
    let per_prefix = Arc::new(PrefixSlots {
        cap: timing.per_prefix,
        open: Mutex::new(HashMap::new()),
    });
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    let mut conns = JoinSet::new();
    loop {
        while conns.try_join_next().is_some() {}
        let Ok(permit) = slots.clone().acquire_owned().await else {
            return;
        };
        let (mut stream, peer) = match listener.accept().await {
            Ok(x) => x,
            Err(e) => {
                tracing::warn!("mailbox: accept: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let roles = Roles {
            mbx: mbx.clone(),
            gw: gateway.clone(),
            dir: directory.clone(),
        };
        let tls = tls.clone();
        let timing = timing.clone();
        let per_prefix = per_prefix.clone();
        conns.spawn(async move {
            let _permit = permit;
            // The PROXY header and the whole TLS handshake, the hello included, within one limit (slowloris)
            let deadline = tokio::time::Instant::now() + HANDSHAKE_TIMEOUT;
            let peer = match tokio::time::timeout_at(
                deadline,
                client_addr(&mut stream, peer, proxy_protocol),
            )
            .await
            {
                Ok(Some(peer)) => peer,
                Ok(None) => return,
                Err(_) => {
                    tracing::debug!("mailbox: proxy header timed out");
                    return;
                }
            };
            // One client's share of the slots, counted on its real address before any TLS work; closing at once
            // costs it nothing to retry, but it cannot hold more than its share
            let Some(_prefix_slot) = per_prefix.take(peer.ip()) else {
                tracing::debug!("mailbox: closed a connection over its prefix's cap");
                return;
            };
            match tls {
                Some(tls) => {
                    match tokio::time::timeout_at(deadline, handshake(stream, tls)).await {
                        Ok(Some(stream)) => serve_connection(stream, roles, peer, timing).await,
                        Ok(None) => {}
                        Err(_) => tracing::debug!("mailbox: tls handshake timed out"),
                    }
                }
                None => serve_connection(stream, roles, peer, timing).await,
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    #[test]
    fn a_body_gets_its_base_time_plus_its_cap_at_the_slowest_rate() {
        let c = Connections::default();
        // The largest `put` at 32 kbit/s, and a small request
        assert_eq!(
            c.body_time(98_304 + PUT_OVERHEAD),
            Duration::from_millis(34_062)
        );
        assert_eq!(c.body_time(SMALL_BODY), Duration::from_secs(12));
        let zero = Connections {
            body_rate: 0,
            ..Connections::default()
        }
        .normalized();
        assert_eq!(zero.body_time(usize::MAX), MAX_BODY_TIME);
    }

    #[tokio::test]
    async fn a_write_the_peer_never_takes_fails_after_the_stall_limit() {
        let (ours, _theirs) = tokio::io::duplex(64);
        let mut io = WriteStall::new(ours, Duration::from_millis(200));
        let started = tokio::time::Instant::now();
        let err = tokio::time::timeout(Duration::from_secs(5), io.write_all(&[0u8; 4096]))
            .await
            .expect("the write ends")
            .expect_err("the peer reads nothing");
        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        let took = started.elapsed();
        assert!(
            took >= Duration::from_millis(200) && took < Duration::from_secs(2),
            "{took:?}"
        );
    }

    #[tokio::test]
    async fn a_slow_reader_that_keeps_taking_bytes_is_not_cut() {
        use tokio::io::AsyncReadExt;
        let (ours, mut theirs) = tokio::io::duplex(64);
        let mut io = WriteStall::new(ours, Duration::from_millis(300));
        let reader = tokio::spawn(async move {
            let mut got = 0;
            let mut buf = [0u8; 64];
            while got < 1024 {
                tokio::time::sleep(Duration::from_millis(20)).await;
                got += theirs.read(&mut buf).await.expect("read");
            }
        });
        // 16 pauses of 20 ms each: longer than the limit in all, never longer than it at once
        io.write_all(&[0u8; 1024])
            .await
            .expect("progress resets the timer");
        reader.await.expect("reader");
    }

    #[test]
    fn a_prefix_holds_at_most_its_cap_and_gets_slots_back() {
        let slots = Arc::new(PrefixSlots {
            cap: 2,
            open: Mutex::new(HashMap::new()),
        });
        let a: IpAddr = "203.0.113.7".parse().expect("ip");
        let same: IpAddr = "203.0.113.99".parse().expect("ip");
        let other: IpAddr = "198.51.100.1".parse().expect("ip");
        let one = slots.take(a).expect("first");
        let _two = slots.take(same).expect("second");
        assert!(slots.take(a).is_none(), "the /24 is full");
        assert!(
            slots.take(other).is_some(),
            "another network has its own share"
        );
        drop(one);
        assert!(
            slots.take(a).is_some(),
            "a closed connection gives its slot back"
        );
        drop(_two);
    }
}
