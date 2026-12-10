// SPDX-License-Identifier: AGPL-3.0-only
//! A public certificate from an ACME authority (RFC 8555), got and renewed while the server runs (MAILBOX §10.1,
//! §15.2, D-149). The ACME client, its account key, the order, the TLS-ALPN-01 challenge (RFC 8737) and the cache are
//! `tokio-rustls-acme` 0.9, the crate iroh-relay's server feature already builds; nothing here signs, hashes or parses a
//! certificate by hand.
//!
//! What this module adds around the crate is the TLS policy of D-148:
//! - the mailbox API keeps TLS 1.3 with `X25519MLKEM768` only ([`crate::tls::provider`]) and takes its certificate
//!   from the crate's resolver; until the first certificate is in place every handshake fails (no self-signed
//!   fallback, so a client never learns to accept a different key for the name);
//! - a TLS-ALPN-01 validation connection (the client offers exactly `acme-tls/1`) is finished with a separate
//!   configuration that offers only that protocol, presents only the challenge certificate for the name, and is closed
//!   right after the handshake: no request is read on it. It accepts TLS 1.2 and the classical groups because the
//!   authority's validator is not ours (RFC 8737 asks only for TLS 1.2 or later), and nothing but a public challenge
//!   travels on it;
//! - the crate's own acceptor and its default `ClientConfig` are not used: they build on the process-wide rustls
//!   provider, which this binary does not install (ring and aws-lc-rs are both in the build).

use std::path::Path;
use std::sync::Arc;

use futures::StreamExt;
use rustls::crypto::aws_lc_rs;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore, ServerConfig};
use tokio_rustls_acme::caches::DirCache;
use tokio_rustls_acme::{AcmeConfig, EventOk};

use crate::error::{Error, Result};
use crate::tls::Tls;

/// Let's Encrypt's production directory, the default of the binary.
pub const LETS_ENCRYPT: &str = tokio_rustls_acme::acme::LETS_ENCRYPT_PRODUCTION_DIRECTORY;

/// Let's Encrypt's staging directory: certificates no client trusts, for trying a deployment out.
pub const LETS_ENCRYPT_STAGING: &str = tokio_rustls_acme::acme::LETS_ENCRYPT_STAGING_DIRECTORY;

/// The ALPN name of a TLS-ALPN-01 validation connection (RFC 8737 §6.2).
pub const ALPN_CHALLENGE: &[u8] = tokio_rustls_acme::acme::ACME_TLS_ALPN_NAME;

/// The name of the cache directory (account key, certificate and its key) inside the data directory.
pub const CACHE_DIR: &str = "acme";

/// At most this many names in one certificate (Let's Encrypt's limit).
pub const MAX_DOMAINS: usize = 100;

/// What to ask the authority for.
#[derive(Clone, Debug)]
pub struct Options {
    /// The DNS names of the certificate; the first one is the name clients use. No IP addresses and no wildcards
    /// (TLS-ALPN-01 cannot prove either).
    pub domains: Vec<String>,
    /// Contact addresses for the account (`mailto:` is added when missing); may be empty.
    pub contact: Vec<String>,
    /// The ACME directory URL (`https://`); [`LETS_ENCRYPT`] by default.
    pub directory: String,
    /// The authorities trusted for the directory's own HTTPS: `None` is the Mozilla list the crate ships
    /// (`webpki-roots`); `Some` trusts only these (a private authority such as Pebble or step-ca).
    pub directory_roots: Option<Vec<CertificateDer<'static>>>,
}

impl Options {
    /// Options for `domains` from Let's Encrypt's production directory.
    pub fn new(domains: Vec<String>) -> Self {
        Self {
            domains,
            contact: Vec::new(),
            directory: LETS_ENCRYPT.to_string(),
            directory_roots: None,
        }
    }

