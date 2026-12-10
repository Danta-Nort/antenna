// SPDX-License-Identifier: AGPL-3.0-only
//! What a HEIF, HEIC or AVIF photo may carry before any decoder sees it (D-226): the item types a camera writes, a
//! bounded number of items, and colour profiles of a bounded size.
//!
//! [`crate::media`] checks a photo's structure with `mp4parse`, which reads the item boxes but types only AV1 items: a
//! HEVC photo passes at its primary item's type, and nothing there looks at what the other items are. The OS's image
//! decoders then open the file (on the iPhone and the Mac out of the app's process first, D-226), and they open every
//! item type they know: JPEG, JPEG 2000, uncompressed or overlay items inside a HEIF are each a decoder of their own,
//! and none of them is what a camera writes. This step reads the item information (`iinf`/`infe`) and the property
//! container (`iprp`/`ipco`) of the `meta` box that `mp4parse` already parsed, and refuses a photo that carries:
//! - an item whose type is not in [`ITEM_TYPES`] (an item entry before version 2 has no type and is refused too);
//! - more than [`MAX_ITEMS`] items;
//! - an ICC profile (`colr` of type `prof` or `rICC`) over [`MAX_ICC`] bytes.
//!
//! A refusal is `media_unverified`: the file is not passed to the decoders and goes to the owner like any photo the
//! check could not vouch for. This step only refuses; it never rewrites the file. It is our own reading of ISO/IEC
//! 14496-12 §8.11 and ISO/IEC 23008-12 §9, small on purpose, with a negative test for each rule below.

/// Item types a camera photo carries: HEVC and AV1 coded images, grids of tiles, an identity derivation, a gain map's
/// tone map (ISO 21496-1), EXIF and XMP metadata.
pub const ITEM_TYPES: &[&[u8; 4]] = &[
    b"hvc1", b"av01", b"grid", b"iden", b"tmap", b"Exif", b"mime",
];

/// Items in one photo. A 48-megapixel phone photo is a grid of about 200 tiles, with its gain map's and depth map's
/// tiles, a thumbnail and its metadata: well under a thousand.
pub const MAX_ITEMS: usize = 2048;

/// Bytes of one embedded ICC profile. A camera's Display P3 or sRGB profile is under 4 KiB; the largest common
/// profile with lookup tables (ICC's sRGB v4 preference profile) is about 60 KiB.
pub const MAX_ICC: usize = 64 << 10;

/// One box inside another: its type and its payload.
pub(crate) type Child<'a> = ([u8; 4], &'a [u8]);

/// The boxes laid end to end in `b`, each size covering its header and ending inside `b` (a size of 0 runs to the end).
pub(crate) fn children(mut b: &[u8]) -> Result<Vec<Child<'_>>, String> {
    let mut out = Vec::new();
    while !b.is_empty() {
        if b.len() < 8 {
            return Err("a box header is cut short".into());
        }
        let name = [b[4], b[5], b[6], b[7]];
        let (size, header) = match u32::from_be_bytes([b[0], b[1], b[2], b[3]]) {
            0 => (b.len() as u64, 8),
            1 => {
                let Some(s) = b.get(8..16) else {
                    return Err("a box header is cut short".into());
                };
                let mut v = [0u8; 8];
                v.copy_from_slice(s);
                (u64::from_be_bytes(v), 16)
            }
            n => (u64::from(n), 8),
        };
        let size = usize::try_from(size).map_err(|_| "a box is too large".to_string())?;
        if size < header || size > b.len() {
            return Err(format!(
                "box '{}' does not fit inside its parent",
                String::from_utf8_lossy(&name).escape_default()
            ));
        }
        out.push((name, &b[header..size]));
        b = &b[size..];
        if out.len() > MAX_ITEMS + 64 {
            return Err(format!("more than {} boxes in one box", MAX_ITEMS + 64));
        }
    }
    Ok(out)
}

/// The payload of a full box after its version and flags, and its version.
pub(crate) fn full(b: &[u8]) -> Result<(u8, &[u8]), String> {
    match b.split_first() {
        Some((v, rest)) if rest.len() >= 3 => Ok((*v, &rest[3..])),
        _ => Err("a full box is cut short".into()),
    }
}

fn shown(t: &[u8]) -> String {
    String::from_utf8_lossy(t).escape_default().to_string()
}

