// SPDX-License-Identifier: AGPL-3.0-only
//! The phone's store in two files (D-164, amended 2026-12-06): an iPhone's Notification Service Extension opens the
//! node's database with a key the keychain gives after the phone's first unlock, so whatever that key opens is what a
//! forensic extraction of an "after first unlock" phone yields. The history is therefore a file of its own,
//! [`HISTORY_FILE`], under a key derived from the root key, which only the owner's unlock and the unlock slot (a
//! keychain key available while the phone is unlocked) give:
//!
//! - **the receive store** (`antenna.db`, its key as before): what receiving and calls need, the links and their keys,
//!   the ratchets, the mailboxes, contacts, groups and their members, pictures, closeness, the outbox (ciphertext
//!   only), and the tables a phone never fills (agents, teams, local models);
//! - **the history** ([`HISTORY_TABLES`]): messages and what hangs on them.
//!
//! One connection holds both (`ATTACH … AS history`), every table lives in one file only, so every query of the store
//! is unchanged. A table's foreign keys to the other file are dropped from its definition (SQLite keeps a foreign key
//! within one file); the deletes their cascades did are explicit. Both files use a rollback journal, not WAL: SQLite
//! commits a transaction over two files atomically only with rollback journals (its multi-file commit through a
//! super-journal), and a ratchet step must never be kept without its message, or a message without its ratchet step.
//!
//! **Receive only** ([`super::Db::open_receive`]): the receive store alone, the history's tables as empty temporary
//! tables in memory, so the extension's rolled-back reading and a call's session run the same code; a transaction
//! that would commit a row of them is refused (the commit hook rolls it back), so nothing that belongs to the history
//! is ever kept where it would be lost.
//!
//! **The split** ([`migrate`]) happens once, at the first open with the root key after the update, where the app hands
//! the core its unlock key. In order: the receive store's journal becomes a rollback journal; a history file left by a
//! split that did not commit is removed; then one transaction over both files copies every history table with its
//! rows, checks the counts, drops the tables from the receive store and marks it split; last, the receive store is
//! copied into a new file that replaces the old one, so the file that held the history goes with its iOS per-file key.
//! A kill at any step leaves a store that opens with all its history.

use std::{
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU8, AtomicU64, Ordering},
    },
};

use antenna_proto::control::code;
use rusqlite::{Connection, OptionalExtension, params};
use zeroize::Zeroizing;

use crate::{
    crypto::Secret32,
    error::{Error, Result},
};

/// The history's file in the data directory.
pub const HISTORY_FILE: &str = "history.db";
/// The `meta` key that says the store is split, and its value.
pub(crate) const LAYOUT_KEY: &str = "layout";
pub(crate) const SPLIT: &str = "split/1";
/// The attached history's schema name.
pub(crate) const SCHEMA: &str = "history";

/// The tables of the history: the messages and what hangs on them (their parents, heads, reactions, edits, notes, the
/// file pieces and records, the requests' texts, the group conversations' messages, events and frames). Everything
/// else is the receive store's.
pub(crate) const HISTORY_TABLES: &[&str] = &[
    "messages",
    "message_parents",
    "heads",
    "peer_media",
    "reactions",
    "msg_actions",
    "notes",
    "note_changes",
    "note_files",
    "sent_files",
    "file_taps",
    "mbx_file_in",
    "mbx_file_out",
    "request_texts",
    "waiting_messages",
    "group_messages",
    "group_events",
    "group_pending",
    "group_in",
    "group_out",
];

/// Whether `table` belongs to the history.
pub(crate) fn is_history(table: &str) -> bool {
    HISTORY_TABLES.contains(&table)
}

/// How an open store is laid out.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// One file (every computer, Android, an iPhone before the split).
    Single,
    /// Two files, both open.
    Split,
    /// Two files, the receive store alone (the phone is locked).
    Receive,
}

