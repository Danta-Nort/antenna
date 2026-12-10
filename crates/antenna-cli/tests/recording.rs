// SPDX-License-Identifier: AGPL-3.0-only
//! Recording a call between two real daemons (PROTOCOL §26.8, CONTROL §43, D-176): the ask, the consent, the start on
//! both sides, a stop by either side, the choice after the call, the exchange of the files over the link when
//! everyone sends, and the folders deleted on both devices when anyone does not. The capture itself is the app's;
//! here the "recorded" files are written into the folder the daemon names, as the app writes them.
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

const T: Duration = Duration::from_secs(30);
const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000\r\n";
/// Recordings and their events are x-control/9.
const PROTO: &str = "x-control/9";

fn nodes(root: &Path, names: &[&str]) -> Vec<Node> {
    nodes_on(root, Net::Local, names)
}

fn nodes_on(root: &Path, net: Net, names: &[&str]) -> Vec<Node> {
    names
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, net.clone());
            x.start();
            x.init();
            x
        })
        .collect()
}

fn owner(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": PROTO, "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            drop(held);
            return v;
        }
    }
    panic!("no reply");
}

fn ok(n: &Node, req: Value) -> Value {
    let r = owner(n, req.clone());
    assert!(r.get("ok").is_some(), "{req} → {r}");
    r["ok"].clone()
}

struct Sub {
    lines: BufReader<UnixStream>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(300)))
            .unwrap();
        let hello = json!({"hello": {"proto": PROTO, "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        Sub {
            lines: BufReader::new(s),
        }
    }

    fn wait(&mut self, kind: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Option<Value> {
        let t = Instant::now();
        while t.elapsed() < within {
            let mut l = String::new();
            if let Ok(n) = self.lines.read_line(&mut l)
                && n > 0
                && let Ok(v) = serde_json::from_str::<Value>(&l)
                && v["event"]["kind"] == kind
                && f(&v["event"])
            {
                return Some(v["event"].clone());
            }
        }
        None
    }

    fn recording(&mut self, call: &str, f: impl Fn(&Value) -> bool) -> Value {
        self.wait("recording", T, |e| e["call"] == call && f(e))
            .unwrap_or_else(|| panic!("no such recording event for {call}"))
    }
}

/// Alice calls Bob (both at 4) and Bob answers: the call ID, and both subscriptions.
fn answered_call(a: &Node, b: &Node) -> (String, Sub, Sub) {
    let mut sa = Sub::open(a);
    let mut sb = Sub::open(b);
    let t = Instant::now();
    let r = loop {
        let r = owner(
            a,
            json!({"cmd": "call_start", "contact": "bob", "media": "video", "sdp": SDP}),
        );
        if r.get("ok").is_some() || r["err"]["code"] != "unknown_command" || t.elapsed() > T {
            break r;
        }
        a.send("bob", "hello");
        std::thread::sleep(Duration::from_millis(300));
    };
    let call = r["ok"]["call"]
        .as_str()
        .expect("the call starts")
        .to_string();
    sb.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("Bob's device rings");
    ok(b, json!({"cmd": "call_answer", "call": call, "sdp": SDP}));
    let ans = sa
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "answered"
        })
        .expect("answered at Alice's");
    assert_eq!(
        ans["can_record"], true,
        "both nodes take record/0, level 2 or above"
    );
    (call, sa, sb)
}

/// Both record: Alice asks for voice and video, Bob agrees.
fn recording(a: &Node, b: &Node) -> (String, Sub, Sub, PathBuf, PathBuf) {
    let (call, mut sa, mut sb) = answered_call(a, b);
    // Nothing records before everyone agreed: no folder is named yet
    let asked = ok(
        a,
        json!({"cmd": "record_ask", "call": call, "kinds": ["audio", "video"]}),
    );
    assert_eq!(asked["phase"], "asking");
    assert!(asked.get("dir").is_none(), "{asked}");
    let q = sb.recording(&call, |e| e["phase"] == "asking");
    assert_eq!(q["by_me"], false);
    assert_eq!(q["kinds"], json!(["audio", "video"]));
    assert!(q.get("dir").is_none());
    // Bob's yes alone does not start Bob's recording: Alice's start does
    let mine = ok(
        b,
        json!({"cmd": "record_consent", "call": call, "audio": true, "video": true}),
    );
    assert_eq!(mine["answered"], true);
    let ra = sa.recording(&call, |e| e["phase"] == "recording");
    let rb = sb.recording(&call, |e| e["phase"] == "recording");
    let da = PathBuf::from(ra["dir"].as_str().unwrap());
    let db = PathBuf::from(rb["dir"].as_str().unwrap());
    assert!(da.join("mine").is_dir() && db.join("mine").is_dir());
    assert!(da.starts_with(&a.dir) && db.starts_with(&b.dir));
    (call, sa, sb, da, db)
}

