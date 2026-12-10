// SPDX-License-Identifier: AGPL-3.0-only
//! The Antenna server, stage M1 of `docs/MAILBOX.md` (D-143): one process with the roles of MAILBOX §3.
//!
//! - `mailbox`: offline mailboxes that hold only blobs under end-to-end encryption, addressed by random capabilities
//!   the server knows only as hashes ([`mailbox`], [`store`]); the API of §4.6 ([`http`], [`wire`]), the proof of work
//!   of §5.2 ([`pow`]), the quotas, limits and expiry of §4.7 ([`limits`]).
//! - `relay`: an iroh-relay for NAT traversal of the nodes' pairwise endpoints (§7), the same crate and version the
//!   integration tests run locally (D-36).
//!
//! - `directory` ([`directory`], D-171, experimental): names that resolve by exact match to the signed record of an
//!   address invite (`docs/DIRECTORY.md`), under `/dir/v1/`, in the same store.
//! - `push` ([`push`], stage M3, D-163): wakes a phone through Apple's push service when a message waits in one of its
//!   mailboxes, with a constant payload and handles sealed for the gateway itself; a mailbox of this server calls it in
//!   process ([`wake`]), one elsewhere over `/push/v1/wake`.
//!
//! **A local test server.** It listens only on loopback addresses, like the local relay of D-36: the `forward` role
//! and metrics are later steps of MAILBOX §11; a public deployment sits behind a front on the same host (D-161). With
//! [`Config::acme`] it gets a public certificate itself ([`acme`], D-149), which the authority can validate only
//! through a TCP pass-through from the public name's port 443 to the loopback listener.
//! [`Server::start`] refuses any other address. On a public server it sits behind a front on the same host that routes
//! its name to it and sends each client's address in a PROXY v2 header ([`proxy`], D-161). The mailbox API speaks TLS 1.3 with `X25519MLKEM768` only ([`tls`],
//! D-148) when [`Config::tls`] is given, as the binary always does; without it, plain HTTP for the in-process test
//! servers of the daemon's integration tests.

pub mod acme;
pub mod catalog;
pub mod check;
pub mod directory;
pub mod error;
pub mod http;
pub mod limits;
pub mod mailbox;
pub mod pow;
pub mod private_file;
pub mod proxy;
pub mod push;
pub mod qr_records;
pub mod quiet;
pub mod store;
pub mod tls;
pub mod wake;
pub mod wire;

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use rand::TryRngCore;
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

use crate::directory::Directory;
use crate::error::{Error, Result, code};
use crate::limits::{Clock, Limits, SystemClock};
use crate::mailbox::{Announce, Mailbox};
use crate::pow::PowState;
use crate::store::Store;

/// The name of the store file in the data directory.
pub const STORE_FILE: &str = "mailbox.sqlite";

/// How the server is started.
pub struct Config {
    /// The data directory (created with owner-only permissions); `None` keeps the store in memory.
    pub data_dir: Option<PathBuf>,
    /// Where the mailbox API listens; a loopback address (port 0 picks a free port).
    pub listen: SocketAddr,
    /// Where the relay listens, if the `relay` role is on; a loopback address.
    pub relay: Option<SocketAddr>,
    /// Proof-of-work difficulty; raised to [`pow::MIN_BITS`] if lower.
    pub pow_bits: u32,
    /// Quotas and rate limits.
    pub limits: Limits,
    /// The clock (tests move it by hand).
    pub clock: Arc<dyn Clock>,
    /// How often expired blobs and idle mailboxes are removed.
    pub gc_every: Duration,
    /// TLS of the mailbox API ([`tls::server_config`]); `None`: plain HTTP (in-process test servers only).
    pub tls: Option<Arc<rustls::ServerConfig>>,
    /// A certificate from an ACME authority instead of [`Config::tls`] (D-149); needs [`Config::data_dir`], where the
    /// account key and the certificate are cached (directory [`acme::CACHE_DIR`]).
    pub acme: Option<acme::Options>,
    /// Every connection starts with a PROXY protocol v2 header from a front on this host ([`proxy`], D-161): the
    /// client's address in it keys the per-address limits (in memory only); a connection without one is closed.
    pub proxy_protocol: bool,
    /// The `push` role (D-163): its keys are kept in the data directory ([`push::keys::KEYS_FILE`]).
    pub push: Option<push::Options>,
    /// The base URL clients name this server's own gateway by in their push targets (`https://name/`); without it,
    /// [`Server::url`].
    pub public_url: Option<String>,
    /// Gateways elsewhere this server's mailboxes may wake devices through (`/push/v1/wake` over HTTPS).
    pub push_gateways: Vec<String>,
    /// The `directory` role (D-171): `/dir/v1/` on the same listener and store.
    pub directory: Option<directory::Options>,
    /// How long each phase of a request may take and how many connections one address prefix may hold.
    pub connections: http::Connections,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            data_dir: None,
            listen: SocketAddr::from(([127, 0, 0, 1], 0)),
            relay: None,
            pow_bits: pow::MIN_BITS,
            limits: Limits::default(),
            clock: Arc::new(SystemClock),
            gc_every: Duration::from_secs(3600),
            tls: None,
            acme: None,
            proxy_protocol: false,
            push: None,
            public_url: None,
            push_gateways: Vec::new(),
            directory: None,
            connections: http::Connections::default(),
        }
    }
}

