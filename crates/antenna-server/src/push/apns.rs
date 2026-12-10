// SPDX-License-Identifier: AGPL-3.0-only
//! The client of the Apple Push Notification service (MAILBOX §6.4, §6.5): HTTP/2 to Apple's provider API with token
//! authentication, carrying only the constant payloads of the gateway: a wake, a verification code, and a call's VoIP
//! push (D-209).
//!
//! No APNs crate (D-163): `a2` 0.10.0, the one maintained Rust client of the past, was last released in 2024-05 and
//! brings a second rustls (0.22) with ring or OpenSSL, and cannot be pointed at a test endpoint. What is left is small
//! and made of what the build already has: reqwest over HTTP/2 (`h2` was already in the tree through hyper), rustls
//! with aws-lc-rs, and the provider token, a JSON Web Token signed with ES256 (ECDSA P-256 with SHA-256, RFC 7518
//! §3.4) by aws-lc-rs's `EcdsaKeyPair`, the signer the core already uses for owner keys (D-102). No cryptography of our
//! own: the token is a base64url encoding around that signature.
//!
//! The key is the publisher's: the `.p8` file from the Apple Developer account, read from a path in the server's
//! configuration, owner-only (refused otherwise, like `ssh` refuses an open private key), never logged. Nothing about
//! a device (its token) is logged either: a failure is logged by its HTTP status and Apple's reason, a fixed word.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use aws_lc_rs::rand::SystemRandom;
use aws_lc_rs::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair};
use data_encoding::BASE64URL_NOPAD;
use rustls::pki_types::PrivateKeyDer;
use rustls::pki_types::pem::PemObject;

use crate::error::{Error, Result};

/// Apple's production endpoint: TestFlight and App Store builds.
pub const PRODUCTION: &str = "https://api.push.apple.com";
/// Apple's development endpoint: builds signed with `aps-environment` `development`.
pub const SANDBOX: &str = "https://api.sandbox.push.apple.com";

/// Apple refuses a provider token older than an hour and one refreshed more often than every 20 minutes.
const TOKEN_EVERY_S: u64 = 40 * 60;
/// A notification that cannot be delivered within a day is dropped by Apple (§6.4 `apns-expiration: +1 day`).
const EXPIRATION_S: u64 = 86_400;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
/// Apple's error answers are a small JSON object.
const MAX_ANSWER: usize = 4096;

/// The body of a wake (§6.4): the same bytes every time, so Apple learns nothing but "Antenna was woken". The text
/// is a key into the app's own `Localizable.strings`, shown in the phone's language.
pub const WAKE_BODY: &str = r#"{"aps":{"alert":{"loc-key":"NEW_MESSAGE"},"mutable-content":1}}"#;

/// The body of a call's VoIP push (D-209): constant like the wake's, so Apple learns only "Antenna was woken for a
/// call". The app reports a call to CallKit before it knows who calls, then reads its mailboxes for the ring.
pub const CALL_BODY: &str = r#"{"aps":{}}"#;

/// A call's ring is stale after a minute (PROTOCOL §26.9, `CALL_RING_FRESH_MS`): Apple keeps a VoIP push no longer, so
/// a phone that comes back into coverage later does not ring for a call that is over.
const CALL_EXPIRATION_S: u64 = 60;

/// The topic of VoIP pushes: the bundle id with `.voip` appended (Apple, "Sending notification requests to APNs").
fn voip_topic(app: &str) -> String {
    format!("{app}.voip")
}

/// How the gateway authenticates with Apple and where it sends.
#[derive(Debug, Clone)]
pub struct Options {
    /// The `.p8` key file (PKCS#8 PEM), owner-only.
    pub key_file: PathBuf,
    /// The key's ID (10 characters, from the Apple Developer account).
    pub key_id: String,
    /// The team ID (10 characters).
    pub team_id: String,
    /// The production endpoint ([`PRODUCTION`]; a test may name a fake one).
    pub production: String,
    /// The development endpoint ([`SANDBOX`]).
    pub sandbox: String,
}

