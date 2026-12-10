// SPDX-License-Identifier: AGPL-3.0-only
//! Waking a mailbox's device (MAILBOX §6.4, D-163): when a `put` asks for it (`notify`) and the mailbox has a push
//! target, the mailbox hands the target's handle to its gateway, at most once every 2 s per mailbox (more are merged
//! into one that follows when the 2 s are over); a gateway that answers `gone` makes the mailbox drop the target.
//!
//! **In process or over HTTPS.** The gateway this server runs itself ([`crate::push`]) is called in process: the same
//! function `/push/v1/wake` calls, with no socket, no TLS and no second copy of the handle in a request. A gateway
//! elsewhere is called over `/push/v1/wake`, only when the operator listed it (`--push-gateway`): a recipient chooses
//! its target's gateway, and a server that posted to any URL a client named would let clients make it post into the
//! operator's own network. A target naming another gateway is kept (MAILBOX §4.6 accepts any) and never woken; the
//! gateways this server wakes are in its `info` (`gateways`), so a client sees that first.
//!
//! **A call** (D-209): a `put` that says `call` asks the gateway to ring the device with a VoIP push when its handle
//! carries a VoIP token. Calls are merged apart from messages (a message never holds a call back by 2 s); a gateway
//! elsewhere that predates D-209 refuses the field, and is asked again for the usual wake.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use crate::error::{Error, Result};
use crate::push::{COLLAPSE, Gateway, Woken};
use crate::store::Store;
use crate::wire::PushTarget;

/// A wake over HTTPS gives up after this.
const REMOTE_TIMEOUT: Duration = Duration::from_secs(10);

/// The gateway a target names, compared as a base URL with its final `/`.
pub fn normalized(url: &str) -> String {
    if url.ends_with('/') {
        url.to_owned()
    } else {
        format!("{url}/")
    }
}

struct BoxWake {
    last: Option<Instant>,
    pending: bool,
}

/// Wakes the devices of this server's mailboxes.
pub struct Waker {
    /// This server's own gateway and the URL clients name it by.
    own: Option<(String, Arc<Gateway>)>,
    /// Gateways elsewhere this server may call, by base URL.
    remote: Vec<String>,
    http: Option<reqwest::Client>,
    store: Arc<Mutex<Store>>,
    /// The 2 s windows by mailbox and kind (a call or not).
    boxes: Mutex<HashMap<(i64, bool), BoxWake>>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The client for gateways elsewhere: Antenna servers, so TLS 1.3 with `X25519MLKEM768` only as between a node and a
/// mailbox (D-148), checked against the Mozilla roots; `http://` only to a loopback address (tests).
fn remote_client() -> Result<reqwest::Client> {
    let mut roots = rustls::RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let mut tls = rustls::ClientConfig::builder_with_provider(crate::tls::provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| Error::internal("wake: tls", e))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"http/1.1".to_vec()];
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .http1_only()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(REMOTE_TIMEOUT)
        .build()
        .map_err(|e| Error::internal("wake: http client", e))
}

/// A gateway URL this server may be told to call: `https://`, or `http://` to a loopback address.
pub fn remote_allowed(url: &str) -> bool {
    crate::push::apns::endpoint_allowed(url)
}

impl Waker {
    /// The waker of this server: its own gateway (with the URL clients name it by) and the gateways elsewhere it may
    /// call.
    pub fn new(
        own: Option<(String, Arc<Gateway>)>,
        remote: &[String],
        store: Arc<Mutex<Store>>,
    ) -> Result<Self> {
        let mut list = Vec::new();
        for r in remote {
            if !remote_allowed(r) {
                return Err(Error::bad(format!(
                    "push gateway {r}: https://…, or http:// to a loopback address"
                )));
            }
            list.push(normalized(r));
        }
        let http = if list.is_empty() {
            None
        } else {
            Some(remote_client()?)
        };
        Ok(Self {
            own: own.map(|(u, g)| (normalized(&u), g)),
            remote: list,
            http,
            store,
            boxes: Mutex::new(HashMap::new()),
        })
    }

