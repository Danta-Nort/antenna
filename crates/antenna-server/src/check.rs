// SPDX-License-Identifier: AGPL-3.0-only
//! `antenna-server --check <server>`: a mailbox server checked from the outside the way a node checks it (D-148), for
//! an operator after an install or a certificate renewal. TLS 1.3 with `X25519MLKEM768` only; the certificate against
//! the server's pins when its text form carries them (`https://…/#pin-sha256=…`), otherwise against the Mozilla roots
//! for its name; then `GET /mbx/v1/info`. Common tools cannot do this yet: the OpenSSL of most distributions has no
//! `X25519MLKEM768`, and the server refuses every classical group.

use std::sync::Arc;
use std::time::Duration;

use antenna_proto::mailbox::{MbxServer, Pin};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::error::{Error, Result};
use crate::tls::{provider, spki_pin};
use crate::wire::{self, ServerInfo};

/// The whole check, connection to answer, must finish within this.
const CHECK_TIMEOUT: Duration = Duration::from_secs(20);

/// The most bytes read of the answer to `info`.
const MAX_ANSWER: u64 = 64 * 1024;

/// What a check found.
#[derive(Debug)]
pub struct Report {
    /// The server's API base.
    pub url: String,
    /// How its certificate was checked: `pin` or `authority`.
    pub verified_by: &'static str,
    /// The server's `info`.
    pub info: ServerInfo,
}

impl std::fmt::Display for Report {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let l = &self.info.limits;
        write!(
            f,
            "{}: ok, TLS 1.3 with X25519MLKEM768, certificate checked by {}; protocol {:?}, roles {}, blobs kept {} \
             days at most, mailboxes unread for {} days deleted, proof of work {} bits",
            self.url,
            self.verified_by,
            self.info.v,
            self.info.roles.join(","),
            l.ttl_days,
            l.idle_days,
            self.info.pow.bits
        )?;
        // The push role and the gateways its mailboxes wake phones through (D-163)
        if !self.info.gateways.is_empty() {
            write!(f, ", wakes phones through {}", self.info.gateways.join(","))?;
        }
        Ok(())
    }
}

