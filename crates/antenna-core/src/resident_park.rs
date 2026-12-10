// SPDX-License-Identifier: AGPL-3.0-only
//! Resident transcripts at rest (PG-24, D-121): while a resident agent (D-93) sleeps, its session's files are not on
//! disk in plain text. The agent CLI keeps its transcript and the agent its notes in the session's HOME and working
//! folder (`<data>/wake/resident/<link>/home`, `work`); both hold what the contact wrote. When the process ends (the
//! idle stop, a crash, `antenna lock`, the daemon stopping) the daemon **parks** them: it reads every file into one
//! record of the node's database, which SQLCipher encrypts like the rest of the history, and deletes the files. The
//! next start **unparks** them before the agent CLI resumes the session. No new cryptography: the database's own.
//!
//! - Symbolic links are kept as links and never followed, so an agent cannot make the daemon read a file outside its
//!   folders into the record; files with more than one hard link are left out for the same reason. Both ways the
//!   daemon goes relative to descriptors of the session's folders, one name at a time with `O_NOFOLLOW`, so a link
//!   the agent left (or a leftover process of it puts) on the way is never followed either (D-71 as amended
//!   2026-12-07, [`crate::agent_dir`]).
//! - A session over [`MAX_PARK_BYTES`] is not parked: the files stay where they are and the owner is told (the
//!   `resident` event and the log), rather than the daemon holding it all in memory.
//! - A daemon that died with a process running leaves the files in plain text; the next unlock parks them
//!   ([`Session::resident_park_leftovers`]).

use std::path::{Path, PathBuf};
use std::sync::PoisonError;

use antenna_proto::LinkId;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};
use crate::node::Session;

/// The largest session the daemon parks, in bytes of file content.
pub(crate) const MAX_PARK_BYTES: u64 = 64 * 1024 * 1024;

/// The folders of a session that are parked; `tmp` and `conf` are only removed.
const PARKED: [&str; 2] = ["home", "work"];

/// How deep a session's folders may nest to be parked; deeper, the session is not parked and the owner is told.
#[cfg_attr(windows, allow(dead_code, reason = "the unix park uses it"))]
const MAX_DEPTH: usize = 128;

/// The record's format.
const PARK_VERSION: u8 = 1;

#[derive(Serialize, Deserialize)]
struct ParkRecord {
    v: u8,
    entries: Vec<Entry>,
}

/// One directory, file or symbolic link, by its path under the session's folder (`home/…`, `work/…`).
#[derive(Serialize, Deserialize)]
struct Entry {
    path: String,
    kind: Kind,
    mode: u32,
    #[serde(with = "serde_bytes", default)]
    data: Vec<u8>,
}

#[derive(Serialize, Deserialize, PartialEq, Eq, Debug)]
enum Kind {
    Dir,
    File,
    /// The link's target, as it was written (never resolved).
    Link(String),
}

/// What parking did.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Parked {
    /// Nothing on disk to park.
    Nothing,
    /// Parked: files and bytes.
    Done(u64, u64),
    /// Too large to park: the files stay on disk.
    TooLarge(u64),
}

/// The stored path back under `base`, refusing anything that would leave it.
#[cfg_attr(
    windows,
    allow(
        dead_code,
        reason = "the unix unpark uses it; the path rules are tested on every OS"
    )
)]
fn path_in(base: &Path, rel: &str) -> Option<PathBuf> {
    let mut out = base.to_path_buf();
    let mut any = false;
    for part in rel.split('/') {
        if part.is_empty() || part == "." || part == ".." || part.contains('\0') {
            return None;
        }
        out.push(part);
        any = true;
    }
    let top = rel.split('/').next()?;
    (any && PARKED.contains(&top)).then_some(out)
}

/// The session folder `top` (`home`, `work`) of `base` and every entry under it, depth first: `false` when there is no
/// such folder.
#[cfg(unix)]
fn walk_top(base: &Path, top: &str, out: &mut Vec<Entry>, bytes: &mut u64) -> Result<bool> {
    use rustix::fs::{Mode, OFlags};
    use std::os::fd::AsFd;
    let flags = OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY | OFlags::CLOEXEC;
    let Ok(fd) = rustix::fs::open(base.join(top), flags, Mode::empty()) else {
        return Ok(false);
    };
    out.push(Entry {
        path: top.to_string(),
        kind: Kind::Dir,
        mode: 0o700,
        data: Vec::new(),
    });
    walk(fd.as_fd(), top, 1, out, bytes)?;
    Ok(true)
}