impl Options {
    /// Apple's own endpoints with this key.
    pub fn apple(key_file: PathBuf, key_id: String, team_id: String) -> Self {
        Self {
            key_file,
            key_id,
            team_id,
            production: PRODUCTION.into(),
            sandbox: SANDBOX.into(),
        }
    }
}

pub use super::Push;

/// How Apple answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Sent {
    /// Accepted.
    Ok,
    /// The token is no longer valid for this app (410, or a token that is not one of this environment's): the
    /// target is useless and goes.
    Gone,
    /// Apple asks to slow down for this device (429).
    TooMany,
    /// Anything else: Apple's reason or a network failure, for the log.
    Failed(String),
}

/// An endpoint the client may use: `https://`, or `http://` to a loopback address for a fake service in the tests
/// (prior-knowledge HTTP/2 without TLS; nothing leaves the machine).
pub fn endpoint_allowed(url: &str) -> bool {
    if url.starts_with("https://") {
        return !url.contains('#') && !url.contains('@');
    }
    let Some(rest) = url.strip_prefix("http://") else {
        return false;
    };
    let authority = rest.split('/').next().unwrap_or_default();
    authority
        .parse::<std::net::SocketAddr>()
        .is_ok_and(|a| a.ip().is_loopback())
}

/// The APNs client.
pub struct Apns {
    key: EcdsaKeyPair,
    key_id: String,
    team_id: String,
    production: String,
    sandbox: String,
    http: reqwest::Client,
    /// The provider token and when it was made (Unix seconds).
    token: Mutex<Option<(u64, String)>>,
}

fn now_s() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Reads the key file: owner-only on Unix, PKCS#8 PEM with a P-256 key.
fn load_key(path: &Path) -> Result<EcdsaKeyPair> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let meta =
            std::fs::metadata(path).map_err(|e| Error::bad(format!("apns: the key file: {e}")))?;
        if meta.permissions().mode() & 0o077 != 0 {
            return Err(Error::bad(
                "apns: the key file is readable by others; make it owner-only (chmod 600)",
            ));
        }
    }
    let pem = zeroize::Zeroizing::new(
        std::fs::read(path).map_err(|e| Error::bad(format!("apns: the key file: {e}")))?,
    );
    let der = PrivateKeyDer::from_pem_slice(&pem)
        .map_err(|_| Error::bad("apns: the key file is not a PEM private key"))?;
    let PrivateKeyDer::Pkcs8(der) = der else {
        return Err(Error::bad(
            "apns: the key is not PKCS#8 (the .p8 file Apple gives)",
        ));
    };
    EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, der.secret_pkcs8_der())
        .map_err(|_| Error::bad("apns: the key is not an ECDSA P-256 key"))
}

fn ten_chars(what: &str, v: &str) -> Result<()> {
    if v.len() == 10 && v.chars().all(|c| c.is_ascii_alphanumeric()) {
        Ok(())
    } else {
        Err(Error::bad(format!("apns: {what} is 10 letters and digits")))
    }
}

/// The HTTP/2 client: rustls with aws-lc-rs and the Mozilla roots (Apple's certificates chain to a public authority),
/// ALPN `h2` only, no proxy from the environment, no redirects.
fn http_client() -> Result<reqwest::Client> {
    let mut roots = rustls::RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = std::sync::Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut tls = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| Error::internal("apns: tls", e))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"h2".to_vec()];
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .http2_prior_knowledge()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(CONNECT_TIMEOUT)
        .timeout(REQUEST_TIMEOUT)
        .pool_idle_timeout(Duration::from_secs(600))
        .build()
        .map_err(|e| Error::internal("apns: http client", e))
}

