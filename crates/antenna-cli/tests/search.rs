// SPDX-License-Identifier: AGPL-3.0-only
//! Searching messages (CONTROL §45): every chat or one contact's, newest first, any letter case (Unicode lower case),
//! paged with a cursor; agents have no such command. Real daemons over loopback.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test search`.

#![cfg(unix)]

mod common;

use common::*;
use serde_json::Value;

fn node(root: &std::path::Path, name: &str) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    n.start();
    n.init();
    n
}

fn search(n: &Node, args: &[&str]) -> Value {
    let mut a = vec!["search"];
    a.extend_from_slice(args);
    n.json(&a)
}

fn texts(v: &Value) -> Vec<String> {
    v["results"]
        .as_array()
        .unwrap()
        .iter()
        .map(|h| h["text"].as_str().unwrap().to_string())
        .collect()
}

#[test]
fn messages_are_found_in_every_chat_newest_first_in_any_case() {
    let root = tempfile::tempdir().unwrap();
    let (a, b, c) = (
        node(root.path(), "alice"),
        node(root.path(), "bob"),
        node(root.path(), "carol"),
    );
    pair(&a, &b, 3);
    pair(&a, &c, 3);
    a.send("bob", "Dinner at seven?");
    b.send("alice", "SEVEN is fine");
    a.send("carol", "the photos from the seventh");
    a.send("carol", "nothing here");
    // A capital Cyrillic yo is found by the small one
    a.send("bob", "\u{401}\u{436} in the garden");
    let wait = std::time::Instant::now();
    while search(&a, &["seven"])["results"].as_array().unwrap().len() < 3 {
        assert!(wait.elapsed() < T, "bob's message did not arrive");
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let all = search(&a, &["Seven"]);
    assert_eq!(
        texts(&all),
        [
            "the photos from the seventh",
            "SEVEN is fine",
            "Dinner at seven?"
        ],
        "{all}"
    );
    assert_eq!(all["results"][0]["contact"], "carol");
    assert_eq!(all["results"][1]["direction"], "in");
    assert!(
        all["next_before"].is_null(),
        "the whole history was looked through"
    );
    // One contact's chat only
    let bob = search(&a, &["seven", "--contact", "bob"]);
    assert_eq!(texts(&bob), ["SEVEN is fine", "Dinner at seven?"]);
    assert_eq!(
        texts(&search(&a, &["\u{451}\u{436}"])),
        ["\u{401}\u{436} in the garden"]
    );
    // Pages: one hit, then the rest from the cursor
    let first = search(&a, &["seven", "--limit", "1"]);
    assert_eq!(texts(&first), ["the photos from the seventh"]);
    let before = first["next_before"].as_i64().unwrap().to_string();
    let rest = search(&a, &["seven", "--before", &before]);
    assert_eq!(texts(&rest), ["SEVEN is fine", "Dinner at seven?"]);
    // Nothing found, and an empty query is refused
    assert!(texts(&search(&a, &["birthday"])).is_empty());
    let out = a.x(&["--json", "search", "  "]);
    assert!(!out.status.success());
    assert_eq!(last_json(&out.stdout)["error"], "bad_request");
}
