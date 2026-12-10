// SPDX-License-Identifier: AGPL-3.0-only
//! Photos and videos in ISO base media file format containers (ISO/IEC 14496-12): HEIF/HEIC and AVIF photos,
//! QuickTime and MP4 videos (maintainer decision D-159, experimental), and the phone's voice messages, MPEG-4 audio
//! with audio tracks only (D-165).
//!
//! Phones send these as they are, in original quality (D-159): nothing here converts, decodes or strips anything. The
//! type comes from the `ftyp` box ([`kind_of_ftyp`]). The structure check has two layers:
//! - **our own walk of the top-level boxes** ([`Walker`]), fed the bytes as they stream past, so a video of any size
//!   is walked without being held in memory: every box header is read, its size must cover its header and end inside
//!   the file, the first box is `ftyp`, nothing follows the last box, and the boxes that describe the content
//!   (`ftyp`, `moov`, `meta`) are kept, up to [`MAX_KEPT`]. This part is self-made and small; its negative tests are
//!   below.
//! - **Mozilla's `mp4parse`** (the parser Firefox ships for MP4 and AVIF, fuzzed continuously) over what was kept: the
//!   movie box of a video (tracks, sample tables, nested box sizes), and for a photo held whole in memory, the whole
//!   file (the item boxes `iinf`, `iloc`, `iprp`/`ipma`, `pitm`, and every location of the primary item inside the
//!   file). It parses AV1 items only, so for a HEVC-coded photo it stops, after the whole tree and the item locations
//!   were read, at the type of the primary item (`ImageItemType`): that answer counts as parsed for HEIC and HEIF.
//!   Our own additions: every chunk offset of a movie points inside the file, and before `mp4parse` runs, every table
//!   it sizes by a count is held to its box's bytes ([`crate::media_tables`]).
//!
//! A photo that parsed then passes [`crate::photo_items`] (D-226): only the item types a camera writes, a bounded
//! number of items, ICC profiles of a bounded size; anything else is `media_unverified` and reaches no decoder.
//!
//! What this does not do: decode a picture or a frame (the receiving device's own decoders do that, as in every
//! messenger, D-159; a contact's are first decoded out of the app's process, D-226), look inside the coded data, or
//! vouch for metadata. A container that fails is `malformed_media`
//! (a threat by severity: at levels 1–2 the verdict, at 3–5 a label, D-130); one too large to check whole is
//! `media_unverified`. The in-process check of a phone accepts only a container that passed (`crate::in_process`).

use std::io::Cursor;

use crate::detect::Kind;
use crate::report::{Finding, Severity};

/// Bytes of the boxes that describe the content (`ftyp`, `moov`, `meta`) kept for the deep check. The movie box of an
/// hour of 4K video from a phone is a few MiB (four bytes per sample size, eight per chunk offset).
pub const MAX_KEPT: usize = 32 << 20;

/// Top-level boxes in one file. A fragmented movie has a `moof` and an `mdat` per fragment; a few seconds each.
pub const MAX_TOP_BOXES: usize = 65_536;

/// The engine name the report lists.
pub const ENGINE: &str = "media-structure (mp4parse 0.17.0)";

/// Major or compatible brands of HEVC-coded HEIF (HEIC): still images, sequences, multi-layer.
const HEIC_BRANDS: &[&[u8; 4]] = &[
    b"heic", b"heix", b"heim", b"heis", b"hevc", b"hevx", b"hevm", b"hevs",
];
/// Brands of AV1-coded HEIF.
const AVIF_BRANDS: &[&[u8; 4]] = &[b"avif", b"avis"];
/// Brands of HEIF of any codec.
const HEIF_BRANDS: &[&[u8; 4]] = &[b"mif1", b"msf1", b"mif2", b"mif3"];
/// QuickTime.
const QT_BRAND: &[u8; 4] = b"qt  ";
/// MP4 and its relatives that carry video: the ISO brands, MP4 v1/v2, AVC, iTunes video, DASH, 3GPP.
const MP4_BRANDS: &[&[u8; 4]] = &[
    b"isom", b"iso2", b"iso3", b"iso4", b"iso5", b"iso6", b"iso7", b"iso8", b"iso9", b"mp41",
    b"mp42", b"mp71", b"avc1", b"M4V ", b"M4VH", b"M4VP", b"dash", b"3gp4", b"3gp5", b"3gp6",
    b"3g2a",
];
/// MPEG-4 audio, as the phone records a voice message (D-165).
const M4A_BRAND: &[u8; 4] = b"M4A ";
/// Other audio-only brands of the MP4 family: an audiobook and a protected song stay unknown, as before.
const AUDIO_BRANDS: &[&[u8; 4]] = &[b"M4B ", b"M4P "];

fn brand_in(b: &[u8], set: &[&[u8; 4]]) -> bool {
    set.iter().any(|x| x[..] == *b)
}

/// The kind of an ISO BMFF file from its `ftyp` box at the very start (`head` is the first bytes of the file):
/// HEIC, HEIF, AVIF, QuickTime, MP4 or MPEG-4 audio, by the major brand first and then the compatible ones. `None` for anything
/// else: no `ftyp` first, a box size that cannot be an `ftyp` (16 bytes and more, a multiple of four, at most 4 KiB),
/// an audiobook or a protected song, or brands of none of these kinds.
pub fn kind_of_ftyp(head: &[u8]) -> Option<Kind> {
    if head.len() < 16 || &head[4..8] != b"ftyp" {
        return None;
    }
    let size = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
    if !(16..=4096).contains(&size) || !size.is_multiple_of(4) {
        return None;
    }
    let major = &head[8..12];
    if brand_in(major, AUDIO_BRANDS) {
        return None;
    }
    // The audio brand decides by itself: its compatible brands (`mp42`, `isom`) are the video kinds'
    if major == M4A_BRAND {
        return Some(Kind::M4a);
    }
    let compat = head[16..size.min(head.len())].as_chunks::<4>().0;
    let by = |b: &[u8]| -> Option<Kind> {
        if brand_in(b, HEIC_BRANDS) {
            Some(Kind::Heic)
        } else if brand_in(b, AVIF_BRANDS) {
            Some(Kind::Avif)
        } else if b == QT_BRAND {
            Some(Kind::QuickTime)
        } else if brand_in(b, MP4_BRANDS) {
            Some(Kind::Mp4)
        } else {
            None
        }
    };
    if let Some(k) = by(major) {
        return Some(k);
    }
    // A generic HEIF major brand (`mif1`) says "an image file"; the codec brand among the compatible ones says which.
    let generic = brand_in(major, HEIF_BRANDS);
    for want in [Kind::Heic, Kind::Avif] {
        if compat.iter().any(|b| by(b) == Some(want)) {
            return Some(want);
        }
    }
    if generic || compat.iter().any(|b| brand_in(b, HEIF_BRANDS)) {
        return Some(Kind::Heif);
    }
    if compat.contains(QT_BRAND) {
        return Some(Kind::QuickTime);
    }
    compat
        .iter()
        .any(|b| brand_in(b, MP4_BRANDS))
        .then_some(Kind::Mp4)
}