/// Real media from the file check's corpus.
fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

fn write(p: &Path, bytes: &[u8]) {
    std::fs::write(p, bytes).unwrap();
}

/// A recording, its stop by the side that did not ask (it stops on both), the choice after the call on both sides,
/// and the files exchanged over the link into each other's recording folder: whole, and only the announced ones.
#[test]
fn everyone_agrees_everyone_sends_and_the_files_are_exchanged() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let (call, mut sa, mut sb, da, db) = recording(a, b);
    // The apps write what their devices recorded: real media, which the check passes whole (a track is taken as a
    // person's photo or video is, D-165)
    let video = std::fs::read(corpus("video-hdr.mov")).unwrap();
    write(&da.join("mine/video.mov"), &video);
    write(
        &da.join("mine/timing.json"),
        br#"{"v":1,"frames":[0,33,66]}"#,
    );
    let audio = std::fs::read(corpus("voice.m4a")).unwrap();
    write(&db.join("mine/audio.m4a"), &audio);
    // A file the app should not have put there is no part of the recording
    write(&db.join("mine/notes.txt"), b"not a track");

    ok(b, json!({"cmd": "record_stop", "call": call}));
    sa.recording(&call, |e| e["phase"] == "stopped");
    sb.recording(&call, |e| e["phase"] == "stopped");
    ok(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );

    let d = ok(
        b,
        json!({"cmd": "record_decide", "call": call, "choice": "send"}),
    );
    assert_eq!(d["mine"], "send");
    assert_eq!(d["phase"], "stopped", "Alice has not chosen yet");
    sa.recording(&call, |e| e["theirs"] == "send");
    ok(
        a,
        json!({"cmd": "record_decide", "call": call, "choice": "send"}),
    );

    let done_a = sa
        .wait("recording", Duration::from_secs(90), |e| {
            e["call"] == call.as_str() && e["complete"] == true
        })
        .expect("Alice has Bob's recording");
    let done_b = sb
        .wait("recording", Duration::from_secs(90), |e| {
            e["call"] == call.as_str() && e["complete"] == true
        })
        .expect("Bob has Alice's recording");
    assert_eq!(std::fs::read(da.join("theirs/audio.m4a")).unwrap(), audio);
    assert_eq!(std::fs::read(db.join("theirs/video.mov")).unwrap(), video);
    assert!(db.join("theirs/timing.json").is_file());
    assert!(!da.join("theirs/notes.txt").exists());
    let names = |e: &Value, side: &str| -> Vec<String> {
        e["tracks"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|t| t["side"] == side)
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect()
    };
    assert_eq!(names(&done_a, "theirs"), vec!["audio.m4a"]);
    assert_eq!(names(&done_b, "theirs"), vec!["video.mov", "timing.json"]);
    // The files are not in the link's folder, where the contact's agents could read them
    let shared = |n: &Node| n.dir.join("links");
    for (n, name) in [(a, "audio.m4a"), (b, "video.mov")] {
        let found = walk(&shared(n)).into_iter().any(|p| p.ends_with(name));
        assert!(!found, "{name} is only in the recording's folder");
    }
    // Deleting it on this device leaves the contact's copy
    ok(a, json!({"cmd": "record_delete", "call": call}));
    assert!(!da.exists());
    assert!(db.join("theirs/video.mov").is_file());
}

fn walk(p: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(rd) = std::fs::read_dir(p) {
        for e in rd.flatten() {
            let path = e.path();
            if path.is_dir() {
                out.extend(walk(&path));
            } else {
                out.push(path);
            }
        }
    }
    out
}