/// The item types of an item information box (`iinf`), in order.
fn item_types(iinf: &[u8]) -> Result<Vec<[u8; 4]>, String> {
    let (version, rest) = full(iinf)?;
    let (count, entries) = if version == 0 {
        let c = rest.get(..2).ok_or("the item information is cut short")?;
        (usize::from(u16::from_be_bytes([c[0], c[1]])), &rest[2..])
    } else {
        let c = rest.get(..4).ok_or("the item information is cut short")?;
        let n = u32::from_be_bytes([c[0], c[1], c[2], c[3]]);
        (usize::try_from(n).unwrap_or(usize::MAX), &rest[4..])
    };
    if count > MAX_ITEMS {
        return Err(format!("it has {count} items, more than {MAX_ITEMS}"));
    }
    let mut types = Vec::with_capacity(count);
    for (name, payload) in children(entries)? {
        if &name != b"infe" {
            continue;
        }
        let (v, body) = full(payload)?;
        // Version 2 has a 16-bit item ID, version 3 a 32-bit one; then the protection index, then the type.
        let at = match v {
            2 => 4,
            3 => 6,
            _ => return Err(format!("an item entry of version {v} has no item type")),
        };
        let t = body.get(at..at + 4).ok_or("an item entry is cut short")?;
        types.push([t[0], t[1], t[2], t[3]]);
    }
    if types.len() > MAX_ITEMS {
        return Err(format!(
            "it has {} items, more than {MAX_ITEMS}",
            types.len()
        ));
    }
    Ok(types)
}

