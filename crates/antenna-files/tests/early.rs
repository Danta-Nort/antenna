// SPDX-License-Identifier: AGPL-3.0-only
//! Early play (FAMILY §4 "Playback before the whole video arrives", D-166): the link store serves verified ranges of
//! an offered blob to its contact only; the receiver finds and checks the movie box first, then reads verified chunks
//! decrypted by their index, in any order; the whole download resumes from what the ranges brought, and the file that
//! arrives is the sent one (BLAKE3).
//!
//! The nodes are real iroh endpoints on 127.0.0.1; the video is the camera fixture `corpus/media/video-hdr.mov`
//! (`ftyp`, `wide`, `mdat`, then `moov` at the end, as a phone writes it), grown where noted by padding its `mdat`.

mod common;

use std::sync::atomic::Ordering::Relaxed;
use std::time::Duration;

use antenna_files::blobs::{LinkBlobs, Outgoing};
use antenna_files::crypt::{CHUNK, FileSecret, StreamDecryptor, encrypt_to_vec};
use antenna_files::early::EarlyFile;
use antenna_files::error::code;
use antenna_files::media::{TopBox, Walker};
use iroh::protocol::Router;
use iroh_blobs::protocol::{ChunkRanges, ChunkRangesExt, GetRequest};

use common::{addr, ep};

const VIDEO: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/tests/corpus/media/video-hdr.mov"
);

struct Side {
    ep: iroh::Endpoint,
    blobs: LinkBlobs,
    router: Router,
}

async fn sender(dir: &std::path::Path, peer: iroh::EndpointId) -> Side {
    let ep = ep().await;
    let blobs = LinkBlobs::open(dir, peer).await.unwrap();
    let router = Router::builder(ep.clone())
        .accept(iroh_blobs::ALPN, blobs.protocol())
        .spawn();
    Side { ep, blobs, router }
}

/// The camera fixture with `pad` more bytes at the end of its `mdat` (the chunk offsets in `moov` point at the start
/// of `mdat`, so they stay right; a player ignores the bytes no sample points at).
fn video(pad: usize) -> Vec<u8> {
    let b = std::fs::read(VIDEO).unwrap();
    // ftyp 0..20, wide 20..28, mdat 28..453729, moov after it (corpus README)
    assert_eq!(&b[32..36], b"mdat");
    let mdat = u32::from_be_bytes(b[28..32].try_into().unwrap()) as usize;
    let end = 28 + mdat;
    let mut out = b[..end].to_vec();
    out[28..32].copy_from_slice(&((mdat + pad) as u32).to_be_bytes());
    out.extend((0..pad).map(|i| (i * 7 + 3) as u8));
    out.extend_from_slice(&b[end..]);
    out
}

/// What the sender's walk recorded: the hint `media_boxes` carries.
fn layout(plain: &[u8]) -> Vec<TopBox> {
    let mut w = Walker::spans_only(plain.len() as u64);
    w.feed(plain);
    w.finish().unwrap().spans
}

fn moov(boxes: &[TopBox]) -> TopBox {
    *boxes.iter().find(|b| &b.name == b"moov").unwrap()
}

async fn decrypt_all(blobs: &LinkBlobs, out: &Outgoing, secret: &FileSecret) -> [u8; 32] {
    use tokio::io::AsyncReadExt;
    let mut r = blobs.reader(out.blob);
    let mut d = StreamDecryptor::new(secret);
    let mut buf = vec![0u8; 1 << 20];
    let mut sink = Vec::new();
    loop {
        let n = r.read(&mut buf).await.unwrap();
        if n == 0 {
            break;
        }
        d.update(&buf[..n], &mut sink).unwrap();
    }
    d.finish(&mut sink).unwrap().blake3
}

struct Pair {
    _t: tempfile::TempDir,
    a: Side,
    b_ep: iroh::Endpoint,
    b: LinkBlobs,
    out: Outgoing,
    secret: FileSecret,
    plain: Vec<u8>,
}

impl Pair {
    async fn new(plain: Vec<u8>) -> Self {
        let t = tempfile::tempdir().unwrap();
        let b_ep = ep().await;
        let a = sender(&t.path().join("a"), b_ep.id()).await;
        let secret = FileSecret::random();
        let out = common::offered(&a.blobs, std::io::Cursor::new(plain.clone()), &secret).await;
        let b = LinkBlobs::open(t.path().join("b"), a.ep.id())
            .await
            .unwrap();
        Self {
            _t: t,
            a,
            b_ep,
            b,
            out,
            secret,
            plain,
        }
    }