    /// The gateways this server wakes devices through (`info`).
    pub fn gateways(&self) -> Vec<String> {
        let mut out: Vec<String> = self.own.iter().map(|(u, _)| u.clone()).collect();
        out.extend(self.remote.iter().cloned());
        out
    }

    /// A `put` with `notify` stored a blob in the mailbox `id`, whose push target is `target`; `call` when it rings a
    /// call (D-209).
    pub fn wake(self: &Arc<Self>, id: i64, target: PushTarget, call: bool) {
        let now = Instant::now();
        let wait = {
            let mut boxes = lock(&self.boxes);
            let b = boxes.entry((id, call)).or_insert(BoxWake {
                last: None,
                pending: false,
            });
            if b.pending {
                return;
            }
            match b.last.map(|l| now.saturating_duration_since(l)) {
                Some(since) if since < COLLAPSE => {
                    b.pending = true;
                    Some(COLLAPSE.saturating_sub(since))
                }
                _ => {
                    b.last = Some(now);
                    None
                }
            }
        };
        let me = self.clone();
        tokio::spawn(async move {
            let target = match wait {
                None => Some(target),
                Some(wait) => {
                    tokio::time::sleep(wait).await;
                    if let Some(b) = lock(&me.boxes).get_mut(&(id, call)) {
                        b.pending = false;
                        b.last = Some(Instant::now());
                    }
                    // The target as it is now: the recipient may have replaced or removed it in the meantime
                    lock(&me.store).push_by_id(id).ok().flatten()
                }
            };
            if let Some(target) = target {
                me.send(id, target, call).await;
            }
        });
    }

    async fn send(&self, id: i64, target: PushTarget, call: bool) {
        let gateway = normalized(&target.gateway);
        let woken = match &self.own {
            Some((own, g)) if *own == gateway => g.wake(&target.handle, call).await,
            _ if self.remote.contains(&gateway) => {
                self.remote(&gateway, &target.handle, call).await
            }
            _ => {
                tracing::debug!("wake: the target's gateway is not one this server calls");
                return;
            }
        };
        match woken {
            Woken::Ok => {}
            Woken::Gone => {
                let cleared = lock(&self.store).clear_push(id, &target.handle);
                if let Err(e) = cleared {
                    tracing::warn!("wake: {e}");
                }
            }
            other => tracing::debug!("wake: {other:?}"),
        }
    }

    async fn remote(&self, gateway: &str, handle: &[u8], call: bool) -> Woken {
        let Some(http) = &self.http else {
            return Woken::Failed;
        };
        let mut call = call;
        loop {
            let Ok(body) = antenna_proto::to_cbor(&crate::push::wire::WakeReq {
                v: crate::push::wire::VERSION,
                handle: serde_bytes::ByteBuf::from(handle.to_vec()),
                call,
            }) else {
                return Woken::Failed;
            };
            let resp = http
                .post(format!("{gateway}push/v1/wake"))
                .header("content-type", "application/cbor")
                .body(body)
                .send()
                .await;
            return match resp.map(|r| r.status().as_u16()) {
                Ok(200) => Woken::Ok,
                Ok(410) => Woken::Gone,
                Ok(429) => Woken::RateLimited,
                Ok(404) => Woken::Unknown,
                // A gateway before D-209 refuses `call` as an unknown field: the usual wake still reaches the phone
                Ok(400) if call => {
                    call = false;
                    continue;
                }
                _ => Woken::Failed,
            };
        }
    }

    /// Forgets the 2 s windows that have ended.
    pub fn gc(&self) {
        let now = Instant::now();
        lock(&self.boxes).retain(|_, b| {
            b.pending
                || b.last
                    .is_some_and(|l| now.saturating_duration_since(l) < COLLAPSE)
        });
    }
}