/// Refuses an address that is not loopback: this build is a local test server (D-143).
pub fn require_loopback(addr: SocketAddr, what: &str) -> Result<()> {
    if addr.ip().is_loopback() {
        Ok(())
    } else {
        Err(Error::bad(format!(
            "{what}: {addr} is not a loopback address; this build is a local test server and listens only on \
             loopback (D-143)"
        )))
    }
}

fn random_key() -> Result<[u8; 32]> {
    let mut k = [0u8; 32];
    rand::rngs::OsRng
        .try_fill_bytes(&mut k)
        .map_err(|e| Error::internal("rng", e))?;
    Ok(k)
}

/// Creates the data directory with owner-only permissions.
#[cfg(unix)]
pub fn private_dir(dir: &std::path::Path) -> Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|e| Error::internal("io", e))?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
        .map_err(|e| Error::internal("io", e))
}

/// Creates the data directory.
#[cfg(not(unix))]
pub fn private_dir(dir: &std::path::Path) -> Result<()> {
    std::fs::create_dir_all(dir).map_err(|e| Error::internal("io", e))
}

/// A running server.
pub struct Server {
    mailbox: Arc<Mailbox>,
    directory: Option<Arc<Directory>>,
    addr: SocketAddr,
    relay_url: Option<String>,
    relay: Option<iroh_relay::server::Server>,
    tasks: Vec<JoinHandle<()>>,
    tls: bool,
}

