// SPDX-License-Identifier: AGPL-3.0-only
//! The spool: blobs read from this node's mailboxes that are not processed yet (`docs/MAILBOX.md` §6.5 stage M3a,
//! D-164; experimental like the mailbox).
//!
//! The phone's Notification Service Extension reads the mailboxes while the app sleeps. It writes every new blob here,
//! still under the outer layer of §4.5, makes it durable (the file and the folder `fsync`ed) and only then
//! acknowledges it on the server: the spool is the commit of receipt, and the ratchet is not touched by it. The blobs
//! are then decrypted from here, by the extension when it can, otherwise by the app's session when it opens, before
//! it reads any mailbox over the network.
//!
//! - **Exactly once.** An entry's name is a hash of the server, the mailbox and the blob's `seq`: a blob read twice (the
//!   extension killed before its acknowledgement, or the app's own reader that read it too) is one entry, and a blob
//!   whose message is already in the history is a duplicate to the ratchet and the history and is dropped.
//! - **Crash safety.** An entry is written to a temporary name, `fsync`ed, renamed, and the folder `fsync`ed; a
//!   half-written temporary file is never read and is replaced by the next write. An entry leaves only after its blob
//!   was committed, refused for good, or found to belong to no mailbox of this node.
//! - **Leftovers.** The spool is in the node's data folder, so a deleted app takes it with it. An entry that names no
//!   mailbox this node reads (a removed contact, a dropped epoch, a node created again in the same folder) cannot be
//!   opened by anything here and is removed.

use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
};

use serde::{Deserialize, Serialize};

use crate::{crypto, owner_only::OwnerOnly};

/// The spool's folder in the data folder.
pub const DIR: &str = "spool";
const ENTRY_VERSION: u8 = 1;
/// Entries larger than this are not read: a blob is at most the mailbox server's limit, well below it.
const MAX_ENTRY: u64 = 1 << 20;

/// One spooled blob.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Entry {
    v: u8,
    /// The server, in its text form.
    pub url: String,
    /// Which of this node's mailboxes on it: [`tag`] of its read capability, never the capability itself.
    #[serde(with = "serde_bytes")]
    pub tag: [u8; 32],
    /// The blob's counter in its mailbox.
    pub seq: u64,
    /// The blob as the server gave it (under the outer layer of §4.5).
    #[serde(with = "serde_bytes")]
    pub blob: Vec<u8>,
}

impl Entry {
    /// A blob of the mailbox with read capability `rcap` on `url`.
    pub(crate) fn new(url: &str, rcap: &[u8; 32], seq: u64, blob: Vec<u8>) -> Self {
        Self {
            v: ENTRY_VERSION,
            url: url.to_string(),
            tag: tag(rcap),
            seq,
            blob,
        }
    }

    /// The entry's file name in the spool.
    pub(crate) fn file_name(&self) -> String {
        let h = crypto::sha256(&[
            b"x/spool/v1/entry",
            &crypto::lp(self.url.as_bytes()),
            &self.tag,
            &self.seq.to_be_bytes(),
        ]);
        format!("{}.cbor", data_encoding::HEXLOWER.encode(&h[..16]))
    }
}

/// The name a mailbox goes by in the spool: a hash of its read capability, so the spool holds no capability.
pub(crate) fn tag(rcap: &[u8; 32]) -> [u8; 32] {
    crypto::sha256(&[b"x/spool/v1/box", rcap])
}

/// The spool's folder.
pub(crate) fn dir(data_dir: &Path) -> PathBuf {
    data_dir.join(DIR)
}

/// Writes an entry durably. `false` when it was already there (the same blob read again).
pub(crate) fn put(data_dir: &Path, e: &Entry) -> io::Result<bool> {
    write(data_dir, e.file_name(), e)
}

/// The extension committed a message read from the mailbox with read capability `rcap` on `url`: the app owes the
/// contact the summary that reading answers with (D-199), which the extension does not send. One marker per mailbox,
/// in an entry's form without the blob, so the spool says no more than the entries it replaces; the app's session
/// takes the markers when it opens ([`take_read`]).
pub(crate) fn mark_read(data_dir: &Path, url: &str, rcap: &[u8; 32]) -> io::Result<()> {
    let e = Entry::new(url, rcap, 0, vec![]);
    let name = e.file_name().replace(".cbor", READ);
    write(data_dir, name, &e).map(|_| ())
}