/// What the top-level walk found.
#[derive(Debug, Default)]
pub struct Layout {
    /// The `ftyp`, `moov` and `meta` boxes, whole, in file order.
    pub kept: Vec<u8>,
    /// How many `moov` boxes.
    pub moov: u32,
    /// How many `meta` boxes.
    pub meta: u32,
    /// How many top-level boxes.
    pub boxes: usize,
    /// A kept box did not fit in [`MAX_KEPT`]: `kept` is incomplete.
    pub over_cap: bool,
    /// The first [`MAX_SPANS`] top-level boxes: where each starts and how long it is (the layout a sender describes to
    /// its contact, FAMILY §4 step 1).
    pub spans: Vec<TopBox>,
}

/// Top-level boxes whose place the walk records in [`Layout::spans`].
pub const MAX_SPANS: usize = 16;

/// One top-level box: its type, where it starts, its size (header included) and its header's length.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TopBox {
    /// The four-character type.
    pub name: [u8; 4],
    /// Offset of its first byte in the file.
    pub offset: u64,
    /// Its size, header included.
    pub size: u64,
    /// Its header's length: 8, or 16 with a 64-bit size.
    pub header: u64,
}

impl TopBox {
    /// The offset just past its last byte.
    pub fn end(&self) -> u64 {
        self.offset + self.size
    }
}

/// The header of a top-level box at `off` in a file of `total` bytes, read from `h` (its 8 bytes, or 16 when the
/// 32-bit size is 1): the rules of the walk ([`Walker`]) for one box. `first`: it must be `ftyp`.
pub fn parse_header(h: &[u8], off: u64, total: u64, first: bool) -> Result<TopBox, String> {
    if h.len() < 8 {
        return Err(format!("the box header at offset {off} is cut short"));
    }
    let name = [h[4], h[5], h[6], h[7]];
    let shown = String::from_utf8_lossy(&name).escape_default().to_string();
    // Four printable characters (ISO/IEC 14496-12 §4.2); `©` (0xA9) appears in QuickTime metadata names.
    if !name.iter().all(|c| (0x20..=0x7E).contains(c) || *c == 0xA9) {
        return Err(format!("bytes at offset {off} are not a box"));
    }
    if first && &name != b"ftyp" {
        return Err(format!("the first box is '{shown}', not 'ftyp'"));
    }
    let size32 = u32::from_be_bytes([h[0], h[1], h[2], h[3]]);
    let (size, hlen) = match size32 {
        // The box runs to the end of the file.
        0 => (total.saturating_sub(off), 8),
        1 => {
            if h.len() < 16 {
                return Err(format!("the box header at offset {off} is cut short"));
            }
            (
                u64::from_be_bytes([h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]]),
                16,
            )
        }
        n => (u64::from(n), 8),
    };
    if size < hlen {
        return Err(format!(
            "box '{shown}' at offset {off} claims {size} bytes, less than its header"
        ));
    }
    match off.checked_add(size) {
        Some(end) if end <= total => {}
        _ => {
            return Err(format!(
                "box '{shown}' at offset {off} claims {size} bytes and runs past the end of the file ({total} bytes)"
            ));
        }
    }
    Ok(TopBox {
        name,
        offset: off,
        size,
        header: hlen,
    })
}

/// The walk of the top-level boxes, fed the file's bytes in order ([`Walker::feed`]), then [`Walker::finish`].
#[derive(Debug)]
pub struct Walker {
    total: u64,
    pos: u64,
    box_start: u64,
    hdr: Vec<u8>,
    body_left: u64,
    keep: bool,
    keep_bodies: bool,
    layout: Layout,
    problem: Option<String>,
}

impl Walker {
    /// A walk of a file of `total` bytes.
    pub fn new(total: u64) -> Self {
        Self {
            total,
            pos: 0,
            box_start: 0,
            hdr: Vec::with_capacity(16),
            body_left: 0,
            keep: false,
            keep_bodies: true,
            layout: Layout::default(),
            problem: None,
        }
    }

    /// A walk that only records where the boxes are ([`Layout::spans`], the counts), keeping no box's bytes: the
    /// sender's look at a video it encrypts (FAMILY §4 step 1).
    pub fn spans_only(total: u64) -> Self {
        Self {
            keep_bodies: false,
            ..Self::new(total)
        }
    }

    fn fail(&mut self, why: String) {
        if self.problem.is_none() {
            self.problem = Some(why);
        }
    }

