// SPDX-License-Identifier: AGPL-3.0-only
//! A person's photos arrive as in any messenger (D-165, as built 2026-12-01), between two real daemons at trust level
//! 2: a JPEG and a camera HEIC that a person sends to someone who keeps them Normal are downloaded, checked and saved
//! by the receiving node without the owner's decision, bit-identical. Kept Limited, the same photo waits for the
//! owner's tap, and after the tap it is checked and still waits for the owner: nothing is saved by itself. An agent's
//! photo from the same contact keeps the check and the owner's decision.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test person_media`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;

/// How long a test waits to be sure something did not happen.
const QUIET: Duration = Duration::from_secs(3);

fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

fn files(n: &Node) -> Vec<Value> {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .clone()
}

fn file(n: &Node, id: &str) -> Value {
    files(n)
        .into_iter()
        .find(|f| f["id"] == id)
        .unwrap_or(Value::Null)
}

fn wait_for(n: &Node, id: &str, what: &str, f: impl Fn(&Value) -> bool) -> Value {
    let t = Instant::now();
    loop {
        let x = file(n, id);
        if f(&x) {
            return x;
        }
        assert!(
            t.elapsed() < Duration::from_secs(90),
            "{}: {what}: {x}",
            n.name
        );
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// Alice's owner shares the fixture `fixture` under `name` with Bob: the file's ID.
fn share(a: &Node, src: &Path, fixture: &str, name: &str) -> (String, Vec<u8>) {
    let data = std::fs::read(corpus(fixture)).unwrap();
    let p = src.join(name);
    std::fs::write(&p, &data).unwrap();
    let v = a.json(&["share", "bob", p.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    (v["id"].as_str().unwrap().to_string(), data)
}

/// Alice and Bob through `relay`: levels 1–2 connect only through a relay.
fn two_nodes(root: &Path, relay: &LocalRelay) -> Vec<Node> {
    ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, Net::LocalRelay(relay.url.clone()));
            // The rule under test: no hold for a person's files
            x.hold_person_files = false;
            x.start();
            x.init();
            x
        })
        .collect()
}

/// Negative controls (each seen failing once): with `save_persons_media` answering false, Bob's photos stayed
/// `checked`; with `from_person` taking Limited, the tapped photo was saved by itself.
#[test]
fn a_persons_photos_are_saved_by_themselves_and_a_limited_ones_are_not() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = two_nodes(root.path(), &relay);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();

    // Normal (the default): saved by itself, as the person took it
    for (fixture, name, mime) in [
        ("poster.jpg", "IMG_0003.JPG", "image/jpeg"),
        ("photo.heic", "IMG_0001.HEIC", "image/heic"),
    ] {
        let (id, data) = share(a, &src, fixture, name);
        let f = wait_for(b, &id, "saved by itself", |x| x["state"] == "accepted");
        assert_eq!(f["mime"], mime, "{f}");
        assert_eq!(f["verdict"], "clean", "{f}");
        assert!(f["held"].is_null(), "{f}");
        let saved = std::fs::read(f["saved_path"].as_str().unwrap()).unwrap();
        assert_eq!(saved, data, "{name}: bit-identical");
    }

    // Limited: the photo waits for the owner's tap; after it, the check runs and the owner still decides
    b.json(&["close", "alice", "limited"]);
    let (id, _) = share(a, &src, "poster.jpg", "IMG_0004.JPG");
    wait_for(b, &id, "the offer", |x| !x.is_null());
    std::thread::sleep(QUIET);
    let f = file(b, &id);
    assert_eq!(f["fetch_on_tap"], true, "{f}");
    assert_eq!(f["state"], "offered", "{f}");
    b.json(&["files", "fetch", &id]);
    let f = wait_for(b, &id, "checked after the tap", |x| x["state"] == "checked");
    assert_eq!(f["mime"], "image/jpeg", "{f}");
    std::thread::sleep(QUIET);
    assert_eq!(file(b, &id)["state"], "checked", "never saved by itself");

    // An agent's photo from a contact kept Normal keeps the owner's decision
    b.json(&["close", "alice", "normal"]);
    // The sender treats the receiver as its own computer so that nothing asks on the sending side
    a.owner_json(&["trust", "bob", "5", "--yes"]);
    let tok = a.agent_add("camera", &["--local-level", "0"]);
    let p = src.join("IMG_0005.JPG");
    std::fs::copy(corpus("poster.jpg"), &p).unwrap();
    let r = a.agent_ok(&tok, &["share", "bob", p.to_str().unwrap()]);
    let id = r["file"]["id"]
        .as_str()
        .or(r["id"].as_str())
        .unwrap()
        .to_string();
    wait_for(b, &id, "the agent's photo is checked", |x| {
        x["state"] == "checked"
    });
    std::thread::sleep(QUIET);
    assert_eq!(file(b, &id)["state"], "checked", "an agent's file waits");
}

/// A minimal PDF with one line of text (its xref offsets computed for real).
fn plain_pdf(text: &str) -> Vec<u8> {
    let content = format!("BT /F1 18 Tf 20 150 Td ({text}) Tj ET");
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_string(),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".into(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>"
            .into(),
        format!("<< /Length {} >>\nstream\n{content}\nendstream", content.len()),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".into(),
    ];
    let mut out = b"%PDF-1.7\n".to_vec();
    let mut offs = Vec::new();
    for (i, o) in objects.iter().enumerate() {
        offs.push(out.len());
        out.extend_from_slice(format!("{} 0 obj\n{o}\nendobj\n", i + 1).as_bytes());
    }
    let xref = out.len();
    out.extend_from_slice(
        format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes(),
    );
    for o in offs {
        out.extend_from_slice(format!("{o:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .as_bytes(),
    );
    out
}

/// Any file from a person (2026-12-02, maintainer decision): a PDF and a text file a person sends to a node that
/// keeps them Normal (an agent host, a service node or anyone's computer) are saved into the link's folder by the node
/// itself, with no `files accept`; at level 3 as at level 2. Negative control (seen failing once): with `passes`
/// answering false, the PDF stayed `checked`.
#[test]
fn a_persons_pdf_and_text_are_saved_without_an_accept() {
    for level in [2u8, 3] {
        let relay = LocalRelay::start();
        let root = tempfile::tempdir().unwrap();
        let ns = two_nodes(root.path(), &relay);
        let (a, b) = (&ns[0], &ns[1]);
        pair(a, b, level);
        let src = root.path().join("src");
        std::fs::create_dir_all(&src).unwrap();
        for (name, data) in [
            ("contract.pdf", plain_pdf("Contract 42")),
            ("notes.txt", b"Shopping: bread, milk\n".to_vec()),
        ] {
            let p = src.join(name);
            std::fs::write(&p, &data).unwrap();
            let v = a.json(&["share", "bob", p.to_str().unwrap()]);
            assert_eq!(v["state"], "sent", "{v}");
            let id = v["id"].as_str().unwrap().to_string();
            let f = wait_for(b, &id, "saved by itself", |x| x["state"] == "accepted");
            assert!(f["held"].is_null(), "level {level} {name}: {f}");
            let saved = f["saved_path"].as_str().unwrap();
            assert!(
                saved.contains(&format!("/{name}")),
                "into the link's folder: {saved}"
            );
            assert_eq!(
                std::fs::read(saved).unwrap(),
                data,
                "level {level} {name}: bit-identical"
            );
        }
    }
}