/// Every entry of the folder open at `dir` (stored as `rel/…`), depth first, relative to the descriptor and without
/// following symbolic links.
#[cfg(unix)]
fn walk(
    dir: std::os::fd::BorrowedFd<'_>,
    rel: &str,
    depth: usize,
    out: &mut Vec<Entry>,
    bytes: &mut u64,
) -> Result<()> {
    use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags};
    use std::io::Read;
    use std::os::fd::AsFd;
    let io = std::io::Error::from;
    if depth > MAX_DEPTH {
        return Err(Error::internal(format!(
            "{rel}: folders nested deeper than {MAX_DEPTH}"
        )));
    }
    let mut names = Vec::new();
    for e in Dir::read_from(dir).map_err(io)? {
        let name = e.map_err(io)?.file_name().to_owned();
        if !matches!(name.to_bytes(), b"." | b"..") {
            names.push(name);
        }
    }
    names.sort();
    for name in names {
        let Ok(s) = name.to_str() else {
            continue;
        };
        let path = format!("{rel}/{s}");
        let st = rustix::fs::statat(dir, name.as_c_str(), AtFlags::SYMLINK_NOFOLLOW).map_err(io)?;
        #[allow(
            clippy::useless_conversion,
            reason = "`st_mode` is a `u32` on Linux and a `u16` on macOS"
        )]
        let mode = u32::from(st.st_mode) & 0o777;
        match FileType::from_raw_mode(st.st_mode) {
            FileType::Symlink => {
                let target =
                    rustix::fs::readlinkat(dir, name.as_c_str(), Vec::new()).map_err(io)?;
                if let Ok(t) = target.into_string() {
                    out.push(Entry {
                        path,
                        kind: Kind::Link(t),
                        mode,
                        data: Vec::new(),
                    });
                }
            }
            FileType::Directory => {
                let flags = OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY | OFlags::CLOEXEC;
                let sub =
                    rustix::fs::openat(dir, name.as_c_str(), flags, Mode::empty()).map_err(io)?;
                out.push(Entry {
                    path: path.clone(),
                    kind: Kind::Dir,
                    mode,
                    data: Vec::new(),
                });
                walk(sub.as_fd(), &path, depth + 1, out, bytes)?;
            }
            FileType::RegularFile if st.st_nlink == 1 => {
                *bytes = bytes.saturating_add(u64::try_from(st.st_size).unwrap_or(0));
                if *bytes > MAX_PARK_BYTES {
                    return Ok(());
                }
                let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
                let fd =
                    rustix::fs::openat(dir, name.as_c_str(), flags, Mode::empty()).map_err(io)?;
                // What is read is what was checked: the same regular file, still with one link
                let now = rustix::fs::fstat(&fd).map_err(io)?;
                if FileType::from_raw_mode(now.st_mode) != FileType::RegularFile
                    || now.st_nlink != 1
                    || now.st_ino != st.st_ino
                    || now.st_dev != st.st_dev
                {
                    continue;
                }
                let mut data = Vec::new();
                std::fs::File::from(fd)
                    .take(MAX_PARK_BYTES.saturating_add(1))
                    .read_to_end(&mut data)?;
                out.push(Entry {
                    path,
                    kind: Kind::File,
                    mode,
                    data,
                });
            }
            // Sockets, pipes, devices and hard-linked files are not kept
            _ => {}
        }
    }
    Ok(())
}

/// Windows: resident agents need the agent sandbox there (D-134, WP-20, phase W3), so no session has files to park;
/// refused.
#[cfg(windows)]
fn walk_top(base: &Path, top: &str, _out: &mut Vec<Entry>, _bytes: &mut u64) -> Result<bool> {
    if !std::fs::symlink_metadata(base.join(top)).is_ok_and(|m| m.is_dir()) {
        return Ok(false);
    }
    Err(not_on_windows())
}

/// Put the parked entries back under `base` (the session's folder), relative to its descriptor: whatever a crash left
/// at a name (a link, a file where a folder goes) is removed, never followed.
#[cfg(unix)]
fn restore(base: &Path, entries: &[Entry]) -> Result<()> {
    let root = crate::agent_dir::AgentDir::open(base)?;
    for e in entries {
        if path_in(base, &e.path).is_none() {
            return Err(Error::internal(
                "parked session: a path outside its folders",
            ));
        }
        let rel = Path::new(&e.path);
        match &e.kind {
            Kind::Dir => root.dir(rel)?.set_mode(e.mode | 0o700)?,
            Kind::File => {
                root.write(rel, &e.data, e.mode)?;
            }
            Kind::Link(target) => root.symlink(rel, Path::new(target))?,
        }
    }
    Ok(())
}

#[cfg(windows)]
fn not_on_windows() -> Error {
    Error::new(
        antenna_proto::control::code::NOT_IMPLEMENTED,
        "resident agents are not available on Windows yet",
    )
}