/// The markers of [`mark_read`], each with its file: the caller removes a marker once it has handled it.
pub(crate) fn take_read(data_dir: &Path) -> Vec<(PathBuf, Entry)> {
    files(data_dir, READ)
}

/// The suffix of a [`mark_read`] marker.
const READ: &str = ".read";

fn write(data_dir: &Path, name: String, e: &Entry) -> io::Result<bool> {
    let dir = dir(data_dir);
    fs::DirBuilder::new()
        .recursive(true)
        .owner_only()
        .create(&dir)?;
    let target = dir.join(&name);
    if target.exists() {
        return Ok(false);
    }
    let bytes = antenna_proto::to_cbor(e).map_err(|e| io::Error::other(e.to_string()))?;
    let tmp = dir.join(format!(".{name}.tmp"));
    {
        let mut f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .owner_only()
            .open(&tmp)?;
        f.write_all(&bytes)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, &target)?;
    sync_dir(&dir)?;
    Ok(true)
}

/// The rename itself made durable: the folder's entry, not only the file's bytes.
fn sync_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        fs::File::open(dir)?.sync_all()?;
    }
    #[cfg(not(unix))]
    let _ = dir;
    Ok(())
}

/// The entries, in order (server, mailbox, `seq`), with their files. Called only by the holder of the data lock (the
/// extension or the app's session): a temporary file, or a file that does not parse, is what a crash left and is
/// removed (only a renamed, `fsync`ed file is an entry).
pub(crate) fn list(data_dir: &Path) -> Vec<(PathBuf, Entry)> {
    files(data_dir, ".cbor")
}

/// The files with `suffix`, parsed, in order (server, mailbox, `seq`).
fn files(data_dir: &Path, suffix: &str) -> Vec<(PathBuf, Entry)> {
    let Ok(rd) = fs::read_dir(dir(data_dir)) else {
        return vec![];
    };
    let mut out = Vec::new();
    for de in rd.flatten() {
        let p = de.path();
        let name = de.file_name();
        let name = name.to_string_lossy();
        // Only the holder of the data lock writes here: a temporary file is what a crash left
        if name.starts_with('.') && name.ends_with(".tmp") {
            let _ = fs::remove_file(&p);
            continue;
        }
        if !name.ends_with(suffix) {
            continue;
        }
        let parsed = fs::metadata(&p)
            .ok()
            .filter(|m| m.is_file() && m.len() <= MAX_ENTRY)
            .and_then(|_| fs::read(&p).ok())
            .and_then(|b| antenna_proto::from_cbor::<Entry>(&b).ok())
            .filter(|e| e.v == ENTRY_VERSION);
        match parsed {
            Some(e) => out.push((p, e)),
            None => {
                tracing::warn!("mailbox spool: an entry that does not parse was removed");
                let _ = fs::remove_file(&p);
            }
        }
    }
    out.sort_by(|a, b| (&a.1.url, a.1.tag, a.1.seq).cmp(&(&b.1.url, b.1.tag, b.1.seq)));
    out
}

/// The number of entries waiting.
pub(crate) fn count(data_dir: &Path) -> usize {
    list(data_dir).len()
}

/// An entry is done (committed, refused for good, or not this node's).
pub(crate) fn remove(path: &Path) {
    if let Err(e) = fs::remove_file(path)
        && e.kind() != io::ErrorKind::NotFound
    {
        tracing::warn!("mailbox spool: cannot remove an entry: {}", e.kind());
    }
    let _ = fs::remove_file(shown_path(path));
}

/// The extension showed the entry's notification while the phone was locked and kept nothing (D-164 as amended
/// 2026-12-06): the run that commits it later shows none again. An empty file beside the entry, gone with it.
pub(crate) fn mark_shown(path: &Path) {
    if let Err(e) = fs::write(shown_path(path), b"") {
        tracing::warn!("mailbox spool: cannot mark a shown entry: {}", e.kind());
    }
}

