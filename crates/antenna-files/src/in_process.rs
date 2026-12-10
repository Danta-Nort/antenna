// SPDX-License-Identifier: AGPL-3.0-only
//! The file check inside the caller's own process, for an embedded core on a phone (D-158, D-159; experimental).
//!
//! iOS starts no processes, so the sandboxed worker of [`crate::sandbox`] cannot run there and every file used to wait
//! unchecked, pictures included. Here the same analysis ([`crate::worker::analyze`]: the type by content, the secret
//! scan, the pure-Rust `image` decoder with size and memory limits, the rebuilt pixels as the only preview, the box
//! tree of a photo or video container) runs on a blocking thread of this process, for three families recognized by
//! their first bytes:
//! - **pictures** (PNG, JPEG, GIF, WebP), decoded and rebuilt, held whole up to [`MAX_BYTES`] (D-158);
//! - **photos** in HEIF containers (HEIC, HEIF, AVIF), held whole up to [`MAX_BYTES`], and
//! - **videos** (QuickTime, MP4) and **voice messages** (MPEG-4 audio, D-165), streamed through the check up to [`MAX_MOVIE_BYTES`] with only the first
//!   [`MOVIE_HEAD`] bytes, one window and the movie box in memory (D-159). Photos and videos are not decoded here: their
//!   structure is checked ([`crate::media`]) and only a container that parsed whole passes; one that is broken or
//!   could not be checked whole fails closed.
//!
//! Any other type, a file over its limit, or a picture the decoder cannot finish fails closed exactly like a missing
//! sandbox (`sandbox_unavailable`): such a file waits for the owner, as before.
//!
//! What is lost against the worker, and why it is accepted for these: no separate address space (a parser bug could
//! reach the app's memory; the decoders and `mp4parse` are memory-safe Rust, the decoder under `image`'s allocation
//! limit), no CPU or memory limit the OS enforces (the check's timeout still applies, but a thread cannot be killed: a
//! decode that never ends keeps one thread busy until the app quits), no YARA rules and no antivirus. The core decides
//! which links may use it (contacts at level 3 and above, D-158); the report names this mode in `sandbox`
//! ([`SANDBOX`]), so the owner and the agents see how a file was checked.

use std::io::{Cursor, Read};
use std::panic::{AssertUnwindSafe, catch_unwind};

use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::mpsc;

use crate::cdr;
use crate::detect::{Kind, sniff};
use crate::report::{Finding, Severity, Verdict};
#[cfg(test)]
use crate::sandbox::InProcess;
use crate::sandbox::{CheckOutcome, CheckerConfig, finalize_preview, sanitize_report};
use crate::worker::{
    AnalyzeCtx, MAX_DEEP, WINDOW, WORKER_PROTOCOL, WorkerRequest, WorkerResponse, analyze,
};

/// The largest picture or photo checked in process: it is held in memory whole (a phone camera's photo is a few MB).
pub const MAX_BYTES: u64 = 64 << 20;

/// The largest video checked in process: it streams through the check (level 4 allows files of 10 GiB, D-F-4).
pub const MAX_MOVIE_BYTES: u64 = 16 << 30;

/// How much of a video the in-process check holds at the start (the rest passes in windows of this size).
pub const MOVIE_HEAD: u64 = 8 << 20;

/// The decoder's allocation limit in process: a 48-megapixel photo decodes in about 190 MiB of RGBA.
pub const MAX_DECODE_ALLOC: u64 = 256 << 20;

/// What the report says in `sandbox` for a check done this way.
pub const SANDBOX: &str =
    "in-process (phone): pictures, photos and videos only, no process isolation";

/// What the first bytes allow here.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Family {
    /// Pictures and photos: held whole.
    Whole,
    /// Videos: streamed.
    Movie,
}

fn family(head: &[u8]) -> Option<Family> {
    match sniff(head) {
        Kind::Png | Kind::Jpeg | Kind::Gif | Kind::Webp => Some(Family::Whole),
        k if k.is_photo_container() => Some(Family::Whole),
        Kind::QuickTime | Kind::Mp4 | Kind::M4a => Some(Family::Movie),
        _ => None,
    }
}

/// Whether a file with these first bytes may be checked in process.
pub fn checkable(head: &[u8]) -> bool {
    family(head).is_some()
}

