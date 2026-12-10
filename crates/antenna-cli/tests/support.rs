// SPDX-License-Identifier: AGPL-3.0-only
//! The built-in Support contact (D-180, experimental) with real daemons over a local relay: a service node
//! (`--service-address 3`) writes its address link; an app's node adds Support by the reserved name with that link
//! pinned (`--support-link`), with no password and no directory; the service node accepts the request by itself, so a
//! text and a screenshot arrive with no prompt anywhere; a node that had no Support gets it on its next start with a
//! build that has one; the reply reaches the person; the inbox watcher (`packaging/support/antenna-support`) puts
//! the report in its folder.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test support`.

#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;

fn until<T>(what: &str, secs: u64, mut f: impl FnMut() -> Option<T>) -> T {
    let t = Instant::now();
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(t.elapsed() < Duration::from_secs(secs), "timed out: {what}");
        std::thread::sleep(Duration::from_millis(150));
    }
}

/// The service node, started and initialized, and the address link it wrote.
fn service(root: &std::path::Path, net: &Net) -> (Node, String) {
    let mut s = Node::new(root, "support", net.clone());
    s.extra_args = vec!["--service-address".into(), "3".into()];
    s.start();
    s.init();
    let file = s.dir.join("service-address.link");
    let link = until("the service address link", 30, || {
        std::fs::read_to_string(&file)
            .ok()
            .filter(|l| !l.trim().is_empty())
    });
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "the link file is owner-only");
    }
    (s, link.trim().to_string())
}

fn app_node(root: &std::path::Path, net: &Net, name: &str, link: &str) -> Node {
    let mut n = Node::new(root, name, net.clone());
    n.extra_args = vec!["--support-link".into(), link.into()];
    n.start();
    n.init();
    n
}

/// `antenna add antenna_support` with no password at all (stdin closed).
fn add_support(n: &Node, name: &str) -> Value {
    let out = n.x_stdin(&["--json", "add", "antenna_support", "--name", name], "");
    assert!(
        out.status.success(),
        "{} add antenna_support: {out:?}",
        n.name
    );
    last_json(&out.stdout)
}

fn tiny_png() -> Vec<u8> {
    let mut out = Vec::new();
    {
        let mut e = png::Encoder::new(&mut out, 24, 12);
        e.set_color(png::ColorType::Rgb);
        e.set_depth(png::BitDepth::Eight);
        let mut w = e.write_header().unwrap();
        let px: Vec<u8> = (0..24 * 12u32)
            .flat_map(|i| [(i * 7 % 256) as u8, 90, 160])
            .collect();
        w.write_image_data(&px).unwrap();
    }
    out
}

fn texts(n: &Node, contact: &str, dir: &str) -> Vec<String> {
    n.json(&["history", contact])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == dir && m["kind"] == "text" && m["status"] != "waiting")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

/// The Support node's contact for a person: the one whose label starts with their name.
fn person_at_support(s: &Node, name: &str) -> Value {
    until("the person at Support", 30, || {
        s.contacts()
            .into_iter()
            .find(|c| c["label"].as_str().unwrap_or("").starts_with(name) && c["state"] == "active")
    })
}

