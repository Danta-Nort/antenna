// SPDX-License-Identifier: AGPL-3.0-only
//! `antenna-server`: the mailbox and relay roles of MAILBOX §3 as a local test server (D-143).
//!
//! The mailbox API speaks TLS 1.3 with `X25519MLKEM768` only (D-148): with the operator's certificate (`--tls-cert`,
//! `--tls-key`), or a self-signed one whose key it keeps in the data directory. On start it prints one JSON line to
//! stdout, so a test or a script can read it; logs go to stderr: `{"mailbox": "https://…/", "server":
//! "https://…/#pin-sha256=…", "pin": "…", "relay": "http://…"}`. `server` is what the owner gives to `antenna mailbox
//! on --server`; for a public certificate it is the URL alone and `pin` is `null`.
//!
//! With `--push-app` it also runs the `push` role (D-163): the gateway API under `/push/v1/`, which wakes phones through
//! Apple's push service with the publisher's key (`--apns-key-file`, owner-only), and with `--unifiedpush` Android
//! phones through the UnifiedPush distributor they chose (D-169); this server's mailboxes call it in process.
//!
//! With `--directory` it also runs the `directory` role (D-171, experimental): `@names` that resolve, by exact match
//! only, to signed records of address invites, under `/dir/v1/` on the same listener and in the same store; the ready
//! line then names its URL in `directory`.
//!
//! With `--acme-domain` the certificate comes from an ACME authority (Let's Encrypt by default) and is renewed while
//! the server runs (D-149): `server` is then `https://<first name>/`, and the authority validates the name over
//! TLS-ALPN-01 on its port 443, which must reach this loopback listener through a TCP pass-through.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

use std::sync::Arc;

use antenna_proto::mailbox::Pin;
use antenna_server::error::Error;
use antenna_server::{Config, Server, acme, pow, tls};
use clap::Parser;

/// Antenna server (local test build): offline mailboxes holding only end-to-end encrypted blobs, a push gateway that
/// wakes phones with no content, a username directory, and an iroh relay. It listens only on loopback addresses.
#[derive(Parser, Debug)]
#[command(name = "antenna-server", version)]
struct Args {
    /// Data directory for the mailbox store (created owner-only); without it the store lives in memory.
    #[arg(long)]
    data_dir: Option<PathBuf>,
    /// Address of the mailbox API (loopback only).
    #[arg(long, default_value = "127.0.0.1:0")]
    listen: SocketAddr,
    /// Also run the relay role on this address (loopback only).
    #[arg(long)]
    relay: Option<SocketAddr>,
    /// Also run the directory role (experimental): `@names` that resolve, by exact match only, to the records their
    /// keys signed, under `/dir/v1/` on the same address and store. Lookups are rate limited per client in memory and
    /// never logged; a new name costs the same proof of work as a mailbox.
    #[arg(long)]
    directory: bool,
    /// With `--directory`: the agent catalog (JSON, `docs/DIRECTORY.md` §10, experimental) served at
    /// `/dir/v1/catalog`; read again when the file changes, the last good copy kept on a bad edit.
    #[arg(long, requires = "directory")]
    catalog: Option<PathBuf>,
    /// Proof-of-work difficulty for creating a mailbox, in leading zero bits (raise only; the minimum is 18).
    #[arg(long, default_value_t = pow::MIN_BITS, value_parser = clap::value_parser!(u32).range(i64::from(pow::MIN_BITS)..=i64::from(pow::MAX_BITS)))]
    pow_bits: u32,
    /// The certificate chain (PEM) from a public authority for the mailbox API; with `--tls-key`. Without both, a
    /// self-signed certificate whose pin clients check (the key is kept in the data directory).
    #[arg(long, requires = "tls_key")]
    tls_cert: Option<PathBuf>,
    /// The private key (PEM) of `--tls-cert`.
    #[arg(long, requires = "tls_cert")]
    tls_key: Option<PathBuf>,
    /// Get and renew a public certificate for this DNS name from an ACME authority (repeat for more names; the first is
    /// the server's address). Needs `--data-dir`, where the account and the certificate are kept.
    #[arg(long = "acme-domain", value_name = "NAME", conflicts_with_all = ["tls_cert", "tls_key"], requires = "data_dir")]
    acme_domains: Vec<String>,
    /// A contact email for the ACME account (repeatable; optional).
    #[arg(long = "acme-contact", value_name = "EMAIL", requires = "acme_domains")]
    acme_contacts: Vec<String>,
    /// The ACME directory URL; Let's Encrypt's staging directory is
    /// https://acme-staging-v02.api.letsencrypt.org/directory.
    #[arg(long, value_name = "URL", default_value = acme::LETS_ENCRYPT, requires = "acme_domains")]
    acme_directory: String,
    /// The authority (PEM) trusted for the directory's own HTTPS instead of the built-in list, for a private ACME
    /// authority.
    #[arg(long, value_name = "PEM", requires = "acme_domains")]
    acme_directory_ca: Option<PathBuf>,
    /// Every connection starts with a PROXY protocol v2 header from the front on this host (HAProxy's
    /// `send-proxy-v2`): the client's address in it keys the per-address limits, in memory only, and is never written
    /// anywhere. A connection without a valid header is closed.
    #[arg(long)]
    proxy_protocol: bool,
    /// Check a mailbox server from the outside as a node would, then exit: TLS 1.3 with X25519MLKEM768, its
    /// certificate against its pins (`https://name/#pin-sha256=…`) or a public authority, and its `info`. Exit code 0
    /// when it passes.
    #[arg(long, value_name = "SERVER", exclusive = true)]
    check: Option<String>,
    /// Run the `push` role for this app (its bundle id, the APNs topic, or its Android package; repeatable): phones of
    /// that app are woken when a message waits in one of their mailboxes, with a constant payload. Needs Apple's key
    /// (`--apns-key-file`, `--apns-key-id`, `--apns-team-id`), `--unifiedpush`, or both; its handle keys are kept in
    /// `--data-dir`.
    #[arg(long = "push-app", value_name = "APP_ID", requires = "data_dir")]
    push_apps: Vec<String>,
    /// Also wake Android phones through UnifiedPush (experimental): the gateway then posts RFC 8291 encrypted pushes
    /// to the endpoint URLs devices register, only over https to port 443 of public addresses.
    #[arg(long, requires = "push_apps")]
    unifiedpush: bool,
    /// The APNs authentication key (the `.p8` file from the Apple Developer account), readable only by this server's
    /// user.
    #[arg(long, value_name = "PATH", requires = "push_apps")]
    apns_key_file: Option<PathBuf>,
    /// The ID of the APNs key (10 characters).
    #[arg(long, value_name = "ID", requires = "push_apps")]
    apns_key_id: Option<String>,
    /// The Apple Developer team ID (10 characters).
    #[arg(long, value_name = "ID", requires = "push_apps")]
    apns_team_id: Option<String>,
    /// The base URL clients name this server's gateway by (`https://name/`); by default the first `--acme-domain`, or
    /// the listening address.
    #[arg(long, value_name = "URL")]
    public_url: Option<String>,
    /// A push gateway elsewhere this server's mailboxes may wake devices through (repeatable); a target naming any
    /// other gateway is kept and never woken.
    #[arg(long = "push-gateway", value_name = "URL")]
    push_gateways: Vec<String>,
    /// TESTS ONLY, debug builds: send APNs pushes to this endpoint instead of Apple's (a fake over HTTP/2 on
    /// loopback).
    #[arg(long, value_name = "URL", hide = true, requires = "push_apps")]
    test_apns_endpoint: Option<String>,
    /// TESTS ONLY, debug builds: UnifiedPush endpoints may also be plain HTTP to a loopback address (a fake push
    /// server).
    #[arg(long, hide = true, requires = "unifiedpush")]
    test_unifiedpush_loopback: bool,
}

