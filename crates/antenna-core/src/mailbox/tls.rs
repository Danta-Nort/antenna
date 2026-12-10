// SPDX-License-Identifier: AGPL-3.0-only
//! TLS of the mailbox client (MAILBOX §3, §4.4, D-148): TLS 1.3 only, the key exchange `X25519MLKEM768` only, and one
//! of two certificate checks per server. A server with pins (a self-signed one, `#pin-sha256=…`) passes when the
//! SHA-256 of its certificate's SubjectPublicKeyInfo is one of them and the handshake is signed by that key; the name,
//! the issuer and the dates do not count, as with Syncthing's device certificates. A server without pins passes the
//! platform's WebPKI check for its name (`rustls-platform-verifier`). Anything else fails the handshake, and the
//! daemon does not use the server (`mailbox_tls`): no custom cryptography, only rustls and aws-lc-rs.

use std::sync::Arc;

use antenna_proto::mailbox::Pin;
use rustls::{
    CertificateError, DigitallySignedStruct, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{CryptoProvider, WebPkiSupportedAlgorithms, aws_lc_rs},
    pki_types::{CertificateDer, ServerName, UnixTime},
};
use sha2::{Digest, Sha256};

use crate::error::{Error, Result};

/// The provider of mailbox connections: the daemon's aws-lc-rs with only `X25519MLKEM768` (MAILBOX §3, §8.1 "harvest
/// now, decrypt later"). A server without the post-quantum group fails the handshake instead of falling back to a
/// classical one: unlike the iroh transport, which keeps `X25519` for relays outside our control (D-5), every mailbox
/// server is an Antenna server or one its owner set up for it.
pub(crate) fn provider() -> Arc<CryptoProvider> {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = vec![aws_lc_rs::kx_group::X25519MLKEM768];
    Arc::new(p)
}

/// A client configuration with this verifier: TLS 1.3 only, [`provider`].
pub(crate) fn client_config(verifier: Arc<dyn ServerCertVerifier>) -> Result<rustls::ClientConfig> {
    Ok(rustls::ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| Error::internal(format!("mailbox tls: {e}")))?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth())
}

/// The WebPKI check of the platform, for servers without pins.
pub(crate) fn webpki() -> Result<Arc<dyn ServerCertVerifier>> {
    let v = rustls_platform_verifier::Verifier::new(provider())
        .map_err(|e| Error::internal(format!("mailbox tls: {e}")))?;
    Ok(Arc::new(v))
}

/// SHA-256 of a certificate's SubjectPublicKeyInfo (MAILBOX §4.4).
pub(crate) fn spki_pin(cert: &CertificateDer<'_>) -> std::result::Result<Pin, rustls::Error> {
    let parsed = rustls::server::ParsedCertificate::try_from(cert)?;
    Ok(Pin(Sha256::digest(
        parsed.subject_public_key_info().as_ref(),
    )
    .into()))
}

/// The check of a server with pins.
#[derive(Debug)]
pub(crate) struct PinVerifier {
    pins: Vec<Pin>,
    algs: WebPkiSupportedAlgorithms,
}

impl PinVerifier {
    /// A verifier that accepts only these pins.
    pub(crate) fn new(pins: Vec<Pin>) -> Self {
        Self {
            pins,
            algs: provider().signature_verification_algorithms,
        }
    }
}

impl ServerCertVerifier for PinVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        let pin = spki_pin(end_entity)?;
        if self.pins.contains(&pin) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(
                CertificateError::ApplicationVerificationFailure,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        // Never reached: the configuration has TLS 1.3 only
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algs)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        // The pinned key signed this handshake: a copy of the certificate without the key gets nowhere
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algs)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algs.supported_schemes()
    }
}

/// The failure is the TLS check (a certificate, a pin, the version or the group), not the network: walks the error's
/// sources, looking inside `std::io::Error`, whose `source()` skips the error it wraps.
pub(crate) fn is_tls_failure(err: &(dyn std::error::Error + 'static)) -> bool {
    let mut cur: Option<&(dyn std::error::Error + 'static)> = Some(err);
    while let Some(e) = cur {
        if e.downcast_ref::<rustls::Error>().is_some() {
            return true;
        }
        if let Some(io) = e.downcast_ref::<std::io::Error>()
            && let Some(inner) = io.get_ref()
            && is_tls_failure(inner)
        {
            return true;
        }
        cur = e.source();
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mailbox_connections_offer_only_the_post_quantum_group() {
        let p = provider();
        assert_eq!(p.kx_groups.len(), 1);
        assert_eq!(p.kx_groups[0].name(), rustls::NamedGroup::X25519MLKEM768);
    }

    #[test]
    fn a_tls_error_is_found_inside_an_io_error() {
        let io = std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            rustls::Error::InvalidCertificate(CertificateError::UnknownIssuer),
        );
        assert!(is_tls_failure(&io));
        let plain = std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "refused");
        assert!(!is_tls_failure(&plain));
    }
}