    async fn conn(&self) -> iroh::endpoint::Connection {
        self.b_ep
            .connect(addr(&self.a.ep), iroh_blobs::ALPN)
            .await
            .unwrap()
    }

    fn early(&self) -> EarlyFile {
        EarlyFile::new(
            self.out.blob,
            self.out.blob_size,
            self.plain.len() as u64,
            "rec",
            self.secret.clone(),
        )
        .unwrap()
    }
}

#[tokio::test]
async fn the_index_comes_first_then_any_range_and_the_whole_download_resumes_to_the_same_file() {
    let p = Pair::new(video(3 << 20)).await;
    let hint = layout(&p.plain);
    let conn = p.conn().await;
    let e = p.early();
    let idx = e.index(&p.b, Some(&conn), &hint).await.unwrap();
    assert_eq!(idx.hops, 0, "a right hint fetches no box header on its own");
    assert_eq!(
        idx.boxes, hint,
        "the receiver's own hops found the sender's layout"
    );
    let (local, complete) = p.b.local(p.out.blob).await.unwrap();
    assert!(
        !complete && local < p.out.blob_size / 4,
        "only the head and the index arrived: {local}"
    );
    // The player's order: the index, then the samples, then a seek near the end of mdat
    let m = moov(&hint);
    let total = p.plain.len() as u64;
    for r in [
        m.offset..m.end(),
        28..28 + 200_000,
        total - 600_000..total - 590_000,
        1..2,
        total - 1..total,
    ] {
        e.fetch(&p.b, &conn, std::slice::from_ref(&r))
            .await
            .unwrap();
        let got = e.read(&p.b, r.clone()).await.unwrap().unwrap();
        assert_eq!(got, p.plain[r.start as usize..r.end as usize], "{r:?}");
    }
    // A range not fetched is not here: the reader gives nothing rather than guess
    let mid = 3 << 20;
    assert!(e.read(&p.b, mid..mid + 10).await.unwrap().is_none());
    // The whole download brings only the rest, and what arrives is the sent file
    let had = p.b.local(p.out.blob).await.unwrap().0;
    let f =
        p.b.fetch(conn, p.out.blob, p.out.blob_size, "rec", |_| {})
            .await
            .unwrap();
    assert_eq!(f.had, had);
    assert_eq!(f.had + f.downloaded, p.out.blob_size, "{f:?}");
    assert_eq!(
        decrypt_all(&p.b, &p.out, &p.secret).await,
        p.out.plain.blake3
    );
    assert_eq!(p.out.plain.blake3, *blake3::hash(&p.plain).as_bytes());
    p.a.router.shutdown().await.unwrap();
}

#[tokio::test]
async fn a_wrong_or_missing_hint_costs_only_a_few_ranges() {
    let p = Pair::new(video(1 << 20)).await;
    let conn = p.conn().await;
    let right = layout(&p.plain);
    let m = moov(&right);
    // The hint points into mdat and calls it moov; and no hint at all
    let lie = vec![TopBox {
        name: *b"moov",
        offset: 300_000,
        size: 5_000,
        header: 8,
    }];
    for hint in [lie, vec![]] {
        let b = LinkBlobs::open(p._t.path().join(format!("b{}", hint.len())), p.a.ep.id())
            .await
            .unwrap();
        let e = p.early();
        let idx = e.index(&b, Some(&conn), &hint).await.unwrap();
        assert!(idx.hops > 0, "the real layout was found by hopping");
        assert_eq!(idx.boxes, right);
        let got = e.read(&b, m.offset..m.end()).await.unwrap().unwrap();
        assert_eq!(got, p.plain[m.offset as usize..m.end() as usize]);
        let local = b.local(p.out.blob).await.unwrap().0;
        assert!(local < p.out.blob_size / 3, "{local}");
    }
    p.a.router.shutdown().await.unwrap();
}

#[tokio::test]
async fn a_movie_box_that_fails_mp4parse_or_a_photo_never_plays() {
    // A child of moov that claims more than moov holds: the top-level layout is fine, mp4parse is not
    let mut bad = video(0);
    let m = moov(&layout(&bad));
    let child = m.offset as usize + 8;
    bad[child..child + 4].copy_from_slice(&0x00FF_FFF0u32.to_be_bytes());
    let photo = std::fs::read(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/corpus/media/photo.heic"
    ))
    .unwrap();
    // Two moov boxes (a brand and content that disagree), and a box running past the end
    let mut two = video(0);
    let tail = two[m.offset as usize..].to_vec();
    two.extend_from_slice(&tail);
    let mut past = video(0);
    past[28..32].copy_from_slice(&0x7FFF_FFF0u32.to_be_bytes());
    for (what, plain) in [
        ("broken movie box", bad),
        ("a photo", photo),
        ("two movie boxes", two),
        ("mdat past the end", past),
    ] {
        let p = Pair::new(plain).await;
        let conn = p.conn().await;
        let hint = layout_or_empty(&p.plain);
        let e = p.early().index(&p.b, Some(&conn), &hint).await.unwrap_err();
        assert_eq!(e.code, code::NOT_PLAYABLE, "{what}: {e}");
        p.a.router.shutdown().await.unwrap();
    }
}

