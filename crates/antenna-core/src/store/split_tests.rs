// SPDX-License-Identifier: AGPL-3.0-only
//! The phone's store in two files (D-164, amended 2026-12-06): the split itself, a kill at each of its steps, a
//! transaction over both files killed mid-way, a build from before the split writing into the store after it, the
//! receive store alone, and what a rollback journal costs against WAL.

use std::collections::{BTreeMap, BTreeSet};

use antenna_proto::{LinkId, MessageId};
use rusqlite::Connection;

use super::super::{Db, FILE_NAME, MessageRecord, tests::new_link};
use super::*;
use crate::crypto;

struct Keys {
    db: Secret32,
    history: Secret32,
}

fn keys() -> Keys {
    Keys {
        db: crypto::random_secret(),
        history: crypto::random_secret(),
    }
}

const LINK: LinkId = LinkId([1; 32]);

fn record<'a>(id: u8, parents: &'a [MessageId], body: &'a str) -> MessageRecord<'a> {
    MessageRecord {
        id: MessageId([id; 32]),
        link_id: LINK,
        incoming: true,
        author: [0; 32],
        lamport: u64::from(id),
        ts: 0,
        kind: "text",
        body,
        core: b"",
        parents,
        n: u64::from(id),
        sig: b"",
        origin: "live",
        agent: None,
        to: None,
        topic: None,
    }
}

/// A single store as the release before the split leaves it: a contact, a chain of texts, a reaction, a note.
fn old_store(dir: &Path, k: &Keys, texts: u8) {
    let mut db = Db::open(&dir.join(FILE_NAME), &k.db).unwrap();
    db.insert_link(&new_link(1, Some("anna")), 1).unwrap();
    let tx = db.tx().unwrap();
    let mut parents: Vec<MessageId> = vec![];
    for i in 1..=texts {
        let body = format!("dinner at {i}");
        Db::insert_message(&tx, &record(i, &parents, &body), 1).unwrap();
        parents = vec![MessageId([i; 32])];
    }
    tx.execute(
        "INSERT INTO reactions(link_id, ref, mine, emoji, n, at_ms) VALUES (?1, ?2, 0, 'x', 1, 1)",
        rusqlite::params![&LINK.0[..], &[1u8; 32][..]],
    )
    .unwrap();
    tx.commit().unwrap();
}

/// Rows of every history table, and the bodies of the messages, in order.
fn history_of(db: &Db) -> (BTreeMap<String, i64>, Vec<String>) {
    let mut counts = BTreeMap::new();
    for t in HISTORY_TABLES {
        let n: i64 = db
            .conn()
            .query_row(&format!("SELECT count(*) FROM {t}"), [], |r| r.get(0))
            .unwrap();
        counts.insert((*t).to_string(), n);
    }
    let mut st = db
        .conn()
        .prepare("SELECT body FROM messages ORDER BY seq")
        .unwrap();
    let bodies = st
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    (counts, bodies)
}