#[test]
fn support_takes_a_message_and_a_screenshot_with_no_prompt_and_answers() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let (s, link) = service(root.path(), &net);
    let a = app_node(root.path(), &net, "alice", &link);

    let r = add_support(&a, "Alice · ios 0.1.3 (dev) · en");
    assert_eq!(r["type"], "linked", "{r}");
    // Accepted by the service node with nobody there: active on both sides, Support at 2 here, the person at 3 there
    let at_a = until("Support accepted", 30, || {
        let c = a.contact("Antenna Support");
        (c["state"] == "active").then_some(c)
    });
    assert_eq!(at_a["trust"], 2, "{at_a}");
    assert_eq!(at_a["username"], "antenna_support", "{at_a}");
    assert_eq!(at_a["net_mode"], "relay_only", "{at_a}");
    let p = person_at_support(&s, "Alice · ios 0.1.3 (dev) · en ");
    assert_eq!(p["trust"], 3, "{p}");
    assert!(
        s.json(&["requests"])["requests"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let label = p["label"].as_str().unwrap().to_string();

    // Adding again changes nothing: the same contact comes back
    let again = add_support(&a, "Alice · ios 0.1.3 (dev) · en");
    assert_eq!(again["link_id"], at_a["link_id"], "{again}");
    assert_eq!(
        a.contacts()
            .iter()
            .filter(|c| c["username"] == "antenna_support")
            .count(),
        1
    );

    // A text and a screenshot, no prompt on either side
    a.send("Antenna Support", "The call button does nothing");
    until("the text at Support", 30, || {
        texts(&s, &label, "in")
            .contains(&"The call button does nothing".to_string())
            .then_some(())
    });
    let shot = root.path().join("screenshot.png");
    std::fs::write(&shot, tiny_png()).unwrap();
    let sent = a.json(&["share", "Antenna Support", shot.to_str().unwrap()]);
    assert_eq!(sent["type"], "file", "{sent}");
    let f = until("the screenshot checked at Support", 60, || {
        s.json(&["files", "pending", "--all"])["files"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["direction"] == "in" && f["state"] == "checked")
            .cloned()
    });
    let acc = s.json(&["files", "accept", f["id"].as_str().unwrap()]);
    assert_eq!(acc["state"], "accepted", "{acc}");
    assert_eq!(
        std::fs::read(acc["saved_path"].as_str().unwrap()).unwrap(),
        tiny_png()
    );

    // The reply reaches the person as an ordinary message from Antenna Support
    s.send(&label, "Fixed in build 263540000");
    until("the reply at alice", 30, || {
        texts(&a, "Antenna Support", "in")
            .contains(&"Fixed in build 263540000".to_string())
            .then_some(())
    });
}

/// Someone whose app had no Support (an older build: no link pinned) gets it once the updated build starts.
#[test]
fn an_existing_node_gets_support_after_the_update() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let (s, link) = service(root.path(), &net);
    let mut b = app_node(root.path(), &net, "bob", "");
    let out = b.x_stdin(&["--json", "add", "antenna_support"], "");
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "not_found", "{out:?}");
    assert!(b.contacts().is_empty());
    // The update: the same data, a build with the link
    b.stop();
    b.extra_args = vec!["--support-link".into(), link];
    b.start();
    b.unlock();
    let r = add_support(&b, "Bob · macos 0.1.3 (dev) · ru");
    assert_eq!(r["type"], "linked", "{r}");
    person_at_support(&s, "Bob · macos");
    until("Support active at bob", 30, || {
        (b.contact("Antenna Support")["state"] == "active").then_some(())
    });
}

/// The reserved name cannot be used to add anyone else, nor at another level, nor on the service node itself.
#[test]
fn support_is_only_the_pinned_address_at_level_two() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let (s, link) = service(root.path(), &net);
    let c = app_node(root.path(), &net, "carol", &link);
    // The level asked for is ignored: Support is never an own computer
    let out = c.x_stdin(
        &[
            "--json",
            "add",
            "@Antenna_Support",
            "--trust",
            "5",
            "--name",
            "Carol",
        ],
        "",
    );
    assert!(out.status.success(), "{out:?}");
    let at_c = until("Support accepted at carol", 30, || {
        let v = c.contact("Antenna Support");
        (v["state"] == "active").then_some(v)
    });
    assert_eq!(at_c["trust"], 2, "{at_c}");
    // Any other name still takes the password
    let out = c.x_stdin(&["--json", "add", "alice_liddell"], "");
    assert!(!out.status.success());
    // The service node adds no Support and takes no @name
    let out = s.x_stdin(&["--json", "add", "antenna_support"], "");
    assert!(!out.status.success(), "{out:?}");
    let out = s.owner(&["username", "set", "helpdesk_one"]);
    assert!(!out.status.success(), "{out:?}");
}