fn refusal(detail: &str) -> CheckOutcome {
    CheckOutcome::failed(
        "sandbox_unavailable",
        format!(
            "this device cannot start an isolated check, so the file was NOT checked: {detail}; the owner may accept \
             it only with --force and the password"
        ),
        SANDBOX.to_string(),
    )
}

/// [`crate::sandbox::InProcess::Refuse`]: no check at all on this device for this file's sender.
pub(crate) fn refused() -> CheckOutcome {
    refusal("files are checked here only from contacts at trust level 3 and above")
}

fn read_failed(e: impl ToString) -> CheckOutcome {
    CheckOutcome::failed("worker_crashed", e.to_string(), SANDBOX.to_string())
}

/// Reads exactly `size` bytes of `data` and checks them here, if they are of a family above (see the module docs).
pub(crate) async fn check(
    cfg: &CheckerConfig,
    data: &mut (impl AsyncRead + Unpin + Send),
    size: u64,
    name: &str,
    preview: bool,
    pixels: bool,
) -> CheckOutcome {
    const ONLY: &str = "only pictures (PNG, JPEG, GIF, WebP) and photos (HEIC, HEIF, AVIF) up to 64 MiB and videos \
                        (MOV, MP4) and voice messages (M4A) up to 16 GiB are checked on this device";
    if size > MAX_MOVIE_BYTES {
        return refusal(ONLY);
    }
    let first = size.min(8192) as usize;
    let mut head = vec![0u8; first];
    if let Err(e) = data.read_exact(&mut head).await {
        return read_failed(format!("content ended early: {e}"));
    }
    let Some(fam) = family(&head) else {
        return refusal(ONLY);
    };
    if fam == Family::Whole && size > MAX_BYTES {
        return refusal(ONLY);
    }
    let req = WorkerRequest {
        v: WORKER_PROTOCOL,
        size,
        name: name.to_string(),
        preview,
        pixels,
        mem_bytes: cfg.mem_bytes,
        cpu_secs: cfg.cpu_secs,
        extra_rules: None,
    };
    let limits = cdr::Limits {
        max_decode_alloc: cfg.limits.max_decode_alloc.min(MAX_DECODE_ALLOC),
        ..cfg.limits
    };
    let ctx = move |max_deep: u64, window: usize| AnalyzeCtx {
        scanner: crate::secrets::scan_secrets,
        #[cfg(feature = "yara")]
        yara: None,
        #[cfg(not(feature = "yara"))]
        _p: std::marker::PhantomData,
        limits,
        max_deep,
        window,
    };
    let resp = match fam {
        Family::Whole => {
            let mut buf = head;
            buf.reserve_exact((size as usize).saturating_sub(buf.len()));
            let rest = size - buf.len() as u64;
            match data.take(rest).read_to_end(&mut buf).await {
                Ok(_) if buf.len() as u64 == size => {}
                Ok(_) => return read_failed("content ended early"),
                Err(e) => return read_failed(e),
            }
            run(move || analyze(&mut Cursor::new(&buf), &req, &ctx(MAX_DEEP, WINDOW))).await
        }
        Family::Movie => {
            // The video streams from the async reader to the blocking check through a small bounded channel: at
            // most a few chunks wait in memory.
            let (tx, rx) = mpsc::channel::<std::io::Result<Vec<u8>>>(4);
            let pump = async move {
                let mut left = size - head.len() as u64;
                if tx.send(Ok(head)).await.is_err() {
                    return;
                }
                while left > 0 {
                    let n = left.min(256 << 10) as usize;
                    let mut chunk = vec![0u8; n];
                    let r = data.read_exact(&mut chunk).await.map(|_| chunk);
                    let failed = r.is_err();
                    if tx.send(r).await.is_err() || failed {
                        return;
                    }
                    left -= n as u64;
                }
            };
            let check = run(move || {
                let mut input = ChannelReader {
                    rx,
                    cur: Vec::new(),
                    at: 0,
                };
                analyze(&mut input, &req, &ctx(MOVIE_HEAD, MOVIE_HEAD as usize))
            });
            let ((), resp) = tokio::join!(pump, check);
            resp
        }
    };
    let Some(resp) = resp else {
        return CheckOutcome::failed(
            "worker_crashed",
            "the in-process check stopped with an error",
            SANDBOX.to_string(),
        );
    };
    let mut report = resp.report;
    sanitize_report(&mut report);
    report.sandbox = SANDBOX.to_string();
    if report.scanned_bytes != size && report.verdict != Verdict::Failed {
        report.push(Finding::new(
            "short_scan",
            Severity::Warn,
            "the check did not see the whole file",
        ));
    }
    // Without process isolation a photo or video passes only when its container parsed whole (D-159).
    if report.kind.is_media()
        && report.verdict != Verdict::Failed
        && report.findings.iter().any(|f| {
            matches!(
                f.code.as_str(),
                "malformed_media" | "media_unverified" | "short_scan"
            )
        })
    {
        report.push(Finding::new(
            "sandbox_unavailable",
            Severity::Threat,
            "this device checks a photo or video only when its container parses whole, so the file was NOT \
             checked; the owner may accept it only with --force and the password",
        ));
        report.verdict = Verdict::Failed;
    }
    let preview = finalize_preview(resp.preview, &mut report, cfg.limits).await;
    CheckOutcome { report, preview }
}

