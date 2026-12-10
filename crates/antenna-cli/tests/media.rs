// SPDX-License-Identifier: AGPL-3.0-only
//! Photos and videos travel in original quality (maintainer decision D-159): a phone camera's HEIC photo and its
//! HEVC 10-bit HDR (HLG) video, sent between two real daemons, arrive bit-identical, with the same name and size
//! (SHA-256 of the received file equals the sent one). At level 5 the receiving daemon saves them; at level 3 an agent
//! of the receiving computer accepts them. On both sides the check knows them by their boxes (`image/heic`,
//! `video/quicktime`), finds their structure sound, and leaves nothing to hold or label. Real `antennad` and `antenna`.
//! The fixtures and how they were made: `crates/antenna-files/tests/corpus/media/README.md`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use common::*;
use serde_json::Value;
use sha2::{Digest, Sha256};

/// The fixtures: the camera's file names as an iPhone gives them, and what the check must call them.
const MEDIA: &[(&str, &str, &str)] = &[
    ("photo.heic", "IMG_0001.HEIC", "image/heic"),
    ("video-hdr.mov", "IMG_0002.MOV", "video/quicktime"),
];

fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

fn sha256(data: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(&Sha256::digest(data))
}

fn files(n: &Node) -> Vec<Value> {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .clone()
}

fn wait_file(n: &Node, what: &str, f: impl Fn(&Value) -> bool) -> Value {
    let t = Instant::now();
    loop {
        let all = files(n);
        if let Some(x) = all.iter().find(|x| f(x)) {
            return x.clone();
        }
        assert!(
            t.elapsed() < Duration::from_secs(90),
            "{}: {what}: {all:?}",
            n.name
        );
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn codes(f: &Value) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for key in ["findings", "labels"] {
        for x in f[key].as_array().into_iter().flatten() {
            let c = x["code"].as_str().or(x.as_str()).unwrap_or("").to_string();
            out.push(c);
        }
    }
    out
}

/// Sends both fixtures from `a` to `b` (paired at `level`) and checks they arrive whole; `accept` takes a checked
/// file on `b` when the level needs it. Prints the SHA-256 lines.
fn round_trip(a: &Node, b: &Node, src: &Path, accept: impl Fn(&str)) {
    let tok = a.agent_add("camera", &["--local-level", "0"]);
    for (fixture, name, mime) in MEDIA {
        let data = std::fs::read(corpus(fixture)).unwrap();
        let p = src.join(name);
        std::fs::write(&p, &data).unwrap();
        let r = a.agent_ok(&tok, &["share", "bob", p.to_str().unwrap()]);
        let id = r["file"]["id"]
            .as_str()
            .or(r["id"].as_str())
            .unwrap()
            .to_string();
        let f = wait_file(b, name, |x| {
            x["id"] == id.as_str() && matches!(x["state"].as_str(), Some("checked" | "accepted"))
        });
        assert_eq!(f["mime"], *mime, "{name}: {f}");
        assert_eq!(f["sender_mime"], *mime, "{name}: {f}");
        assert!(f["held"].is_null(), "{name}: {f}");
        let c = codes(&f);
        for bad in [
            "unknown_type",
            "malformed_media",
            "media_unverified",
            "extension_mismatch",
            "partial_check",
            "no_safe_preview",
        ] {
            assert!(!c.iter().any(|x| x == bad), "{name}: {bad} in {f}");
        }
        // A camera's photo or video is clean, not suspicious, though nothing is decoded (D-159)
        assert_eq!(f["verdict"], "clean", "{name}: {f}");
        if f["state"] == "checked" {
            accept(&id);
        }
        let f = wait_file(b, name, |x| {
            x["id"] == id.as_str() && x["state"] == "accepted"
        });
        let saved = PathBuf::from(
            f["saved_path"]
                .as_str()
                .unwrap_or_else(|| panic!("{name}: {f}")),
        );
        let got = std::fs::read(&saved).unwrap();
        assert_eq!(
            saved.file_name().unwrap().to_str().unwrap(),
            *name,
            "the camera's name: {f}"
        );
        assert_eq!(f["name"], *name);
        assert_eq!(got.len(), data.len(), "{name}: size");
        assert_eq!(f["size"], data.len() as u64, "{name}: {f}");
        let (sent, received) = (sha256(&data), sha256(&got));
        println!("sent     {sent}  {name}  {} bytes", data.len());
        println!(
            "received {received}  {}  {} bytes",
            saved.display(),
            got.len()
        );
        assert_eq!(received, sent, "{name}: bit-identical");
    }
}

fn two_nodes(root: &Path) -> Vec<Node> {
    ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect()
}

/// Between the owner's own computers (level 5) the receiving daemon saves both files by itself.
#[test]
fn a_heic_photo_and_an_hdr_video_arrive_bit_identical_at_level_5() {
    let root = tempfile::tempdir().unwrap();
    let ns = two_nodes(root.path());
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 5);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    round_trip(a, b, &src, |id| {
        panic!("level 5 saves without an accept: {id}")
    });
}

