// SPDX-License-Identifier: AGPL-3.0-only
//! The UnifiedPush client (MAILBOX §6.4, §6.5; D-169, experimental): an RFC 8030 push message to the endpoint a
//! phone without Google services got from its distributor (ntfy and others), carrying only the two constant
//! plaintexts of the gateway, encrypted for the app with RFC 8291.
//!
//! - **The encryption is not ours.** RFC 8291 (ECDH P-256, HKDF-SHA256, `aes128gcm` of RFC 8188) comes whole from
//!   `web-push-native` (RustCrypto underneath): the gateway hands it the plaintext and the app's two keys and posts the
//!   bytes it returns. No primitive is composed here.
//! - **The endpoint is a URL a device names, so it is treated as hostile (server-side request forgery).** Only
//!   `https://` on port 443; a host given as an address must be a public one, and a name is resolved by this client's
//!   own resolver, which refuses the whole answer when any address in it is not public ([`is_public`]): loopback,
//!   private, link-local, shared (CGNAT), multicast, unspecified, documentation, benchmarking, unique local, IPv4
//!   mapped or embedded in IPv6. The connection goes to exactly the addresses that resolver vetted (no second
//!   resolution), with no proxy from the environment, no redirects, short timeouts, and only the status of the answer
//!   read. At most [`PER_DEVICE`] posts to one device and [`IN_FLIGHT_MAX`] in all are in flight at once, so slow
//!   endpoints cannot hold the gateway.
//! - **The log never names the endpoint** (it is the device's address at its distributor, often a capability): a
//!   failure is logged by the push server's HTTP status or a fixed word.
//!
//! Tests point the client at a fake push server over plain HTTP on a loopback address; that switch exists only in
//! debug builds ([`Options::test_loopback_http`] is ignored in a release build, and the server binary refuses its
//! flag there).

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use reqwest::Url;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use web_push_native::p256::PublicKey;

use super::Push;
use super::wire::WebPushKeys;
use crate::error::{Error, Result};

/// The plaintext of a wake (MAILBOX §6.4): one byte, the same every time.
pub const WAKE_PLAINTEXT: [u8; 1] = [0x01];
/// A push the distributor cannot deliver within a day is dropped (§6.4 `TTL: 86400`).
pub const TTL_S: u64 = 86_400;
/// At most this many posts to one device at once.
pub const PER_DEVICE: usize = 2;
/// At most this many posts at once in all.
pub const IN_FLIGHT_MAX: usize = 64;
/// The only port an endpoint may name.
const PORT: u16 = 443;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// How the client is set up.
#[derive(Debug, Clone, Default)]
pub struct Options {
    /// TESTS ONLY, and only in debug builds: also post to `http://` on a loopback address given as an IP literal (a
    /// fake push server). A release build ignores it.
    pub test_loopback_http: bool,
}

/// How the push server answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Posted {
    /// Accepted (RFC 8030: `201 Created`; any 2xx).
    Ok,
    /// The endpoint is gone (404, 410): the distributor no longer knows it, the target goes.
    Gone,
    /// The push server asks to slow down (429), or this device or the gateway already has its most posts in flight.
    TooMany,
    /// The endpoint's host is not a public address: never posted to.
    NotPublic,
    /// Anything else, for the log: a status or a fixed word, never the endpoint.
    Failed(String),
}

/// Whether an address may be posted to: a public unicast address, nothing on this host's or any private network.
pub fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4_public(v4),
        IpAddr::V6(v6) => v6_public(v6),
    }
}

fn v4_public(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    let special = a == 0 // "this network", the unspecified address
        || a == 10 // private
        || a == 127 // loopback
        || (a == 100 && (64..=127).contains(&b)) // shared address space (CGNAT), 100.64.0.0/10
        || (a == 169 && b == 254) // link-local
        || (a == 172 && (16..=31).contains(&b)) // private
        || (a == 192 && b == 0 && c == 0) // IETF protocol assignments
        || (a == 192 && b == 0 && c == 2) // documentation (TEST-NET-1)
        || (a == 192 && b == 88 && c == 99) // the 6to4 relay anycast
        || (a == 192 && b == 168) // private
        || (a == 198 && (b == 18 || b == 19)) // benchmarking, 198.18.0.0/15
        || (a == 198 && b == 51 && c == 100) // documentation (TEST-NET-2)
        || (a == 203 && b == 0 && c == 113) // documentation (TEST-NET-3)
        || a >= 224; // multicast, reserved, broadcast
    !special
}