    /// The next bytes of the file.
    pub fn feed(&mut self, mut data: &[u8]) {
        while !data.is_empty() && self.problem.is_none() {
            if self.body_left > 0 {
                let n = usize::try_from(self.body_left)
                    .unwrap_or(usize::MAX)
                    .min(data.len());
                if self.keep {
                    self.keep_bytes(&data[..n]);
                }
                self.body_left -= n as u64;
                self.pos += n as u64;
                data = &data[n..];
                continue;
            }
            // A header: 8 bytes, 16 when the 32-bit size is 1 (a 64-bit size follows the type).
            if self.hdr.is_empty() {
                self.box_start = self.pos;
            }
            let want = if self.hdr.len() >= 4 && self.hdr[..4] == 1u32.to_be_bytes() {
                16
            } else {
                8
            };
            let n = (want - self.hdr.len()).min(data.len());
            self.hdr.extend_from_slice(&data[..n]);
            self.pos += n as u64;
            data = &data[n..];
            if self.hdr.len() == 8 && self.hdr[..4] == 1u32.to_be_bytes() {
                continue;
            }
            if self.hdr.len() == want {
                self.start_box();
            }
        }
    }

    fn keep_bytes(&mut self, b: &[u8]) {
        if self.layout.kept.len() + b.len() > MAX_KEPT {
            self.layout.over_cap = true;
            self.keep = false;
            return;
        }
        self.layout.kept.extend_from_slice(b);
    }

    fn start_box(&mut self) {
        let h = std::mem::take(&mut self.hdr);
        let b = match parse_header(&h, self.box_start, self.total, self.layout.boxes == 0) {
            Ok(b) => b,
            Err(why) => return self.fail(why),
        };
        self.layout.boxes += 1;
        if self.layout.boxes > MAX_TOP_BOXES {
            return self.fail(format!("more than {MAX_TOP_BOXES} top-level boxes"));
        }
        if self.layout.spans.len() < MAX_SPANS {
            self.layout.spans.push(b);
        }
        match &b.name {
            b"moov" => self.layout.moov += 1,
            b"meta" => self.layout.meta += 1,
            _ => {}
        }
        self.keep = self.keep_bodies && matches!(&b.name, b"ftyp" | b"moov" | b"meta");
        if self.keep {
            self.keep_bytes(&h);
        }
        self.body_left = b.size - b.header;
    }

    /// The end of the file: the walk's result, or why the box tree is broken.
    pub fn finish(mut self) -> Result<Layout, String> {
        if let Some(p) = self.problem.take() {
            return Err(p);
        }
        if !self.hdr.is_empty() {
            return Err(format!(
                "{} bytes at the end of the file are not a box",
                self.hdr.len()
            ));
        }
        if self.body_left > 0 || self.pos != self.total {
            return Err(format!(
                "the file ended after {} of {} bytes",
                self.pos, self.total
            ));
        }
        if self.layout.boxes == 0 {
            return Err("no boxes".into());
        }
        Ok(self.layout)
    }
}

/// The result of the structure check.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// The box tree and the content's description parsed.
    Parsed,
    /// The container is broken, or its brand and content disagree.
    Malformed(String),
    /// It could not be checked whole (too large to hold, or its description over [`MAX_KEPT`]).
    Unverified(String),
}

impl Outcome {
    /// The report's finding (none when it parsed).
    pub fn finding(&self, kind: Kind) -> Option<Finding> {
        match self {
            Outcome::Parsed => None,
            Outcome::Malformed(why) => Some(Finding::new(
                "malformed_media",
                Severity::Threat,
                format!("{} container is broken: {why}", kind.mime()),
            )),
            Outcome::Unverified(why) => Some(Finding::new(
                "media_unverified",
                Severity::Warn,
                format!("{} container was not checked whole: {why}", kind.mime()),
            )),
        }
    }
}

/// The deep check of a walked file of `total` bytes of `kind` (a photo or a video kind of [`Kind::is_media`]):
/// `walk` is [`Walker::finish`], `whole` the file when it is in memory whole (a photo's items are located in it).
pub fn check(
    kind: Kind,
    walk: Result<Layout, String>,
    whole: Option<&[u8]>,
    total: u64,
) -> Outcome {
    check_with_length(kind, walk, whole, total).0
}

/// [`check`], and the length of a video or a voice message whose container parsed: its longest track, in ms (D-218),
/// so a receiver shows the length of a voice message nobody described. `None` for a photo, for anything that did not
/// parse, and for a track without a length or longer than [`MAX_LENGTH_MS`].
pub fn check_with_length(
    kind: Kind,
    walk: Result<Layout, String>,
    whole: Option<&[u8]>,
    total: u64,
) -> (Outcome, Option<u64>) {
    let layout = match walk {
        Ok(l) => l,
        Err(why) => return (Outcome::Malformed(why), None),
    };
    if kind.is_photo_container() {
        if layout.meta != 1 {
            return (
                Outcome::Malformed(format!(
                    "a photo has one 'meta' box at the top level, this file has {} (brand and content disagree)",
                    layout.meta
                )),
                None,
            );
        }
        let Some(data) = whole else {
            return (
                Outcome::Unverified("too large to hold in memory".into()),
                None,
            );
        };
        (photo(kind, data, &layout.kept), None)
    } else {
        if layout.moov != 1 {
            return (
                Outcome::Malformed(format!(
                    "a video has one 'moov' box, this file has {} (brand and content disagree)",
                    layout.moov
                )),
                None,
            );
        }
        if layout.over_cap {
            return (
                Outcome::Unverified(format!("its movie box is over {} MiB", MAX_KEPT >> 20)),
                None,
            );
        }
        let (parsed, length) = movie(&layout.kept, total);
        if kind == Kind::M4a && parsed == Outcome::Parsed {
            let only = audio_only(&layout.kept);
            let length = length.filter(|_| only == Outcome::Parsed);
            return (only, length);
        }
        (parsed, length)
    }
}

/// The longest length [`check_with_length`] reports: a day, the bound of a described length (PROTOCOL §27.1).
pub const MAX_LENGTH_MS: u64 = 86_400_000;

/// The longest track's length in ms, from each track's media header (`mdhd`: its duration over its timescale).
fn length_ms(ctx: &mp4parse::MediaContext) -> Option<u64> {
    ctx.tracks
        .iter()
        .filter_map(|t| {
            let (d, s) = (t.duration?.0, t.timescale?.0);
            if s == 0 {
                return None;
            }
            u64::try_from(u128::from(d) * 1000 / u128::from(s)).ok()
        })
        .max()
        .filter(|ms| *ms > 0 && *ms <= MAX_LENGTH_MS)
}

