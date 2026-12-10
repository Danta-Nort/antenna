// SPDX-License-Identifier: AGPL-3.0-only
//! Upgrades to the current schema from the shapes earlier builds left: the phone build with contacts and closeness
//! (its 21, no group tables), a development build of group conversations (its own 21, no contacts or closeness
//! tables), the night build's 25 (no group info page, no notes or reactions) and 29 (notes and reactions, no group info
//! page). Each fixture is that build's `sqlite_master`;
//! after [`Db::open`] the file has exactly the tables, columns and indexes of a new database, keeps its rows, and says
//! the current version.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use super::*;
use crate::crypto;

const CONTACTS_21: &str = include_str!("testdata/schema21-contacts.sql");
const GROUPS_21: &str = include_str!("testdata/schema21-groups.sql");

/// A file in an older build's shape, encrypted with `key` the way [`Db::open`] reads it.
fn old_file(path: &Path, key: &Secret32, schema: &str, rows: &str) {
    let conn = Connection::open(path).unwrap();
    let hex = format!("x'{}'", data_encoding::HEXLOWER.encode(key.as_slice()));
    conn.pragma_update(None, "key", hex.as_str()).unwrap();
    conn.execute_batch(schema).unwrap();
    conn.execute_batch(rows).unwrap();
}

/// Every table's columns and every index, by name.
fn shape(db: &Db) -> (BTreeMap<String, BTreeSet<String>>, BTreeSet<String>) {
    let c = db.conn();
    let mut st = c
        .prepare("SELECT name, type FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
        .unwrap();
    let all: Vec<(String, String)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    let mut tables = BTreeMap::new();
    let mut indexes = BTreeSet::new();
    for (name, kind) in all {
        if kind == "index" {
            indexes.insert(name);
            continue;
        }
        let mut cols = c
            .prepare(&format!("SELECT name FROM pragma_table_info('{name}')"))
            .unwrap();
        let cols: BTreeSet<String> = cols
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        tables.insert(name, cols);
    }
    (tables, indexes)
}

fn version(db: &Db) -> i64 {
    db.conn()
        .query_row(
            "SELECT value FROM meta WHERE key = 'schema_version'",
            [],
            |r| r.get(0),
        )
        .unwrap()
}

fn fresh_shape() -> (BTreeMap<String, BTreeSet<String>>, BTreeSet<String>) {
    let dir = tempfile::tempdir().unwrap();
    let db = Db::open(&dir.path().join(FILE_NAME), &crypto::random_secret()).unwrap();
    assert_eq!(version(&db), SCHEMA_VERSION);
    shape(&db)
}

#[test]
fn the_contacts_build_database_gains_the_group_tables() {
    assert!(!CONTACTS_21.contains("CREATE TABLE groups("));
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE_NAME);
    let key = crypto::random_secret();
    old_file(
        &path,
        &key,
        CONTACTS_21,
        "INSERT INTO invites(id, kind, trust, ek, secret, created_ms, expires_ms)
           VALUES ('i1', 'link', 3, x'01', x'02', 1, 2);
         INSERT INTO meta(key, value) VALUES ('kept', 'yes');",
    );
    let db = Db::open(&path, &key).unwrap();
    assert_eq!(version(&db), SCHEMA_VERSION);
    assert_eq!(shape(&db), fresh_shape());
    let kept: (String, String) = db
        .conn()
        .query_row(
            "SELECT i.kind, m.value FROM invites i, meta m WHERE i.id = 'i1' AND m.key = 'kept'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(kept, ("link".into(), "yes".into()));
    drop(db);
    // A second open changes nothing
    let db = Db::open(&path, &key).unwrap();
    assert_eq!(version(&db), SCHEMA_VERSION);
    assert_eq!(shape(&db), fresh_shape());
}

#[test]
fn the_groups_build_database_gains_the_contacts_and_closeness_tables() {
    assert!(GROUPS_21.contains("CREATE TABLE groups("));
    assert!(!GROUPS_21.contains("CREATE TABLE wakes("));
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE_NAME);
    let key = crypto::random_secret();
    old_file(
        &path,
        &key,
        GROUPS_21,
        "INSERT INTO groups(group_id, name, suite, status, created_ms) VALUES (x'0a', 'Family', 3, 'member', 1);",
    );
    let db = Db::open(&path, &key).unwrap();
    assert_eq!(version(&db), SCHEMA_VERSION);
    assert_eq!(shape(&db), fresh_shape());
    let name: String = db
        .conn()
        .query_row("SELECT name FROM groups WHERE group_id = x'0a'", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(name, "Family");
}

/// The fixtures are what they say: without the merge's tables the two shapes differ from a new file, so the equality
/// above is not trivially true.
#[test]
fn the_fixtures_lack_what_the_upgrade_adds() {
    let fresh = fresh_shape().0;
    for (fixture, missing) in [(CONTACTS_21, "group_out"), (GROUPS_21, "pending_joins")] {
        assert!(fresh.contains_key(missing));
        assert!(!fixture.contains(&format!("CREATE TABLE {missing}(")));
    }
}

/// What the group info page added (schema 30, D-197, D-198), taken out of a new file to give it an earlier build's shape.
const WITHOUT_GROUP_INFO: &str = "DROP TABLE group_admins; DROP TABLE group_join_links;
     ALTER TABLE groups DROP COLUMN muted; ALTER TABLE groups DROP COLUMN blocked;
     ALTER TABLE groups DROP COLUMN creator; ALTER TABLE groups DROP COLUMN read_told;
     ALTER TABLE group_marks DROP COLUMN read_ms; ALTER TABLE invites DROP COLUMN group_id;";

/// A file of an earlier build's `version`, made from a new one with `drop` applied and holding one group, gains back
/// everything (its shape equals a new file's), says the current version, and keeps its group.
fn upgrades_from(version_before: i64, drop: &str, gone: &[&str]) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE_NAME);
    let key = crypto::random_secret();
    {
        let db = Db::open(&path, &key).unwrap();
        db.conn()
            .execute_batch(&format!(
                "{drop}
                 UPDATE meta SET value = {version_before} WHERE key = 'schema_version';
                 INSERT INTO groups(group_id, name, suite, status, created_ms) VALUES (x'0b', 'Family', 3, 'member', 1);"
            ))
            .unwrap();
        let tables = shape(&db).0;
        for t in gone {
            assert!(!tables.contains_key(*t), "{t} still there");
        }
        assert_eq!(version(&db), version_before);
    }
    let db = Db::open(&path, &key).unwrap();
    assert_eq!(version(&db), SCHEMA_VERSION);
    assert_eq!(shape(&db), fresh_shape());
    let name: String = db
        .conn()
        .query_row("SELECT name FROM groups WHERE group_id = x'0b'", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(name, "Family");
}