/// The watcher puts a report in the inbox: the text, the screenshot, the person's first name and client; the
/// signal file has the id only; `reply` reaches the person.
#[test]
fn the_inbox_watcher_files_a_report_and_replies() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let (s, link) = service(root.path(), &net);
    let a = app_node(root.path(), &net, "dana", &link);
    let home = root.path().join("support-home");
    std::fs::create_dir_all(&home).unwrap();
    std::os::unix::fs::symlink(&s.dir, home.join("node")).unwrap();
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(home.join("password"))
            .unwrap();
        std::io::Write::write_all(&mut f, s.password.as_bytes()).unwrap();
    }
    let tool = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/support/antenna-support");
    let watcher = std::process::Command::new("python3")
        .arg(&tool)
        .arg("serve")
        .env("ANTENNA_SUPPORT_HOME", &home)
        .env("ANTENNA_SUPPORT_TMUX", "")
        .stderr(std::process::Stdio::null())
        .spawn()
        .expect("python3");
    struct Kill(std::process::Child);
    impl Drop for Kill {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _w = Kill(watcher);

    add_support(&a, "\u{414}\u{430}\u{43d}\u{430} · ios 0.1.3 (dev) · ru");
    until("Support accepted", 30, || {
        (a.contact("Antenna Support")["state"] == "active").then_some(())
    });
    a.send("Antenna Support", "\u{42d}\u{43a}\u{440}\u{430}\u{43d} \u{437}\u{432}\u{43e}\u{43d}\u{43a}\u{430} \u{43f}\u{443}\u{441}\u{442}\u{43e}\u{439}");
    let shot = root.path().join("shot.png");
    std::fs::write(&shot, tiny_png()).unwrap();
    a.json(&["share", "Antenna Support", shot.to_str().unwrap()]);

    let reports = home.join("inbox/reports");
    let (dir, _first) = until("a report with the text and the file", 60, || {
        let d = std::fs::read_dir(&reports).ok()?.flatten().next()?.path();
        let m: Value =
            serde_json::from_str(&std::fs::read_to_string(d.join("meta.json")).ok()?).ok()?;
        let items = m["items"].as_array()?;
        (items.iter().any(|i| i["kind"] == "text")
            && items
                .iter()
                .any(|i| i["kind"] == "file" && i["path"].is_string()))
        .then_some((d, m))
    });
    // The sender's name message can arrive after the first text or photo: the watcher then fills the name in
    // within its 5 s pass, so a report is never left signed by the placeholder label
    let meta = until("the report signed with the sender's name", 15, || {
        let m: Value =
            serde_json::from_str(&std::fs::read_to_string(dir.join("meta.json")).ok()?).ok()?;
        (m["first_name"] == "\u{414}\u{430}\u{43d}\u{430}").then_some(m)
    });
    assert_eq!(meta["language"], "ru", "{meta}");
    let text_item = meta["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["kind"] == "text")
        .unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.join(text_item["path"].as_str().unwrap())).unwrap(),
        "\u{42d}\u{43a}\u{440}\u{430}\u{43d} \u{437}\u{432}\u{43e}\u{43d}\u{43a}\u{430} \u{43f}\u{443}\u{441}\u{442}\u{43e}\u{439}"
    );
    let file_item = meta["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["kind"] == "file")
        .unwrap();
    assert_eq!(
        std::fs::read(dir.join(file_item["path"].as_str().unwrap())).unwrap(),
        tiny_png()
    );
    {
        use std::os::unix::fs::PermissionsExt;
        for p in [home.join("inbox"), dir.clone()] {
            assert_eq!(
                std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o700,
                "{p:?}"
            );
        }
    }
    let rid = meta["id"].as_str().unwrap().to_string();
    let out = std::process::Command::new("python3")
        .arg(&tool)
        .args(["reply", &rid, "\u{421}\u{43f}\u{430}\u{441}\u{438}\u{431}\u{43e}, \u{441}\u{43c}\u{43e}\u{442}\u{440}\u{438}\u{43c}"])
        .env("ANTENNA_SUPPORT_HOME", &home)
        .output()
        .unwrap();
    assert!(out.status.success(), "{out:?}");
    until("the reply at dana", 30, || {
        texts(&a, "Antenna Support", "in")
            .contains(&"\u{421}\u{43f}\u{430}\u{441}\u{438}\u{431}\u{43e}, \u{441}\u{43c}\u{43e}\u{442}\u{440}\u{438}\u{43c}".to_string())
            .then_some(())
    });
    // A closed ticket's reports are gone (D-183), yet "fixed in N" still reaches the person: `reply T-n` uses the
    // link the ticket keeps
    let support = |args: &[&str]| {
        let out = std::process::Command::new("python3")
            .arg(&tool)
            .args(args)
            .env("ANTENNA_SUPPORT_HOME", &home)
            .output()
            .unwrap();
        assert!(out.status.success(), "{args:?}: {out:?}");
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    };
    let ticket = support(&["ticket", "open", &rid, "A test ticket"]);
    assert_eq!(ticket, "T-1");
    support(&["ticket", "close", &ticket, "fixed in a test build"]);
    assert!(!dir.exists(), "the closed ticket's report stays: {dir:?}");
    support(&["reply", &ticket, "Fixed in build 1, please update"]);
    until("the reply by ticket at dana", 30, || {
        texts(&a, "Antenna Support", "in")
            .contains(&"Fixed in build 1, please update".to_string())
            .then_some(())
    });
    // An automatic error report (D-183): over the Support link, into an error group, with nothing that names the link
    let before = a.json(&["history", "Antenna Support"])["messages"]
        .as_array()
        .unwrap()
        .len();
    let report = serde_json::json!({
        "id": "r8k2m0x9q1", "kind": "call_failed", "code": "turn_403", "at": 1796140800,
        "build": "0.1.3 (263540000)", "os": "iOS 26.1", "device": "iPhone17,2", "net": "cellular",
        "steps": {"ice_ms": 4100}, "counters": {"retries": 2},
        "frames": ["package:antenna_desktop/state/calls.dart 225:12 CallsMixin.start"]
    });
    let ok = raw_owner(
        &a,
        serde_json::json!({"cmd": "support_diag", "report": report}),
    );
    assert_eq!(ok["state"], "sent", "{ok}");
    let group = until("the error group", 30, || {
        let d = std::fs::read_dir(home.join("inbox/diag"))
            .ok()?
            .flatten()
            .next()?
            .path();
        let g: Value =
            serde_json::from_str(&std::fs::read_to_string(d.join("group.json")).ok()?).ok()?;
        Some((d, g))
    });
    assert_eq!(group.1["kind"], "call_failed", "{}", group.1);
    assert_eq!(group.1["count"], 1);
    let link = a.contact("Antenna Support")["link_id"]
        .as_str()
        .unwrap()
        .to_string();
    for f in std::fs::read_dir(&group.0).unwrap().flatten() {
        let body = std::fs::read_to_string(f.path()).unwrap();
        assert!(
            !body.contains(&link[..16]) && !body.contains("\u{414}\u{430}\u{43d}\u{430}"),
            "{body}"
        );
    }
    assert_eq!(
        a.json(&["history", "Antenna Support"])["messages"]
            .as_array()
            .unwrap()
            .len(),
        before,
        "a report is never a message in either history"
    );
    // A report that could carry a person is refused whole
    let mut bad = report.clone();
    bad["code"] = "no answer from \u{414}\u{430}\u{43d}\u{430}".into();
    let e = raw_owner_err(
        &a,
        serde_json::json!({"cmd": "support_diag", "report": bad}),
    );
    assert_eq!(e["code"], "bad_request", "{e}");

    // The signal names the report and nothing else
    let signal = until("the signal of the report", 40, || {
        std::fs::read_to_string(home.join("inbox/new"))
            .ok()
            .filter(|s| s.contains(&rid))
    });
    assert!(
        signal.contains(&rid)
            && !signal.contains("\u{414}\u{430}\u{43d}\u{430}")
            && !signal.contains("\u{42d}\u{43a}\u{440}\u{430}\u{43d}"),
        "{signal}"
    );
    assert!(
        signal.contains(group.0.file_name().unwrap().to_str().unwrap()),
        "{signal}"
    );
}