impl Session {
    /// Park link `link`'s resident session: its files into the database, then off the disk. Call only while no
    /// process of the session runs.
    pub(crate) fn resident_park(&self, link: &LinkId) -> Result<Parked> {
        let dir = self.resident_dir(link);
        let mut entries = Vec::new();
        let mut bytes = 0u64;
        for top in PARKED {
            walk_top(&dir, top, &mut entries, &mut bytes)?;
        }
        if bytes > MAX_PARK_BYTES {
            return Ok(Parked::TooLarge(bytes));
        }
        let files = entries.iter().filter(|e| e.kind == Kind::File).count() as u64;
        if entries.iter().all(|e| e.kind == Kind::Dir) {
            // Empty folders: nothing worth a record; the folders go
            self.resident_remove_files(link);
            return Ok(Parked::Nothing);
        }
        let blob = antenna_proto::to_cbor(&ParkRecord {
            v: PARK_VERSION,
            entries,
        })?;
        {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn().execute(
                "INSERT INTO resident_park(link_id, data, files, bytes, parked_ms) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(link_id) DO UPDATE SET data = excluded.data, files = excluded.files,
                 bytes = excluded.bytes, parked_ms = excluded.parked_ms",
                params![
                    &link.0[..],
                    blob,
                    files as i64,
                    bytes as i64,
                    crate::now_ms() as i64
                ],
            )?;
        }
        // Only after the record is committed
        self.resident_remove_files(link);
        Ok(Parked::Done(files, bytes))
    }

    /// Restore a parked session before its process starts; the record goes once the files are back.
    #[cfg(unix)]
    pub(crate) fn resident_unpark(&self, link: &LinkId) -> Result<()> {
        let blob: Option<Vec<u8>> = {
            let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
            db.conn()
                .query_row(
                    "SELECT data FROM resident_park WHERE link_id = ?1",
                    params![&link.0[..]],
                    |r| r.get(0),
                )
                .optional()?
        };
        let Some(blob) = blob else {
            return Ok(());
        };
        let parked: ParkRecord = antenna_proto::from_cbor(&blob)?;
        if parked.v != PARK_VERSION {
            return Err(Error::internal("parked session: unknown format"));
        }
        restore(&self.resident_dir(link), &parked.entries)?;
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.conn().execute(
            "DELETE FROM resident_park WHERE link_id = ?1",
            params![&link.0[..]],
        )?;
        Ok(())
    }

    /// Windows: refused (no resident session runs there yet, WP-20); a record parked elsewhere stays in the database.
    #[cfg(windows)]
    pub(crate) fn resident_unpark(&self, _link: &LinkId) -> Result<()> {
        Err(not_on_windows())
    }

    /// The session's record goes with the session (a reset, wake off).
    pub(crate) fn resident_park_forget(&self, link: &LinkId) {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = db.conn().execute(
            "DELETE FROM resident_park WHERE link_id = ?1",
            params![&link.0[..]],
        );
    }

    /// Whether link `link` has a parked session (for tests and the session view).
    pub(crate) fn resident_parked(&self, link: &LinkId) -> bool {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        db.conn()
            .query_row(
                "SELECT 1 FROM resident_park WHERE link_id = ?1",
                params![&link.0[..]],
                |_| Ok(()),
            )
            .optional()
            .ok()
            .flatten()
            .is_some()
    }

    fn resident_remove_files(&self, link: &LinkId) {
        let dir = self.resident_dir(link);
        for top in PARKED.iter().chain(["tmp", "conf"].iter()) {
            let _ = std::fs::remove_dir_all(dir.join(top));
        }
    }