fn v6_public(ip: Ipv6Addr) -> bool {
    let s = ip.segments();
    // Global unicast is 2000::/3; that alone refuses the unspecified and loopback addresses, IPv4-mapped and
    // -compatible ones, NAT64 (64:ff9b::/96 and /48), discard-only, unique local, link-local, site-local and multicast
    if s[0] & 0xe000 != 0x2000 {
        return false;
    }
    let special = (s[0] == 0x2001 && s[1] < 0x0200) // IETF protocol assignments 2001::/23: Teredo (an IPv4 inside), benchmarking, ORCHID
        || (s[0] == 0x2001 && s[1] == 0x0db8) // documentation
        || s[0] == 0x2002 // 6to4: an IPv4 address inside
        || (s[0] == 0x3fff && s[1] & 0xf000 == 0); // documentation, 3fff::/20
    !special
}

/// The shape of an endpoint, whatever the gateway's policy: an absolute `https://` (or `http://`) URL of printable
/// ASCII without spaces, with a host, without userinfo or fragment, at most `max` bytes; returned in its normalized
/// form (lower-case scheme and host, no default port), so two spellings of one endpoint are one device.
pub fn endpoint_shape(t: &str, max: usize) -> Result<String> {
    let bad = || Error::bad("t: a UnifiedPush endpoint is an https:// URL of at most 512 bytes");
    if t.len() > max || !t.bytes().all(|c| c.is_ascii_graphic()) || t.contains('\\') {
        return Err(bad());
    }
    // The URL parser forgives what browsers forgive (`https:///host`, `https:host`); an endpoint is spelled out
    let lower = t.to_ascii_lowercase();
    let rest = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"));
    if rest.is_none_or(|r| r.is_empty() || r.starts_with('/')) {
        return Err(bad());
    }
    let url = Url::parse(t).map_err(|_| bad())?;
    if !matches!(url.scheme(), "https" | "http")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        return Err(bad());
    }
    let normalized = String::from(url);
    if normalized.len() > max {
        return Err(bad());
    }
    Ok(normalized)
}

/// The gateway's policy for an endpoint: `https://` on port 443 to a name or a public address; `http://` to a loopback
/// address only with the test switch of a debug build. A name is vetted later, by the resolver, when it is posted to.
fn endpoint(t: &str, test_loopback_http: bool) -> std::result::Result<Url, Posted> {
    let url = Url::parse(t).map_err(|_| Posted::Failed("endpoint".into()))?;
    if url.host_str().is_none() {
        return Err(Posted::Failed("endpoint".into()));
    }
    let literal = literal(&url);
    match url.scheme() {
        "https" if url.port_or_known_default() == Some(PORT) => match literal {
            Some(ip) if !is_public(ip) => Err(Posted::NotPublic),
            _ => Ok(url),
        },
        "http" if test_loopback_http && literal.is_some_and(|ip| ip.is_loopback()) => Ok(url),
        "https" | "http" => Err(Posted::NotPublic),
        _ => Err(Posted::Failed("endpoint".into())),
    }
}

/// The host when it is an address: the URL parser has already turned every spelling of one (`0x7f.1`, `2130706433`,
/// `[::ffff:a00:1]`) into its canonical text.
fn literal(url: &Url) -> Option<IpAddr> {
    url.host_str()?
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse()
        .ok()
}

/// The resolver's refusal: an address in the answer is not public.
#[derive(Debug)]
struct NotPublic;

impl std::fmt::Display for NotPublic {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("not a public address")
    }
}

impl std::error::Error for NotPublic {}

/// Resolves a name and hands the connector only public addresses: an answer with any other address is refused whole,
/// so a name that resolves to both a public and a private address (DNS rebinding) reaches neither.
struct PublicOnly;

async fn resolve_public(
    host: String,
) -> std::result::Result<Vec<SocketAddr>, Box<dyn std::error::Error + Send + Sync>> {
    let addrs: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), PORT))
        .await?
        .collect();
    if addrs.is_empty() || addrs.iter().any(|a| !is_public(a.ip())) {
        return Err(Box::new(NotPublic));
    }
    Ok(addrs)
}

impl Resolve for PublicOnly {
    fn resolve(&self, name: Name) -> Resolving {
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let addrs = resolve_public(host).await?;
            let addrs: Addrs = Box::new(addrs.into_iter());
            Ok(addrs)
        })
    }
}