/// Runs the analysis on a blocking thread; a panic in a decoder or parser is a failed check, not a crashed app.
async fn run(f: impl FnOnce() -> WorkerResponse + Send + 'static) -> Option<WorkerResponse> {
    match tokio::task::spawn_blocking(move || catch_unwind(AssertUnwindSafe(f))).await {
        Ok(Ok(r)) => Some(r),
        Ok(Err(_)) | Err(_) => None,
    }
}

/// The blocking side of the channel a video streams through.
struct ChannelReader {
    rx: mpsc::Receiver<std::io::Result<Vec<u8>>>,
    cur: Vec<u8>,
    at: usize,
}

impl Read for ChannelReader {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        while self.at == self.cur.len() {
            match self.rx.blocking_recv() {
                Some(Ok(c)) => {
                    self.cur = c;
                    self.at = 0;
                }
                Some(Err(e)) => return Err(e),
                None => return Ok(0),
            }
        }
        let n = out.len().min(self.cur.len() - self.at);
        out[..n].copy_from_slice(&self.cur[self.at..self.at + n]);
        self.at += n;
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sandbox::Checker;

    fn checker() -> Checker {
        let mut c = CheckerConfig::new("/nonexistent/antenna-worker");
        c.in_process = InProcess::Pictures;
        Checker::new(c)
    }

    fn png(w: u32, h: u32) -> Vec<u8> {
        let img = image::RgbaImage::from_pixel(w, h, image::Rgba([200, 30, 30, 255]));
        let mut out = Vec::new();
        img.write_to(&mut Cursor::new(&mut out), image::ImageFormat::Png)
            .expect("encode a test PNG");
        out
    }

    #[tokio::test]
    async fn a_picture_is_checked_in_process_and_gets_its_rebuilt_preview() {
        let data = png(64, 48);
        let o = checker()
            .check(&data[..], data.len() as u64, "photo.png", true)
            .await;
        assert_eq!(o.report.sandbox, SANDBOX);
        assert_eq!(o.report.mime, "image/png");
        assert_ne!(o.report.verdict, Verdict::Failed, "{:?}", o.report);
        assert!(
            o.preview.is_some(),
            "a checked picture has its safe preview"
        );
    }

    #[tokio::test]
    async fn anything_but_a_picture_fails_closed() {
        let pdf = b"%PDF-1.7\n1 0 obj << >> endobj\ntrailer << >>\n%%EOF\n".to_vec();
        for (name, data) in [
            ("doc.pdf", pdf),
            ("note.txt", b"hello".to_vec()),
            ("a.zip", b"PK\x03\x04rest".to_vec()),
        ] {
            let o = checker()
                .check(&data[..], data.len() as u64, name, true)
                .await;
            assert_eq!(o.report.verdict, Verdict::Failed, "{name}");
            assert!(
                o.report
                    .findings
                    .iter()
                    .any(|f| f.code == "sandbox_unavailable"),
                "{name}: {:?}",
                o.report.findings
            );
            assert!(o.preview.is_none());
        }
    }