/// The push role's options, when `--push-app` is given.
fn push_options(args: &Args) -> Result<Option<antenna_server::push::Options>, Error> {
    use antenna_server::push::{Options, apns, up};
    if args.push_apps.is_empty() {
        return Ok(None);
    }
    let apns = match (&args.apns_key_file, &args.apns_key_id, &args.apns_team_id) {
        (Some(file), Some(key_id), Some(team_id)) => Some(apns::Options::apple(
            file.clone(),
            key_id.clone(),
            team_id.clone(),
        )),
        (None, None, None) if args.unifiedpush => None,
        _ => {
            return Err(Error::bad(
                "--push-app needs --apns-key-file, --apns-key-id and --apns-team-id, or --unifiedpush",
            ));
        }
    };
    let apns = match (apns, &args.test_apns_endpoint) {
        (Some(mut opts), Some(e)) => {
            // Another endpoint than Apple's would let a configuration send devices' tokens elsewhere: debug builds only
            if !cfg!(debug_assertions) {
                return Err(Error::bad(
                    "--test-apns-endpoint exists only in debug builds",
                ));
            }
            opts.production = e.clone();
            opts.sandbox = e.clone();
            Some(opts)
        }
        (None, Some(_)) => return Err(Error::bad("--test-apns-endpoint needs Apple's key")),
        (opts, None) => opts,
    };
    // Posting to a loopback endpoint would let a device make the gateway call this host's own services: debug builds
    // only (and `up::UnifiedPush` ignores the switch in a release build too)
    if args.test_unifiedpush_loopback && !cfg!(debug_assertions) {
        return Err(Error::bad(
            "--test-unifiedpush-loopback exists only in debug builds",
        ));
    }
    let up = args.unifiedpush.then_some(up::Options {
        test_loopback_http: args.test_unifiedpush_loopback,
    });
    Ok(Some(Options {
        apns,
        up,
        apps: args.push_apps.clone(),
    }))
}

