// SPDX-License-Identifier: AGPL-3.0-only
//! Playing a video before all of it has arrived, without changing its bytes (FAMILY §4 "Playback before the whole video
//! arrives", D-166, experimental).
//!
//! A camera writes the movie box (`moov`, the index a player needs first) at the end of the file. Nothing is remuxed:
//! the receiver fetches the chunks that hold the index first.
//! 1. The contact's `media_boxes` message (PROTOCOL §27.2) hints where `ftyp` and `moov` are. It is only a hint: the
//!    receiver finds the real top-level boxes itself by hopping from box header to box header
//!    ([`EarlyFile::index`]), and a wrong hint costs a wasted range, never wrong content.
//! 2. Plaintext offset `o` is in STREAM chunk `⌊o / 65,536⌋`, at a fixed place in the `xfile/0` blob
//!    ([`crate::crypt::chunk_span`]); the receiver asks the contact's link store for those blob ranges
//!    ([`LinkBlobs::fetch_ranges`]), which iroh-blobs verifies against the blob's BLAKE3 as they arrive (bao).
//! 3. Each verified chunk is decrypted at its index ([`crate::crypt::ChunkDecryptor`]: `aead-stream`'s own stateless
//!    STREAM primitive, no construction of ours).
//! 4. The box layout and the movie box pass [`crate::media::check_index`] (`mp4parse`, D-159) before a player gets a
//!    single byte; after that, [`EarlyFile::read`] gives only verified, decrypted ranges.
//!
//! The file is not trusted for being playable: when its last chunk arrives, the whole-file check runs as for any file
//! (the manifest's BLAKE3 over the whole plaintext, then the sandboxed check), and what is saved is the sent file. Who
//! may play early (a contact at trust level 3 and above, the owner only) is the daemon's rule, not this module's.

use std::ops::Range;
use std::sync::OnceLock;

use iroh::endpoint::Connection;
use iroh_blobs::Hash;

use crate::blobs::LinkBlobs;
use crate::crypt::{CHUNK, ChunkDecryptor, FileSecret, HEADER_LEN, chunk_span, ciphertext_len};
use crate::detect::Kind;
use crate::error::{Error, Result, code};
use crate::media::{self, Outcome, TopBox};

/// The most top-level boxes early play hops through. A camera's file has four or five (`ftyp`, `wide`, `mdat`,
/// `moov`, sometimes `free` or `meta`); a fragmented movie has two per fragment, and plays once it has arrived.
pub const MAX_EARLY_BOXES: usize = 64;

/// The most bytes [`EarlyFile::read`] returns at once.
pub const MAX_READ: u64 = 4 << 20;

/// What the check of the index found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Index {
    /// QuickTime or MP4.
    pub kind: Kind,
    /// The top-level boxes, in file order.
    pub boxes: Vec<TopBox>,
    /// Box headers fetched one by one because the hint did not cover them (zero with a right hint).
    pub hops: u32,
}

/// One incoming file being played before it has arrived. It holds the file's secret (from the quarantine record);
/// the secret never leaves it.
pub struct EarlyFile {
    hash: Hash,
    blob_size: u64,
    plain_len: u64,
    owner: String,
    secret: FileSecret,
    dec: OnceLock<ChunkDecryptor>,
}

impl std::fmt::Debug for EarlyFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "EarlyFile({}, {} bytes)",
            self.hash.fmt_short(),
            self.plain_len
        )
    }
}

/// The STREAM chunks that hold plaintext `r`.
fn chunks_of(r: &Range<u64>) -> Range<u64> {
    let c = CHUNK as u64;
    r.start / c..r.end.div_ceil(c)
}

impl EarlyFile {
    /// For a file record `owner` whose manifest names blob `hash` of `blob_size` bytes and a plaintext of `plain_len`
    /// bytes; the sizes must agree (`xfile/0`), or the manifest is broken. The daemon makes one from a quarantine
    /// record ([`crate::quarantine::Quarantine::early`]).
    pub fn new(
        hash: Hash,
        blob_size: u64,
        plain_len: u64,
        owner: &str,
        secret: FileSecret,
    ) -> Result<Self> {
        if ciphertext_len(plain_len) != blob_size {
            return Err(Error::corrupt(
                "the manifest's sizes do not fit an xfile/0 ciphertext",
            ));
        }
        Ok(Self {
            hash,
            blob_size,
            plain_len,
            owner: owner.to_string(),
            secret,
            dec: OnceLock::new(),
        })
    }