/// One owner request with a held session: the final `ok`.
fn raw_owner(n: &Node, req: Value) -> Value {
    let v = raw_owner_any(n, req);
    assert!(v.get("ok").is_some(), "{v}");
    v["ok"].clone()
}

/// One owner request with a held session: the final `err`.
fn raw_owner_err(n: &Node, req: Value) -> Value {
    let v = raw_owner_any(n, req);
    assert!(v.get("err").is_some(), "{v}");
    v["err"].clone()
}

fn raw_owner_any(n: &Node, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    Value::Null
}

/// A voice note is heard before the curator is woken: the watcher transcribes it on this machine (fake ffmpeg and
/// whisper here) and the report's item carries the words when the signal comes. More from the person after the
/// signal signals again, so nothing sent after the first look is missed (the owner's 12 items, 04.12.2026).
#[test]
fn the_inbox_watcher_transcribes_a_voice_note_before_waking_and_wakes_again_for_more() {
    use std::os::unix::fs::PermissionsExt;
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let (s, link) = service(root.path(), &net);
    let a = app_node(root.path(), &net, "dana", &link);
    let home = root.path().join("support-home");
    std::fs::create_dir_all(&home).unwrap();
    std::os::unix::fs::symlink(&s.dir, home.join("node")).unwrap();
    std::fs::write(home.join("password"), s.password.as_bytes()).unwrap();
    std::fs::set_permissions(
        home.join("password"),
        std::fs::Permissions::from_mode(0o600),
    )
    .unwrap();
    // The tools: ffmpeg copies its input to its output; whisper takes longer than the wake's quiet pause
    let tools = root.path().join("tools");
    std::fs::create_dir_all(&tools).unwrap();
    let script = |name: &str, body: &str| {
        let p = tools.join(name);
        std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let ffmpeg = script(
        "ffmpeg",
        "for a; do last=$a; done; while [ $# -gt 0 ]; do [ \"$1\" = -i ] && src=$2; shift; done; cp \"$src\" \"$last\"",
    );
    let whisper = script(
        "whisper-cli",
        "sleep 25; echo ' the words of the voice note '",
    );
    let model = tools.join("model.bin");
    std::fs::write(&model, b"model").unwrap();
    std::fs::write(
        home.join("transcribe.json"),
        serde_json::json!({"ffmpeg": ffmpeg, "whisper": whisper, "model": model, "threads": 1})
            .to_string(),
    )
    .unwrap();
    let tool = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packaging/support/antenna-support");
    struct Kill(std::process::Child);
    impl Drop for Kill {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let watcher = || {
        Kill(
            std::process::Command::new("python3")
                .arg(&tool)
                .arg("serve")
                .env("ANTENNA_SUPPORT_HOME", &home)
                .env("ANTENNA_SUPPORT_TMUX", "")
                .stderr(std::process::Stdio::null())
                .spawn()
                .expect("python3"),
        )
    };
    let w = watcher();

    add_support(&a, "Dana · ios 0.1.3 (dev) · en");
    until("Support accepted", 30, || {
        (a.contact("Antenna Support")["state"] == "active").then_some(())
    });
    // An AAC voice note in an MP4 container (its first box is enough for the check)
    let voice = root.path().join("voice.m4a");
    let mut m4a = b"\0\0\0\x18ftypM4A \0\0\0\0M4A isom".to_vec();
    m4a.extend_from_slice(b"\0\0\0\x10mdat\0\0\0\0\0\0\0\0");
    std::fs::write(&voice, &m4a).unwrap();
    a.json(&["share", "Antenna Support", voice.to_str().unwrap()]);

    let reports = home.join("inbox/reports");
    let dir = until("the report", 60, || {
        Some(std::fs::read_dir(&reports).ok()?.flatten().next()?.path())
    });
    let rid = dir.file_name().unwrap().to_str().unwrap().to_string();
    let signals = || {
        std::fs::read_to_string(home.join("inbox/new"))
            .unwrap_or_default()
            .lines()
            .filter(|l| l.contains(&rid))
            .count()
    };
    until("the signal", 120, || (signals() == 1).then_some(()));
    // When the curator is woken, the voice note has its words already
    let meta: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("meta.json")).unwrap()).unwrap();
    let item = meta["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["kind"] == "file")
        .cloned()
        .unwrap();
    let words = item["transcript"]
        .as_str()
        .unwrap_or_else(|| panic!("no transcript at the wake: {meta}"));
    assert_eq!(
        std::fs::read_to_string(dir.join(words)).unwrap(),
        "the words of the voice note"
    );
    // The wav is gone; the words are the person's: owner-only
    assert!(
        std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .all(|e| !e.file_name().to_string_lossy().ends_with(".wav"))
    );
    assert_eq!(
        std::fs::metadata(dir.join(words))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    let out = std::process::Command::new("python3")
        .arg(&tool)
        .args(["show", &rid])
        .env("ANTENNA_SUPPORT_HOME", &home)
        .output()
        .unwrap();
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("said: the words of the voice note"),
        "{out:?}"
    );

    // More after the first look: the same report, and a second signal
    a.send("Antenna Support", "and one more thing");
    until("the second signal", 60, || (signals() == 2).then_some(()));
    let meta: Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("meta.json")).unwrap()).unwrap();
    assert!(
        meta["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|i| i["kind"] == "text"),
        "{meta}"
    );

    // A voice note whose transcription dies with the watcher (a restart, a reload) still has its words at the next
    // wake: the new watcher finds it without words and transcribes it
    let voice2 = root.path().join("voice2.m4a");
    *m4a.last_mut().unwrap() = 1;
    std::fs::write(&voice2, &m4a).unwrap();
    a.json(&["share", "Antenna Support", voice2.to_str().unwrap()]);
    let files = || -> Vec<Value> {
        let meta: Value =
            serde_json::from_str(&std::fs::read_to_string(dir.join("meta.json")).unwrap()).unwrap();
        meta["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|i| i["kind"] == "file" && i["path"].is_string())
            .cloned()
            .collect()
    };
    until("the second voice note filed", 60, || {
        (files().len() == 2).then_some(())
    });
    assert!(
        files()[1]["transcript"].is_null(),
        "transcribed before the restart"
    );
    drop(w);
    let _w = watcher();
    until("the third signal", 120, || (signals() == 3).then_some(()));
    let words = files()[1]["transcript"]
        .as_str()
        .map(str::to_string)
        .unwrap_or_else(|| {
            panic!(
                "no transcript at the wake after a restart: {:?}",
                files()[1]
            )
        });
    assert_eq!(
        std::fs::read_to_string(dir.join(words)).unwrap(),
        "the words of the voice note"
    );
}
