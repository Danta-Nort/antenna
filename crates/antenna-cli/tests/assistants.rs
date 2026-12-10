// SPDX-License-Identifier: AGPL-3.0-only
//! Personal assistants (D-205, amended 2026-12-02; experimental) with real daemons over a local relay and a local
//! directory whose catalog names the assistant factory: the app's node adds the factory with no password and asks it
//! for an assistant; the runner (`packaging/assistants/antenna-assistants`) makes the assistant's node, and the
//! factory answers with its `@name`; the app adds that name with no password (the factory's own message named it);
//! the assistant greets its creator, answers through the model command (a fake here: it records its input and gives a
//! fixed answer) and keeps what it was asked to remember; someone else gets one polite line and the model is not called.
//!
//! The runner makes nodes through `ANTENNA_ASSISTANTS_NODE_MAKER`: here a script that asks this test for the node and
//! waits until the test has started it, so every daemon stays this test's child.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test assistants`.

#![cfg(unix)]

mod common;

use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use common::*;
use serde_json::{Value, json};

const FACTORY: &str = "assistant_maker";
const CREATOR: &str = "alice_family";
const STRANGER: &str = "bob_stranger";
const ANSWER: &str = "Noted: you like tea.";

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

/// A local `antenna-server` with the directory role and an agent catalog (plain HTTP: the daemons run with the
/// debug-only `--test-mailbox-http`).
struct DirServer {
    url: String,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl DirServer {
    fn with_catalog(catalog: PathBuf) -> Self {
        let (tx, rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let cfg = antenna_server::Config {
                    listen: "127.0.0.1:0".parse().unwrap(),
                    directory: Some(antenna_server::directory::Options {
                        catalog: Some(catalog),
                        ..Default::default()
                    }),
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx
            .recv_timeout(Duration::from_secs(20))
            .expect("directory server");
        Self {
            url: format!("http://{addr}/dir/v1/"),
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }
}

impl Drop for DirServer {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

struct Kill(std::process::Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn write_mode(p: &Path, body: &str, mode: u32) {
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .open(p)
        .unwrap();
    std::io::Write::write_all(&mut f, body.as_bytes()).unwrap();
}

/// One request on its own owner connection, within a held session or without one: the `ok` or `err` line.
fn owner_line(n: &Node, with_session: bool, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = with_session.then(|| n.held_session());
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = match &held {
        Some(h) => json!({"hello": {"proto": "x-control/9", "role": "owner", "session": h.token}}),
        None => json!({"hello": {"proto": "x-control/9", "role": "owner"}}),
    };
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply");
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

/// An agent node as `antenna-agent new` makes one: `<agents>/<id>/node` (a service node at [level] with the
/// directory), its password in `<agents>/<id>/password` (0600), its `@name` published.
fn agent_node(agents: &Path, id: &str, level: u8, net: &Net, dir: &[String]) -> Node {
    let home = agents.join(id);
    std::fs::create_dir_all(&home).unwrap();
    std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut n = Node::new(&home, "node", net.clone());
    n.extra_args = vec!["--service-address".into(), level.to_string()];
    n.extra_args.extend(dir.iter().cloned());
    n.start();
    n.init();
    let u = n.json(&["username", "set", id]);
    assert_eq!(u["name"], id, "{u}");
    write_mode(&home.join("password"), &format!("{}\n", n.password), 0o600);
    n
}

/// The nodes the runner asked for (`<make>/<id>.req`: the id, the name, the picture): started, then `<id>.done`.
fn make_requested(make: &Path, agents: &Path, net: &Net, dir: &[String], made: &mut Vec<Node>) {
    let Ok(rd) = std::fs::read_dir(make) else {
        return;
    };
    for e in rd.flatten() {
        let p = e.path();
        if p.extension().and_then(|x| x.to_str()) != Some("req") {
            continue;
        }
        let body = std::fs::read_to_string(&p).unwrap();
        let mut lines = body.lines();
        let id = lines.next().unwrap().to_string();
        assert_eq!(lines.next(), Some("Max"), "the name the person gave");
        assert_eq!(
            lines.next(),
            Some("set1/fox"),
            "the picture the person chose"
        );
        assert!(
            id.len() == 13
                && id.starts_with("pa_")
                && id[3..].bytes().all(|b| b.is_ascii_hexdigit()),
            "{id}"
        );
        std::fs::remove_file(&p).unwrap();
        made.push(agent_node(agents, &id, 2, net, dir));
        std::fs::write(make.join(format!("{id}.done")), "").unwrap();
    }
}

fn model_calls(calls: &Path) -> usize {
    std::fs::read_dir(calls)
        .map(|r| {
            r.flatten()
                .filter(|e| e.path().extension().and_then(|x| x.to_str()) == Some("stdin"))
                .count()
        })
        .unwrap_or(0)
}

#[test]
fn the_factory_makes_an_assistant_that_greets_answers_and_remembers_and_serves_only_its_creator() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let r = root.path();
    let catalog = r.join("catalog.json");
    std::fs::write(
        &catalog,
        json!({"v": 1, "categories": [], "agents": [], "assistant_factory": FACTORY,
               "assistant_prefix": "pa_"})
        .to_string(),
    )
    .unwrap();
    let directory = DirServer::with_catalog(catalog);
    let dir: Vec<String> = vec![
        "--test-mailbox-http".into(),
        "--directory".into(),
        directory.url.clone(),
    ];

    // The operator's side: the factory's node, the allow-list, factory.json, the fake model and the node maker
    let agents = r.join("agents");
    let home = r.join("assistants");
    let make = r.join("make");
    let calls = r.join("model-calls");
    for d in [&agents, &home, &make, &calls] {
        std::fs::create_dir_all(d).unwrap();
        std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let _factory = agent_node(&agents, FACTORY, 3, &net, &dir);
    std::fs::create_dir_all(agents.join("allow")).unwrap();
    std::fs::write(agents.join("allow/family.txt"), format!("@{CREATOR}\n")).unwrap();
    write_mode(
        &home.join("factory.json"),
        &json!({"agent": FACTORY, "allow": ["family"]}).to_string(),
        0o600,
    );
    let model = r.join("fake-model.sh");
    write_mode(
        &model,
        &format!(
            "#!/bin/sh\nn=$(ls {c} | grep -c stdin)\necho \"$@\" > {c}/$n.argv\ncat > {c}/$n.stdin\n\
             echo '{{\"reply\":\"{ANSWER}\",\"remember\":[\"Likes tea\"],\"forget\":[]}}'\n",
            c = calls.display()
        ),
        0o700,
    );
    let maker = r.join("make-node.sh");
    write_mode(
        &maker,
        &format!(
            "#!/bin/sh\nprintf '%s\\n%s\\n%s\\n' \"$1\" \"$2\" \"$3\" > {m}/$1.tmp && mv {m}/$1.tmp {m}/$1.req\n\
             i=0\nwhile [ ! -e {m}/$1.done ]; do i=$((i+1)); [ $i -gt 900 ] && exit 3; sleep 0.1; done\n",
            m = make.display()
        ),
        0o700,
    );
    let tool =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../packaging/assistants/antenna-assistants");
    let log = std::fs::File::create(r.join("runner.log")).unwrap();
    let _runner = Kill(
        std::process::Command::new("python3")
            .arg(&tool)
            .arg("serve")
            .env("ANTENNA_ASSISTANTS_HOME", &home)
            .env("ANTENNA_AGENTS_HOME", &agents)
            .env("ANTENNA_ASSISTANTS_NODE_MAKER", &maker)
            .env("ANTENNA_ASSISTANT_MODEL", &model)
            .env("ANTENNA_ASSISTANTS_WAKE", "")
            .stderr(log)
            .spawn()
            .expect("python3"),
    );

    // The person: a phone with a proven @name on the allow-list
    let mut a = Node::new(r, "alice", net.clone());
    a.extra_args = dir.clone();
    a.start();
    a.init();
    a.json(&["username", "set", CREATOR]);
    // The catalog as the daemon gives it to the app: the factory and how its assistants' @names begin
    let cat = a.json(&["agents", "catalog"]);
    assert_eq!(cat["catalog"]["assistant_factory"], FACTORY, "{cat}");
    assert_eq!(cat["catalog"]["assistant_prefix"], "pa_", "{cat}");

    // "Create an assistant": the factory, added with no password (a catalog name), gets one text
    let v = owner_line(
        &a,
        true,
        json!({"cmd": "contact_add", "username": FACTORY, "trust": 2, "password": "", "label": "Factory"}),
    );
    assert_eq!(v["ok"]["type"], "linked", "{v}");
    until("the factory accepted", 30, || {
        (a.contact("Factory")["state"] == "active").then_some(())
    });
    a.send(
        "Factory",
        &json!({"create_assistant": {"name": "Max", "icon": "set1/fox", "lang": "en"}}).to_string(),
    );
    let mut made = Vec::new();
    let reply = until("the factory's answer", 120, || {
        make_requested(&make, &agents, &net, &dir, &mut made);
        texts(&a, "Factory", "in").into_iter().next()
    });
    let at = reply
        .split('@')
        .nth(1)
        .map(|s| s.chars().take(13).collect::<String>())
        .unwrap_or_else(|| panic!("no @name in {reply:?}"));
    assert_eq!(
        reply,
        format!("Done: your assistant \u{201c}Max\u{201d} is @{at}")
    );
    assert_eq!(made.len(), 1);
    let rec: Value = serde_json::from_str(
        &std::fs::read_to_string(home.join(&at).join("assistant.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        (&rec["creator"], &rec["name"], &rec["lang"]),
        (&json!(CREATOR), &json!("Max"), &json!("en")),
        "{rec}"
    );
    for p in [home.join(&at), home.join(&at).join("assistant.json")] {
        assert_eq!(
            std::fs::metadata(&p).unwrap().permissions().mode() & 0o077,
            0,
            "{p:?} is owner-only"
        );
    }

    // The new assistant: no password because the factory's own message named it; not at level 3, not without a
    // session, and no other name
    let v = owner_line(
        &a,
        true,
        json!({"cmd": "contact_add", "username": at, "trust": 3, "password": ""}),
    );
    assert_eq!(v["err"]["code"], "wrong_password", "{v}");
    let v = owner_line(
        &a,
        false,
        json!({"cmd": "contact_add", "username": at, "trust": 2, "password": ""}),
    );
    assert_eq!(v["err"]["code"], "wrong_password", "{v}");
    let v = owner_line(
        &a,
        true,
        json!({"cmd": "contact_add", "username": STRANGER, "trust": 2, "password": ""}),
    );
    assert_eq!(v["err"]["code"], "wrong_password", "{v}");
    let v = owner_line(
        &a,
        true,
        json!({"cmd": "contact_add", "username": format!("@{}", at.to_uppercase()), "trust": 2, "password": "",
               "label": "Max"}),
    );
    assert_eq!(v["ok"]["type"], "linked", "{v}");

    // The greeting, without the model
    let greeting = until("the greeting", 60, || {
        texts(&a, "Max", "in").into_iter().next()
    });
    assert_eq!(
        greeting,
        "Hi! I'm Max, your personal assistant. Tell me what to help with, and I'll remember."
    );
    assert_eq!(model_calls(&calls), 0);

    // A text: the model's answer comes back and what it was asked to remember is kept
    a.send("Max", "remember: I like tea");
    until("the answer", 60, || {
        (texts(&a, "Max", "in").len() == 2).then_some(())
    });
    assert_eq!(texts(&a, "Max", "in")[1], ANSWER);
    let memory = std::fs::read_to_string(home.join(&at).join("memory.md")).unwrap();
    assert_eq!(memory, "- Likes tea\n");
    let argv = std::fs::read_to_string(calls.join("0.argv")).unwrap();
    assert!(
        argv.contains("--json-schema") && argv.contains("--system-prompt-file"),
        "{argv}"
    );
    assert!(
        std::fs::read_to_string(calls.join("0.stdin"))
            .unwrap()
            .contains("remember: I like tea")
    );
    // The next call has the memory and the new text
    a.send("Max", "what do I like?");
    until("the second answer", 60, || {
        (texts(&a, "Max", "in").len() == 3).then_some(())
    });
    let second = std::fs::read_to_string(calls.join("1.stdin")).unwrap();
    assert!(
        second.contains("- Likes tea") && second.contains("what do I like?"),
        "{second}"
    );
    let history = std::fs::read_to_string(home.join(&at).join("history.jsonl")).unwrap();
    assert_eq!(history.lines().count(), 5, "{history}");

    // Someone else: one polite line, nothing kept, no model call
    let mut b = Node::new(r, "bob", net.clone());
    b.extra_args = dir.clone();
    b.start();
    b.init();
    // No @name of his own: the directory takes 3 new names a day from one address, and the factory, the person and
    // the assistant used them; a stranger is anyone who is not the creator
    let v = b.owner_json(&["add", &format!("@{at}"), "--name", "Bob"]);
    assert_eq!(v["state"], "requested", "{v}");
    let link = until("the assistant at bob", 30, || {
        b.contacts()
            .into_iter()
            .find(|c| c["username"] == at.as_str() && c["state"] == "active")
            .map(|c| c["link_id"].as_str().unwrap()[..16].to_string())
    });
    b.send(&link, "hi, who are you?");
    let line = until("the polite line", 60, || {
        texts(&b, &link, "in").into_iter().next()
    });
    assert_eq!(
        line,
        "I'm someone's personal assistant and answer only them."
    );
    b.send(&link, "please answer");
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(texts(&b, &link, "in").len(), 1, "one line a day");
    assert_eq!(
        model_calls(&calls),
        2,
        "the model is not called for anyone else"
    );
    let kept = std::fs::read_to_string(home.join(&at).join("history.jsonl")).unwrap();
    assert!(!kept.contains("who are you"), "{kept}");

    // The runner's log carries no name and no text
    let runner_log = std::fs::read_to_string(r.join("runner.log")).unwrap();
    for secret in ["Max", "tea", CREATOR, STRANGER, "who are you"] {
        assert!(!runner_log.contains(secret), "{secret} in {runner_log}");
    }
}