/// A file of schema 25 (the night build of 2026-12-01: delivery marks; no notes, reactions or group info page) gains
/// all three and says the current version, and keeps its groups.
#[test]
fn a_schema_25_database_gains_the_group_info_page() {
    upgrades_from(
        25,
        &format!(
            "DROP TABLE note_files; DROP TABLE notes; DROP TABLE reactions; {WITHOUT_GROUP_INFO}"
        ),
        &["group_admins", "notes", "reactions"],
    );
}

/// A file of schema 29 (the night build of 2026-12-02: Note to Self and reactions, D-196, D-195; no group info page)
/// gains the group info page's tables and columns (D-197, D-198), says the current version, and keeps its groups.
#[test]
fn a_schema_29_database_gains_the_group_info_page() {
    upgrades_from(
        29,
        WITHOUT_GROUP_INFO,
        &["group_admins", "group_join_links"],
    );
}

/// A file of schema 30 (the night build of 2026-12-02: the group info page) gains `links.features_told` (D-211), says
/// the current version, and keeps its groups.
#[test]
fn a_schema_30_database_gains_the_told_features() {
    upgrades_from(30, "ALTER TABLE links DROP COLUMN features_told;", &[]);
}

/// A file of schema 31 (the night build of 2026-12-03) gains `msg_actions` (D-215), says the current version, and keeps
/// its groups.
#[test]
fn a_schema_31_database_gains_message_actions() {
    upgrades_from(31, "DROP TABLE msg_actions;", &["msg_actions"]);
}

/// A file of schema 32 (the night build of 2026-12-04) gains `note_changes` (D-216), says 33, and keeps its groups.
#[test]
fn a_schema_32_database_gains_note_changes() {
    assert_eq!(SCHEMA_VERSION, 33);
    upgrades_from(32, "DROP TABLE note_changes;", &["note_changes"]);
}