/// A voice message carries sound and nothing else (D-165): every track of an `M4A ` file is an audio track, so the
/// brand and the content agree, as for a photo's `meta` and a video's `moov`.
fn audio_only(kept: &[u8]) -> Outcome {
    let Ok(ctx) = read_movie(kept) else {
        return Outcome::Malformed("movie box".into());
    };
    match ctx
        .tracks
        .iter()
        .find(|t| t.track_type != mp4parse::TrackType::Audio)
    {
        Some(t) => Outcome::Malformed(format!(
            "an audio file has audio tracks only, track {} is not one (brand and content disagree)",
            t.id
        )),
        None => Outcome::Parsed,
    }
}

/// A photo's deep check: `mp4parse` over the whole file, then what its items may be ([`crate::photo_items`], D-226)
/// over the kept `meta` box.
fn photo(kind: Kind, data: &[u8], kept: &[u8]) -> Outcome {
    use mp4parse::{Error, ParseStrictness, Status};
    // The same boxes `read_avif` reads in `data`: the walk kept every top-level `meta` and `moov`
    if let Err(why) = crate::media_tables::photo(kept) {
        return Outcome::Malformed(format!("photo items: {why}"));
    }
    let parsed = match mp4parse::read_avif(&mut Cursor::new(data), ParseStrictness::Permissive) {
        Ok(_) => Outcome::Parsed,
        // mp4parse types AV1 items only: for a HEVC-coded primary item it stops here, after the box tree, the item
        // information, properties and associations, and the primary item's locations inside the file were read.
        Err(Error::InvalidData(Status::ImageItemType)) if kind != Kind::Avif => Outcome::Parsed,
        Err(e) => Outcome::Malformed(format!("photo items: {e}")),
    };
    match parsed {
        Outcome::Parsed => match crate::photo_items::check(kept) {
            Ok(()) => Outcome::Parsed,
            Err(why) => Outcome::Unverified(why),
        },
        other => other,
    }
}

/// `mp4parse` over a movie's kept top-level boxes, once [`crate::media_tables::movie`] found every table it sizes by a
/// count held to its box's bytes. `Err` says why, in words for the report.
pub(crate) fn read_movie(kept: &[u8]) -> Result<mp4parse::MediaContext, String> {
    crate::media_tables::movie(kept)?;
    mp4parse::read_mp4(&mut Cursor::new(kept)).map_err(|e| e.to_string())
}

/// The movie box's deep check, and the length it read when it parsed.
fn movie(kept: &[u8], total: u64) -> (Outcome, Option<u64>) {
    let ctx = match read_movie(kept) {
        Ok(c) => c,
        Err(e) => return (Outcome::Malformed(format!("movie box: {e}")), None),
    };
    if ctx.tracks.is_empty() {
        return (Outcome::Malformed("the movie has no tracks".into()), None);
    }
    for t in ctx.tracks.iter() {
        if let Some(stco) = &t.stco
            && let Some(bad) = stco.offsets.iter().find(|o| **o >= total)
        {
            return (
                Outcome::Malformed(format!(
                    "track {} points at offset {bad}, past the end of the file ({total} bytes)",
                    t.id
                )),
                None,
            );
        }
    }
    (Outcome::Parsed, length_ms(&ctx))
}

/// The top-level boxes of a file of `total` bytes, as early play found them by hopping from header to header
/// (FAMILY §4 steps 2–4, D-166): they follow one another from offset 0 to the end, the first is `ftyp`, and there is
/// one `moov`. The same rules as the whole walk ([`Walker`]), for a file read only at its box headers.
pub fn check_boxes(boxes: &[TopBox], total: u64) -> Result<(), String> {
    let Some(first) = boxes.first() else {
        return Err("no boxes".into());
    };
    if &first.name != b"ftyp" || first.offset != 0 {
        return Err("the first box is not 'ftyp'".into());
    }
    if boxes.len() > MAX_TOP_BOXES {
        return Err(format!("more than {MAX_TOP_BOXES} top-level boxes"));
    }
    let mut at = 0;
    for b in boxes {
        if b.offset != at || b.size < b.header || b.end() > total {
            return Err(format!(
                "the box at offset {} does not follow the one before",
                b.offset
            ));
        }
        at = b.end();
    }
    if at != total {
        return Err(format!("the file ended after {at} of {total} bytes"));
    }
    let moov = boxes.iter().filter(|b| &b.name == b"moov").count();
    if moov != 1 {
        return Err(format!(
            "a video has one 'moov' box, this file has {moov} (brand and content disagree)"
        ));
    }
    Ok(())
}