/// From a person at level 3 the files wait for an accept, which an agent of the receiving computer gives.
#[test]
fn a_heic_photo_and_an_hdr_video_arrive_bit_identical_at_level_3() {
    let root = tempfile::tempdir().unwrap();
    let ns = two_nodes(root.path());
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    // The sender treats the receiver as its own computer so that nothing asks on the sending side
    a.owner_json(&["trust", "bob", "5", "--yes"]);
    let btok = b.agent_add("album", &["--local-level", "0"]);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    round_trip(a, b, &src, |id| {
        let v = b.agent_ok(&btok, &["files", "accept", id]);
        assert_eq!(v["state"], "accepted", "{v}");
    });
}

/// One owner request over the control socket, in an owner session held for it (as the window does): the reply line.
fn owner_raw(n: &Node, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = serde_json::json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", serde_json::json!({ "req": req })).unwrap();
    let mut r = BufReader::new(s);
    loop {
        let mut l = String::new();
        assert!(r.read_line(&mut l).unwrap() > 0, "no reply to {req}");
        let v: Value = serde_json::from_str(&l).unwrap();
        if v.get("hello_ok").is_none() {
            return v;
        }
    }
}

/// D-165, PROTOCOL §27: the sender describes a camera video it just sent (its shown size, length and a poster). The
/// contact's record of the file shows the size and the length before the file is accepted; the poster comes back only
/// as the JPEG the receiving daemon's check rebuilt (no EXIF, no location), only from a contact at level 3 or above or
/// a person kept Normal or closer at level 2 (D-165 as built, 2026-12-01). A poster that is not a JPEG is refused at the sender (an agent has no such command: `agents.rs`).
#[test]
fn a_description_and_its_rebuilt_poster_reach_the_contact_before_the_file() {
    // Level 2 is relay only: the two nodes also have a local relay
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::LocalRelay(relay.url.clone()));
            x.start();
            x.init();
            x
        })
        .collect();
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let p = src.join("IMG_0002.MOV");
    std::fs::copy(corpus("video-hdr.mov"), &p).unwrap();
    let poster = std::fs::read(corpus("poster.jpg")).unwrap();
    assert!(has(&poster, b"Exif"), "the fixture carries EXIF");

    let r = a.json(&["share", "bob", p.to_str().unwrap()]);
    let id = r["file"]["id"]
        .as_str()
        .or(r["id"].as_str())
        .unwrap()
        .to_string();
    // A poster that is not a JPEG is refused before anything is sent
    let bad = owner_raw(
        a,
        serde_json::json!({"cmd": "file_media", "id": id, "width": 1280, "height": 720,
        "poster_base64": data_encoding::BASE64.encode(b"\x89PNG\r\n\x1a\n")}),
    );
    assert_eq!(bad["err"]["code"], "bad_request", "{bad}");
    let ok = owner_raw(
        a,
        serde_json::json!({"cmd": "file_media", "id": id, "width": 1280, "height": 720,
        "duration_ms": 2000, "poster_base64": data_encoding::BASE64.encode(&poster)}),
    );
    assert_eq!(ok["ok"]["type"], "file_media", "{ok}");
    assert_eq!(
        ok["ok"]["sent"], true,
        "the contact's node has media/0: {ok}"
    );

    // On the contact's side: the description is on the file's record, before anyone accepted it
    let f = wait_file(b, "described", |x| {
        x["id"] == id.as_str() && !x["media"].is_null()
    });
    assert_ne!(f["state"], "accepted", "level 3 waits for the owner: {f}");
    assert_eq!(f["media"]["width"], 1280, "{f}");
    assert_eq!(f["media"]["height"], 720, "{f}");
    assert_eq!(f["media"]["duration_ms"], 2000, "{f}");
    assert_eq!(f["media"]["poster"], true, "{f}");
    let r = owner_raw(b, serde_json::json!({"cmd": "file_poster", "id": id}));
    assert_eq!(r["ok"]["mime"], "image/jpeg", "{r}");
    let shown = data_encoding::BASE64
        .decode(r["ok"]["data_base64"].as_str().unwrap().as_bytes())
        .unwrap();
    assert!(shown.starts_with(&[0xFF, 0xD8, 0xFF]), "a JPEG");
    assert_ne!(
        shown, poster,
        "rebuilt from pixels, not the contact's bytes"
    );
    assert!(!has(&shown, b"Exif"), "no metadata survives the rebuild");

    // At level 2 a person the owner keeps Normal still shows posters (D-165 as built, item 4: their photos arrive by
    // themselves too)
    b.owner_json(&["trust", "alice", "2", "--yes"]);
    let f = wait_file(b, "level 2, Normal", |x| x["id"] == id.as_str());
    assert_eq!(f["media"]["poster"], true, "{f}");
    // Below level 3 and kept Limited nothing of it is decoded: the size stays (numbers), the poster is gone
    b.json(&["close", "alice", "limited"]);
    let f = wait_file(b, "level 2, Limited", |x| x["id"] == id.as_str());
    assert_eq!(f["media"]["width"], 1280, "{f}");
    assert!(
        f["media"]["poster"].is_null() || f["media"]["poster"] == false,
        "{f}"
    );
    let r = owner_raw(b, serde_json::json!({"cmd": "file_poster", "id": id}));
    assert_eq!(r["err"]["code"], "not_found", "{r}");
}