/// Whether [`mark_shown`] marked the entry.
pub(crate) fn shown(path: &Path) -> bool {
    shown_path(path).exists()
}

fn shown_path(entry: &Path) -> PathBuf {
    entry.with_extension("shown")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(seq: u64) -> Entry {
        Entry::new("https://mbx.example.com/", &[7; 32], seq, vec![1, 2, 3])
    }

    /// Negative control (seen failing once): with a random part in the name, the same blob written twice was two
    /// entries.
    #[test]
    fn the_same_blob_is_one_entry() {
        let d = tempfile::tempdir().unwrap();
        assert!(put(d.path(), &entry(5)).unwrap());
        assert!(!put(d.path(), &entry(5)).unwrap());
        assert!(put(d.path(), &entry(6)).unwrap());
        // Another server's mailbox with the same capability and seq is another blob
        let mut other = entry(5);
        other.url = "https://other.example.com/".into();
        assert!(put(d.path(), &other).unwrap());
        assert_eq!(count(d.path()), 3);
    }

    #[test]
    fn entries_come_in_order_and_hold_no_capability() {
        let d = tempfile::tempdir().unwrap();
        for seq in [9, 3, 7] {
            put(d.path(), &entry(seq)).unwrap();
        }
        let seqs: Vec<u64> = list(d.path()).iter().map(|(_, e)| e.seq).collect();
        assert_eq!(seqs, [3, 7, 9]);
        for f in fs::read_dir(dir(d.path())).unwrap() {
            let b = fs::read(f.unwrap().path()).unwrap();
            assert!(
                !b.windows(32).any(|w| w == [7; 32]),
                "the read capability is not in the spool"
            );
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let m = fs::metadata(dir(d.path())).unwrap().permissions().mode();
            assert_eq!(m & 0o777, 0o700);
            let (p, _) = &list(d.path())[0];
            assert_eq!(fs::metadata(p).unwrap().permissions().mode() & 0o777, 0o600);
        }
    }

    /// A read the extension committed is one marker per mailbox, apart from the entries, without the capability.
    #[test]
    fn a_committed_read_is_one_marker_per_mailbox() {
        let d = tempfile::tempdir().unwrap();
        put(d.path(), &entry(4)).unwrap();
        for _ in 0..2 {
            mark_read(d.path(), "https://mbx.example.com/", &[7; 32]).unwrap();
        }
        mark_read(d.path(), "https://other.example.com/", &[7; 32]).unwrap();
        let marks = take_read(d.path());
        assert_eq!(marks.len(), 2);
        assert!(
            marks
                .iter()
                .all(|(_, e)| e.tag == tag(&[7; 32]) && e.blob.is_empty())
        );
        // Not an entry: the spool's count and list are the blobs only
        assert_eq!(count(d.path()), 1);
        for f in fs::read_dir(dir(d.path())).unwrap() {
            let b = fs::read(f.unwrap().path()).unwrap();
            assert!(!b.windows(32).any(|w| w == [7; 32]));
        }
        for (p, _) in &marks {
            remove(p);
        }
        assert!(take_read(d.path()).is_empty());
        assert_eq!(count(d.path()), 1);
    }

    /// A crash while writing leaves a temporary file (never read, replaced by the next write) or a damaged file
    /// (removed, never taken for a blob).
    #[test]
    fn half_written_entries_are_never_read() {
        let d = tempfile::tempdir().unwrap();
        put(d.path(), &entry(1)).unwrap();
        let e = entry(2);
        fs::write(
            dir(d.path()).join(format!(".{}.tmp", e.file_name())),
            b"\xa5half",
        )
        .unwrap();
        fs::write(dir(d.path()).join("0011.cbor"), b"\xa5garbage").unwrap();
        let l = list(d.path());
        assert_eq!(l.len(), 1);
        assert!(!dir(d.path()).join("0011.cbor").exists());
        assert!(
            !dir(d.path())
                .join(format!(".{}.tmp", e.file_name()))
                .exists()
        );
        assert!(put(d.path(), &e).unwrap());
        assert_eq!(count(d.path()), 2);
        remove(&l[0].0);
        remove(&l[0].0);
        assert_eq!(count(d.path()), 1);
    }
}