    #[tokio::test]
    async fn a_picture_named_as_a_picture_but_not_one_fails_closed() {
        let data = b"MZ\x90\x00 not a picture".to_vec();
        let o = checker()
            .check(&data[..], data.len() as u64, "photo.jpg", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert!(o.preview.is_none());
    }

    #[tokio::test]
    async fn a_file_over_the_limit_is_not_read() {
        // The size alone refuses it: nothing is read from the (empty) input.
        let o = checker()
            .check(&b""[..], MAX_MOVIE_BYTES + 1, "big.mov", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert!(
            o.report
                .findings
                .iter()
                .any(|f| f.code == "sandbox_unavailable")
        );
        // A picture over its limit: refused after its first 8 KiB, the rest is never read.
        let mut head = png(8, 8);
        head.resize(8192, 0);
        let o = checker()
            .check(&head[..], MAX_BYTES + 1, "big.png", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert!(
            o.report
                .findings
                .iter()
                .any(|f| f.code == "sandbox_unavailable"),
            "{:?}",
            o.report.findings
        );
    }

    /// The camera's own photo and video (D-159) and a voice message (D-165): checked by their box tree, not decoded, and passed whole.
    #[tokio::test]
    async fn a_photo_and_a_video_from_the_camera_pass_by_their_structure() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/corpus/media");
        for (name, file, mime) in [
            ("IMG_0001.HEIC", "photo.heic", "image/heic"),
            ("IMG_0002.MOV", "video-hdr.mov", "video/quicktime"),
            // A voice message (D-165): MPEG-4 audio, by the same structure check as a video
            ("Voice message.m4a", "voice.m4a", "audio/mp4"),
        ] {
            let data =
                std::fs::read(dir.join(file)).expect("the media fixtures (tests/corpus/media)");
            let o = checker()
                .check(&data[..], data.len() as u64, name, true)
                .await;
            assert_eq!(o.report.sandbox, SANDBOX);
            assert_eq!(o.report.mime, mime, "{name}");
            // Clean, not suspicious: a missing preview is the normal state of a photo or video (D-159)
            assert_eq!(o.report.verdict, Verdict::Clean, "{name}: {:?}", o.report);
            assert!(
                !o.report.findings.iter().any(|f| f.code == "unknown_type"
                    || f.code == "malformed_media"
                    || f.code == "media_unverified"),
                "{name}: {:?}",
                o.report.findings
            );
            assert!(
                o.report.engines.iter().any(|e| e == crate::media::ENGINE),
                "{name}"
            );
            assert_eq!(o.report.scanned_bytes, data.len() as u64, "{name}");
            assert!(o.preview.is_none(), "nothing is decoded here: {name}");
        }
    }

    /// The check reports whether a video's tracks have the plain shape our recorders write (`movie_tracks`): a
    /// camera's HEVC and a video message's H.264 with AAC, and a voice message, are plain; the same video retyped as
    /// ProRes is not, though its container still passes; a photo has no tracks to report.
    #[tokio::test]
    async fn a_videos_tracks_are_reported_plain_only_when_a_recorder_could_have_written_them() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/corpus/media");
        let read =
            |f: &str| std::fs::read(dir.join(f)).expect("the media fixtures (tests/corpus/media)");
        let camera = read("video-hdr.mov");
        let at = camera
            .windows(4)
            .position(|w| w == b"hvc1")
            .expect("the HEVC sample entry");
        let mut prores = camera.clone();
        prores[at..at + 4].copy_from_slice(b"apcn");
        for (name, data, plain) in [
            ("IMG_0002.MOV", camera, Some(true)),
            ("circle-1.mp4", read("circle.mp4"), Some(true)),
            ("voice.m4a", read("voice.m4a"), Some(true)),
            ("video.mov", prores, Some(false)),
            ("IMG_0001.HEIC", read("photo.heic"), None),
        ] {
            let o = checker()
                .check(&data[..], data.len() as u64, name, false)
                .await;
            assert_eq!(o.report.verdict, Verdict::Clean, "{name}: {:?}", o.report);
            assert_eq!(o.report.plain_tracks, plain, "{name}");
        }
    }

    /// The sender's own check of a voice message (the phone's in-process check, D-165 as built) names it `audio/mp4`:
    /// what the offer's manifest carries as the sender's type, so the contact's app knows it is a voice message.
    #[tokio::test]
    async fn the_senders_check_names_a_voice_message_audio_mp4() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/corpus/media");
        let data =
            std::fs::read(dir.join("voice.m4a")).expect("the media fixtures (tests/corpus/media)");
        let o = checker()
            .check_outgoing(&data[..], data.len() as u64, "voice-20261201-174512.m4a")
            .await;
        assert_eq!(o.report.mime, "audio/mp4", "{:?}", o.report);
        assert_eq!(o.report.verdict, Verdict::Clean, "{:?}", o.report);
    }