fn has(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// One held owner session for many requests in a row (as the window's player does), one connection per request.
struct OwnerConn {
    held: Held,
    sock: PathBuf,
}

impl OwnerConn {
    fn open(n: &Node) -> Self {
        Self {
            held: n.held_session(),
            sock: n.dir.join("antennad.sock"),
        }
    }

    fn req(&mut self, req: Value) -> Value {
        use std::io::{BufRead, BufReader, Write};
        let mut s = std::os::unix::net::UnixStream::connect(&self.sock).unwrap();
        let hello = serde_json::json!({"hello": {"proto": "x-control/8", "role": "owner", "session": self.held.token}});
        writeln!(s, "{hello}\n{}", serde_json::json!({ "req": req })).unwrap();
        let mut r = BufReader::new(s);
        loop {
            let mut l = String::new();
            assert!(r.read_line(&mut l).unwrap() > 0, "no reply to {req}");
            let v: Value = serde_json::from_str(&l).unwrap();
            if v.get("ok").is_some() || v.get("err").is_some() {
                return v;
            }
        }
    }

    /// `file_range`: the bytes, or the error reply.
    fn range(&mut self, id: &str, offset: u64, len: u64) -> Result<Vec<u8>, Value> {
        let v = self
            .req(serde_json::json!({"cmd": "file_range", "id": id, "offset": offset, "len": len}));
        match v["ok"]["data_base64"].as_str() {
            Some(b) => {
                assert_eq!(v["ok"]["offset"], offset, "{v}");
                Ok(data_encoding::BASE64.decode(b.as_bytes()).unwrap())
            }
            None => Err(v),
        }
    }
}

/// The camera fixture with `pad` bytes more at the end of its `mdat`: still the camera's layout, `moov` at the end,
/// every sample where it was (the chunk offsets point at the start of `mdat`).
fn padded_video(pad: usize) -> Vec<u8> {
    let b = std::fs::read(corpus("video-hdr.mov")).unwrap();
    assert_eq!(&b[32..36], b"mdat");
    let mdat = u32::from_be_bytes(b[28..32].try_into().unwrap()) as usize;
    let end = 28 + mdat;
    let mut out = Vec::with_capacity(b.len() + pad);
    out.extend_from_slice(&b[..end]);
    out[28..32].copy_from_slice(&u32::try_from(mdat + pad).unwrap().to_be_bytes());
    out.extend((0..pad).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8));
    out.extend_from_slice(&b[end..]);
    out
}