/// Early play's check of a video before a player sees any of it (FAMILY §4 step 4, D-166): the box layout of
/// [`check_boxes`], a video brand in `ftyp` (QuickTime or MP4: a photo or anything else never plays), and `mp4parse`
/// over the movie box with every chunk offset inside the file, the same deep check as the whole-file check's
/// ([`check`]). `ftyp` and `moov` are those boxes' bytes, headers included.
pub fn check_index(boxes: &[TopBox], ftyp: &[u8], moov: &[u8], total: u64) -> Outcome {
    if let Err(why) = check_boxes(boxes, total) {
        return Outcome::Malformed(why);
    }
    match kind_of_ftyp(ftyp) {
        Some(Kind::QuickTime | Kind::Mp4) => {}
        _ => return Outcome::Malformed("not a video by its brand".into()),
    }
    if moov.len() > MAX_KEPT {
        return Outcome::Unverified(format!("its movie box is over {} MiB", MAX_KEPT >> 20));
    }
    let mut kept = Vec::with_capacity(ftyp.len() + moov.len());
    kept.extend_from_slice(ftyp);
    kept.extend_from_slice(moov);
    movie(&kept, total).0
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A box: size, type, payload.
    pub(crate) fn bx(name: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = ((payload.len() + 8) as u32).to_be_bytes().to_vec();
        b.extend_from_slice(name);
        b.extend_from_slice(payload);
        b
    }

    /// A full box: version and flags, then the payload.
    fn full(name: &[u8; 4], version: u8, payload: &[u8]) -> Vec<u8> {
        let mut p = vec![version, 0, 0, 0];
        p.extend_from_slice(payload);
        bx(name, &p)
    }

    pub(crate) fn ftyp(major: &[u8; 4], compat: &[&[u8; 4]]) -> Vec<u8> {
        let mut p = major.to_vec();
        p.extend_from_slice(&0u32.to_be_bytes());
        for c in compat {
            p.extend_from_slice(*c);
        }
        bx(b"ftyp", &p)
    }

    /// A minimal QuickTime movie: one video track of one sample, its chunk at `chunk_at`, then `mdat`.
    pub(crate) fn movie_file(chunk_at: Option<u32>) -> Vec<u8> {
        let ft = ftyp(b"qt  ", &[b"qt  "]);
        let mdat = bx(b"mdat", &[0x11; 64]);
        // The sample's offset: the first byte of mdat's payload, after ftyp and mdat's header.
        let at = chunk_at.unwrap_or((ft.len() + 8) as u32);
        // Full boxes with their version and flags (zero) at the front, laid out as ISO/IEC 14496-12 version 0.
        let unity = [0x0001_0000u32, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000];
        let put = |b: &mut [u8], at: usize, v: u32| b[at..at + 4].copy_from_slice(&v.to_be_bytes());
        let mut mvhd = vec![0u8; 100];
        put(&mut mvhd, 12, 600); // timescale
        put(&mut mvhd, 16, 600); // duration
        put(&mut mvhd, 20, 0x0001_0000); // rate
        mvhd[24..26].copy_from_slice(&0x0100u16.to_be_bytes()); // volume
        for (i, v) in unity.iter().enumerate() {
            put(&mut mvhd, 36 + i * 4, *v);
        }
        put(&mut mvhd, 96, 2); // next track ID
        let mut tkhd = vec![0u8; 84];
        put(&mut tkhd, 12, 1); // track ID
        put(&mut tkhd, 20, 600); // duration
        for (i, v) in unity.iter().enumerate() {
            put(&mut tkhd, 40 + i * 4, *v);
        }
        put(&mut tkhd, 76, 64 << 16); // width
        put(&mut tkhd, 80, 48 << 16); // height
        let mut mdhd = vec![0u8; 24];
        put(&mut mdhd, 12, 600);
        put(&mut mdhd, 16, 600);
        mdhd[20..22].copy_from_slice(&0x55c4u16.to_be_bytes()); // language: und
        let mut hdlr = vec![0u8; 4];
        hdlr.extend_from_slice(b"vide");
        hdlr.extend_from_slice(&[0; 12]);
        hdlr.extend_from_slice(b"Video\0");
        // A visual sample entry of a codec mp4parse does not know (`hvc1`): skipped, as in a phone's video.
        let mut entry = vec![0u8; 6];
        entry.extend_from_slice(&1u16.to_be_bytes()); // data reference index
        entry.extend_from_slice(&[0; 16]);
        entry.extend_from_slice(&64u16.to_be_bytes());
        entry.extend_from_slice(&48u16.to_be_bytes());
        entry.extend_from_slice(&0x0048_0000u32.to_be_bytes());
        entry.extend_from_slice(&0x0048_0000u32.to_be_bytes());
        entry.extend_from_slice(&[0; 4]);
        entry.extend_from_slice(&1u16.to_be_bytes());
        entry.extend_from_slice(&[0; 32]);
        entry.extend_from_slice(&0x0018u16.to_be_bytes());
        entry.extend_from_slice(&0xFFFFu16.to_be_bytes());
        let mut stsd = 1u32.to_be_bytes().to_vec();
        stsd.extend(bx(b"hvc1", &entry));
        let mut stts = 1u32.to_be_bytes().to_vec();
        stts.extend_from_slice(&1u32.to_be_bytes());
        stts.extend_from_slice(&600u32.to_be_bytes());
        let mut stsc = 1u32.to_be_bytes().to_vec();
        for v in [1u32, 1, 1] {
            stsc.extend_from_slice(&v.to_be_bytes());
        }
        let mut stsz = 64u32.to_be_bytes().to_vec();
        stsz.extend_from_slice(&1u32.to_be_bytes());
        let mut stco = 1u32.to_be_bytes().to_vec();
        stco.extend_from_slice(&at.to_be_bytes());
        let stbl = [
            full(b"stsd", 0, &stsd),
            full(b"stts", 0, &stts),
            full(b"stsc", 0, &stsc),
            full(b"stsz", 0, &stsz),
            full(b"stco", 0, &stco),
        ]
        .concat();
        let minf = bx(b"minf", &bx(b"stbl", &stbl));
        let mdia = bx(
            b"mdia",
            &[
                full(b"mdhd", 0, &mdhd[4..]),
                full(b"hdlr", 0, &hdlr[..]),
                minf,
            ]
            .concat(),
        );
        let trak = bx(b"trak", &[full(b"tkhd", 0, &tkhd[4..]), mdia].concat());
        let moov = bx(b"moov", &[full(b"mvhd", 0, &mvhd[4..]), trak].concat());
        [ft, mdat, moov].concat()
    }

    fn walk(data: &[u8], step: usize) -> Result<Layout, String> {
        let mut w = Walker::new(data.len() as u64);
        for c in data.chunks(step.max(1)) {
            w.feed(c);
        }
        w.finish()
    }

    fn outcome(data: &[u8]) -> Outcome {
        let kind = kind_of_ftyp(data).expect("an ISO BMFF fixture");
        check(kind, walk(data, 7), Some(data), data.len() as u64)
    }

    fn fixture(file: &str) -> Vec<u8> {
        let p = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/corpus/media")
            .join(file);
        std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
    }

    /// The camera's HEVC 10-bit HLG video (`tests/corpus/media/README.md`): a QuickTime movie, `moov` at the end.
    #[test]
    fn the_cameras_video_parses() {
        let v = fixture("video-hdr.mov");
        assert_eq!(kind_of_ftyp(&v), Some(Kind::QuickTime));
        let l = walk(&v, 65_536).unwrap();
        assert_eq!((l.moov, l.meta), (1, 0));
        assert_eq!(
            check(Kind::QuickTime, walk(&v, 4096), None, v.len() as u64),
            Outcome::Parsed
        );
        // Cut anywhere in its last box, it is malformed
        let cut = &v[..v.len() - 100];
        assert!(matches!(
            check(Kind::QuickTime, walk(cut, 4096), None, cut.len() as u64),
            Outcome::Malformed(_)
        ));
    }

    /// The phone's voice message (`tests/corpus/media/README.md`): AAC in MPEG-4 audio, `moov` first.
    #[test]
    fn a_voice_message_parses_and_carries_audio_only() {
        let v = fixture("voice.m4a");
        assert_eq!(kind_of_ftyp(&v), Some(Kind::M4a));
        assert_eq!(Kind::M4a.mime(), "audio/mp4");
        assert_eq!(
            check(Kind::M4a, walk(&v, 4096), None, v.len() as u64),
            Outcome::Parsed
        );
        let cut = &v[..v.len() - 100];
        assert!(matches!(
            check(Kind::M4a, walk(cut, 4096), None, cut.len() as u64),
            Outcome::Malformed(_)
        ));
        // A video under the audio brand: brand and content disagree (negative control: without `audio_only` it parses)
        let mut disguised = movie_file(None);
        let ft = ftyp(b"qt  ", &[b"qt  "]);
        let m4a = ftyp(b"M4A ", &[b"M4A "]);
        assert_eq!(ft.len(), m4a.len());
        disguised[..m4a.len()].copy_from_slice(&m4a);
        assert_eq!(kind_of_ftyp(&disguised), Some(Kind::M4a));
        let len = disguised.len() as u64;
        assert_eq!(
            check(Kind::QuickTime, walk(&disguised, 4096), None, len),
            Outcome::Parsed
        );
        match check(Kind::M4a, walk(&disguised, 4096), None, len) {
            Outcome::Malformed(why) => assert!(why.contains("audio tracks only"), "{why}"),
            o => panic!("{o:?}"),
        }
    }

    /// D-218: the length of a voice message, a video message and a camera video, read from their own containers as
    /// `ffprobe` reads them (2.090667 s, 1.0 s, 2.0 s, the longest track); none for a photo or a broken container.
    #[test]
    fn the_length_is_read_from_a_parsed_container_only() {
        let length = |kind: Kind, data: &[u8]| {
            check_with_length(kind, walk(data, 4096), Some(data), data.len() as u64)
        };
        let v = fixture("voice.m4a");
        assert_eq!(length(Kind::M4a, &v), (Outcome::Parsed, Some(2090)));
        let (o, ms) = length(Kind::Mp4, &fixture("circle.mp4"));
        assert_eq!(o, Outcome::Parsed);
        assert!(ms.is_some_and(|ms| (1000..1100).contains(&ms)), "{ms:?}");
        let (o, ms) = length(Kind::QuickTime, &fixture("video-hdr.mov"));
        assert_eq!(o, Outcome::Parsed);
        assert!(ms.is_some_and(|ms| (2000..2100).contains(&ms)), "{ms:?}");
        assert_eq!(
            length(Kind::Heic, &fixture("photo.heic")),
            (Outcome::Parsed, None)
        );
        let cut = &v[..v.len() - 100];
        assert!(matches!(
            length(Kind::M4a, cut),
            (Outcome::Malformed(_), None)
        ));
        // A video under the audio brand is refused, and says no length
        let mut disguised = movie_file(None);
        let m4a = ftyp(b"M4A ", &[b"M4A "]);
        disguised[..m4a.len()].copy_from_slice(&m4a);
        assert!(matches!(
            length(Kind::M4a, &disguised),
            (Outcome::Malformed(_), None)
        ));
        // The synthetic movie: 600 units at 600 a second in its media header is one second
        let m = movie_file(None);
        assert_eq!(length(Kind::QuickTime, &m).1, Some(1000));
    }

    /// The camera's HEIC photo: items in a 'meta' box, a grid of HEVC tiles.
    #[test]
    fn the_cameras_photo_parses() {
        let p = fixture("photo.heic");
        assert_eq!(kind_of_ftyp(&p), Some(Kind::Heic));
        assert_eq!(
            check(Kind::Heic, walk(&p, 4096), Some(&p), p.len() as u64),
            Outcome::Parsed
        );
        // Without the whole file in memory it is not vouched for
        assert!(matches!(
            check(Kind::Heic, walk(&p, 4096), None, p.len() as u64),
            Outcome::Unverified(_)
        ));
        let cut = &p[..p.len() - 1];
        assert!(matches!(
            check(Kind::Heic, walk(cut, 4096), Some(cut), cut.len() as u64),
            Outcome::Malformed(_)
        ));
    }

    /// A 1.9 KB voice message whose time-to-sample table claims 1,986,622,208 entries of 8 bytes, 15.9 GB that
    /// `mp4parse` would reserve before reading one (`tests/corpus/media/stts-count.m4a`): the table check refuses it
    /// before `mp4parse` runs. The camera's files pass the same check.
    #[test]
    fn a_table_count_its_box_cannot_hold_is_refused_before_parsing() {
        let v = fixture("stts-count.m4a");
        assert_eq!(kind_of_ftyp(&v), Some(Kind::M4a));
        let kept = walk(&v, 4096).unwrap().kept;
        let why = crate::media_tables::movie(&kept).unwrap_err();
        assert!(why.contains("'stts' claims 1986622208 entries"), "{why}");
        match check(Kind::M4a, walk(&v, 4096), None, v.len() as u64) {
            Outcome::Malformed(why) => assert!(
                why.contains("'stts' claims 1986622208 entries"),
                "refused by mp4parse, not before it: {why}"
            ),
            o => panic!("{o:?}"),
        }
        assert!(crate::movie_tracks::check(&kept).is_err());
        for (file, kind) in [
            ("voice.m4a", Kind::M4a),
            ("circle.mp4", Kind::Mp4),
            ("video-hdr.mov", Kind::QuickTime),
        ] {
            let f = fixture(file);
            let kept = walk(&f, 4096).unwrap().kept;
            assert_eq!(crate::media_tables::movie(&kept), Ok(()), "{file}");
            assert_eq!(
                check(kind, walk(&f, 4096), None, f.len() as u64),
                Outcome::Parsed,
                "{file}"
            );
        }
        let p = fixture("photo.heic");
        let kept = walk(&p, 4096).unwrap().kept;
        assert_eq!(crate::media_tables::photo(&kept), Ok(()));
    }

    #[test]
    fn brands() {
        let k = |major: &[u8; 4], compat: &[&[u8; 4]]| kind_of_ftyp(&ftyp(major, compat));
        assert_eq!(k(b"heic", &[b"mif1", b"heic"]), Some(Kind::Heic));
        assert_eq!(k(b"mif1", &[b"mif1", b"heic"]), Some(Kind::Heic));
        assert_eq!(k(b"mif1", &[b"mif1", b"miaf"]), Some(Kind::Heif));
        assert_eq!(k(b"avif", &[b"mif1", b"avif"]), Some(Kind::Avif));
        assert_eq!(k(b"mif1", &[b"avif"]), Some(Kind::Avif));
        assert_eq!(k(b"qt  ", &[b"qt  "]), Some(Kind::QuickTime));
        assert_eq!(
            k(b"isom", &[b"isom", b"iso2", b"avc1", b"mp41"]),
            Some(Kind::Mp4)
        );
        assert_eq!(k(b"mp42", &[b"isom"]), Some(Kind::Mp4));
        assert_eq!(k(b"M4V ", &[b"M4V ", b"mp42"]), Some(Kind::Mp4));
        assert_eq!(k(b"XAVC", &[b"XAVC", b"mp42", b"iso2"]), Some(Kind::Mp4));
        // A voice message is audio whatever its compatible brands say; an audiobook, a protected song and unknown
        // brands stay unknown
        assert_eq!(k(b"M4A ", &[b"M4A ", b"mp42", b"isom"]), Some(Kind::M4a));
        assert_eq!(k(b"M4B ", &[b"M4B ", b"mp42", b"isom"]), None);
        assert_eq!(k(b"M4P ", &[b"M4P ", b"mp42"]), None);
        assert_eq!(k(b"abcd", &[b"efgh"]), None);
        // Not an ftyp box, or a size that cannot be one
        assert_eq!(kind_of_ftyp(b"\0\0\0\x18moovheicmif1heic"), None);
        let mut odd = ftyp(b"heic", &[b"mif1"]);
        odd[3] = 0x15;
        assert_eq!(kind_of_ftyp(&odd), None);
        let mut huge = ftyp(b"heic", &[b"mif1"]);
        huge[..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        assert_eq!(kind_of_ftyp(&huge), None);
    }

    #[test]
    fn a_movie_walks_and_parses_in_any_slices() {
        let m = movie_file(None);
        for step in [1, 3, 8, 16, 4096] {
            let l = walk(&m, step).unwrap();
            assert_eq!((l.moov, l.meta, l.boxes), (1, 0, 3), "{step}");
        }
        assert_eq!(outcome(&m), Outcome::Parsed);
    }

    #[test]
    fn a_large_size_box_and_a_box_to_the_end_are_walked() {
        let ft = ftyp(b"qt  ", &[b"qt  "]);
        let mut big = 1u32.to_be_bytes().to_vec();
        big.extend_from_slice(b"free");
        big.extend_from_slice(&(16u64 + 5).to_be_bytes());
        big.extend_from_slice(b"12345");
        let mut to_end = 0u32.to_be_bytes().to_vec();
        to_end.extend_from_slice(b"mdat");
        to_end.extend_from_slice(&[7; 33]);
        let f = [ft, big, to_end].concat();
        assert_eq!(walk(&f, 5).unwrap().boxes, 3);
    }

    /// The negative tests of D-159: each one must fail with its rule taken out.
    #[test]
    fn a_truncated_box_tree_is_malformed() {
        let m = movie_file(None);
        for cut in [m.len() - 1, m.len() - 40, 30, 21] {
            let short = &m[..cut];
            let o = check(
                Kind::QuickTime,
                walk(short, 9),
                Some(short),
                short.len() as u64,
            );
            assert!(matches!(o, Outcome::Malformed(_)), "{cut}: {o:?}");
            // The walk alone, so mp4parse cannot be what catches it
            assert!(
                walk(short, 9).is_err(),
                "{cut}: the walk accepted a cut file"
            );
        }
        // A size smaller than the header, and a 64-bit size past the end
        let mut tiny = ftyp(b"qt  ", &[b"qt  "]);
        tiny.extend_from_slice(&4u32.to_be_bytes());
        tiny.extend_from_slice(b"free");
        assert!(walk(&tiny, 4).unwrap_err().contains("less than its header"));
        let mut big = ftyp(b"qt  ", &[b"qt  "]);
        big.extend_from_slice(&1u32.to_be_bytes());
        big.extend_from_slice(b"mdat");
        big.extend_from_slice(&u64::MAX.to_be_bytes());
        assert!(walk(&big, 4).unwrap_err().contains("past the end"));
        // A 64-bit size past the end that does not overflow the offset
        let mut long = ftyp(b"qt  ", &[b"qt  "]);
        long.extend_from_slice(&1u32.to_be_bytes());
        long.extend_from_slice(b"mdat");
        long.extend_from_slice(&1000u64.to_be_bytes());
        long.extend_from_slice(&[0; 16]);
        assert!(walk(&long, 4).unwrap_err().contains("past the end"));
        // Bytes after the last box
        let mut tail = movie_file(None);
        tail.extend_from_slice(&[0, 0, 0]);
        assert!(walk(&tail, 64).unwrap_err().contains("not a box"));
    }

    #[test]
    fn an_overlapping_box_tree_is_malformed() {
        // The track box inside the movie box claims more bytes than the movie box holds: mp4parse refuses it.
        let mut m = movie_file(None);
        let trak = m.windows(4).position(|w| w == b"trak").unwrap() - 4;
        let size = u32::from_be_bytes(m[trak..trak + 4].try_into().unwrap());
        m[trak..trak + 4].copy_from_slice(&(size + 64).to_be_bytes());
        assert!(walk(&m, 11).is_ok(), "the top level is intact");
        assert!(
            matches!(outcome(&m), Outcome::Malformed(_)),
            "{:?}",
            outcome(&m)
        );
        // A chunk offset past the end of the file
        let far = movie_file(Some(1 << 30));
        assert!(matches!(outcome(&far), Outcome::Malformed(w) if w.contains("past the end")));
    }

    #[test]
    fn a_wrong_brand_is_malformed() {
        // A movie whose ftyp says HEIC: a photo needs its 'meta' box
        let mut m = movie_file(None);
        let heic = ftyp(b"heic", &[b"heic"]);
        let qt = ftyp(b"qt  ", &[b"qt  "]);
        assert_eq!(heic.len(), qt.len());
        m[..heic.len()].copy_from_slice(&heic);
        assert_eq!(kind_of_ftyp(&m), Some(Kind::Heic));
        assert!(matches!(outcome(&m), Outcome::Malformed(w) if w.contains("'meta'")));
        // A photo-shaped file (one 'meta' box) with an image brand mp4parse finds no image in
        let mut p = ftyp(b"heic", &[b"heic"]);
        p.extend(full(
            b"meta",
            0,
            &full(
                b"hdlr",
                0,
                &[
                    0, 0, 0, 0, b'p', b'i', b'c', b't', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                ],
            ),
        ));
        assert!(
            matches!(outcome(&p), Outcome::Malformed(_)),
            "{:?}",
            outcome(&p)
        );
        // The first box is not ftyp
        let mut moved = bx(b"free", &[0; 8]);
        moved.extend(movie_file(None));
        assert!(walk(&moved, 8).unwrap_err().contains("not 'ftyp'"));
    }

    #[test]
    fn a_movie_box_over_the_cap_is_unverified_not_parsed() {
        let mut w = Walker::new(16 + 8 + MAX_KEPT as u64);
        w.feed(&ftyp(b"qt  ", &[]));
        let mut h = ((MAX_KEPT + 8) as u32).to_be_bytes().to_vec();
        h.extend_from_slice(b"moov");
        w.feed(&h);
        w.feed(&vec![0; MAX_KEPT]);
        let l = w.finish().unwrap();
        assert!(l.over_cap);
        assert!(matches!(
            check(Kind::QuickTime, Ok(l), None, 0),
            Outcome::Unverified(_)
        ));
    }

    #[test]
    fn the_spans_walk_records_where_the_boxes_are_and_keeps_no_bytes() {
        let f = movie_file(None);
        let mut w = Walker::spans_only(f.len() as u64);
        for piece in f.chunks(5) {
            w.feed(piece);
        }
        let l = w.finish().unwrap();
        assert!(l.kept.is_empty());
        let names: Vec<&[u8; 4]> = l.spans.iter().map(|b| &b.name).collect();
        assert_eq!(names, [b"ftyp", b"mdat", b"moov"]);
        assert_eq!(l.spans[0].offset, 0);
        assert_eq!(l.spans[2].end(), f.len() as u64);
        // The hop walk's rules agree with the walk's
        assert_eq!(check_boxes(&l.spans, f.len() as u64), Ok(()));
        let moov = l.spans[2];
        let o = moov.offset as usize;
        assert_eq!(
            check_index(
                &l.spans,
                &f[..l.spans[0].size as usize],
                &f[o..],
                f.len() as u64
            ),
            Outcome::Parsed
        );
    }

    #[test]
    fn the_hop_walks_rules_refuse_what_the_walk_refuses() {
        let f = movie_file(None);
        let total = f.len() as u64;
        let mut w = Walker::spans_only(total);
        w.feed(&f);
        let spans = w.finish().unwrap().spans;
        let ftyp_bytes = &f[..spans[0].size as usize];
        let moov_bytes = &f[spans[2].offset as usize..];
        // A header: shorter than itself, past the end, not a box, not ftyp first, a 64-bit size cut short
        assert!(parse_header(&[0, 0, 0, 4, b'f', b't', b'y', b'p'], 0, 100, true).is_err());
        assert!(parse_header(&[0, 0, 0, 200, b'f', b't', b'y', b'p'], 0, 100, true).is_err());
        assert!(parse_header(&[0, 0, 0, 8, 0, 1, 2, 3], 8, 100, false).is_err());
        assert!(parse_header(&[0, 0, 0, 8, b'f', b'r', b'e', b'e'], 0, 100, true).is_err());
        assert!(parse_header(&[0, 0, 0, 1, b'm', b'd', b'a', b't', 0, 0], 8, 100, false).is_err());
        let big = [0, 0, 0, 1, b'm', b'd', b'a', b't', 0, 0, 0, 0, 0, 0, 0, 92];
        assert_eq!(parse_header(&big, 8, 100, false).unwrap().header, 16);
        // A gap, an overlap, a short end, no moov, two moov
        let mut gap = spans.clone();
        gap[2].offset += 1;
        let mut short = spans.clone();
        short.pop();
        let mut two = spans.clone();
        two[1].name = *b"moov";
        for (what, s) in [("gap", gap), ("short", short), ("two moov", two)] {
            assert!(check_boxes(&s, total).is_err(), "{what}");
        }
        assert!(check_boxes(&[], total).is_err());
        // A photo's brand on a movie, and a movie box mp4parse refuses
        let heic = ftyp(b"heic", &[b"mif1"]);
        assert!(matches!(
            check_index(&spans, &heic, moov_bytes, total),
            Outcome::Malformed(_)
        ));
        let mut broken = moov_bytes.to_vec();
        broken[8..12].copy_from_slice(&0x00FF_FFF0u32.to_be_bytes());
        assert!(matches!(
            check_index(&spans, ftyp_bytes, &broken, total),
            Outcome::Malformed(_)
        ));
    }
}