    /// Checks the options and returns them normalized: names lowercase without a trailing dot, duplicates removed,
    /// contacts as `mailto:` URIs. Anything the authority would refuse anyway is refused here, at start.
    pub fn normalized(&self) -> Result<Self> {
        let mut domains: Vec<String> = Vec::new();
        for d in &self.domains {
            let d = d.trim().trim_end_matches('.').to_ascii_lowercase();
            if d.contains('*') {
                return Err(Error::bad(format!(
                    "acme: {d}: a wildcard needs a DNS challenge; TLS-ALPN-01 proves one name at a time"
                )));
            }
            match ServerName::try_from(d.as_str()) {
                Ok(ServerName::DnsName(_)) if d.contains('.') => {}
                Ok(ServerName::IpAddress(_)) => {
                    return Err(Error::bad(format!(
                        "acme: {d} is an IP address; a public certificate needs a DNS name (an IP-only server runs \
                         self-signed with a pin)"
                    )));
                }
                _ => {
                    return Err(Error::bad(format!("acme: {d:?} is not a public DNS name")));
                }
            }
            if !domains.contains(&d) {
                domains.push(d);
            }
        }
        if domains.is_empty() {
            return Err(Error::bad("acme: no domain"));
        }
        if domains.len() > MAX_DOMAINS {
            return Err(Error::bad(format!(
                "acme: at most {MAX_DOMAINS} names in one certificate"
            )));
        }
        let mut contact = Vec::new();
        for c in &self.contact {
            let addr = c.trim();
            let addr = addr.strip_prefix("mailto:").unwrap_or(addr);
            let valid = addr
                .split_once('@')
                .is_some_and(|(user, host)| !user.is_empty() && host.contains('.'))
                && !addr.chars().any(|ch| ch.is_whitespace() || ch == ',');
            if !valid {
                return Err(Error::bad(format!("acme: {c:?} is not an email address")));
            }
            contact.push(format!("mailto:{addr}"));
        }
        if !self.directory.starts_with("https://") {
            return Err(Error::bad(format!(
                "acme: the directory {:?} is not an https:// URL",
                self.directory
            )));
        }
        if self.directory_roots.as_ref().is_some_and(Vec::is_empty) {
            return Err(Error::bad(
                "acme: no certificate for the directory's authority",
            ));
        }
        Ok(Self {
            domains,
            contact,
            directory: self.directory.clone(),
            directory_roots: self.directory_roots.clone(),
        })
    }

    /// The text form of this server for the owner's settings: its first name, no pin (WebPKI, D-148).
    pub fn spec(&self) -> String {
        crate::tls::spec(
            &format!(
                "https://{}/",
                self.domains.first().map_or("", |d| d.as_str())
            ),
            None,
        )
    }
}

/// Whether a ClientHello is a TLS-ALPN-01 validation: it offers exactly one protocol, `acme-tls/1` (RFC 8737 §3).
/// The same test the crate's resolver makes, so the two never disagree about which certificate to present.
pub fn is_challenge<'a>(alpn: Option<impl Iterator<Item = &'a [u8]>>) -> bool {
    alpn.into_iter().flatten().eq([ALPN_CHALLENGE])
}