impl Server {
    /// Starts the server: opens the store, binds the mailbox API and, if configured, the relay.
    pub async fn start(config: Config) -> Result<Self> {
        require_loopback(config.listen, "mailbox")?;
        if let Some(r) = config.relay {
            require_loopback(r, "relay")?;
        }
        let acme_tls = match (&config.acme, &config.tls, &config.data_dir) {
            (Some(_), Some(_), _) => {
                return Err(Error::bad(
                    "acme: give either a certificate or ACME, not both",
                ));
            }
            (Some(_), None, None) => {
                // Without a cache every start would order a new certificate and soon hit the authority's limits
                return Err(Error::bad(
                    "acme: needs a data directory to keep the account and the certificate",
                ));
            }
            (Some(opts), None, Some(dir)) => {
                private_dir(dir)?;
                Some(acme::start(opts, &dir.join(acme::CACHE_DIR))?)
            }
            (None, ..) => None,
        };
        let store = match &config.data_dir {
            Some(dir) => {
                private_dir(dir)?;
                Store::open(Some(&dir.join(STORE_FILE)))?
            }
            None => Store::open(None)?,
        };
        let listener = TcpListener::bind(config.listen)
            .await
            .map_err(|e| Error::internal("bind", e))?;
        let addr = listener
            .local_addr()
            .map_err(|e| Error::internal("bind", e))?;

        let (relay, relay_url) = match config.relay {
            Some(bind) => {
                let mut cfg = iroh_relay::server::ServerConfig::default();
                cfg.relay = Some(iroh_relay::server::RelayConfig::new(bind));
                let server = iroh_relay::server::Server::spawn(cfg)
                    .await
                    .map_err(|e| Error::internal("relay", e))?;
                let url = server
                    .http_addr()
                    .map(|a| format!("http://{a}"))
                    .ok_or_else(|| Error::new(code::INTERNAL, "relay: no HTTP address"))?;
                (Some(server), Some(url))
            }
            None => (None, None),
        };

        let announce = Announce {
            relay: relay_url.clone(),
            policy: None,
            push: config.push.is_some(),
            directory: config.directory.is_some(),
        };
        let pow = PowState::new(random_key()?, config.pow_bits);
        let gc_clock = config.clock.clone();
        let gateway = match &config.push {
            Some(opts) => {
                let keys = config
                    .data_dir
                    .as_ref()
                    .map(|d| d.join(push::keys::KEYS_FILE));
                Some(Arc::new(push::Gateway::new(
                    opts,
                    keys.as_deref(),
                    random_key()?,
                    config.pow_bits,
                    config.clock.clone(),
                )?))
            }
            None => None,
        };
        let mailbox = Arc::new(Mailbox::new(
            store,
            pow,
            config.limits,
            config.clock.clone(),
            announce,
        ));

        let directory = match config.directory {
            Some(opts) => Some(Arc::new(Directory::new(
                mailbox.store_handle(),
                random_key()?,
                config.pow_bits,
                config.clock.clone(),
                opts,
            ))),
            None => None,
        };

        let tls = config.tls.is_some() || config.acme.is_some();
        let scheme = if tls { "https" } else { "http" };
        let own_url = config
            .public_url
            .clone()
            .unwrap_or_else(|| format!("{scheme}://{addr}/"));
        if gateway.is_some() || !config.push_gateways.is_empty() {
            let waker = wake::Waker::new(
                gateway.clone().map(|g| (own_url, g)),
                &config.push_gateways,
                mailbox.store_handle(),
            )?;
            mailbox.set_waker(Arc::new(waker));
        }
        let mut tasks = Vec::new();
        let listener_tls = match acme_tls {
            Some((t, driver)) => {
                tasks.push(tokio::spawn(driver));
                Some(t)
            }
            None => config.tls.map(|config| tls::Tls {
                config,
                challenge: None,
            }),
        };
        tasks.push(tokio::spawn(http::serve(
            listener,
            http::Front {
                tls: listener_tls,
                proxy_protocol: config.proxy_protocol,
                gateway: gateway.clone(),
                directory: directory.clone(),
                connections: config.connections.clone(),
            },
            mailbox.clone(),
        )));
        let gc_box = mailbox.clone();
        let gc_gateway = gateway;
        let gc_dir = directory.clone();
        let every = config.gc_every.max(Duration::from_secs(1));
        tasks.push(tokio::spawn(async move {
            loop {
                if let Err(e) = gc_box.gc() {
                    tracing::warn!("mailbox gc: {e}");
                }
                // The gateway's keys rotate on the day they are due, and its per-device counts of past days go
                if let Some(g) = &gc_gateway
                    && let Err(e) = g.gc()
                {
                    tracing::warn!("push gc: {e}");
                }
                // Holds that ended and the directory's rate windows go
                if let Some(d) = &gc_dir
                    && let Err(e) = d.gc()
                {
                    tracing::warn!("directory gc: {e}");
                }
                // Also right after midnight: a blob whose last day ended is deleted then, not up to `every` later
                // (D-160)
                tokio::time::sleep(limits::gc_delay(gc_clock.now_s(), every)).await;
            }
        }));
        Ok(Self {
            mailbox,
            directory,
            addr,
            relay_url,
            relay,
            tasks,
            tls,
        })
    }

    /// The address of the mailbox API.
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// The base URL of the mailbox API (`https://127.0.0.1:PORT/`, or `http://…` without TLS).
    pub fn url(&self) -> String {
        let scheme = if self.tls { "https" } else { "http" };
        format!("{scheme}://{}/", self.addr)
    }

    /// The relay URL, when the `relay` role is on.
    pub fn relay_url(&self) -> Option<&str> {
        self.relay_url.as_deref()
    }

    /// Runs expiry now (tests, after moving the clock); returns (blobs, mailboxes) removed.
    pub fn gc(&self) -> Result<(u64, u64)> {
        self.mailbox.gc()
    }

    /// Runs the directory's expiry now (tests, after moving the clock); returns the holds removed (0 without the
    /// role).
    pub fn directory_gc(&self) -> Result<u64> {
        match &self.directory {
            Some(d) => d.gc(),
            None => Ok(0),
        }
    }

    /// Stops the server: closes the listener, every connection and the relay.
    pub async fn shutdown(mut self) {
        for t in self.tasks.drain(..) {
            t.abort();
            let _ = t.await;
        }
        if let Some(r) = self.relay.take() {
            let _ = r.shutdown().await;
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        for t in &self.tasks {
            t.abort();
        }
    }
}