    /// The plaintext's length (the manifest's).
    pub fn len(&self) -> u64 {
        self.plain_len
    }

    /// An empty file (never a video).
    pub fn is_empty(&self) -> bool {
        self.plain_len == 0
    }

    /// The blob ranges that hold plaintext ranges `plain`: the header (every tag's AAD) and the chunks.
    fn blob_ranges(&self, plain: &[Range<u64>]) -> Vec<Range<u64>> {
        let mut out = Vec::with_capacity(plain.len() + 1);
        out.push(0..HEADER_LEN as u64);
        for r in plain {
            let r = r.start.min(self.plain_len)..r.end.min(self.plain_len);
            let chunks = chunks_of(&r);
            if chunks.is_empty() {
                continue;
            }
            let first = chunk_span(self.plain_len, chunks.start).map(|s| s.1.start);
            let last = chunk_span(self.plain_len, chunks.end - 1).map(|s| s.1.end);
            if let (Some(a), Some(b)) = (first, last) {
                out.push(a..b);
            }
        }
        out
    }

    /// Fetches the chunks that hold plaintext ranges `plain` from the contact (only what is not here yet), verified
    /// as they arrive. Returns the bytes read.
    pub async fn fetch(
        &self,
        blobs: &LinkBlobs,
        conn: &Connection,
        plain: &[Range<u64>],
    ) -> Result<u64> {
        blobs
            .fetch_ranges(
                conn.clone(),
                self.hash,
                self.blob_size,
                &self.owner,
                &self.blob_ranges(plain),
            )
            .await
    }

    /// Whether plaintext range `plain` can be read now (its chunks are here, verified).
    pub async fn has(&self, blobs: &LinkBlobs, plain: Range<u64>) -> Result<bool> {
        blobs
            .has_ranges(self.hash, &self.blob_ranges(&[plain]))
            .await
    }

    fn decryptor(&self, header: &[u8]) -> Result<&ChunkDecryptor> {
        if let Some(d) = self.dec.get() {
            return Ok(d);
        }
        let d = ChunkDecryptor::new(&self.secret, header, self.plain_len)?;
        Ok(self.dec.get_or_init(|| d))
    }

    /// Plaintext range `plain` (at most [`MAX_READ`] bytes, cut at the end of the file), decrypted from verified chunks
    /// only: each chunk's ciphertext comes from the store only if it was verified against the blob's BLAKE3, then its
    /// tag is checked at its index. `None` when a chunk is not here yet; `file_corrupt` when a chunk fails its tag.
    pub async fn read(&self, blobs: &LinkBlobs, plain: Range<u64>) -> Result<Option<Vec<u8>>> {
        let r = plain.start.min(self.plain_len)..plain.end.min(self.plain_len);
        if r.end - r.start > MAX_READ {
            return Err(Error::new(code::BAD_STATE, "range too large"));
        }
        if r.is_empty() {
            return Ok(Some(Vec::new()));
        }
        let dec = match self.dec.get() {
            Some(d) => d,
            None => {
                let Some(h) = blobs.read_verified(self.hash, 0..HEADER_LEN as u64).await? else {
                    return Ok(None);
                };
                self.decryptor(&h)?
            }
        };
        let mut out = Vec::with_capacity((r.end - r.start) as usize);
        for i in chunks_of(&r) {
            let Some((p, c)) = chunk_span(self.plain_len, i) else {
                return Err(Error::corrupt("chunk past the end of the file"));
            };
            let Some(ct) = blobs.read_verified(self.hash, c).await? else {
                return Ok(None);
            };
            let pt = dec.decrypt(i, &ct)?;
            let a = (r.start.max(p.start) - p.start) as usize;
            let b = (r.end.min(p.end) - p.start) as usize;
            out.extend_from_slice(&pt[a..b]);
        }
        Ok(Some(out))
    }

    /// Plaintext range `plain`, fetched first when it is not here (with no connection, only what is here).
    async fn need(
        &self,
        blobs: &LinkBlobs,
        conn: Option<&Connection>,
        plain: Range<u64>,
    ) -> Result<Vec<u8>> {
        if let Some(b) = self.read(blobs, plain.clone()).await? {
            return Ok(b);
        }
        let Some(conn) = conn else {
            return Err(Error::new(
                code::TRANSFER,
                "not here yet, and the contact is not reachable",
            ));
        };
        self.fetch(blobs, conn, std::slice::from_ref(&plain))
            .await?;
        self.read(blobs, plain)
            .await?
            .ok_or_else(|| Error::new(code::TRANSFER, "the contact did not send the range"))
    }