impl Apns {
    /// The client with this key and these endpoints.
    pub fn new(opts: &Options) -> Result<Self> {
        ten_chars("the key ID", &opts.key_id)?;
        ten_chars("the team ID", &opts.team_id)?;
        for e in [&opts.production, &opts.sandbox] {
            if !endpoint_allowed(e) {
                return Err(Error::bad(
                    "apns: an endpoint is https://, or http:// to loopback for a test",
                ));
            }
        }
        Ok(Self {
            key: load_key(&opts.key_file)?,
            key_id: opts.key_id.clone(),
            team_id: opts.team_id.clone(),
            production: opts.production.trim_end_matches('/').to_owned(),
            sandbox: opts.sandbox.trim_end_matches('/').to_owned(),
            http: http_client()?,
            token: Mutex::new(None),
        })
    }

    /// The provider token (RFC 7519 with ES256): made at most every 40 minutes; `fresh` makes a new one now (Apple
    /// said the last one expired).
    fn provider_token(&self, fresh: bool) -> Result<String> {
        let now = now_s();
        let mut cached = self.token.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((at, t)) = cached.as_ref()
            && !fresh
            && now.saturating_sub(*at) < TOKEN_EVERY_S
        {
            return Ok(t.clone());
        }
        let header = serde_json::json!({ "alg": "ES256", "kid": self.key_id });
        let claims = serde_json::json!({ "iss": self.team_id, "iat": now });
        let input = format!(
            "{}.{}",
            BASE64URL_NOPAD.encode(header.to_string().as_bytes()),
            BASE64URL_NOPAD.encode(claims.to_string().as_bytes())
        );
        let sig = self
            .key
            .sign(&SystemRandom::new(), input.as_bytes())
            .map_err(|_| Error::internal("apns", "signing the provider token"))?;
        let token = format!("{input}.{}", BASE64URL_NOPAD.encode(sig.as_ref()));
        *cached = Some((now, token.clone()));
        Ok(token)
    }

    /// Sends one push to `token` of app `topic`, to the sandbox for a development build.
    pub async fn send(&self, sandbox: bool, topic: &str, token: &str, push: Push) -> Sent {
        let mut fresh = false;
        loop {
            let sent = self.send_once(sandbox, topic, token, push, fresh).await;
            match sent {
                Err(Retry::Token) if !fresh => fresh = true,
                Err(Retry::Token) => return Sent::Failed("provider token refused".into()),
                Ok(s) => return s,
            }
        }
    }

    async fn send_once(
        &self,
        sandbox: bool,
        topic: &str,
        token: &str,
        push: Push,
        fresh: bool,
    ) -> std::result::Result<Sent, Retry> {
        let jwt = match self.provider_token(fresh) {
            Ok(j) => j,
            Err(e) => return Ok(Sent::Failed(e.message)),
        };
        let base = if sandbox {
            &self.sandbox
        } else {
            &self.production
        };
        let mut topic = topic.to_owned();
        let mut expiration = now_s() + EXPIRATION_S;
        let (body, collapse, push_type) = match push {
            Push::Wake => (WAKE_BODY.to_owned(), Some("m"), "alert"),
            // No collapse: every VoIP push must be reported to CallKit, and two calls are two pushes
            Push::Call => {
                topic = voip_topic(&topic);
                expiration = now_s() + CALL_EXPIRATION_S;
                (CALL_BODY.to_owned(), None, "voip")
            }
            // The code next to "aps" (§6.3). `content-available` hands it to the app in the background too; in the
            // foreground the app takes it without showing anything.
            Push::Code(c) => (
                serde_json::json!({
                    "aps": { "alert": { "loc-key": "PUSH_READY" }, "content-available": 1 },
                    "c": BASE64URL_NOPAD.encode(&c),
                })
                .to_string(),
                Some("v"),
                "alert",
            ),
        };
        let mut req = self
            .http
            .post(format!("{base}/3/device/{token}"))
            .header("authorization", format!("bearer {jwt}"))
            .header("apns-topic", topic)
            .header("apns-push-type", push_type)
            .header("apns-priority", "10")
            .header("apns-expiration", expiration.to_string());
        if let Some(c) = collapse {
            req = req.header("apns-collapse-id", c);
        }
        let resp = req
            .header("content-type", "application/json")
            .body(body)
            .send()
            .await;
        let resp = match resp {
            Ok(r) => r,
            // Without the URL: it holds the device token
            Err(e) => return Ok(Sent::Failed(format!("network: {}", e.without_url()))),
        };
        let status = resp.status().as_u16();
        if status == 200 {
            return Ok(Sent::Ok);
        }
        let reason = reason(resp).await;
        Ok(match (status, reason.as_str()) {
            (410, _) | (400, "BadDeviceToken" | "DeviceTokenNotForTopic") => Sent::Gone,
            (403, "ExpiredProviderToken" | "InvalidProviderToken") => return Err(Retry::Token),
            (429, _) => Sent::TooMany,
            _ => Sent::Failed(format!("{status} {reason}")),
        })
    }
}