    /// After an unlock: sessions a dead daemon left on disk are parked now (no resident process runs yet).
    pub(crate) fn resident_park_leftovers(&self) {
        let base = self.cfg.data_dir.join("wake").join("resident");
        let Ok(dirs) = std::fs::read_dir(&base) else {
            return;
        };
        let links = self
            .db
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .links()
            .unwrap_or_default();
        for d in dirs.flatten() {
            let name = d.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            let Some(row) = links.iter().find(|r| r.link_id.to_hex().starts_with(name)) else {
                continue;
            };
            if !PARKED.iter().any(|t| d.path().join(t).exists()) {
                continue;
            }
            match self.resident_park(&row.link_id) {
                Ok(Parked::TooLarge(b)) => tracing::warn!(
                    "resident session of {}: {b} bytes, over the limit to keep it encrypted; its files stay on disk",
                    &row.link_id.to_hex()[..8]
                ),
                Ok(_) => {}
                Err(e) => tracing::warn!(
                    "resident session of {}: cannot park it: {}",
                    &row.link_id.to_hex()[..8],
                    e.message
                ),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stored_paths_stay_inside_the_session_folders() {
        let base = Path::new("/data/wake/resident/abcd");
        assert_eq!(
            path_in(base, "home/.claude/projects/x.jsonl"),
            Some(base.join("home/.claude/projects/x.jsonl"))
        );
        assert_eq!(
            path_in(base, "work/notes.md"),
            Some(base.join("work/notes.md"))
        );
        for bad in [
            "",
            "home/../../keystore.cbor",
            "/etc/passwd",
            "tmp/x",
            "home//x",
            "home/./x",
            "proxy.sock",
        ] {
            assert_eq!(path_in(base, bad), None, "{bad}");
        }
    }

    // Unix symlinks and link counts; Windows has no resident sessions yet (WP-20).
    #[cfg(unix)]
    #[test]
    fn walking_keeps_links_as_links_and_skips_hard_links() {
        let t = tempfile::tempdir().unwrap();
        let base = t.path();
        let home = base.join("home");
        std::fs::create_dir_all(home.join("sub")).unwrap();
        std::fs::write(home.join("sub/t.jsonl"), b"transcript").unwrap();
        let secret = base.join("secret");
        std::fs::write(&secret, b"KEYSTORE").unwrap();
        std::os::unix::fs::symlink(&secret, home.join("ln")).unwrap();
        std::fs::hard_link(&secret, home.join("hard")).unwrap();
        let mut out = Vec::new();
        let mut bytes = 0;
        assert!(walk_top(base, "home", &mut out, &mut bytes).unwrap());
        assert!(!walk_top(base, "work", &mut out, &mut bytes).unwrap());
        let paths: Vec<&str> = out.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(paths, ["home", "home/ln", "home/sub", "home/sub/t.jsonl"]);
        assert_eq!(
            out[1].kind,
            Kind::Link(secret.to_str().unwrap().to_string())
        );
        assert!(
            out.iter().all(|e| e.data != b"KEYSTORE"),
            "a link is never followed"
        );
        assert_eq!(bytes, 10);
        // A linked session folder itself is not walked either.
        let linked = base.join("linked");
        std::fs::create_dir_all(&linked).unwrap();
        std::os::unix::fs::symlink(base.join("home"), linked.join("work")).unwrap();
        let mut out = Vec::new();
        assert!(!walk_top(&linked, "work", &mut out, &mut bytes).unwrap());
        assert!(out.is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn folders_nested_too_deep_are_not_parked() {
        let t = tempfile::tempdir().unwrap();
        let base = t.path();
        let mut d = base.join("home");
        for _ in 0..=MAX_DEPTH {
            d.push("d");
        }
        std::fs::create_dir_all(&d).unwrap();
        let (mut out, mut bytes) = (Vec::new(), 0);
        assert!(walk_top(base, "home", &mut out, &mut bytes).is_err());
    }

    /// D-71 as amended 2026-12-07: a crash may leave the session's files on disk next to its record, links the agent
    /// planted among them. Restoring the record never goes through them: a linked folder becomes a real one again and
    /// the files land inside the session's folder, nothing outside changes.
    #[cfg(unix)]
    #[test]
    fn restoring_never_follows_links_left_in_the_session() {
        let t = tempfile::tempdir().unwrap();
        let base = t.path().join("session");
        let outside = t.path().join("owner-claude");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join(".credentials.json"), "LOGIN").unwrap();
        std::fs::create_dir_all(base.join("home")).unwrap();
        std::os::unix::fs::symlink(&outside, base.join("home/.claude")).unwrap();
        std::os::unix::fs::symlink(outside.join("victim"), base.join("home/notes.md")).unwrap();
        let entry = |path: &str, kind: Kind, data: &[u8]| Entry {
            path: path.into(),
            kind,
            mode: 0o600,
            data: data.to_vec(),
        };
        let entries = [
            entry("home", Kind::Dir, b""),
            entry("home/.claude", Kind::Dir, b""),
            entry("home/.claude/.credentials.json", Kind::File, b"parked"),
            entry("home/notes.md", Kind::File, b"notes"),
            entry("home/ln", Kind::Link("/anywhere".into()), b""),
        ];
        restore(&base, &entries).unwrap();
        assert_eq!(
            std::fs::read_to_string(outside.join(".credentials.json")).unwrap(),
            "LOGIN"
        );
        assert!(!outside.join("victim").exists());
        assert!(
            std::fs::symlink_metadata(base.join("home/.claude"))
                .unwrap()
                .is_dir()
        );
        assert_eq!(
            std::fs::read_to_string(base.join("home/.claude/.credentials.json")).unwrap(),
            "parked"
        );
        assert_eq!(
            std::fs::read_to_string(base.join("home/notes.md")).unwrap(),
            "notes"
        );
        assert_eq!(
            std::fs::read_link(base.join("home/ln")).unwrap(),
            Path::new("/anywhere")
        );
        let bad = [entry("tmp/x", Kind::File, b"x")];
        assert!(restore(&base, &bad).is_err());
    }
}