    /// Finds and checks the video's index before any of it reaches a player (FAMILY §4 steps 1–4): fetches the
    /// ranges `hint` names together with the file's head in one request, then hops from box header to box header
    /// (fetching any header the hint did not cover), and checks the layout and the movie box
    /// ([`media::check_index`]). `not_playable` when the file is not a video that passed; the whole-file check still
    /// runs when it has arrived. Without a connection, only what is here is read (a file that arrived whole).
    pub async fn index(
        &self,
        blobs: &LinkBlobs,
        conn: Option<&Connection>,
        hint: &[TopBox],
    ) -> Result<Index> {
        let total = self.plain_len;
        let unplayable = |why: String| Error::new(code::NOT_PLAYABLE, why);
        if total < 16 {
            return Err(unplayable("too short for a video".into()));
        }
        // One request for the head and every hinted box that early play reads (a bounded `moov`): a right hint means
        // no box header is fetched on its own
        let mut first = Vec::with_capacity(hint.len() + 1);
        first.push(0..total.min(CHUNK as u64));
        for b in hint {
            let end = b.offset.saturating_add(b.size);
            let wanted = matches!(&b.name, b"ftyp" | b"moov");
            if wanted && end <= total && b.size <= media::MAX_KEPT as u64 {
                first.push(b.offset..end);
            }
        }
        if let Some(conn) = conn {
            self.fetch(blobs, conn, &first).await?;
        }
        let mut boxes: Vec<TopBox> = Vec::new();
        let mut hops = 0u32;
        let mut at = 0u64;
        while at < total {
            if boxes.len() >= MAX_EARLY_BOXES {
                return Err(unplayable(format!(
                    "more than {MAX_EARLY_BOXES} top-level boxes: it plays once it has arrived"
                )));
            }
            let h = at..(at + 16).min(total);
            if !self.has(blobs, h.clone()).await? {
                hops += 1;
            }
            let head = self.need(blobs, conn, h).await?;
            let b = media::parse_header(&head, at, total, boxes.is_empty()).map_err(unplayable)?;
            at = b.end();
            boxes.push(b);
        }
        if let Err(why) = media::check_boxes(&boxes, total) {
            return Err(unplayable(why));
        }
        let find = |name: &[u8; 4]| boxes.iter().find(|b| &b.name == name).copied();
        let (Some(ftyp), Some(moov)) = (find(b"ftyp"), find(b"moov")) else {
            return Err(unplayable("no 'ftyp' or no 'moov'".into()));
        };
        if moov.size > media::MAX_KEPT as u64 || ftyp.size > 4096 {
            return Err(unplayable(format!(
                "its movie box is over {} MiB",
                media::MAX_KEPT >> 20
            )));
        }
        // Both boxes, fetched in one request when the hint missed them, then read in pieces of at most MAX_READ
        let wanted = [ftyp.offset..ftyp.end(), moov.offset..moov.end()];
        let mut here = true;
        for w in &wanted {
            here &= self.has(blobs, w.clone()).await?;
        }
        if !here && let Some(conn) = conn {
            self.fetch(blobs, conn, &wanted).await?;
        }
        let ftyp_bytes = self.need(blobs, conn, ftyp.offset..ftyp.end()).await?;
        let mut moov_bytes = Vec::with_capacity(moov.size as usize);
        let mut o = moov.offset;
        while o < moov.end() {
            let e = (o + MAX_READ).min(moov.end());
            moov_bytes.extend_from_slice(&self.need(blobs, conn, o..e).await?);
            o = e;
        }
        let kind = media::kind_of_ftyp(&ftyp_bytes);
        match media::check_index(&boxes, &ftyp_bytes, &moov_bytes, total) {
            Outcome::Parsed => {}
            Outcome::Malformed(why) | Outcome::Unverified(why) => return Err(unplayable(why)),
        }
        let Some(kind @ (Kind::QuickTime | Kind::Mp4)) = kind else {
            return Err(unplayable("not a video by its brand".into()));
        };
        Ok(Index { kind, boxes, hops })
    }
}