fn layout_or_empty(plain: &[u8]) -> Vec<TopBox> {
    let mut w = Walker::spans_only(plain.len() as u64);
    w.feed(plain);
    w.finish().map(|l| l.spans).unwrap_or_default()
}

#[tokio::test]
async fn a_tampered_chunk_never_reaches_the_reader() {
    let plain = video(0);
    let t = tempfile::tempdir().unwrap();
    let b_ep = ep().await;
    let a = sender(&t.path().join("a"), b_ep.id()).await;
    let secret = FileSecret::random();
    // The sender's ciphertext has one byte flipped in chunk 2 before it ever became a blob: bao is happy (the blob is
    // what the manifest names), the chunk's tag is not
    let (mut ct, _) = encrypt_to_vec(&secret, &plain).unwrap();
    let at = 44 + 2 * (CHUNK + 16) + 100;
    ct[at] ^= 1;
    let blob = a.blobs.store().blobs().add_bytes(ct.clone()).await.unwrap();
    a.blobs.offer_existing(blob.hash).await.unwrap();
    let b = LinkBlobs::open(t.path().join("b"), a.ep.id())
        .await
        .unwrap();
    let conn = b_ep.connect(addr(&a.ep), iroh_blobs::ALPN).await.unwrap();
    let e = EarlyFile::new(
        blob.hash,
        ct.len() as u64,
        plain.len() as u64,
        "rec",
        secret,
    )
    .unwrap();
    let hint = layout(&plain);
    e.index(&b, Some(&conn), &hint).await.unwrap();
    let c2 = 2 * CHUNK as u64;
    e.fetch(&b, &conn, std::slice::from_ref(&(c2..c2 + 10)))
        .await
        .unwrap();
    let r = e.read(&b, c2..c2 + 10).await.unwrap_err();
    assert_eq!(r.code, code::CORRUPT);
    // Its neighbours are fine
    let c1 = CHUNK as u64;
    e.fetch(&b, &conn, std::slice::from_ref(&(c1..c1 + 10)))
        .await
        .unwrap();
    assert_eq!(
        e.read(&b, c1..c1 + 10).await.unwrap().unwrap(),
        plain[CHUNK..CHUNK + 10]
    );
    a.router.shutdown().await.unwrap();
}

#[tokio::test]
async fn bytes_changed_on_the_senders_disk_never_complete_a_range() {
    // A byte substituted in the sender's stored data after the blob was made: bao keeps it out of the receiver's store
    let p = Pair::new(video(2 << 20)).await;
    p.a.blobs.store().sync_db().await.unwrap();
    let hex = p.out.blob.to_hex().to_string();
    let f = walk(p._t.path().join("a").as_path())
        .into_iter()
        .find(|f| {
            f.file_name().unwrap().to_string_lossy().starts_with(&hex)
                && f.extension().is_some_and(|e| e == "data")
        })
        .expect("data file");
    let mut bytes = std::fs::read(&f).unwrap();
    let at = 1_500_000;
    bytes[at] ^= 0xFF;
    std::fs::write(&f, &bytes).unwrap();
    let conn = p.conn().await;
    let e = p.early();
    let r = 1_400_000..1_600_000;
    let _ = e.fetch(&p.b, &conn, std::slice::from_ref(&r)).await;
    assert!(
        e.read(&p.b, r).await.unwrap().is_none(),
        "an unverified range never reaches the reader"
    );
    p.a.router.shutdown().await.unwrap();
}