/// The tables in `schema`, each with its columns.
fn tables(c: &Connection, schema: &str) -> BTreeMap<String, BTreeSet<String>> {
    let mut st = c
        .prepare(&format!(
            "SELECT name FROM {schema}.sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        ))
        .unwrap();
    let names: Vec<String> = st
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    names
        .into_iter()
        .map(|t| {
            let mut c = c
                .prepare(&format!("PRAGMA {schema}.table_info({t})"))
                .unwrap();
            let cols = c
                .query_map([], |r| r.get(1))
                .unwrap()
                .map(|r| r.unwrap())
                .collect();
            (t, cols)
        })
        .collect()
}

#[test]
fn a_split_store_has_every_table_once_with_the_columns_of_one_file() {
    let one = tempfile::tempdir().unwrap();
    let two = tempfile::tempdir().unwrap();
    let k = keys();
    let single = Db::open(&one.path().join(FILE_NAME), &k.db).unwrap();
    let whole = tables(single.conn(), "main");
    let split = open_full(two.path(), &k.db, &k.history, true).unwrap();
    assert_eq!(split.mode(), Mode::Split);
    let receive = tables(split.conn(), "main");
    let history = tables(split.conn(), SCHEMA);
    for t in receive.keys() {
        assert!(!is_history(t), "{t} is in the receive store");
    }
    assert_eq!(
        history.keys().cloned().collect::<BTreeSet<_>>(),
        HISTORY_TABLES.iter().map(|t| t.to_string()).collect(),
        "the history holds exactly its tables"
    );
    let mut both = receive;
    both.extend(history);
    assert_eq!(both, whole, "the same tables and columns as one file");
}

/// The release before the split leaves one file; the first open with the unlock key splits it, once, and every row of
/// the history is in the history file afterwards, none in the receive store. The receive store's key does not open
/// the history.
#[test]
fn a_store_from_the_previous_release_is_split_once_and_loses_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let k = keys();
    old_store(dir.path(), &k, 5);
    let before = history_of(&Db::open(&dir.path().join(FILE_NAME), &k.db).unwrap());
    assert_eq!(before.1.len(), 5);

    let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
    assert_eq!(history_of(&db), before);
    assert_eq!(db.links().unwrap()[0].label, "anna");
    assert_eq!(
        Db::heads(db.conn(), &LINK).unwrap(),
        vec![MessageId([5; 32])]
    );
    drop(db);

    // Once: a second open changes nothing
    let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
    assert_eq!(history_of(&db), before);
    drop(db);
    assert!(dir.path().join(COPIED_MARK).exists());

    // The receive store alone has none of the history
    let r = Db::open_receive(dir.path(), &k.db).unwrap();
    assert_eq!(r.mode(), Mode::Receive);
    assert!(tables(r.conn(), "main").keys().all(|t| !is_history(t)));
    assert_eq!(history_of(&r).1, Vec::<String>::new());
    assert_eq!(r.links().unwrap()[0].label, "anna");
    drop(r);

    // Neither the receive store's key nor the file alone opens the history
    let h = Connection::open(dir.path().join(HISTORY_FILE)).unwrap();
    h.pragma_update(None, "key", key_literal(&k.db).as_str())
        .unwrap();
    assert!(
        h.query_row("SELECT count(*) FROM sqlite_master", [], |r| r
            .get::<_, i64>(0))
            .is_err()
    );
    // And the plain store no longer opens without the history's key, so nothing makes the history's tables anew in it
    let e = Db::open(&dir.path().join(FILE_NAME), &k.db).unwrap_err();
    assert_eq!(e.code, code::LOCKED);
}

/// A kill after each step of the split: the store opens with all its history (as one file before the commit, as two
/// after it), and the next open finishes the split. Negative control (seen failing once): the tables dropped from the
/// receive store before the history's copy is committed (two transactions) lost the messages when stopped between.
#[test]
fn a_kill_at_any_step_of_the_split_leaves_a_store_that_opens_with_all_its_history() {
    for stop in [
        Stop::AfterJournal,
        Stop::AfterHistoryMade,
        Stop::AfterCommit,
        Stop::AfterCopy,
    ] {
        let dir = tempfile::tempdir().unwrap();
        let k = keys();
        old_store(dir.path(), &k, 4);
        let before = history_of(&Db::open(&dir.path().join(FILE_NAME), &k.db).unwrap());
        migrate_until(dir.path(), &k.db, &k.history, Some(stop)).unwrap();
        // What the node opens next, with the unlock key not at hand (the phone locked again): as it was
        let db = open_full(dir.path(), &k.db, &k.history, false).unwrap();
        assert_eq!(history_of(&db), before, "{stop:?}");
        drop(db);
        // And with it: split, whole
        let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
        assert_eq!(db.mode(), Mode::Split, "{stop:?}");
        assert_eq!(history_of(&db), before, "{stop:?}");
        drop(db);
        assert!(dir.path().join(COPIED_MARK).exists(), "{stop:?}");
        assert!(!fresh_path(dir.path()).exists(), "{stop:?}");
    }
}

/// A build from before the split, started after it (a phone that went back to an older build): it finds its contacts
/// and keys in the receive store, makes the history's tables there anew and writes a text into them. The next open of
/// this build moves that text into the history, after what was there, and the receive store has none of the tables
/// again.
#[test]
fn a_text_an_older_build_kept_after_the_split_goes_into_the_history() {
    let dir = tempfile::tempdir().unwrap();
    let k = keys();
    old_store(dir.path(), &k, 3);
    drop(open_full(dir.path(), &k.db, &k.history, true).unwrap());

    // The older build: no idea of the split, its whole schema in the one file it knows
    let conn = Db::connect(&dir.path().join(FILE_NAME), &k.db).unwrap();
    conn.execute_batch("PRAGMA journal_mode = WAL;").unwrap();
    let all = Db::schemas();
    let (t, ix) = all.split_at(all.len() - 1);
    for sql in t {
        conn.execute_batch(sql).unwrap();
    }
    Db::upgrade_columns(&conn, None).unwrap();
    conn.execute_batch(ix[0]).unwrap();
    let old = Db {
        conn,
        mode: Mode::Single,
    };
    assert_eq!(
        old.links().unwrap()[0].label,
        "anna",
        "the older build has its contacts"
    );
    assert_eq!(history_of(&old).1.len(), 0, "and no history");
    let p = [MessageId([3; 32])];
    Db::insert_message(old.conn(), &record(4, &p, "while on the older build"), 1).unwrap();
    drop(old);

    let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
    let (_, bodies) = history_of(&db);
    assert_eq!(
        bodies,
        vec![
            "dinner at 1",
            "dinner at 2",
            "dinner at 3",
            "while on the older build"
        ]
    );
    assert_eq!(
        Db::heads(db.conn(), &LINK).unwrap(),
        vec![MessageId([4; 32])]
    );
    assert!(tables(db.conn(), "main").keys().all(|t| !is_history(t)));
}

/// While the phone is locked the store opens without its history: reading works on empty tables, and a transaction
/// that would keep a message is rolled back instead of committed, while one that keeps only receive-store rows commits.
/// Negative control (seen failing once): without the commit hook the message was "committed" into the temporary table
/// and gone at the next open.
#[test]
fn without_the_history_nothing_of_it_is_ever_committed() {
    let dir = tempfile::tempdir().unwrap();
    let k = keys();
    old_store(dir.path(), &k, 1);
    drop(open_full(dir.path(), &k.db, &k.history, true).unwrap());

    let mut r = Db::open_receive(dir.path(), &k.db).unwrap();
    let tx = r.tx().unwrap();
    Db::insert_message(&tx, &record(9, &[], "must not stay"), 1).unwrap();
    assert!(tx.commit().is_err(), "the commit is refused");
    assert_eq!(history_of(&r).1, Vec::<String>::new());

    let tx = r.tx().unwrap();
    Db::bump_state(&tx, &LINK).unwrap();
    tx.commit().unwrap();
    drop(r);

    let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
    assert_eq!(history_of(&db).1, vec!["dinner at 1"]);
}

const KILL_DIR: &str = "ANTENNA_TEST_SPLIT_KILL_DIR";

/// The child of [`a_transaction_over_both_files_is_all_or_nothing`]: commits forever, each transaction a message in
/// the history and the link's counter in the receive store, the counter always the number of messages.
#[test]
#[ignore = "run by a_transaction_over_both_files_is_all_or_nothing"]
fn split_writer_child() {
    let Some(dir) = std::env::var_os(KILL_DIR) else {
        return;
    };
    let dir = PathBuf::from(dir);
    let k = Keys {
        db: Zeroizing::new([7; 32]),
        history: Zeroizing::new([8; 32]),
    };
    let mut db = open_full(&dir, &k.db, &k.history, true).unwrap();
    std::fs::write(dir.join("ready"), b"").unwrap();
    let mut i = 0u32;
    loop {
        i = i.wrapping_add(1);
        let tx = db.tx().unwrap();
        let n: i64 = tx
            .query_row("SELECT count(*) FROM messages", [], |r| r.get(0))
            .unwrap();
        let mut id = [0u8; 32];
        id[..8].copy_from_slice(&(n as u64).to_be_bytes());
        id[8..12].copy_from_slice(&i.to_be_bytes());
        let body = "x".repeat(2000);
        Db::insert_message(
            &tx,
            &MessageRecord {
                id: MessageId(id),
                n: 0,
                ..record(1, &[], &body)
            },
            1,
        )
        .unwrap();
        tx.execute(
            "UPDATE links SET lamport = ?1 WHERE link_id = ?2",
            rusqlite::params![n + 1, &LINK.0[..]],
        )
        .unwrap();
        tx.commit().unwrap();
    }
}

/// A process that commits transactions over both files is killed at random moments, again and again: every time the
/// receive store's counter and the history's messages agree (SQLite's multi-file commit with rollback journals). With
/// WAL they would not have to.
#[cfg(unix)]
#[test]
fn a_transaction_over_both_files_is_all_or_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let k = Keys {
        db: Zeroizing::new([7; 32]),
        history: Zeroizing::new([8; 32]),
    };
    {
        let mut db = Db::open(&dir.path().join(FILE_NAME), &k.db).unwrap();
        db.insert_link(&new_link(1, Some("anna")), 1).unwrap();
    }
    drop(open_full(dir.path(), &k.db, &k.history, true).unwrap());
    let exe = std::env::current_exe().unwrap();
    let mut seen = 0;
    for round in 0..25u64 {
        let _ = std::fs::remove_file(dir.path().join("ready"));
        let mut child = std::process::Command::new(&exe)
            .args([
                "store::split::tests::split_writer_child",
                "--exact",
                "--ignored",
                "--test-threads=1",
            ])
            .env(KILL_DIR, dir.path())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let t = std::time::Instant::now();
        while !dir.path().join("ready").exists() && t.elapsed() < std::time::Duration::from_secs(30)
        {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        std::thread::sleep(std::time::Duration::from_millis(50 + (round * 37) % 400));
        // SIGKILL by its own PID
        child.kill().unwrap();
        let _ = child.wait();
        let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
        let n: i64 = db
            .conn()
            .query_row("SELECT count(*) FROM messages", [], |r| r.get(0))
            .unwrap();
        let lamport = Db::lamport(db.conn(), &LINK).unwrap();
        assert_eq!(n as u64, lamport, "round {round}: the two files disagree");
        seen = n;
    }
    assert!(seen > 0, "the child committed something");
    eprintln!("25 kills mid-commit, {seen} transactions kept, the two files agreeing every time");
}

/// What a rollback journal costs against WAL (D-164, amended 2026-12-06): 100 sends (the ratchet's record rewritten,
/// the message kept, the outbox row) and 100 receives (the record, the message, the link's counter), each its own
/// transaction over both files; 100 commits of the receive store alone and 100 of the history alone; on a single
/// store in WAL and on split stores with the pragmas tried. Prints the times; run by hand:
/// `cargo test -p antenna-core --release --lib -- --ignored --nocapture split_cost`.
#[test]
#[ignore = "a measurement, run by hand"]
fn split_cost_against_wal() {
    fn send_receive(db: &mut Db) -> (std::time::Duration, std::time::Duration) {
        let record_blob = vec![5u8; 1800];
        let t = std::time::Instant::now();
        for i in 0..100u32 {
            let tx = db.tx().unwrap();
            tx.execute(
                "UPDATE sig_session SET record = ?1 WHERE link_id = ?2",
                rusqlite::params![&record_blob, &LINK.0[..]],
            )
            .unwrap();
            let mut id = [1u8; 32];
            id[..4].copy_from_slice(&i.to_be_bytes());
            Db::insert_message(
                &tx,
                &MessageRecord {
                    id: MessageId(id),
                    incoming: false,
                    n: 0,
                    ..record(1, &[], "see you at seven, bring the bread please")
                },
                1,
            )
            .unwrap();
            Db::outbox_push(&tx, &LINK, &MessageId(id), &record_blob, 1).unwrap();
            tx.commit().unwrap();
        }
        let send = t.elapsed();
        let t = std::time::Instant::now();
        for i in 0..100u32 {
            let tx = db.tx().unwrap();
            tx.execute(
                "UPDATE sig_session SET record = ?1 WHERE link_id = ?2",
                rusqlite::params![&record_blob, &LINK.0[..]],
            )
            .unwrap();
            let mut id = [2u8; 32];
            id[..4].copy_from_slice(&i.to_be_bytes());
            Db::insert_message(
                &tx,
                &MessageRecord {
                    id: MessageId(id),
                    n: 0,
                    ..record(1, &[], "see you at seven, bring the bread please")
                },
                1,
            )
            .unwrap();
            Db::bump_state(&tx, &LINK).unwrap();
            tx.commit().unwrap();
        }
        (send, t.elapsed())
    }
    fn one_file(db: &mut Db) -> (std::time::Duration, std::time::Duration) {
        let t = std::time::Instant::now();
        for _ in 0..100 {
            let tx = db.tx().unwrap();
            Db::bump_state(&tx, &LINK).unwrap();
            tx.commit().unwrap();
        }
        let receive_store = t.elapsed();
        let t = std::time::Instant::now();
        for i in 0..100u32 {
            let tx = db.tx().unwrap();
            let mut id = [3u8; 32];
            id[..4].copy_from_slice(&i.to_be_bytes());
            Db::insert_message(
                &tx,
                &MessageRecord {
                    id: MessageId(id),
                    n: 0,
                    ..record(1, &[], "a mark")
                },
                1,
            )
            .unwrap();
            tx.commit().unwrap();
        }
        (receive_store, t.elapsed())
    }
    fn split_store(pragmas: &str) -> (tempfile::TempDir, Db) {
        let k = keys();
        let dir = tempfile::tempdir().unwrap();
        {
            let mut db = Db::open(&dir.path().join(FILE_NAME), &k.db).unwrap();
            db.insert_link(&new_link(1, Some("anna")), 1).unwrap();
        }
        let db = open_full(dir.path(), &k.db, &k.history, true).unwrap();
        for p in pragmas.split(';').filter(|p| !p.trim().is_empty()) {
            let _ = db
                .conn()
                .query_row(p, [], |_| Ok(()))
                .or_else(|_| db.conn().execute_batch(p));
        }
        (dir, db)
    }
    let per = |d: std::time::Duration| d / 100;
    let k = keys();
    let one = tempfile::tempdir().unwrap();
    let mut single = Db::open(&one.path().join(FILE_NAME), &k.db).unwrap();
    single.insert_link(&new_link(1, Some("anna")), 1).unwrap();
    let (s, r) = send_receive(&mut single);
    let (m, h) = one_file(&mut single);
    println!(
        "WAL, one file: a send {:?}, a receive {:?}, a counter alone {:?}, a message alone {:?}",
        per(s),
        per(r),
        per(m),
        per(h)
    );
    for (name, pragmas) in [
        ("rollback journals, two files (as built)", ""),
        (
            "the same, locking_mode EXCLUSIVE",
            "PRAGMA main.locking_mode = EXCLUSIVE; PRAGMA history.locking_mode = EXCLUSIVE",
        ),
        (
            "the same, EXCLUSIVE and cache_size -8000",
            "PRAGMA main.locking_mode = EXCLUSIVE; PRAGMA history.locking_mode = EXCLUSIVE; \
             PRAGMA main.cache_size = -8000; PRAGMA history.cache_size = -8000",
        ),
        (
            "the same, plain fsync (fullfsync off: NOT power-safe, for comparison only)",
            "PRAGMA fullfsync = OFF",
        ),
        (
            "WAL on both files (each file atomic, the pair NOT)",
            "PRAGMA main.journal_mode = WAL; PRAGMA history.journal_mode = WAL",
        ),
    ] {
        let (_dir, mut db) = split_store(pragmas);
        let (s, r) = send_receive(&mut db);
        let (m, h) = one_file(&mut db);
        println!(
            "{name}: a send {:?}, a receive {:?}, a counter alone {:?}, a message alone {:?}",
            per(s),
            per(r),
            per(m),
            per(h)
        );
    }
}