/// Accepts the certificate only when its key hashes to one of the pins, as the daemon does for a self-signed server.
#[derive(Debug)]
struct Pinned(Vec<Pin>);

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        let pin = spki_pin(end_entity).map_err(|e| rustls::Error::General(e.message))?;
        if self.0.contains(&pin) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General(
                "the certificate matches no pin".into(),
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        // The configuration offers TLS 1.3 only, so this is never called; refuse if it is
        Err(rustls::Error::General("TLS 1.2 is not offered".into()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// The host and port of an `https://host[:port]/` URL.
fn host_port(url: &str) -> Result<(String, u16)> {
    let rest = url
        .strip_prefix("https://")
        .and_then(|r| r.strip_suffix('/'))
        .ok_or_else(|| Error::bad("check: the server is https://name/ or https://name:port/"))?;
    let port = |p: &str| {
        p.parse::<u16>()
            .map_err(|_| Error::bad("check: not a port in the URL"))
    };
    let (host, port) = match rest.strip_prefix('[') {
        Some(v6) => match v6.split_once(']') {
            Some((h, "")) => (h, 443),
            Some((h, p)) => (
                h,
                port(
                    p.strip_prefix(':')
                        .ok_or_else(|| Error::bad("check: not a URL"))?,
                )?,
            ),
            None => return Err(Error::bad("check: not a URL")),
        },
        None => match rest.split_once(':') {
            Some((h, p)) => (h, port(p)?),
            None => (rest, 443),
        },
    };
    if host.is_empty() {
        return Err(Error::bad("check: no host in the URL"));
    }
    Ok((host.to_owned(), port))
}

/// Checks the server `spec` (its text form, with pins for a self-signed one). `roots` replaces the Mozilla roots for
/// a server without pins (a private authority, tests).
pub async fn check(spec: &str, roots: Option<Vec<CertificateDer<'static>>>) -> Result<Report> {
    let server = MbxServer::from_spec(spec).ok_or_else(|| {
        Error::bad("check: not a mailbox server: https://name/ (with #pin-sha256=… if self-signed)")
    })?;
    let (host, port) = host_port(&server.url)?;
    let builder = ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| Error::bad(format!("check: {e}")))?;
    let (mut cfg, verified_by) = match &server.pin {
        Some(pins) => (
            builder
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(Pinned(pins.clone())))
                .with_no_client_auth(),
            "pin",
        ),
        None => {
            let mut store = RootCertStore::empty();
            match roots {
                Some(r) => {
                    for c in r {
                        store.add(c).map_err(|e| {
                            Error::bad(format!("check: a root does not parse: {e}"))
                        })?;
                    }
                }
                None => store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned()),
            }
            (
                builder.with_root_certificates(store).with_no_client_auth(),
                "authority",
            )
        }
    };
    cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
    let name =
        ServerName::try_from(host.clone()).map_err(|_| Error::bad("check: not a host name"))?;
    let request = format!("GET /mbx/v1/info HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n");
    let run = async {
        let tcp = tokio::net::TcpStream::connect((host.as_str(), port))
            .await
            .map_err(|e| Error::bad(format!("check: cannot connect: {e}")))?;
        let mut tls = tokio_rustls::TlsConnector::from(Arc::new(cfg))
            .connect(name, tcp)
            .await
            .map_err(|e| Error::bad(format!("check: TLS: {e}")))?;
        tls.write_all(request.as_bytes())
            .await
            .map_err(|e| Error::bad(format!("check: {e}")))?;
        let mut answer = Vec::new();
        // The server may close without close_notify after `connection: close`; what arrived counts
        let _ = (&mut tls).take(MAX_ANSWER).read_to_end(&mut answer).await;
        Ok::<_, Error>(answer)
    };
    let answer = tokio::time::timeout(CHECK_TIMEOUT, run)
        .await
        .map_err(|_| Error::bad("check: no answer in time"))??;
    let split = answer
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| Error::bad("check: not an HTTP answer"))?;
    let head = String::from_utf8_lossy(&answer[..split]);
    let status = head.lines().next().unwrap_or_default();
    if !status.starts_with("HTTP/1.1 200") {
        return Err(Error::bad(format!("check: info answered {status}")));
    }
    let info: ServerInfo = wire::decode(&answer[split + 4..])?;
    Ok(Report {
        url: server.url,
        verified_by,
        info,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_report_names_the_push_role_and_its_gateways() {
        let info = ServerInfo {
            v: vec![1],
            roles: vec!["mailbox".into(), "push".into()],
            limits: crate::limits::Limits::default().info(),
            pow: crate::wire::InfoPow {
                bits: 18,
                challenge: serde_bytes::ByteBuf::from(vec![0; 32]),
                valid_s: 600,
            },
            relay: None,
            policy: None,
            gateways: vec!["https://m.example.com/".into()],
        };
        let line = Report {
            url: "https://m.example.com/".into(),
            verified_by: "authority",
            info,
        }
        .to_string();
        assert!(line.contains("roles mailbox,push"), "{line}");
        assert!(
            line.ends_with("proof of work 18 bits, wakes phones through https://m.example.com/"),
            "{line}"
        );
    }

    #[test]
    fn hosts_and_ports_of_server_urls() {
        assert_eq!(
            host_port("https://m.example.com/").unwrap(),
            ("m.example.com".into(), 443)
        );
        assert_eq!(
            host_port("https://localhost:8443/").unwrap(),
            ("localhost".into(), 8443)
        );
        assert_eq!(
            host_port("https://127.0.0.1:9/").unwrap(),
            ("127.0.0.1".into(), 9)
        );
        assert!(host_port("http://m.example.com/").is_err());
        assert!(host_port("https://m.example.com:x/").is_err());
        assert_eq!(
            host_port("https://[2001:db8::1]:8443/").unwrap(),
            ("2001:db8::1".into(), 8443)
        );
        assert!(host_port("https:///").is_err());
    }
}