/// The statements of a schema text: its `--` comments dropped (a comment may hold a `;`), then split at `;` (no
/// statement of ours has one inside a string).
pub(crate) fn statements(sql: &str) -> Vec<String> {
    let bare: String = sql
        .lines()
        .map(|l| l.find("--").map_or(l, |i| &l[..i]))
        .collect::<Vec<_>>()
        .join("\n");
    bare.split(';')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

/// The table a `CREATE TABLE` or `CREATE INDEX` statement is about, and whether it is an index.
fn subject(stmt: &str) -> Option<(&str, bool)> {
    const TABLE: &str = "CREATE TABLE IF NOT EXISTS ";
    if let Some(rest) = stmt.strip_prefix(TABLE) {
        let end = rest.find(|c: char| c == '(' || c.is_whitespace())?;
        return Some((&rest[..end], false));
    }
    let rest = stmt
        .strip_prefix("CREATE INDEX IF NOT EXISTS ")
        .or_else(|| stmt.strip_prefix("CREATE UNIQUE INDEX IF NOT EXISTS "))?;
    let on = rest.find(" ON ")?;
    let after = &rest[on + 4..];
    let end = after.find(|c: char| c == '(' || c.is_whitespace())?;
    Some((&after[..end], true))
}

/// `stmt` for the schema `schema` (`history` or `temp`): the object's name qualified, and foreign keys to tables of
/// the receive store dropped.
fn qualified(stmt: &str, schema: &str) -> String {
    let s = stmt
        .replacen(
            "CREATE TABLE IF NOT EXISTS ",
            &format!("CREATE TABLE IF NOT EXISTS {schema}."),
            1,
        )
        .replacen(
            "CREATE INDEX IF NOT EXISTS ",
            &format!("CREATE INDEX IF NOT EXISTS {schema}."),
            1,
        )
        .replacen(
            "CREATE UNIQUE INDEX IF NOT EXISTS ",
            &format!("CREATE UNIQUE INDEX IF NOT EXISTS {schema}."),
            1,
        );
    strip_foreign_keys(&s)
}

/// Drops every ` REFERENCES t(c)` clause (with its `ON DELETE …`) whose table is not the history's.
fn strip_foreign_keys(s: &str) -> String {
    const REF: &str = " REFERENCES ";
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find(REF) {
        let after = &rest[i + REF.len()..];
        let name_end = after.find('(').unwrap_or(after.len());
        let table = after[..name_end].trim();
        let close = after.find(')').map_or(after.len(), |c| c + 1);
        if is_history(table) {
            out.push_str(&rest[..i + REF.len() + close]);
            rest = &after[close..];
            continue;
        }
        out.push_str(&rest[..i]);
        let mut tail = &after[close..];
        for clause in [
            " ON DELETE CASCADE",
            " ON DELETE SET NULL",
            " ON DELETE RESTRICT",
        ] {
            if let Some(t) = tail.strip_prefix(clause) {
                tail = t;
            }
        }
        rest = tail;
    }
    out.push_str(rest);
    out
}

/// Runs a schema text in `mode`: the history's statements go to the attached history (`Split`), to temporary tables
/// (`Receive`), or stay as they are (`Single`).
pub(crate) fn apply(conn: &Connection, sql: &str, mode: Mode) -> Result<()> {
    if mode == Mode::Single {
        conn.execute_batch(sql)?;
        return Ok(());
    }
    for stmt in statements(sql) {
        match subject(&stmt) {
            Some((table, _)) if is_history(table) => {
                let schema = if mode == Mode::Split { SCHEMA } else { "temp" };
                conn.execute_batch(&qualified(&stmt, schema))?;
            }
            _ => conn.execute_batch(&stmt)?,
        }
    }
    Ok(())
}

/// Whether the store at `conn` is split (its `meta` says so).
pub(crate) fn is_split(conn: &Connection) -> Result<bool> {
    let has_meta = conn
        .query_row(
            "SELECT 1 FROM main.sqlite_master WHERE type = 'table' AND name = 'meta'",
            [],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !has_meta {
        return Ok(false);
    }
    let v: Option<String> = conn
        .query_row(
            "SELECT value FROM main.meta WHERE key = ?1",
            params![LAYOUT_KEY],
            |r| r.get(0),
        )
        .optional()?;
    Ok(v.as_deref() == Some(SPLIT))
}

/// The history's tables that exist in `schema`.
fn tables_in(conn: &Connection, schema: &str) -> Result<Vec<String>> {
    let mut st = conn.prepare(&format!(
        "SELECT name FROM {schema}.sqlite_master WHERE type = 'table'"
    ))?;
    let all: Vec<String> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    Ok(all.into_iter().filter(|t| is_history(t)).collect())
}

/// A table's columns in `schema`, and its `INTEGER PRIMARY KEY` column when the table numbers its rows itself.
fn columns(conn: &Connection, schema: &str, table: &str) -> Result<(Vec<String>, Option<String>)> {
    let mut st = conn.prepare(&format!("PRAGMA {schema}.table_info({table})"))?;
    let cols: Vec<(String, String, i64)> = st
        .query_map([], |r| Ok((r.get(1)?, r.get(2)?, r.get(5)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let pks: Vec<&(String, String, i64)> = cols.iter().filter(|c| c.2 > 0).collect();
    let rowid = match pks.as_slice() {
        [(name, ty, _)] if ty.eq_ignore_ascii_case("INTEGER") => Some(name.clone()),
        _ => None,
    };
    Ok((cols.into_iter().map(|c| c.0).collect(), rowid))
}

fn count(conn: &Connection, schema: &str, table: &str) -> Result<i64> {
    Ok(
        conn.query_row(&format!("SELECT count(*) FROM {schema}.{table}"), [], |r| {
            r.get(0)
        })?,
    )
}

/// Moves the rows of the history's tables that are in the receive store into the history, then drops those tables
/// from the receive store. `verbatim` (the first split, the history empty): every column as it is, row for row, the
/// counts checked. Otherwise (a build from before the split ran on this store after it and made the tables again):
/// a row the history already has (same key) is kept once, rows that number themselves get new numbers after the
/// history's, and the heads of the links are rebuilt. Inside the caller's transaction.
fn move_rows(conn: &Connection, verbatim: bool) -> Result<()> {
    let mut links_touched = false;
    for table in tables_in(conn, "main")? {
        let (main_cols, rowid) = columns(conn, "main", &table)?;
        let (hist_cols, _) = columns(conn, SCHEMA, &table)?;
        let cols: Vec<&String> = main_cols
            .iter()
            .filter(|c| hist_cols.contains(c) && (verbatim || Some(*c) != rowid.as_ref()))
            .collect();
        let list = cols
            .iter()
            .map(|c| format!("\"{c}\""))
            .collect::<Vec<_>>()
            .join(", ");
        let before = count(conn, SCHEMA, &table)?;
        let n = count(conn, "main", &table)?;
        let verb = if verbatim {
            "INSERT"
        } else {
            "INSERT OR IGNORE"
        };
        conn.execute(
            &format!(
                "{verb} INTO {SCHEMA}.{table}({list}) SELECT {list} FROM main.{table} ORDER BY rowid"
            ),
            [],
        )?;
        if verbatim && count(conn, SCHEMA, &table)? != before + n {
            return Err(Error::internal(format!(
                "split: {table} did not copy whole"
            )));
        }
        if n > 0 && (table == "messages" || table == "message_parents") {
            links_touched = true;
        }
        conn.execute_batch(&format!("DROP TABLE main.{table}"))?;
    }
    if links_touched && !verbatim {
        let links: Vec<Vec<u8>> = conn
            .prepare("SELECT DISTINCT link_id FROM history.messages")?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        for l in links {
            if let Ok(id) = <[u8; 32]>::try_from(l.as_slice()) {
                super::Db::rebuild_heads(conn, &antenna_proto::LinkId(id))?;
            }
        }
    }
    Ok(())
}

/// The key as SQLCipher reads it (`x'…'`).
pub(crate) fn key_literal(key: &Secret32) -> Zeroizing<String> {
    Zeroizing::new(format!(
        "x'{}'",
        data_encoding::HEXLOWER.encode(key.as_slice())
    ))
}

/// Attaches the history at `dir` with `key` (made when there is none), its pragmas as the receive store's.
pub(crate) fn attach(conn: &Connection, dir: &Path, key: &Secret32, create: bool) -> Result<()> {
    let path = dir.join(HISTORY_FILE);
    if !create && !path.exists() {
        // Could not verify = refuse: a split store without its history is never opened as if it had none
        return Err(Error::internal("the history file is missing"));
    }
    conn.execute(
        &format!("ATTACH DATABASE ?1 AS {SCHEMA} KEY ?2"),
        params![path.to_string_lossy(), key_literal(key).as_str()],
    )?;
    conn.query_row(
        &format!("SELECT count(*) FROM {SCHEMA}.sqlite_master"),
        [],
        |r| r.get::<_, i64>(0),
    )
    .map_err(|_| Error::internal("history key mismatch or the history is corrupt"))?;
    conn.execute_batch(&format!(
        "PRAGMA {SCHEMA}.secure_delete = ON; PRAGMA {SCHEMA}.journal_mode = DELETE; \
         PRAGMA {SCHEMA}.synchronous = FULL;"
    ))?;
    let _ = crate::owner_only::owner_only_file(&path);
    Ok(())
}

/// A split store opened with the root key whose receive store still has history tables (a build from before the
/// split ran on it): their rows go into the history.
pub(crate) fn merge_leftovers(conn: &mut Connection, dir: &Path) -> Result<()> {
    if tables_in(conn, "main")?.is_empty() {
        return Ok(());
    }
    let tx = conn.transaction()?;
    move_rows(&tx, false)?;
    tx.commit()?;
    remove_quietly(&dir.join(COPIED_MARK));
    tracing::info!("store: what an older build wrote went into the history");
    Ok(())
}

/// The commits of every split store in this process, by what they wrote: both files, the receive store alone, the
/// history alone. A measurement (how many `fsync`s a message costs), read by [`commit_counts`]; each commit is also
/// logged at `trace` level.
static COMMITS: [AtomicU64; 3] = [AtomicU64::new(0), AtomicU64::new(0), AtomicU64::new(0)];

/// [`COMMITS`]: (both files, the receive store alone, the history alone).
pub fn commit_counts() -> (u64, u64, u64) {
    (
        COMMITS[0].load(Ordering::Relaxed),
        COMMITS[1].load(Ordering::Relaxed),
        COMMITS[2].load(Ordering::Relaxed),
    )
}

const TOUCHED_MAIN: u8 = 1;
const TOUCHED_HISTORY: u8 = 2;
const TOUCHED_TEMP_HISTORY: u8 = 4;

/// A split store's hooks. The update hook notes which file a transaction wrote; the commit hook counts the commit
/// ([`commit_counts`]) and, without the history (`receive_only`), turns a commit that wrote one of the history's
/// temporary tables into a rollback, so nothing of the history is ever kept where it would be lost; the rollback hook
/// forgets the notes.
pub(crate) fn hooks(conn: &Connection, receive_only: bool) -> Result<()> {
    let touched = Arc::new(AtomicU8::new(0));
    // The tables a transaction wrote, for the trace line (which flow made the commit)
    let tables = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let t = touched.clone();
    let names = tables.clone();
    conn.update_hook(Some(
        move |_: rusqlite::hooks::Action, db: &str, table: &str, _: i64| {
            let bit = match db {
                "main" => TOUCHED_MAIN,
                SCHEMA => TOUCHED_HISTORY,
                "temp" if is_history(table) => TOUCHED_TEMP_HISTORY,
                _ => 0,
            };
            t.fetch_or(bit, Ordering::SeqCst);
            if tracing::enabled!(tracing::Level::TRACE) {
                let mut n = names
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if !n.iter().any(|x| x == table) {
                    n.push(table.to_string());
                }
            }
        },
    ))?;
    let t = touched.clone();
    let names = tables.clone();
    conn.commit_hook(Some(move || {
        let written = std::mem::take(
            &mut *names
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        let w = t.swap(0, Ordering::SeqCst);
        if receive_only && w & TOUCHED_TEMP_HISTORY != 0 {
            tracing::warn!("store: a commit of the history while the phone is locked was refused");
            return true;
        }
        let (i, what) = match (w & TOUCHED_MAIN != 0, w & TOUCHED_HISTORY != 0) {
            (true, true) => (0, "both files"),
            (true, false) => (1, "the receive store"),
            (false, true) => (2, "the history"),
            (false, false) => return false,
        };
        COMMITS[i].fetch_add(1, Ordering::Relaxed);
        tracing::trace!("store commit: {what} ({})", written.join(", "));
        false
    }))?;
    conn.rollback_hook(Some(move || {
        touched.store(0, Ordering::SeqCst);
        tables
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
    }))?;
    Ok(())
}

/// Where a split stops early, as a kill there would (tests only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stop {
    /// The receive store's journal changed, nothing else.
    AfterJournal,
    /// The history file made and its tables created, no row moved.
    AfterHistoryMade,
    /// Committed, the receive store not yet copied into a new file.
    AfterCommit,
    /// The new receive store written, not yet in place.
    AfterCopy,
}

/// Splits the single store at `dir` (`antenna.db` under `key`) into the receive store and the history under
/// `history_key` (see the module). Nothing happens to a store that is split already.
pub fn migrate(dir: &Path, key: &Secret32, history_key: &Secret32) -> Result<()> {
    migrate_until(dir, key, history_key, None)
}

/// [`migrate`] that stops at `stop` (tests only: a kill there).
pub fn migrate_until(
    dir: &Path,
    key: &Secret32,
    history_key: &Secret32,
    stop: Option<Stop>,
) -> Result<()> {
    let path = dir.join(super::FILE_NAME);
    let fresh = fresh_path(dir);
    // A copy from an earlier try that never took its place
    remove_quietly(&fresh);
    let split = {
        let c = super::Db::connect(&path, key)?;
        is_split(&c)?
    };
    if !split {
        // The single store's schema brought up to date first, so both files get the same columns
        drop(super::Db::open(&path, key)?);
    }
    let mut conn = super::Db::connect(&path, key)?;
    if !split {
        // The receive store's journal first: a transaction over two files is atomic only with rollback journals
        conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
        conn.query_row("PRAGMA journal_mode = DELETE", [], |_| Ok(()))?;
        if stop == Some(Stop::AfterJournal) {
            return Ok(());
        }
        // The store is not split, so a history file here is what a split that did not commit left: its rows are
        // still in the receive store (its own journal, if any, was rolled back when the receive store opened above)
        for leftover in [
            dir.join(HISTORY_FILE),
            dir.join(format!("{HISTORY_FILE}-journal")),
        ] {
            remove_quietly(&leftover);
        }
        attach(&conn, dir, history_key, true)?;
        // The tables, their columns as the receive store has them now, then the indexes of those columns: one
        // transaction, one commit (each statement on its own would wait for its own `fsync`)
        let made = conn.transaction()?;
        let all = super::Db::schemas();
        let (tables, indexes) = all.split_at(all.len() - 1);
        let history_part = |sql: &str| -> Result<()> {
            for stmt in statements(sql) {
                if let Some((table, _)) = subject(&stmt)
                    && is_history(table)
                {
                    made.execute_batch(&qualified(&stmt, SCHEMA))?;
                }
            }
            Ok(())
        };
        for sql in tables {
            history_part(sql)?;
        }
        super::Db::upgrade_columns(&made, Some(SCHEMA))?;
        for sql in indexes {
            history_part(sql)?;
        }
        made.commit()?;
        if stop == Some(Stop::AfterHistoryMade) {
            return Ok(());
        }
        let tx = conn.transaction()?;
        move_rows(&tx, true)?;
        tx.execute(
            "INSERT INTO meta(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![LAYOUT_KEY, SPLIT],
        )?;
        tx.commit()?;
        tracing::info!("store: the history is a file of its own now");
        if stop == Some(Stop::AfterCommit) {
            return Ok(());
        }
    } else {
        conn.query_row("PRAGMA journal_mode = DELETE", [], |_| Ok(()))?;
        attach(&conn, dir, history_key, false)?;
        merge_leftovers(&mut conn, dir)?;
    }
    conn.execute_batch(&format!("DETACH DATABASE {SCHEMA}"))?;
    // The receive store into a new file that replaces the old one: the pages that held the history go with the old
    // file (on an iPhone, with its per-file key), whatever the file system kept of them
    if !dir.join(COPIED_MARK).exists() {
        conn.execute(
            "ATTACH DATABASE ?1 AS fresh KEY ?2",
            params![fresh.to_string_lossy(), key_literal(key).as_str()],
        )?;
        conn.query_row("SELECT sqlcipher_export('fresh')", [], |_| Ok(()))?;
        conn.execute_batch("DETACH DATABASE fresh")?;
        drop(conn);
        verify_copy(&path, &fresh, key)?;
        if stop == Some(Stop::AfterCopy) {
            return Ok(());
        }
        replace(&fresh, &path)?;
        mark_fresh(dir)?;
    }
    Ok(())
}

/// Opens the node's store with the root key's two keys (the receive store's `key`, the history's `history_key`): a
/// split store with its history, finishing a split a kill interrupted; a single store split first when `may_split`
/// (an iPhone whose app handed the core its unlock key), as it is otherwise.
pub fn open_full(
    dir: &Path,
    key: &Secret32,
    history_key: &Secret32,
    may_split: bool,
) -> Result<super::Db> {
    let path = dir.join(super::FILE_NAME);
    let split = {
        let c = super::Db::connect(&path, key)?;
        is_split(&c)?
    };
    if split {
        if !dir.join(COPIED_MARK).exists() {
            migrate(dir, key, history_key)?;
        }
        return super::Db::open_split(dir, key, history_key);
    }
    if may_split {
        migrate(dir, key, history_key)?;
        return super::Db::open_split(dir, key, history_key);
    }
    super::Db::open(&path, key)
}

/// Whether the store at `dir` is split, read with the receive store's `key`.
pub fn is_split_at(dir: &Path, key: &Secret32) -> Result<bool> {
    let c = super::Db::connect(&dir.join(super::FILE_NAME), key)?;
    is_split(&c)
}

/// The new receive store's path while it is written.
fn fresh_path(dir: &Path) -> PathBuf {
    dir.join(format!("{}.new", super::FILE_NAME))
}

/// An empty file that says the receive store was copied into a new file after the split: its presence is the fact.
/// Removed again when an older build's rows were moved into the history, so the copy runs once more.
pub(crate) const COPIED_MARK: &str = "history.split";

fn mark_fresh(dir: &Path) -> Result<()> {
    std::fs::write(dir.join(COPIED_MARK), b"")?;
    sync_dir(dir);
    Ok(())
}

/// The copy opens with the key and has the same tables with the same number of rows.
fn verify_copy(old: &Path, new: &Path, key: &Secret32) -> Result<()> {
    let a = super::Db::connect(old, key)?;
    let b = super::Db::connect(new, key)?;
    let mut st = a.prepare("SELECT name FROM main.sqlite_master WHERE type = 'table'")?;
    let tables: Vec<String> = st
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for t in tables {
        if count(&a, "main", &t)? != count(&b, "main", &t)? {
            return Err(Error::internal(format!("split: the copy of {t} differs")));
        }
    }
    let ok: String = b.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    if ok != "ok" {
        return Err(Error::internal("split: the copy is not whole"));
    }
    Ok(())
}

/// `from` takes the place of `to` (a rename on the same volume, the folder synced).
fn replace(from: &Path, to: &Path) -> Result<()> {
    for side in ["-journal", "-wal", "-shm"] {
        remove_quietly(&PathBuf::from(format!("{}{side}", to.display())));
    }
    std::fs::rename(from, to)?;
    if let Some(d) = to.parent() {
        sync_dir(d);
    }
    let _ = crate::owner_only::owner_only_file(to);
    Ok(())
}

fn sync_dir(d: &Path) {
    #[cfg(unix)]
    if let Ok(f) = std::fs::File::open(d) {
        let _ = f.sync_all();
    }
    #[cfg(not(unix))]
    let _ = d;
}

fn remove_quietly(p: &Path) {
    if let Err(e) = std::fs::remove_file(p)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        tracing::warn!("store: cannot remove {}: {e}", p.display());
    }
}

/// The error a store gives when it is split and opened without the history's key.
pub(crate) fn needs_history_key() -> Error {
    Error::new(
        code::LOCKED,
        "the history is a file of its own: it opens only with its key",
    )
}

#[cfg(test)]
#[path = "split_tests.rs"]
mod tests;