/// The rules of this module over the `meta` box's payload (after its version and flags).
fn meta_rules(meta: &[u8]) -> Result<(), String> {
    let (_, body) = full(meta)?;
    for (name, payload) in children(body)? {
        match &name {
            b"iinf" => {
                if let Some(t) = item_types(payload)?
                    .into_iter()
                    .find(|t| !ITEM_TYPES.contains(&t))
                {
                    return Err(format!(
                        "it carries an item of type '{}', which no camera writes",
                        shown(&t)
                    ));
                }
            }
            b"iprp" => {
                for (n, ipco) in children(payload)? {
                    if &n != b"ipco" {
                        continue;
                    }
                    for (p, prop) in children(ipco)? {
                        let icc =
                            &p == b"colr" && matches!(prop.get(..4), Some(b"prof") | Some(b"rICC"));
                        if icc && prop.len() - 4 > MAX_ICC {
                            return Err(format!(
                                "its colour profile is {} bytes, more than {MAX_ICC}",
                                prop.len() - 4
                            ));
                        }
                    }
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// The check of a photo's `meta` box: `top` holds the photo's top-level boxes (at least its `meta`, as
/// [`crate::media::Layout::kept`] keeps them). `Err` says why the photo is not passed to the decoders.
pub fn check(top: &[u8]) -> Result<(), String> {
    for (name, payload) in children(top)? {
        if &name == b"meta" {
            meta_rules(payload)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::detect::Kind;
    use crate::media::{Outcome, Walker, check as media_check, tests::bx};

    fn full_box(name: &[u8; 4], version: u8, payload: &[u8]) -> Vec<u8> {
        let mut p = vec![version, 0, 0, 0];
        p.extend_from_slice(payload);
        bx(name, &p)
    }

    /// An item entry of version 2: ID, no protection, type, an empty name.
    fn infe(id: u16, t: &[u8; 4]) -> Vec<u8> {
        let mut p = id.to_be_bytes().to_vec();
        p.extend_from_slice(&0u16.to_be_bytes());
        p.extend_from_slice(t);
        p.push(0);
        full_box(b"infe", 2, &p)
    }

    /// A HEIC still image as `mp4parse` reads it: `ftyp`, then `meta` (`hdlr pict`, `pitm`, `iinf`, `iloc`, `iprp`
    /// with a colour box and `ispe`, `ipma`), then `mdat` with the primary item's 16 bytes. Item 1 is the primary
    /// `hvc1`; [types] are more items after it. [icc]: an ICC profile of that many bytes instead of `nclx`.
    fn heic(types: &[&[u8; 4]], icc: Option<usize>) -> Vec<u8> {
        let ftyp = {
            let mut p = b"heic".to_vec();
            p.extend_from_slice(&0u32.to_be_bytes());
            p.extend_from_slice(b"mif1heic");
            bx(b"ftyp", &p)
        };
        let mut hdlr = 0u32.to_be_bytes().to_vec();
        hdlr.extend_from_slice(b"pict");
        hdlr.extend_from_slice(&[0; 12]);
        hdlr.push(0);
        let mut entries = infe(1, b"hvc1");
        for (i, t) in types.iter().enumerate() {
            entries.extend(infe(u16::try_from(i + 2).expect("few items"), t));
        }
        let count = u16::try_from(types.len() + 1).expect("few items");
        let iinf = full_box(
            b"iinf",
            0,
            &[count.to_be_bytes().to_vec(), entries].concat(),
        );
        let colr = match icc {
            Some(n) => bx(b"colr", &[b"prof".to_vec(), vec![0x5A; n]].concat()),
            None => bx(
                b"colr",
                &[b"nclx".as_slice(), &[0, 1, 0, 13, 0, 1, 0x80]].concat(),
            ),
        };
        let mut ispe = 64u32.to_be_bytes().to_vec();
        ispe.extend_from_slice(&48u32.to_be_bytes());
        let ipco = bx(b"ipco", &[colr, full_box(b"ispe", 0, &ispe)].concat());
        // Item 1: two associations, the colour (1) and the size (2).
        let mut ipma = 1u32.to_be_bytes().to_vec();
        ipma.extend_from_slice(&1u16.to_be_bytes());
        ipma.extend_from_slice(&[2, 1, 2]);
        let iprp = bx(b"iprp", &[ipco, full_box(b"ipma", 0, &ipma)].concat());
        let iloc_with = |offset: u32| {
            // Offsets and lengths of 4 bytes, no base offset; item 1, one extent.
            let mut p = vec![0x44, 0x00];
            p.extend_from_slice(&1u16.to_be_bytes());
            p.extend_from_slice(&1u16.to_be_bytes());
            p.extend_from_slice(&0u16.to_be_bytes());
            p.extend_from_slice(&1u16.to_be_bytes());
            p.extend_from_slice(&offset.to_be_bytes());
            p.extend_from_slice(&16u32.to_be_bytes());
            full_box(b"iloc", 0, &p)
        };
        let meta_with = |offset: u32| {
            full_box(
                b"meta",
                0,
                &[
                    full_box(b"hdlr", 0, &hdlr),
                    full_box(b"pitm", 0, &1u16.to_be_bytes()),
                    iinf.clone(),
                    iloc_with(offset),
                    iprp.clone(),
                ]
                .concat(),
            )
        };
        let at = ftyp.len() + meta_with(0).len() + 8;
        let meta = meta_with(u32::try_from(at).expect("a small file"));
        [ftyp, meta, bx(b"mdat", &[0x11; 16])].concat()
    }

    fn outcome(data: &[u8]) -> Outcome {
        let mut w = Walker::new(data.len() as u64);
        w.feed(data);
        media_check(Kind::Heic, w.finish(), Some(data), data.len() as u64)
    }

    fn refused(data: &[u8], why: &str) {
        match outcome(data) {
            Outcome::Unverified(w) => assert!(w.contains(why), "{w}"),
            o => panic!("expected media_unverified ({why}), got {o:?}"),
        }
    }

    #[test]
    fn a_camera_photos_items_pass() {
        assert_eq!(
            outcome(&heic(&[b"hvc1", b"grid", b"Exif", b"mime"], None)),
            Outcome::Parsed
        );
        assert_eq!(
            outcome(&heic(&[b"av01", b"iden", b"tmap"], Some(536))),
            Outcome::Parsed
        );
        assert_eq!(outcome(&heic(&[], Some(MAX_ICC))), Outcome::Parsed);
    }

    #[test]
    fn a_photo_carrying_an_item_type_no_camera_writes_is_not_passed_to_decoders() {
        for t in [b"j2k1", b"jpeg", b"unci", b"iovl", b"avc1", b"hvt1"] {
            refused(
                &heic(&[b"Exif", t], None),
                &format!("an item of type '{}'", shown(t)),
            );
        }
    }

    #[test]
    fn a_photo_with_too_many_items_is_not_passed_to_decoders() {
        let many = vec![b"hvc1"; MAX_ITEMS];
        refused(&heic(&many, None), "more than 2048");
        assert_eq!(outcome(&heic(&many[1..], None)), Outcome::Parsed);
    }

    #[test]
    fn a_photo_with_an_oversized_colour_profile_is_not_passed_to_decoders() {
        refused(&heic(&[], Some(MAX_ICC + 1)), "colour profile");
    }

    /// The camera fixture (an iPhone-style HEIC with a grid of HEVC tiles, EXIF and XMP) passes; the same file with
    /// one tile's type changed to JPEG 2000 does not.
    #[test]
    fn the_cameras_photo_passes_and_a_retyped_item_does_not() {
        let p = std::fs::read(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/corpus/media/photo.heic"),
        )
        .expect("the fixture");
        assert_eq!(outcome(&p), Outcome::Parsed);
        let at = p
            .windows(4)
            .position(|w| w == b"hvc1")
            .expect("an hvc1 item");
        let mut q = p.clone();
        q[at..at + 4].copy_from_slice(b"j2k1");
        refused(&q, "an item of type 'j2k1'");
    }

    #[test]
    fn broken_item_boxes_are_not_passed() {
        assert!(check(&bx(b"meta", &[0, 0, 0])).is_err());
        let iinf = full_box(b"iinf", 0, &[0, 1]);
        let bad = [0u8, 0, 0, 0xFF, b'i', b'n', b'f', b'e'];
        let meta = full_box(b"meta", 0, &[iinf.clone(), bad.to_vec()].concat());
        assert!(check(&meta).is_err());
        let old = full_box(b"infe", 1, &[0, 1, 0, 0, 0]);
        let iinf = full_box(b"iinf", 0, &[vec![0, 1], old].concat());
        let err = check(&full_box(b"meta", 0, &iinf)).unwrap_err();
        assert!(err.contains("version 1"), "{err}");
    }
}