/// Whether the resolver refused the endpoint's host, somewhere in the error's chain.
fn not_public(e: &reqwest::Error) -> bool {
    let mut source: Option<&(dyn std::error::Error + 'static)> = Some(e);
    while let Some(s) = source {
        if s.downcast_ref::<NotPublic>().is_some() {
            return true;
        }
        source = s.source();
    }
    false
}

/// The HTTP client: rustls with aws-lc-rs and the Mozilla roots (push servers have public certificates), HTTP/2 or
/// HTTP/1.1 by ALPN (RFC 8030 servers speak either), the vetting resolver, no proxy, no redirects.
fn http_client() -> Result<reqwest::Client> {
    let mut roots = rustls::RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut tls = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13, &rustls::version::TLS12])
        .map_err(|e| Error::internal("unifiedpush: tls", e))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .dns_resolver(Arc::new(PublicOnly))
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(CONNECT_TIMEOUT)
        .timeout(REQUEST_TIMEOUT)
        .pool_idle_timeout(Duration::from_secs(90))
        .build()
        .map_err(|e| Error::internal("unifiedpush: http client", e))
}

/// The UnifiedPush client.
pub struct UnifiedPush {
    http: reqwest::Client,
    test_loopback_http: bool,
    in_flight: Arc<Semaphore>,
    per_device: Arc<Mutex<HashMap<[u8; 32], usize>>>,
}

/// One post in flight for a device; dropping it frees the place.
struct Slot {
    key: [u8; 32],
    per_device: Arc<Mutex<HashMap<[u8; 32], usize>>>,
    _permit: OwnedSemaphorePermit,
}

impl Drop for Slot {
    fn drop(&mut self) {
        let mut m = self
            .per_device
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(n) = m.get_mut(&self.key) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                m.remove(&self.key);
            }
        }
    }
}