/// The HTTPS client of the ACME API calls: aws-lc-rs with its default groups and versions (the directory is a third
/// party, as the relays outside our control are in D-5), checking the directory's certificate against `roots`.
fn client_config(roots: Option<&[CertificateDer<'static>]>) -> Result<Arc<ClientConfig>> {
    let mut store = RootCertStore::empty();
    match roots {
        Some(certs) => {
            for c in certs {
                store
                    .add(c.clone())
                    .map_err(|e| Error::bad(format!("acme: directory authority: {e}")))?;
            }
        }
        None => store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned()),
    }
    let cfg = ClientConfig::builder_with_provider(Arc::new(aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|e| Error::bad(format!("acme: {e}")))?
        .with_root_certificates(store)
        .with_no_client_auth();
    Ok(Arc::new(cfg))
}

/// Starts the ACME client: the certificate cached in `cache_dir` is deployed first (no network needed for that), a
/// new one is ordered when there is none or two thirds of its lifetime have passed. Returns the listener's TLS and
/// the future that drives the client; the caller spawns it and aborts it on shutdown.
pub fn start(
    opts: &Options,
    cache_dir: &Path,
) -> Result<(Tls, impl std::future::Future<Output = ()> + Send + 'static)> {
    let opts = opts.normalized()?;
    crate::private_dir(cache_dir)?;
    let mut state = AcmeConfig::new_with_client_tls_config(
        opts.domains.clone(),
        client_config(opts.directory_roots.as_deref())?,
    )
    .contact(opts.contact.clone())
    .directory(&opts.directory)
    .cache(DirCache::new(cache_dir.to_path_buf()))
    .state();
    let resolver = state.resolver();

    let mut config = ServerConfig::builder_with_provider(crate::tls::provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| Error::bad(format!("tls: {e}")))?
        .with_no_client_auth()
        .with_cert_resolver(resolver.clone());
    config.alpn_protocols = vec![b"http/1.1".to_vec()];

    let mut challenge =
        ServerConfig::builder_with_provider(Arc::new(aws_lc_rs::default_provider()))
            .with_safe_default_protocol_versions()
            .map_err(|e| Error::bad(format!("tls: {e}")))?
            .with_no_client_auth()
            .with_cert_resolver(resolver);
    challenge.alpn_protocols = vec![ALPN_CHALLENGE.to_vec()];

    let names = opts.domains.join(",");
    let driver = async move {
        while let Some(event) = state.next().await {
            // Names and the crate's error only: the account key and the certificate's key never reach a log.
            match event {
                Ok(EventOk::DeployedCachedCert) => {
                    tracing::info!(names = %names, "acme: serving the cached certificate");
                }
                Ok(EventOk::DeployedNewCert) => {
                    tracing::info!(names = %names, "acme: serving a new certificate");
                }
                Ok(ok) => tracing::debug!("acme: {ok:?}"),
                // The crate backs off by itself; the cached certificate, if any, stays in use meanwhile.
                Err(e) => tracing::warn!(names = %names, "acme: {e}"),
            }
        }
    };
    Ok((
        Tls {
            config: Arc::new(config),
            challenge: Some(Arc::new(challenge)),
        },
        driver,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn opts(domains: &[&str]) -> Options {
        Options::new(domains.iter().map(|d| (*d).to_string()).collect())
    }

    #[test]
    fn names_are_normalized_and_what_tls_alpn_01_cannot_prove_is_refused() {
        let o = opts(&["Mbx.Example.com.", "mbx.example.com", "b.example.com"])
            .normalized()
            .unwrap();
        assert_eq!(o.domains, ["mbx.example.com", "b.example.com"]);
        assert_eq!(o.spec(), "https://mbx.example.com/");
        for bad in [
            &[][..],
            &["203.0.113.7"],
            &["2001:db8::1"],
            &["*.example.com"],
            &["localhost"],
            &["exa mple.com"],
            &[""],
        ] {
            assert!(opts(bad).normalized().is_err(), "{bad:?}");
        }
        let many: Vec<String> = (0..=MAX_DOMAINS)
            .map(|i| format!("n{i}.example.com"))
            .collect();
        assert!(Options::new(many).normalized().is_err());
    }

    #[test]
    fn contacts_become_mailto_and_the_directory_must_be_https() {
        let mut o = opts(&["mbx.example.com"]);
        o.contact = vec!["ops@example.com".into(), "mailto:admin@example.com".into()];
        assert_eq!(
            o.normalized().unwrap().contact,
            ["mailto:ops@example.com", "mailto:admin@example.com"]
        );
        for bad in [
            "ops",
            "@example.com",
            "ops@localhost",
            "a@b.com,c@d.com",
            "a b@c.com",
        ] {
            o.contact = vec![bad.into()];
            assert!(o.normalized().is_err(), "{bad}");
        }
        o.contact.clear();
        o.directory = "http://acme.example.com/directory".into();
        assert!(o.normalized().is_err());
        o.directory = LETS_ENCRYPT_STAGING.into();
        o.directory_roots = Some(Vec::new());
        assert!(o.normalized().is_err());
        o.directory_roots = None;
        assert!(o.normalized().is_ok());
    }

    #[test]
    fn only_a_hello_offering_exactly_acme_tls_1_is_a_challenge() {
        let c = |protos: &[&'static [u8]]| is_challenge(Some(protos.iter().copied()));
        assert!(c(&[b"acme-tls/1"]));
        assert!(!c(&[b"http/1.1"]));
        assert!(!c(&[b"http/1.1", b"acme-tls/1"]));
        assert!(!c(&[b"acme-tls/1", b"http/1.1"]));
        assert!(!c(&[]));
        assert!(!is_challenge(None::<std::iter::Empty<&[u8]>>));
    }

    #[tokio::test]
    async fn the_mailbox_side_stays_post_quantum_only_and_the_cache_is_private() {
        let dir = tempfile::tempdir().unwrap();
        let cache = dir.path().join(CACHE_DIR);
        let mut o = opts(&["mbx.example.com"]);
        // Nothing listens there and nothing is fetched: the driver is never polled in this test.
        o.directory = "https://127.0.0.1:9/dir".into();
        let (tls, _driver) = start(&o, &cache).unwrap();
        let groups: Vec<_> = tls
            .config
            .crypto_provider()
            .kx_groups
            .iter()
            .map(|g| g.name())
            .collect();
        assert_eq!(groups, [rustls::NamedGroup::X25519MLKEM768]);
        assert_eq!(tls.config.alpn_protocols, [b"http/1.1".to_vec()]);
        let challenge = tls.challenge.unwrap();
        assert_eq!(challenge.alpn_protocols, [ALPN_CHALLENGE.to_vec()]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&cache).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o700);
        }
    }
}