enum Retry {
    /// Make a new provider token and send again, once.
    Token,
}

/// Apple's `reason`, one of its fixed words (`Unregistered`, `BadDeviceToken`, …); anything else is `other`, so no
/// text from the answer reaches the log.
async fn reason(resp: reqwest::Response) -> String {
    let mut resp = resp;
    let mut body = Vec::new();
    while let Ok(Some(chunk)) = resp.chunk().await {
        if body.len() + chunk.len() > MAX_ANSWER {
            break;
        }
        body.extend_from_slice(&chunk);
    }
    serde_json::from_slice::<serde_json::Value>(&body)
        .ok()
        .and_then(|v| v.get("reason").and_then(|r| r.as_str()).map(str::to_owned))
        .filter(|r| r.len() <= 40 && r.chars().all(|c| c.is_ascii_alphanumeric()))
        .unwrap_or_else(|| "other".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoints_are_https_or_loopback_http() {
        assert!(endpoint_allowed(PRODUCTION));
        assert!(endpoint_allowed(SANDBOX));
        assert!(endpoint_allowed("http://127.0.0.1:4000"));
        assert!(endpoint_allowed("http://[::1]:4000/"));
        assert!(!endpoint_allowed("http://api.push.apple.com"));
        assert!(!endpoint_allowed("http://192.0.2.1:443"));
        assert!(!endpoint_allowed("https://user@api.push.apple.com"));
        assert!(!endpoint_allowed("ftp://api.push.apple.com"));
    }

    #[test]
    fn the_wake_payload_is_the_constant_of_the_specification() {
        let v: serde_json::Value = serde_json::from_str(WAKE_BODY).unwrap();
        assert_eq!(v["aps"]["alert"]["loc-key"], "NEW_MESSAGE");
        assert_eq!(v["aps"]["mutable-content"], 1);
        assert_eq!(v.as_object().unwrap().len(), 1, "nothing but aps");
    }

    #[test]
    fn the_call_payload_is_constant_and_goes_to_the_voip_topic() {
        let v: serde_json::Value = serde_json::from_str(CALL_BODY).unwrap();
        assert_eq!(v.as_object().unwrap().len(), 1, "nothing but aps");
        assert!(
            v["aps"].as_object().unwrap().is_empty(),
            "no alert, no content"
        );
        assert_eq!(voip_topic("com.example.app"), "com.example.app.voip");
    }

    #[cfg(unix)]
    #[test]
    fn a_key_file_others_can_read_is_refused() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let doc =
            EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &SystemRandom::new())
                .unwrap();
        let pem = format!(
            "-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",
            data_encoding::BASE64.encode(doc.as_ref())
        );
        let path = dir.path().join("AuthKey.p8");
        std::fs::write(&path, pem).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let opts = Options::apple(path.clone(), "ABCDE12345".into(), "TEAM123456".into());
        let err = Apns::new(&opts).err().expect("refused");
        assert!(err.message.contains("owner-only"), "{}", err.message);
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        Apns::new(&opts).expect("accepted owner-only");
        let short = Options::apple(path, "ABC".into(), "TEAM123456".into());
        assert!(Apns::new(&short).is_err());
    }
}