impl UnifiedPush {
    /// The client with these options.
    pub fn new(opts: &Options) -> Result<Self> {
        Ok(Self {
            http: http_client()?,
            // The switch is honored only by a debug build: a release build posts only to public https:// endpoints
            test_loopback_http: cfg!(debug_assertions) && opts.test_loopback_http,
            in_flight: Arc::new(Semaphore::new(IN_FLIGHT_MAX)),
            per_device: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    /// The endpoint is one this gateway may post to, as far as its text tells: https on 443 to a name or a public
    /// address (`verify` and `handles` refuse the rest before anything is posted or sealed).
    pub fn allowed(&self, t: &str) -> bool {
        endpoint(t, self.test_loopback_http).is_ok()
    }

    /// The endpoint's host resolves to public addresses only (or is one): `verify` asks before it posts, so the
    /// device hears why it was refused. The post itself vets again, through the same resolver.
    pub async fn vet(&self, t: &str) -> bool {
        let Ok(url) = endpoint(t, self.test_loopback_http) else {
            return false;
        };
        match (literal(&url), url.host_str()) {
            (Some(_), _) => true,
            (None, Some(name)) => resolve_public(name.to_owned()).await.is_ok(),
            (None, None) => false,
        }
    }

    fn slot(&self, key: [u8; 32]) -> Option<Slot> {
        let permit = self.in_flight.clone().try_acquire_owned().ok()?;
        let mut m = self
            .per_device
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let n = m.entry(key).or_insert(0);
        if *n >= PER_DEVICE {
            return None;
        }
        *n += 1;
        drop(m);
        Some(Slot {
            key,
            per_device: self.per_device.clone(),
            _permit: permit,
        })
    }

    /// Posts one push to the endpoint `t` with the app's keys `k`; `device` is the key the gateway counts the device by.
    pub async fn send(&self, device: [u8; 32], t: &str, k: &WebPushKeys, push: Push) -> Posted {
        let url = match endpoint(t, self.test_loopback_http) {
            Ok(u) => u,
            Err(p) => return p,
        };
        let Some(_slot) = self.slot(device) else {
            return Posted::TooMany;
        };
        let (plaintext, topic) = match push {
            // A call is a wake here: UnifiedPush has no VoIP kind, and the gateway seals no VoIP token for `up` (D-209)
            Push::Wake | Push::Call => (WAKE_PLAINTEXT.to_vec(), "m"),
            // The code as the message plaintext (§6.3); its own topic, so a wake never replaces it at the distributor
            Push::Code(c) => (c.to_vec(), "v"),
        };
        let Ok(public) = PublicKey::from_sec1_bytes(&k.p256dh) else {
            return Posted::Failed("p256dh".into());
        };
        let Ok(auth) = <[u8; 16]>::try_from(k.auth.as_slice()) else {
            return Posted::Failed("auth".into());
        };
        let body = match web_push_native::encrypt(plaintext, &public, &auth.into()) {
            Ok(b) => b,
            Err(_) => return Posted::Failed("encryption".into()),
        };
        let resp = self
            .http
            .post(url)
            .header("ttl", TTL_S.to_string())
            .header("urgency", "high")
            .header("topic", topic)
            .header("content-encoding", "aes128gcm")
            .header("content-type", "application/octet-stream")
            .body(body)
            .send()
            .await;
        // Only the status is read; the body is dropped unread
        match resp.map(|r| r.status().as_u16()) {
            Ok(200..=299) => Posted::Ok,
            Ok(404 | 410) => Posted::Gone,
            Ok(429) => Posted::TooMany,
            Ok(status) => Posted::Failed(status.to_string()),
            Err(e) if not_public(&e) => Posted::NotPublic,
            // A fixed word: the error's text may carry the endpoint or its address
            Err(e) if e.is_timeout() => Posted::Failed("timeout".into()),
            Err(e) if e.is_connect() => Posted::Failed("connect".into()),
            Err(_) => Posted::Failed("network".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use web_push_native::p256::elliptic_curve::sec1::ToEncodedPoint;

    #[test]
    fn only_public_unicast_addresses_are_posted_to() {
        for (ip, public) in [
            ("93.184.215.14", true),
            ("1.1.1.1", true),
            ("8.8.8.8", true),
            ("100.63.255.255", true),
            ("100.128.0.1", true),
            ("172.15.0.1", true),
            ("172.32.0.1", true),
            ("198.20.0.1", true),
            ("223.255.255.254", true),
            ("0.0.0.0", false),
            ("0.1.2.3", false),
            ("10.0.0.1", false),
            ("127.0.0.1", false),
            ("127.255.255.254", false),
            ("100.64.0.1", false),
            ("100.127.255.254", false),
            ("169.254.169.254", false),
            ("172.16.0.1", false),
            ("172.31.255.254", false),
            ("192.0.0.8", false),
            ("192.0.2.1", false),
            ("192.88.99.1", false),
            ("192.168.1.1", false),
            ("198.18.0.1", false),
            ("198.19.255.254", false),
            ("198.51.100.7", false),
            ("203.0.113.7", false),
            ("224.0.0.1", false),
            ("239.255.255.250", false),
            ("240.0.0.1", false),
            ("255.255.255.255", false),
            ("2606:4700:4700::1111", true),
            ("2a00:1450:4001:80b::200e", true),
            ("2001:4860:4860::8888", true),
            ("::", false),
            ("::1", false),
            ("::ffff:127.0.0.1", false),
            ("::ffff:93.184.215.14", false),
            ("::127.0.0.1", false),
            ("64:ff9b::a00:1", false),
            ("64:ff9b:1::1", false),
            ("100::1", false),
            ("fc00::1", false),
            ("fd12:3456::1", false),
            ("fe80::1", false),
            ("fec0::1", false),
            ("ff02::1", false),
            ("2001::1", false),
            ("2001:2::1", false),
            ("2001:10::1", false),
            ("2001:db8::1", false),
            ("2002:a00:1::1", false),
            ("3fff::1", false),
            ("3fff:fff::1", false),
        ] {
            let addr: IpAddr = ip.parse().unwrap();
            assert_eq!(is_public(addr), public, "{ip}");
        }
    }

    #[test]
    fn endpoints_are_https_on_443_to_a_name_or_a_public_address() {
        for (url, ok) in [
            ("https://ntfy.example.com/upAbCdEf?up=1", true),
            ("https://ntfy.example.com:443/up", true),
            ("https://93.184.215.14/up", true),
            ("https://[2606:4700:4700::1111]/up", true),
            ("https://ntfy.example.com:8443/up", false),
            ("http://ntfy.example.com/up", false),
            ("https://10.0.0.1/up", false),
            ("https://127.0.0.1/up", false),
            ("https://0x7f.1/up", false),
            ("https://2130706433/up", false),
            ("https://[::1]/up", false),
            ("https://[::ffff:10.0.0.1]/up", false),
            ("https://169.254.169.254/latest/meta-data", false),
            ("http://127.0.0.1:8080/up", false),
            ("ftp://ntfy.example.com/up", false),
        ] {
            assert_eq!(endpoint(url, false).is_ok(), ok, "{url}");
        }
        // The test switch: plain HTTP to a loopback literal, nothing else
        assert!(endpoint("http://127.0.0.1:8080/up", true).is_ok());
        assert!(endpoint("http://[::1]:8080/up", true).is_ok());
        assert!(endpoint("http://localhost:8080/up", true).is_err());
        assert!(endpoint("http://10.0.0.1:8080/up", true).is_err());
    }

    #[test]
    fn endpoint_shapes_are_checked_and_normalized() {
        assert_eq!(
            endpoint_shape("HTTPS://Ntfy.Example.com:443/upX?up=1", 512).unwrap(),
            "https://ntfy.example.com/upX?up=1"
        );
        for bad in [
            "",
            "ntfy.example.com/up",
            "https://user:pw@ntfy.example.com/up",
            "https://user@ntfy.example.com/up",
            "https://ntfy.example.com/up#frag",
            "https://ntfy.example.com/u p",
            "https://ntfy.example.com/up\n",
            "file:///etc/passwd",
            "https:///up",
            "https:ntfy.example.com/up",
            "https://ntfy.example.com\\up",
            "https://",
            "mailto:someone@example.com",
        ] {
            assert!(endpoint_shape(bad, 512).is_err(), "{bad:?}");
        }
        let long = format!("https://ntfy.example.com/{}", "a".repeat(512));
        assert!(endpoint_shape(&long, 512).is_err());
    }

    #[tokio::test]
    async fn the_resolver_refuses_a_name_with_a_private_address() {
        // `localhost` resolves from the hosts file, without the network
        let err = PublicOnly
            .resolve("localhost".parse().unwrap())
            .await
            .err()
            .expect("refused");
        assert!(err.downcast_ref::<NotPublic>().is_some(), "{err}");
        let up = UnifiedPush::new(&Options::default()).unwrap();
        assert!(!up.vet("https://localhost/up").await);
        assert!(!up.vet("https://127.0.0.1/up").await);
        assert!(up.vet("https://93.184.215.14/up").await);
    }

    #[tokio::test]
    async fn a_post_to_a_name_with_a_private_address_is_never_made() {
        let up = UnifiedPush::new(&Options::default()).unwrap();
        let keys = WebPushKeys {
            p256dh: serde_bytes::ByteBuf::from(
                web_push_native::p256::SecretKey::from_slice(&[7u8; 32])
                    .unwrap()
                    .public_key()
                    .to_encoded_point(false)
                    .as_bytes()
                    .to_vec(),
            ),
            auth: serde_bytes::ByteBuf::from(vec![1u8; 16]),
        };
        assert_eq!(
            up.send([0; 32], "https://localhost/up", &keys, Push::Wake)
                .await,
            Posted::NotPublic
        );
    }

    #[test]
    fn a_device_has_at_most_per_device_posts_in_flight() {
        let up = UnifiedPush::new(&Options::default()).unwrap();
        let a: Vec<_> = (0..PER_DEVICE)
            .map(|_| up.slot([1; 32]).expect("a place"))
            .collect();
        assert!(up.slot([1; 32]).is_none(), "the device is full");
        assert!(up.slot([2; 32]).is_some(), "another device is not");
        drop(a);
        assert!(up.slot([1; 32]).is_some(), "the places came back");
        assert!(up.per_device.lock().unwrap().is_empty());
    }

    /// RFC 8291 §5's example, decrypted with the crate's receiving side: the crate is RFC 8291 as published.
    #[test]
    fn the_crate_decrypts_the_example_of_rfc_8291() {
        use data_encoding::BASE64URL_NOPAD as B;
        let ua_private = B
            .decode(b"q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94")
            .unwrap();
        let auth = B.decode(b"BTBZMqHH6r4Tts7J_aSIgg").unwrap();
        let message = B
            .decode(
                b"DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN",
            )
            .unwrap();
        let secret = web_push_native::p256::SecretKey::from_slice(&ua_private).unwrap();
        let auth: [u8; 16] = auth.try_into().unwrap();
        let plain = web_push_native::decrypt(message, &secret, &auth.into()).unwrap();
        assert_eq!(plain, b"When I grow up, I want to be a watermelon");
    }
}