/// One "don't send" discards the recording on both devices: both folders are gone, nothing was exchanged.
#[test]
fn one_dont_send_deletes_the_recording_on_both_devices() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let (call, mut sa, mut sb, da, db) = recording(a, b);
    write(
        &da.join("mine/video.mov"),
        b"\x00\x00\x00\x14ftypqt  alice's camera",
    );
    write(
        &db.join("mine/video.mov"),
        b"\x00\x00\x00\x14ftypqt  bob's camera",
    );
    // The end of the call stops the recording on both sides
    ok(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    sa.recording(&call, |e| e["phase"] == "stopped");
    sb.recording(&call, |e| e["phase"] == "stopped");
    ok(
        a,
        json!({"cmd": "record_decide", "call": call, "choice": "send"}),
    );
    let gone = ok(
        b,
        json!({"cmd": "record_decide", "call": call, "choice": "discard"}),
    );
    assert_eq!(gone["phase"], "discarded");
    assert!(!db.exists(), "Bob's recording is deleted at once");
    let r = sa.recording(&call, |e| e["phase"] == "discarded");
    assert_eq!(r["reason"], "contact_discarded");
    assert!(r.get("dir").is_none());
    let t = Instant::now();
    while da.exists() && t.elapsed() < T {
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(
        !da.exists(),
        "Alice's recording is deleted as soon as she learns"
    );
    std::thread::sleep(Duration::from_secs(2));
    assert!(walk(&a.dir).iter().all(|p| !p.ends_with("video.mov")));
    assert!(walk(&b.dir).iter().all(|p| !p.ends_with("video.mov")));
}

/// A no, or an ask withdrawn, records nothing: no folder on either side; and a recording cannot be asked for a call
/// that is not running.
#[test]
fn a_no_records_nothing_and_nothing_starts_without_a_running_call() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    let (call, mut sa, mut sb) = answered_call(a, b);
    ok(
        a,
        json!({"cmd": "record_ask", "call": call, "kinds": ["audio"]}),
    );
    sb.recording(&call, |e| e["phase"] == "asking");
    let no = ok(
        b,
        json!({"cmd": "record_consent", "call": call, "audio": false}),
    );
    assert_eq!(no["phase"], "declined");
    let r = sa.recording(&call, |e| e["phase"] == "declined");
    assert_eq!(r["reason"], "contact_declined");
    // A yes to the voice when voice and video were asked is no yes
    ok(
        a,
        json!({"cmd": "record_ask", "call": call, "kinds": ["audio", "video"]}),
    );
    sb.recording(&call, |e| e["phase"] == "asking");
    ok(
        b,
        json!({"cmd": "record_consent", "call": call, "audio": true, "video": false}),
    );
    sa.recording(&call, |e| e["phase"] == "declined");
    // Bob cannot stop a recording that does not run, nor decide on it
    let e = owner(
        b,
        json!({"cmd": "record_decide", "call": call, "choice": "send"}),
    );
    assert_eq!(e["err"]["code"], "bad_request", "{e}");
    for n in [a, b] {
        let listed = ok(n, json!({"cmd": "recordings"}));
        assert!(
            listed["recordings"]
                .as_array()
                .unwrap()
                .iter()
                .all(|r| r.get("dir").is_none()),
            "{listed}"
        );
        assert!(!n.dir.join("recordings").join(&call).exists());
    }
    ok(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    sb.wait("call", T, |e| e["phase"] == "ended").unwrap();
    let e = owner(
        a,
        json!({"cmd": "record_ask", "call": call, "kinds": ["audio"]}),
    );
    assert!(e.get("err").is_some(), "{e}");
}

/// Two people who keep each other at level 2, the level every new contact gets (D-25), record and exchange as at any
/// level above it (D-176 as amended 2026-12-04). Level 1 has no calls at all (`calls.rs`), so nothing to record.
#[test]
fn contacts_at_the_default_level_record_and_exchange() {
    // Levels 1–2 reach each other only through a relay
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes_on(
        root.path(),
        Net::LocalRelay(relay.url.clone()),
        &["alice", "bob"],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let (call, mut sa, mut sb, da, db) = recording(a, b);
    // Real media: at level 2 a file is saved only when the check finds it clean (D-165)
    let video = std::fs::read(corpus("video-hdr.mov")).unwrap();
    let audio = std::fs::read(corpus("voice.m4a")).unwrap();
    write(&da.join("mine/video.mov"), &video);
    write(
        &da.join("mine/timing.json"),
        br#"{"v":1,"start_wall_ms":1000}"#,
    );
    write(&db.join("mine/audio.m4a"), &audio);
    ok(a, json!({"cmd": "record_stop", "call": call}));
    sb.recording(&call, |e| e["phase"] == "stopped");
    for n in [a, b] {
        ok(
            n,
            json!({"cmd": "record_decide", "call": call, "choice": "send"}),
        );
    }
    for s in [&mut sa, &mut sb] {
        s.wait("recording", Duration::from_secs(90), |e| {
            e["call"] == call.as_str() && e["complete"] == true
        })
        .expect("each has the other's recording at level 2");
    }
    assert_eq!(std::fs::read(db.join("theirs/video.mov")).unwrap(), video);
    assert!(db.join("theirs/timing.json").is_file());
    assert_eq!(std::fs::read(da.join("theirs/audio.m4a")).unwrap(), audio);
}

/// A track whose container passes the check but whose codec none of our recorders writes (the camera's HEVC video
/// retyped as ProRes) is not taken into the recording, where the app would decode it by itself to compose the video
/// (D-226): it waits for the owner as an ordinary file, and the recording never counts it as here. The timing sidecar
/// beside it is taken as usual.
#[test]
fn a_recording_track_of_a_codec_no_recorder_writes_is_held_for_the_owner() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let (call, mut sa, mut sb, _da, db) = recording(a, b);
    let mut video = std::fs::read(corpus("video-hdr.mov")).unwrap();
    let at = video
        .windows(4)
        .position(|w| w == b"hvc1")
        .expect("the HEVC sample entry");
    video[at..at + 4].copy_from_slice(b"apcn");
    write(&db.join("mine/video.mov"), &video);
    write(
        &db.join("mine/timing.json"),
        br#"{"v":1,"start_wall_ms":1000}"#,
    );
    ok(b, json!({"cmd": "record_stop", "call": call}));
    sa.recording(&call, |e| e["phase"] == "stopped");
    sb.recording(&call, |e| e["phase"] == "stopped");
    for n in [a, b] {
        ok(
            n,
            json!({"cmd": "record_decide", "call": call, "choice": "send"}),
        );
    }
    let r = ok(a, json!({"cmd": "recordings"}));
    let dir = PathBuf::from(
        r["recordings"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["call"] == call.as_str())
            .unwrap()["dir"]
            .as_str()
            .unwrap(),
    );
    // Both files arrived and were checked: the sidecar is in the recording, the track's container passed as clean
    let t = Instant::now();
    let track = loop {
        let files = ok(a, json!({"cmd": "files_pending", "all": true}))["files"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        let track = files
            .iter()
            .find(|f| f["name"] == "video.mov" && !f["verdict"].is_null())
            .cloned();
        if let Some(f) = track
            && dir.join("theirs/timing.json").is_file()
        {
            break f;
        }
        assert!(
            t.elapsed() < Duration::from_secs(90),
            "the files were not checked: {files:?}"
        );
        std::thread::sleep(Duration::from_millis(200));
    };
    assert_eq!(track["verdict"], "clean", "{track}");
    std::thread::sleep(Duration::from_secs(1));
    let files = ok(a, json!({"cmd": "files_pending", "all": true}))["files"].clone();
    let track = files
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["name"] == "video.mov")
        .cloned()
        .unwrap_or_default();
    assert_ne!(
        track["state"], "accepted",
        "a ProRes track is not taken: {track}"
    );
    assert!(!dir.join("theirs/video.mov").exists());
    let r = ok(a, json!({"cmd": "recordings"}));
    let rec = r["recordings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["call"] == call.as_str())
        .unwrap()
        .clone();
    assert_ne!(rec["complete"], true, "{rec}");
}

/// A file of a recording the check finds a threat in is never taken as the recording's: the timing sidecar, though its
/// own validation does not need the check, and a broken track, though at level 4 the D-130 rules would only label it
/// (D-176 as amended 2026-12-04). Each is held for the owner, and the recording never counts it as here.
#[test]
fn a_recording_file_with_a_threat_is_held_for_the_owner() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let (call, mut sa, mut sb, _da, db) = recording(a, b);
    // The EICAR test string (the standard antivirus test, not a virus), assembled from parts
    let mut eicar = b"X5O!P%@AP[4\\PZX54(P^)7CC)7}$".to_vec();
    eicar.extend_from_slice(b"EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*");
    write(
        &db.join("mine/audio.m4a"),
        b"\x00\x00\x00\x18ftypM4A  bob's microphone",
    );
    write(&db.join("mine/timing.json"), &eicar);
    // The broken audio is a threat to the check too (`malformed_media`): at level 4 the D-130 rules would only label
    // it, but a track is taken only as a person's media is, so it waits for the owner as well
    ok(b, json!({"cmd": "record_stop", "call": call}));
    sa.recording(&call, |e| e["phase"] == "stopped");
    sb.recording(&call, |e| e["phase"] == "stopped");
    for n in [a, b] {
        ok(
            n,
            json!({"cmd": "record_decide", "call": call, "choice": "send"}),
        );
    }
    let t = Instant::now();
    let held = loop {
        let files = ok(a, json!({"cmd": "files_pending", "all": true}))["files"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if let Some(f) = files
            .iter()
            .find(|f| f["name"] == "timing.json" && !f["held"].is_null())
        {
            break f.clone();
        }
        assert!(
            t.elapsed() < Duration::from_secs(60),
            "the threat was not held for the owner: {files:?}"
        );
        std::thread::sleep(Duration::from_millis(200));
    };
    assert_eq!(held["verdict"], "threat", "{held}");
    let files = ok(a, json!({"cmd": "files_pending", "all": true}))["files"].clone();
    let audio = files
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["name"] == "audio.m4a")
        .cloned()
        .unwrap_or_default();
    assert_ne!(
        audio["state"], "accepted",
        "a broken track is not taken: {audio}"
    );
    let r = ok(a, json!({"cmd": "recordings"}));
    let rec = r["recordings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["call"] == call.as_str())
        .unwrap()
        .clone();
    assert_ne!(rec["complete"], true, "{rec}");
    let dir = PathBuf::from(rec["dir"].as_str().unwrap());
    assert!(!dir.join("theirs/timing.json").exists());
    assert!(!dir.join("theirs/audio.m4a").exists());
}
