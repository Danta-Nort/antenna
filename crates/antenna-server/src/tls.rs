// SPDX-License-Identifier: AGPL-3.0-only
//! TLS of the mailbox API (MAILBOX §3, D-148): TLS 1.3 only, the key exchange `X25519MLKEM768` only, through rustls
//! with aws-lc-rs, the provider the daemon already uses (D-5). No custom cryptography: the handshake, the certificate
//! parsing and the key generation are rustls, aws-lc-rs and rcgen (already in the build through iroh-relay).
//!
//! Two kinds of certificate: one the operator has from a public authority (`--tls-cert`, `--tls-key`, PEM; clients
//! check it with WebPKI), or a self-signed one whose key the server keeps in its data directory, so its pin (the
//! SHA-256 of its SubjectPublicKeyInfo, MAILBOX §4.4) stays the same across restarts; clients check that one against
//! the pin. A third kind, a public certificate got and renewed automatically, is [`crate::acme`] (D-149).

use std::path::Path;
use std::sync::Arc;

use antenna_proto::mailbox::{MbxServer, Pin};
use rustls::ServerConfig;
use rustls::crypto::aws_lc_rs::{self, kx_group};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use sha2::{Digest, Sha256};

use crate::error::{Error, Result};

/// The TLS side of the mailbox listener: the API's configuration and, with ACME, the configuration of TLS-ALPN-01
/// validation connections ([`crate::acme`]), which are closed right after their handshake.
#[derive(Clone)]
pub struct Tls {
    /// The mailbox API: TLS 1.3, `X25519MLKEM768` only ([`server_config`], or the ACME resolver behind the same
    /// provider).
    pub config: Arc<ServerConfig>,
    /// TLS-ALPN-01 validation connections, when ACME is on.
    pub challenge: Option<Arc<ServerConfig>>,
}

/// The name of the self-signed key in the data directory.
pub const KEY_FILE: &str = "tls-key.pem";

/// A certificate chain and its key, ready for [`server_config`].
pub struct Identity {
    /// The end-entity certificate first, then intermediates.
    pub certs: Vec<CertificateDer<'static>>,
    /// The private key.
    pub key: PrivateKeyDer<'static>,
}

impl Identity {
    /// The pin of the end-entity certificate (MAILBOX §4.4).
    pub fn pin(&self) -> Result<Pin> {
        let cert = self
            .certs
            .first()
            .ok_or_else(|| Error::bad("tls: no certificate"))?;
        spki_pin(cert)
    }
}

/// SHA-256 of a certificate's SubjectPublicKeyInfo: what a client compares with a pin.
pub fn spki_pin(cert: &CertificateDer<'_>) -> Result<Pin> {
    let parsed = rustls::server::ParsedCertificate::try_from(cert)
        .map_err(|e| Error::bad(format!("tls: the certificate does not parse: {e}")))?;
    Ok(Pin(Sha256::digest(
        parsed.subject_public_key_info().as_ref(),
    )
    .into()))
}

/// The provider of the mailbox API: aws-lc-rs with only `X25519MLKEM768` (MAILBOX §3, §8.1 "harvest now, decrypt
/// later"). A client that offers no post-quantum group gets a handshake failure, not a classical fallback.
pub fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = vec![kx_group::X25519MLKEM768];
    Arc::new(p)
}

/// The server's TLS configuration: TLS 1.3 only, [`provider`], no client certificates, HTTP/1.1.
pub fn server_config(id: Identity) -> Result<Arc<ServerConfig>> {
    let mut cfg = ServerConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| Error::bad(format!("tls: {e}")))?
        .with_no_client_auth()
        .with_single_cert(id.certs, id.key)
        .map_err(|e| Error::bad(format!("tls: the certificate and key do not fit: {e}")))?;
    cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(Arc::new(cfg))
}