    /// A video streams through the check in pieces smaller than its head and its windows, and its box tree is walked
    /// across them.
    #[tokio::test]
    async fn a_video_larger_than_the_head_is_streamed_and_walked_whole() {
        let mut m = crate::media::tests::movie_file(None);
        // A 'free' box of 20 MiB between the media data and the movie box: the movie box lies beyond the head.
        let pad = 20usize << 20;
        let moov = m.windows(4).position(|w| w == b"moov").unwrap() - 4;
        let mut free = ((pad + 8) as u32).to_be_bytes().to_vec();
        free.extend_from_slice(b"free");
        free.extend(std::iter::repeat_n(0x5Au8, pad));
        m.splice(moov..moov, free);
        let o = checker()
            .check(&m[..], m.len() as u64, "clip.mov", true)
            .await;
        assert_ne!(o.report.verdict, Verdict::Failed, "{:?}", o.report);
        assert_eq!(o.report.scanned_bytes, m.len() as u64);
        // The same file cut short inside its movie box fails closed.
        let cut = &m[..m.len() - 10];
        let o = checker()
            .check(cut, cut.len() as u64, "clip.mov", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert!(
            o.report
                .findings
                .iter()
                .any(|f| f.code == "malformed_media"),
            "{:?}",
            o.report.findings
        );
    }

    /// The negative controls of D-159 on the phone: a broken box tree, a wrong brand, an executable under a camera
    /// name. None passes; the executable is also named for what it is.
    #[tokio::test]
    async fn broken_or_disguised_containers_fail_closed() {
        let m = crate::media::tests::movie_file(None);
        let truncated = m[..m.len() - 1].to_vec();
        let mut overlapping = m.clone();
        let trak = overlapping.windows(4).position(|w| w == b"trak").unwrap() - 4;
        let size = u32::from_be_bytes(overlapping[trak..trak + 4].try_into().unwrap());
        overlapping[trak..trak + 4].copy_from_slice(&(size + 64).to_be_bytes());
        let mut wrong_brand = m.clone();
        wrong_brand[..20].copy_from_slice(&crate::media::tests::ftyp(b"heic", &[b"heic"]));
        let mut elf = b"\x7FELF\x02\x01\x01\x00".to_vec();
        elf.extend_from_slice(&[0; 120]);
        for (name, data) in [
            ("IMG_1.MOV", truncated),
            ("IMG_2.MOV", overlapping),
            ("IMG_3.HEIC", wrong_brand),
            ("IMG_4.HEIC", elf.clone()),
            ("IMG_5.MOV", elf),
        ] {
            let o = checker()
                .check(&data[..], data.len() as u64, name, true)
                .await;
            assert_eq!(o.report.verdict, Verdict::Failed, "{name}: {:?}", o.report);
            assert!(o.preview.is_none(), "{name}");
        }
    }

    #[tokio::test]
    async fn a_broken_picture_gets_no_preview() {
        let mut data = png(64, 48);
        data.truncate(60);
        let o = checker()
            .check(&data[..], data.len() as u64, "photo.png", true)
            .await;
        assert!(o.preview.is_none(), "{:?}", o.report);
    }

    #[tokio::test]
    async fn refuse_starts_nothing_and_checks_nothing() {
        let mut c = CheckerConfig::new("/nonexistent/antenna-worker");
        c.in_process = InProcess::Refuse;
        let data = png(8, 8);
        let o = Checker::new(c)
            .check(&data[..], data.len() as u64, "photo.png", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert_eq!(o.report.sandbox, SANDBOX);
        assert!(o.preview.is_none());
    }

    #[tokio::test]
    async fn without_the_switch_a_missing_worker_still_fails_closed() {
        let c = Checker::new(CheckerConfig::new("/nonexistent/antenna-worker"));
        let data = png(8, 8);
        let o = c
            .check(&data[..], data.len() as u64, "photo.png", true)
            .await;
        assert_eq!(o.report.verdict, Verdict::Failed);
        assert!(o.preview.is_none());
    }
}
