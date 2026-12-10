// SPDX-License-Identifier: AGPL-3.0-only
//! A fake Apple Push Notification service for the push role's tests (D-163): HTTP/2 without TLS (prior knowledge) on
//! loopback, which records every push and checks its provider token with the key's public half. A token marked gone
//! gets Apple's 410 `Unregistered`.

use std::collections::HashSet;
use std::convert::Infallible;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aws_lc_rs::rand::SystemRandom;
use aws_lc_rs::signature::{
    ECDSA_P256_SHA256_FIXED, ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair,
    UnparsedPublicKey,
};
use data_encoding::BASE64URL_NOPAD;
use http_body_util::{BodyExt, Full};
use hyper::body::{Bytes, Incoming};
use hyper::{Request, Response};
use hyper_util::rt::{TokioExecutor, TokioIo};

/// The key ID and team ID the tests configure.
pub const KEY_ID: &str = "ABCDE12345";
pub const TEAM_ID: &str = "TEAM123456";

/// One push as the fake received it.
#[derive(Debug, Clone)]
pub struct Pushed {
    /// The device token from the path.
    pub token: String,
    /// `apns-push-type`, `apns-topic`, `apns-collapse-id`, `apns-priority`.
    pub push_type: String,
    pub topic: String,
    pub collapse: String,
    pub priority: String,
    /// `apns-expiration`, Unix seconds.
    pub expiration: u64,
    /// The body exactly as sent.
    pub body: String,
    /// The provider token verified against the key, with the right `kid` and `iss`.
    pub token_ok: bool,
}

impl Pushed {
    /// The verification code of a code push (`c`, base64url).
    pub fn code(&self) -> Option<[u8; 16]> {
        let v: serde_json::Value = serde_json::from_str(&self.body).ok()?;
        let c = BASE64URL_NOPAD
            .decode(v.get("c")?.as_str()?.as_bytes())
            .ok()?;
        <[u8; 16]>::try_from(c.as_slice()).ok()
    }
}

/// The running fake.
pub struct FakeApns {
    pub addr: SocketAddr,
    pushes: Arc<Mutex<Vec<Pushed>>>,
    gone: Arc<Mutex<HashSet<String>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for FakeApns {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// A fresh APNs key, written as Apple gives it (a PKCS#8 PEM `.p8`), owner-only; its public key for the checks.
pub fn key_file(dir: &Path) -> (PathBuf, Vec<u8>) {
    let doc = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &SystemRandom::new())
        .expect("key");
    let pair =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, doc.as_ref()).expect("parse");
    let pem = format!(
        "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
        data_encoding::BASE64.encode(doc.as_ref())
    );
    let path = dir.join(format!("AuthKey_{KEY_ID}.p8"));
    std::fs::write(&path, pem).expect("write key");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).expect("chmod");
    }
    (path, pair.public_key().as_ref().to_vec())
}

fn token_ok(auth: &str, public: &[u8]) -> bool {
    let Some(jwt) = auth.strip_prefix("bearer ") else {
        return false;
    };
    let parts: Vec<&str> = jwt.split('.').collect();
    let [h, c, s] = parts.as_slice() else {
        return false;
    };
    let (Ok(hb), Ok(cb), Ok(sig)) = (
        BASE64URL_NOPAD.decode(h.as_bytes()),
        BASE64URL_NOPAD.decode(c.as_bytes()),
        BASE64URL_NOPAD.decode(s.as_bytes()),
    ) else {
        return false;
    };
    let (Ok(header), Ok(claims)) = (
        serde_json::from_slice::<serde_json::Value>(&hb),
        serde_json::from_slice::<serde_json::Value>(&cb),
    ) else {
        return false;
    };
    header["alg"] == "ES256"
        && header["kid"] == KEY_ID
        && claims["iss"] == TEAM_ID
        && claims["iat"].as_u64().is_some()
        && UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, public)
            .verify(format!("{h}.{c}").as_bytes(), &sig)
            .is_ok()
}

async fn serve(
    req: Request<Incoming>,
    public: Arc<Vec<u8>>,
    pushes: Arc<Mutex<Vec<Pushed>>>,
    gone: Arc<Mutex<HashSet<String>>>,
) -> Result<Response<Full<Bytes>>, Infallible> {
    let header = |n: &str| {
        req.headers()
            .get(n)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_owned()
    };
    let token = req
        .uri()
        .path()
        .strip_prefix("/3/device/")
        .unwrap_or_default()
        .to_owned();
    let auth = header("authorization");
    let mut p = Pushed {
        token: token.clone(),
        push_type: header("apns-push-type"),
        topic: header("apns-topic"),
        collapse: header("apns-collapse-id"),
        priority: header("apns-priority"),
        expiration: header("apns-expiration").parse().unwrap_or(0),
        body: String::new(),
        token_ok: token_ok(&auth, &public),
    };
    let body = req
        .into_body()
        .collect()
        .await
        .map(|b| b.to_bytes())
        .unwrap_or_default();
    p.body = String::from_utf8_lossy(&body).into_owned();
    pushes.lock().unwrap().push(p);
    let resp = if gone.lock().unwrap().contains(&token) {
        let mut r = Response::new(Full::new(Bytes::from_static(
            br#"{"reason":"Unregistered","timestamp":1}"#,
        )));
        *r.status_mut() = hyper::StatusCode::GONE;
        r
    } else {
        Response::new(Full::new(Bytes::new()))
    };
    Ok(resp)
}

impl FakeApns {
    /// A fake that checks provider tokens against `public`.
    pub async fn start(public: Vec<u8>) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let pushes = Arc::new(Mutex::new(Vec::new()));
        let gone = Arc::new(Mutex::new(HashSet::new()));
        let public = Arc::new(public);
        let (p, g) = (pushes.clone(), gone.clone());
        let task = tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let (public, p, g) = (public.clone(), p.clone(), g.clone());
                tokio::spawn(async move {
                    let svc = hyper::service::service_fn(move |req| {
                        serve(req, public.clone(), p.clone(), g.clone())
                    });
                    let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new())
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

    /// The endpoint the gateway is pointed at.
    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    /// Every push so far.
    pub fn pushes(&self) -> Vec<Pushed> {
        self.pushes.lock().unwrap().clone()
    }

    /// From now on `token` gets 410 `Unregistered`.
    pub fn set_gone(&self, token: &str) {
        self.gone.lock().unwrap().insert(token.to_owned());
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