fn walk(p: &std::path::Path) -> Vec<std::path::PathBuf> {
    let mut out = vec![];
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

#[tokio::test]
async fn ranges_go_to_the_links_contact_only_and_only_of_blobs_sent_in_the_link() {
    let t = tempfile::tempdir().unwrap();
    let b_ep = ep().await;
    let a = sender(&t.path().join("a"), b_ep.id()).await;
    let plain = video(0);
    let out = common::offered(
        &a.blobs,
        std::io::Cursor::new(plain.clone()),
        &FileSecret::random(),
    )
    .await;
    let range = ChunkRanges::bytes(100_000..200_000);
    let get = |b: &LinkBlobs, conn: iroh::endpoint::Connection, hash| {
        let s = b
            .store()
            .remote()
            .execute_get(conn, GetRequest::blob_ranges(hash, range.clone()));
        async move { tokio::time::timeout(Duration::from_secs(10), s.complete()).await }
    };
    // The contact gets a range of a sent blob, verified, and only that range
    let b = LinkBlobs::open(t.path().join("b"), a.ep.id())
        .await
        .unwrap();
    let conn = b_ep.connect(addr(&a.ep), iroh_blobs::ALPN).await.unwrap();
    assert!(matches!(get(&b, conn.clone(), out.blob).await, Ok(Ok(_))));
    let (local, complete) = b.local(out.blob).await.unwrap();
    assert!(
        !complete && local > 0 && local < out.blob_size / 2,
        "{local}"
    );
    // Another peer, asking for the same range by the same hash: its connection is refused
    let c_ep = ep().await;
    let c = LinkBlobs::open(t.path().join("c"), a.ep.id())
        .await
        .unwrap();
    // A refused connection is fine too: either way nothing arrives
    if let Ok(cc) = c_ep.connect(addr(&a.ep), iroh_blobs::ALPN).await {
        assert!(!matches!(get(&c, cc, out.blob).await, Ok(Ok(_))));
    }
    assert_eq!(
        c.local(out.blob).await.unwrap().0,
        0,
        "nothing reached another peer"
    );
    assert!(a.blobs.acl_stats().denied_connections.load(Relaxed) >= 1);
    // A blob in the sender's store that was not sent in this link, and a blob it received: no range of either
    let private = a
        .blobs
        .store()
        .blobs()
        .add_bytes(vec![5u8; 300_000])
        .await
        .unwrap();
    let before = a.blobs.acl_stats().denied_requests.load(Relaxed);
    assert!(!matches!(
        get(&b, conn.clone(), private.hash).await,
        Ok(Ok(_))
    ));
    assert_eq!(b.local(private.hash).await.unwrap().0, 0);
    assert!(a.blobs.acl_stats().denied_requests.load(Relaxed) > before);
    // Nor the children of a sent blob as a hash sequence, or an empty request
    let s = b.store().remote().execute_get(
        conn.clone(),
        GetRequest::new(
            out.blob,
            iroh_blobs::protocol::ChunkRangesSeq::from_ranges([
                ChunkRanges::empty(),
                range.clone(),
            ]),
        ),
    );
    let r = tokio::time::timeout(Duration::from_secs(10), s.complete()).await;
    assert!(!matches!(r, Ok(Ok(_))), "{r:?}");
    a.router.shutdown().await.unwrap();
}

#[tokio::test]
async fn a_dropped_connection_and_a_restart_resume_where_the_ranges_stopped() {
    let p = Pair::new(video(4 << 20)).await;
    let hint = layout(&p.plain);
    let bdir = p._t.path().join("b2");
    let e = p.early();
    {
        let b = LinkBlobs::open(&bdir, p.a.ep.id()).await.unwrap();
        let conn = p.conn().await;
        e.index(&b, Some(&conn), &hint).await.unwrap();
        e.fetch(&b, &conn, std::slice::from_ref(&(28..1_000_000)))
            .await
            .unwrap();
        // The network changes: the connection is gone, then the daemon restarts
        conn.close(1u32.into(), b"network change");
        let r = e
            .fetch(&b, &conn, std::slice::from_ref(&(2_000_000..2_100_000)))
            .await;
        assert!(r.is_err(), "a closed connection fetches nothing");
        b.shutdown().await.unwrap();
    }
    let b = LinkBlobs::open(&bdir, p.a.ep.id()).await.unwrap();
    // What arrived before is still here and still reads, verified, with a fresh decryptor
    let e = p.early();
    let r = 500_000..500_100;
    assert_eq!(
        e.read(&b, r.clone()).await.unwrap().unwrap(),
        p.plain[r.start as usize..r.end as usize]
    );
    let idx = e.index(&b, None, &[]).await.unwrap();
    assert_eq!(
        idx.hops, 0,
        "the index is here from before the restart: no connection needed"
    );
    let conn = p.conn().await;
    let had = b.local(p.out.blob).await.unwrap().0;
    let f = b
        .fetch(conn, p.out.blob, p.out.blob_size, "rec", |_| {})
        .await
        .unwrap();
    assert_eq!((f.had, f.had + f.downloaded), (had, p.out.blob_size));
    assert_eq!(decrypt_all(&b, &p.out, &p.secret).await, p.out.plain.blake3);
    p.a.router.shutdown().await.unwrap();
}
