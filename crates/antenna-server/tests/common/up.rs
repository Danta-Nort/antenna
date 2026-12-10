// SPDX-License-Identifier: AGPL-3.0-only
//! A fake UnifiedPush push server (an RFC 8030 endpoint, as a distributor such as ntfy runs) for the push role's tests
//! (D-169): HTTP/1.1 without TLS on loopback, which records every push with all its headers and its body. An endpoint
//! marked gone gets 410. The device's side is [`Device`]: the app's Web Push keys, which decrypt what was pushed with
//! the same crate the gateway encrypts with.

use std::collections::HashSet;
use std::convert::Infallible;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use http_body_util::{BodyExt, Full};
use hyper::body::{Bytes, Incoming};
use hyper::{Request, Response};
use hyper_util::rt::TokioIo;
use web_push_native::p256::SecretKey;
use web_push_native::p256::elliptic_curve::sec1::ToEncodedPoint;

/// One push as the fake received it.
#[derive(Debug, Clone)]
pub struct Pushed {
    /// The path and query of the endpoint.
    pub path: String,
    /// Every header, names in lower case, in the order received.
    pub headers: Vec<(String, String)>,
    /// The body exactly as sent.
    pub body: Vec<u8>,
}

impl Pushed {
    /// One header's value.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(n, _)| n == name)
            .map(|(_, v)| v.as_str())
    }
}

/// An app's Web Push keys: the private key stays here, `p256dh` and `auth` go to the gateway.
pub struct Device {
    secret: SecretKey,
    pub auth: [u8; 16],
}

impl Device {
    /// Fresh keys.
    pub fn new() -> Self {
        // The RNG of the crate's own curve library, so the daemon's tests need nothing more to include this file
        use web_push_native::p256::elliptic_curve::rand_core::{OsRng, RngCore};
        let mut auth = [0u8; 16];
        OsRng.fill_bytes(&mut auth);
        Self {
            secret: SecretKey::random(&mut OsRng),
            auth,
        }
    }

    /// The public key, uncompressed (65 bytes).
    pub fn p256dh(&self) -> Vec<u8> {
        self.secret
            .public_key()
            .to_encoded_point(false)
            .as_bytes()
            .to_vec()
    }

    /// The plaintext of an RFC 8291 message to this device; `None` when it does not decrypt.
    pub fn decrypt(&self, body: &[u8]) -> Option<Vec<u8>> {
        web_push_native::decrypt(body.to_vec(), &self.secret, &self.auth.into()).ok()
    }
}

/// The running fake.
pub struct FakeUp {
    pub addr: SocketAddr,
    pushes: Arc<Mutex<Vec<Pushed>>>,
    gone: Arc<Mutex<HashSet<String>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for FakeUp {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn serve(
    req: Request<Incoming>,
    pushes: Arc<Mutex<Vec<Pushed>>>,
    gone: Arc<Mutex<HashSet<String>>>,
) -> Result<Response<Full<Bytes>>, Infallible> {
    let path = req
        .uri()
        .path_and_query()
        .map(|p| p.as_str().to_owned())
        .unwrap_or_default();
    let headers = req
        .headers()
        .iter()
        .map(|(n, v)| {
            (
                n.as_str().to_ascii_lowercase(),
                v.to_str().unwrap_or_default().to_owned(),
            )
        })
        .collect();
    let body = req
        .into_body()
        .collect()
        .await
        .map(|b| b.to_bytes().to_vec())
        .unwrap_or_default();
    let is_gone = gone.lock().unwrap().contains(&path);
    pushes.lock().unwrap().push(Pushed {
        path,
        headers,
        body,
    });
    let mut r = Response::new(Full::new(Bytes::new()));
    *r.status_mut() = if is_gone {
        hyper::StatusCode::GONE
    } else {
        hyper::StatusCode::CREATED
    };
    Ok(r)
}

impl FakeUp {
    /// A fake on a loopback port.
    pub async fn start() -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let pushes = Arc::new(Mutex::new(Vec::new()));
        let gone = Arc::new(Mutex::new(HashSet::new()));
        let (p, g) = (pushes.clone(), gone.clone());
        let task = tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let (p, g) = (p.clone(), g.clone());
                tokio::spawn(async move {
                    let svc =
                        hyper::service::service_fn(move |req| serve(req, p.clone(), g.clone()));
                    let _ = hyper::server::conn::http1::Builder::new()
                        .serve_connection(TokioIo::new(stream), svc)
                        .await;
                });
            }
        });
        Self {
            addr,
            pushes,
            gone,
            task,
        }
    }

    /// An endpoint on the fake, as a distributor would hand one to an app.
    pub fn endpoint(&self, name: &str) -> String {
        format!("http://{}/{name}?up=1", self.addr)
    }

    /// Every push so far.
    pub fn pushes(&self) -> Vec<Pushed> {
        self.pushes.lock().unwrap().clone()
    }

    /// From now on the endpoint `name` gets 410.
    pub fn set_gone(&self, name: &str) {
        self.gone.lock().unwrap().insert(format!("/{name}?up=1"));
    }

    /// Waits until at least `n` pushes arrived (at most `timeout`), then returns them all.
    pub async fn wait_for(&self, n: usize, timeout: Duration) -> Vec<Pushed> {
        let start = tokio::time::Instant::now();
        loop {
            let p = self.pushes();
            if p.len() >= n || start.elapsed() >= timeout {
                return p;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }
}
