// SPDX-License-Identifier: AGPL-3.0-only
//! The Notification Service Extension's work as one process, to measure its memory (D-164): iOS ends an extension
//! that goes over about 24 MB. Runs `antenna_nse_run`'s path ([`antenna_core::extension::run`]) on a data folder and
//! prints the report the extension's Swift reads. Measure a release build with the system's tools, for example on a
//! Mac: `/usr/bin/time -l target/release/examples/nse_probe <data folder> <device key, 64 hex>` ("peak memory
//! footprint" is what iOS counts). `nse_probe --serve <server data folder> <address>` runs a plain-HTTP test mailbox
//! server (as the integration tests do) in its own process, so the measured process holds only the extension's work.

use std::time::Duration;

use antenna_core::{extension, keystore::slots::DeviceKey};

fn main() {
    let mut args = std::env::args().skip(1);
    if std::env::args().nth(1).as_deref() == Some("--serve") {
        let (Some(dir), Some(addr)) = (std::env::args().nth(2), std::env::args().nth(3)) else {
            eprintln!("usage: nse_probe --serve <server data folder> <address>");
            std::process::exit(2);
        };
        serve(dir, &addr);
        return;
    }
    let (Some(dir), Some(key)) = (args.next(), args.next()) else {
        eprintln!("usage: nse_probe <data folder> <device key, 64 hex>");
        std::process::exit(2);
    };
    let bytes = data_encoding::HEXLOWER_PERMISSIVE
        .decode(key.as_bytes())
        .ok()
        .and_then(|b| <[u8; 32]>::try_from(b).ok());
    let Some(bytes) = bytes else {
        eprintln!("the device key is 32 bytes in hex");
        std::process::exit(2);
    };
    let cfg = extension::Config {
        data_dir: dir.into(),
        device_key: DeviceKey::new(zeroize::Zeroizing::new(bytes)),
        unlock_key: None,
        preview: extension::Preview::Content,
        deadline: Duration::from_secs(20),
        lock_wait: Duration::ZERO,
        http_loopback: true,
        crash_after_first_step: false,
    };
    let t = std::time::Instant::now();
    let out = extension::run(&cfg);
    println!("{}", antenna_mobile::ffi::report_json(&out));
    eprintln!("took {:?}", t.elapsed());
}

/// The test mailbox server until the process is killed.
fn serve(dir: String, addr: &str) {
    let Ok(listen) = addr.parse() else {
        eprintln!("bad address: {addr}");
        std::process::exit(2);
    };
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("a runtime for the test server");
    rt.block_on(async move {
        let cfg = antenna_server::Config {
            listen,
            data_dir: Some(dir.into()),
            ..Default::default()
        };
        let server = antenna_server::Server::start(cfg)
            .await
            .expect("the test server starts");
        eprintln!("serving on {}", server.addr());
        std::future::pending::<()>().await;
    });
}