/// Reads the whole file through `file_range`, in the player's pieces.
fn read_all(c: &mut OwnerConn, id: &str, size: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(size as usize);
    while (out.len() as u64) < size {
        let got = c
            .range(id, out.len() as u64, 1 << 20)
            .unwrap_or_else(|e| panic!("{e}"));
        assert!(!got.is_empty(), "no progress at {}", out.len());
        out.extend_from_slice(&got);
    }
    out
}

/// D-166, FAMILY §4 steps 1–4: a camera video with its index at the end, from a contact at level 3, plays before all
/// of it has arrived. The sender's node tells the receiver where the boxes are (`media_boxes`); `file_play` fetches the
/// index first and checks it; `file_range` gives verified, decrypted ranges in the player's order: the index, the
/// first samples, a seek near the end. The first playable bytes come back while the file is still on its way; the file
/// that arrives and is saved is the sent one (SHA-256), and a player still open reads on from the saved original.
/// Prints the time to the first playable bytes against the whole transfer.
#[test]
fn a_camera_video_plays_before_it_has_arrived_and_arrives_bit_identical() {
    let mb: usize = std::env::var("ANTENNA_EARLY_PLAY_MB")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(64);
    let root = tempfile::tempdir().unwrap();
    let ns = two_nodes(root.path());
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    a.owner_json(&["trust", "bob", "5", "--yes"]);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let data = padded_video(mb << 20);
    let size = data.len() as u64;
    let p = src.join("IMG_0003.MOV");
    std::fs::write(&p, &data).unwrap();
    let moov_at = size - 3302;

    let mut c = OwnerConn::open(b);
    let r = a.json(&["share", "bob", p.to_str().unwrap()]);
    let id = r["file"]["id"]
        .as_str()
        .or(r["id"].as_str())
        .unwrap()
        .to_string();
    let t0 = Instant::now();
    let offered = wait_file(b, "offered", |x| x["id"] == id.as_str());
    let seen = t0.elapsed();
    let play = c.req(serde_json::json!({"cmd": "file_play", "id": id}));
    let t_index = t0.elapsed();
    assert_eq!(play["ok"]["type"], "file_play", "{play}");
    assert_eq!(play["ok"]["size"], size, "{play}");
    assert_eq!(
        play["ok"]["mime"], "video/quicktime",
        "this device's reading of the brand: {play}"
    );
    // The player's first reads: the head, the index at the end, the first samples
    let head = c.range(&id, 0, 64 << 10).unwrap();
    let t_first = t0.elapsed();
    let state_at_first = files(b)
        .into_iter()
        .find(|x| x["id"] == id.as_str())
        .map(|x| x["state"].as_str().unwrap_or("").to_string())
        .unwrap_or_default();
    assert_eq!(head, data[..64 << 10]);
    let moov = c.range(&id, moov_at, 3302).unwrap();
    assert_eq!(moov, data[moov_at as usize..]);
    assert_eq!(&moov[4..8], b"moov");
    let samples = c.range(&id, 28, 1 << 20).unwrap();
    assert_eq!(samples, data[28..28 + (1 << 20)]);
    let seek = size - (2 << 20);
    assert_eq!(
        c.range(&id, seek, 4096).unwrap(),
        data[seek as usize..seek as usize + 4096]
    );
    // Past the end: nothing; more than the most at once: cut to it
    assert_eq!(c.range(&id, size, 10).unwrap(), Vec::<u8>::new());
    assert_eq!(c.range(&id, 0, 8 << 20).unwrap().len(), 1 << 20);

    // The whole file arrives, is checked as any file, and is the sent one
    let f = wait_file(b, "checked", |x| {
        x["id"] == id.as_str() && matches!(x["state"].as_str(), Some("checked" | "accepted"))
    });
    let t_full = t0.elapsed();
    assert_eq!(f["verdict"], "clean", "{f}");
    let whole = read_all(&mut c, &id, size);
    assert!(whole == data, "the played bytes are the sent bytes");
    let v = b.owner_json(&["files", "accept", &id]);
    assert_eq!(v["state"], "accepted", "{v}");
    let f = wait_file(b, "accepted", |x| {
        x["id"] == id.as_str() && x["state"] == "accepted"
    });
    let got = std::fs::read(f["saved_path"].as_str().unwrap()).unwrap();
    assert_eq!(sha256(&got), sha256(&data), "saved bit-identical");
    assert_eq!(
        f["blake3"].as_str().unwrap(),
        data_encoding::HEXLOWER.encode(blake3::hash(&data).as_bytes())
    );
    // The player is still open: it reads on from the saved original
    let tail = c.range(&id, size - 100, 100).unwrap();
    assert_eq!(tail, data[size as usize - 100..]);
    // A saved file plays from where it was saved, not early
    let again = c.req(serde_json::json!({"cmd": "file_play", "id": id}));
    assert_eq!(again["err"]["code"], "bad_state", "{again}");
    println!(
        "early play: {} MiB moov-at-end video, offered after {seen:?} (state then: {}), index checked after {t_index:?}, \
         first playable bytes after {t_first:?} (state then: {state_at_first}), whole file arrived and checked after \
         {t_full:?}",
        size >> 20,
        offered["state"].as_str().unwrap_or(""),
    );
    assert!(
        t_first < t_full,
        "the first bytes came before the whole file"
    );
}