/// The ACME options of the arguments, when `--acme-domain` is given.
fn acme_options(args: &Args) -> Result<Option<acme::Options>, Error> {
    if args.acme_domains.is_empty() {
        return Ok(None);
    }
    let directory_roots = match &args.acme_directory_ca {
        Some(path) => Some(tls::load_certs(path)?),
        None => None,
    };
    let opts = acme::Options {
        domains: args.acme_domains.clone(),
        contact: args.acme_contacts.clone(),
        directory: args.acme_directory.clone(),
        directory_roots,
    };
    Ok(Some(opts.normalized()?))
}

/// The TLS configuration and, for a self-signed certificate, its pin.
fn tls(args: &Args) -> Result<(Arc<rustls::ServerConfig>, Option<Pin>), Error> {
    let (id, self_signed) = match (&args.tls_cert, &args.tls_key) {
        (Some(c), Some(k)) => (tls::load_pem(c, k)?, false),
        _ => {
            if let Some(dir) = &args.data_dir {
                antenna_server::private_dir(dir)?;
            }
            let names = vec!["localhost".to_string(), args.listen.ip().to_string()];
            (tls::self_signed(args.data_dir.as_deref(), names)?, true)
        }
    };
    let pin = if self_signed { Some(id.pin()?) } else { None };
    Ok((tls::server_config(id)?, pin))
}

fn exit_code(e: &Error) -> ExitCode {
    eprintln!("antenna-server: {}", e.message);
    ExitCode::from(if e.code == antenna_server::error::code::BAD_REQUEST {
        2
    } else {
        1
    })
}

/// The log filter: this crate's events at the level `ANTENNA_SERVER_LOG` names (`error`, `warn`, `info`, `debug`,
/// `trace` or `off`; `info` otherwise) and nothing from any other crate. The relay's and the TLS stacks' own logs carry
/// a connection's peer address (iroh-relay opens a span `conn{peer=…}` per connection), and this server writes no
/// client address anywhere (MAILBOX Q-M5 a, D-160), so they stay off whatever the variable says.
fn log_filter(var: Option<&str>) -> tracing_subscriber::EnvFilter {
    const LEVELS: [&str; 6] = ["error", "warn", "info", "debug", "trace", "off"];
    let level = var
        .map(str::trim)
        .filter(|l| LEVELS.contains(l))
        .unwrap_or("info");
    tracing_subscriber::EnvFilter::new(format!("off,antenna_server={level}"))
}

/// A panic is reported by where it happened, never by its message: a dependency's message could carry a peer's
/// address or a request's bytes (D-160). The process then exits and systemd restarts it.
fn quiet_panics() {
    std::panic::set_hook(Box::new(|info| {
        let at = info
            .location()
            .map(|l| format!("{}:{}", l.file(), l.line()))
            .unwrap_or_default();
        eprintln!("antenna-server: internal error (panic at {at})");
    }));
}

#[tokio::main]
async fn main() -> ExitCode {
    quiet_panics();
    let var = std::env::var("ANTENNA_SERVER_LOG").ok();
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .with_env_filter(log_filter(var.as_deref()))
        .init();
    let args = Args::parse();
    if let Some(server) = &args.check {
        return match antenna_server::check::check(server, None).await {
            Ok(report) => {
                println!("{report}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("antenna-server: {}", e.message);
                ExitCode::from(1)
            }
        };
    }
    if let Err(e) = antenna_server::require_loopback(args.listen, "mailbox") {
        return exit_code(&e);
    }
    let acme = match acme_options(&args) {
        Ok(a) => a,
        Err(e) => return exit_code(&e),
    };
    let push = match push_options(&args) {
        Ok(p) => p,
        Err(e) => return exit_code(&e),
    };
    let (tls, pin) = if acme.is_some() {
        (None, None)
    } else {
        match tls(&args) {
            Ok((t, p)) => (Some(t), p),
            Err(e) => return exit_code(&e),
        }
    };
    let spec_override = acme.as_ref().map(acme::Options::spec);
    let public_url = args.public_url.clone().or_else(|| spec_override.clone());
    let config = Config {
        data_dir: args.data_dir,
        listen: args.listen,
        relay: args.relay,
        pow_bits: args.pow_bits,
        tls,
        acme,
        proxy_protocol: args.proxy_protocol,
        push,
        public_url,
        push_gateways: args.push_gateways.clone(),
        directory: args.directory.then(|| antenna_server::directory::Options {
            catalog: args.catalog.clone(),
            ..Default::default()
        }),
        ..Config::default()
    };
    let server = match Server::start(config).await {
        Ok(s) => s,
        Err(e) => return exit_code(&e),
    };
    let url = server.url();
    let directory_url = args.directory.then(|| url.clone());
    let ready = serde_json::json!({
        "mailbox": url,
        "server": spec_override.unwrap_or_else(|| tls::spec(&url, pin)),
        "pin": pin.map(|p| data_encoding::BASE64.encode(&p.0)),
        "relay": server.relay_url(),
        "directory": directory_url,
    });
    println!("{ready}");
    tracing::info!("antenna-server: serving");
    let _ = tokio::signal::ctrl_c().await;
    server.shutdown().await;
    ExitCode::SUCCESS
}