/// A certificate chain and key from PEM files (`--tls-cert`, `--tls-key`).
pub fn load_pem(cert: &Path, key: &Path) -> Result<Identity> {
    let read = |p: &Path| {
        std::fs::read(p).map_err(|e| Error::bad(format!("tls: cannot read {}: {e}", p.display())))
    };
    let certs = load_certs(cert)?;
    let key = PrivateKeyDer::from_pem_slice(&read(key)?)
        .map_err(|e| Error::bad(format!("tls: {}: {e}", key.display())))?;
    Ok(Identity { certs, key })
}

/// The certificates of a PEM file, at least one.
pub fn load_certs(path: &Path) -> Result<Vec<CertificateDer<'static>>> {
    let bytes = std::fs::read(path)
        .map_err(|e| Error::bad(format!("tls: cannot read {}: {e}", path.display())))?;
    let certs = CertificateDer::pem_slice_iter(&bytes)
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(|e| Error::bad(format!("tls: {}: {e}", path.display())))?;
    if certs.is_empty() {
        return Err(Error::bad(format!(
            "tls: no certificate in {}",
            path.display()
        )));
    }
    Ok(certs)
}

/// A self-signed certificate for `names`. With a data directory the key is kept there (owner-only) and reused, so the
/// pin does not change; without one it lives only as long as the process.
pub fn self_signed(data_dir: Option<&Path>, names: Vec<String>) -> Result<Identity> {
    let key = match data_dir {
        Some(dir) => {
            let path = dir.join(KEY_FILE);
            match std::fs::read_to_string(&path) {
                Ok(pem) => rcgen::KeyPair::from_pem(&pem)
                    .map_err(|e| Error::bad(format!("tls: {}: {e}", path.display())))?,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    let key = rcgen::KeyPair::generate()
                        .map_err(|e| Error::internal("tls: key generation", e))?;
                    write_private(&path, key.serialize_pem().as_bytes())?;
                    key
                }
                Err(e) => return Err(Error::internal("tls: read key", e)),
            }
        }
        None => {
            rcgen::KeyPair::generate().map_err(|e| Error::internal("tls: key generation", e))?
        }
    };
    let params = rcgen::CertificateParams::new(names)
        .map_err(|e| Error::bad(format!("tls: certificate names: {e}")))?;
    let cert = params
        .self_signed(&key)
        .map_err(|e| Error::internal("tls: self-signed certificate", e))?;
    let key = PrivateKeyDer::try_from(key.serialize_der())
        .map_err(|e| Error::bad(format!("tls: key: {e}")))?;
    Ok(Identity {
        certs: vec![cert.der().clone()],
        key,
    })
}

/// The text form of this server for the owner's settings: the URL, with the pin when the certificate is self-signed
/// (`https://…/#pin-sha256=…`, D-148).
pub fn spec(url: &str, pin: Option<Pin>) -> String {
    MbxServer {
        url: url.to_string(),
        pin: pin.map(|p| vec![p]),
    }
    .to_spec()
}

#[cfg(unix)]
fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| Error::internal("tls: write key", e))?;
    f.write_all(bytes)
        .and_then(|()| f.sync_all())
        .map_err(|e| Error::internal("tls: write key", e))
}

#[cfg(not(unix))]
fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    std::fs::write(path, bytes).map_err(|e| Error::internal("tls: write key", e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_kept_self_signed_key_keeps_its_pin() {
        let dir = tempfile::tempdir().unwrap();
        let a = self_signed(Some(dir.path()), vec!["localhost".into()]).unwrap();
        let b = self_signed(Some(dir.path()), vec!["localhost".into()]).unwrap();
        assert_eq!(a.pin().unwrap(), b.pin().unwrap());
        let c = self_signed(None, vec!["localhost".into()]).unwrap();
        assert_ne!(a.pin().unwrap(), c.pin().unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(KEY_FILE))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        server_config(a).unwrap();
    }

    #[test]
    fn the_server_offers_only_tls_1_3_and_the_post_quantum_group() {
        let p = provider();
        assert_eq!(p.kx_groups.len(), 1);
        assert_eq!(p.kx_groups[0].name(), rustls::NamedGroup::X25519MLKEM768);
    }
}