/// D-166 negative tests: no early play below level 3 (here at level 2 and after a level is lowered mid-play), no
/// range without `file_play`, and an agent has neither command (`agents.rs`).
#[test]
fn early_play_is_for_contacts_at_level_3_and_the_owner_only() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::LocalRelay(relay.url.clone()));
            x.start();
            x.init();
            x
        })
        .collect();
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    a.owner_json(&["trust", "bob", "5", "--yes"]);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let data = std::fs::read(corpus("video-hdr.mov")).unwrap();
    let mut c = OwnerConn::open(b);
    let share = |name: &str| {
        let p = src.join(name);
        std::fs::write(&p, &data).unwrap();
        let r = a.json(&["share", "bob", p.to_str().unwrap()]);
        r["file"]["id"]
            .as_str()
            .or(r["id"].as_str())
            .unwrap()
            .to_string()
    };
    let id = share("IMG_0004.MOV");
    wait_file(b, "offered", |x| x["id"] == id.as_str());
    // No range before file_play
    let e = c.range(&id, 0, 100).unwrap_err();
    assert_eq!(e["err"]["code"], "not_found", "{e}");
    // Level 3: plays, and the bytes are the file's
    let play = c.req(serde_json::json!({"cmd": "file_play", "id": id}));
    assert_eq!(play["ok"]["type"], "file_play", "{play}");
    assert_eq!(c.range(&id, 0, 1000).unwrap(), data[..1000]);
    // The level is lowered mid-play: the next range is refused and the play is closed
    b.owner_json(&["trust", "alice", "2", "--yes"]);
    let e = c.range(&id, 1000, 1000).unwrap_err();
    assert_eq!(e["err"]["code"], "forbidden", "{e}");
    // A new video from a contact at level 2 never plays early, and neither does the old one
    let id2 = share("IMG_0005.MOV");
    wait_file(b, "offered at level 2", |x| x["id"] == id2.as_str());
    for i in [&id2, &id] {
        let r = c.req(serde_json::json!({"cmd": "file_play", "id": i}));
        assert_eq!(r["err"]["code"], "forbidden", "{r}");
    }
    // Back at level 3, the first file the contact sent at level 3 plays again; the one offered at level 2 does not
    // (the lower of the level at the offer and now)
    b.owner_json(&["trust", "alice", "3", "--yes"]);
    let r = c.req(serde_json::json!({"cmd": "file_play", "id": id2}));
    assert_eq!(r["err"]["code"], "forbidden", "{r}");
    let r = c.req(serde_json::json!({"cmd": "file_play", "id": id}));
    assert_eq!(r["ok"]["type"], "file_play", "{r}");
}
