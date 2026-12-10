// SPDX-License-Identifier: AGPL-3.0-only
//! Counts against bytes, before `mp4parse` sees a movie or a photo's items ([`crate::media`], D-159).
//!
//! `mp4parse` 0.17 sizes its tables by the counts written in the boxes before it reads a single entry: the sample
//! tables (`stsd`, `stts`, `stsc`, `stsz`, `stco`, `co64`, `stss`, `ctts`), the edit list (`elst`), the protection
//! header's key IDs (`pssh`) and the item boxes (`iinf`, `iloc`, `ipma`, `iref`); it also reads boxes such as `hdlr`,
//! `pssh`, `idat` or `colr` into a buffer of the size their header declares, before it knows the bytes are there. Its
//! allocations are fallible, so a refused one fails closed; a granted one reserves gigabytes for a file of two
//! kilobytes (a 32-bit count of 8-byte entries asks for up to 32 GiB).
//!
//! This walk goes down the same boxes `mp4parse` reads, over the boxes [`crate::media::Walker`] kept, and refuses:
//! - a box whose size does not cover its header or runs past its parent (`mp4parse` refuses that box too, after its
//!   buffer was sized);
//! - a table whose count times its smallest entry is more than the bytes after the count.
//!
//! The walk follows `mp4parse`'s own rules where it tolerates something: fewer than eight bytes after the last child
//! of a box are padding, a sample description box is read up to its count only, and a box it does not read is not
//! looked into. A refusal is `malformed_media`, as `mp4parse`'s own would be. It is our own reading of ISO/IEC 14496-12
//! §8 and ISO/IEC 23008-12 §9 for these boxes only, small on purpose, with a negative test for each table below.

use crate::photo_items::full;

/// The boxes laid end to end in `b`, as `mp4parse` iterates them: each box's size covers its header and ends inside
/// `b` (a size of 0 runs to the end); fewer than eight bytes after the last box end the iteration.
struct Boxes<'a> {
    rest: &'a [u8],
}

impl<'a> Iterator for Boxes<'a> {
    type Item = Result<([u8; 4], &'a [u8]), String>;

    fn next(&mut self) -> Option<Self::Item> {
        let b = self.rest;
        if b.len() < 8 {
            return None;
        }
        let name = [b[4], b[5], b[6], b[7]];
        let (size, header): (u64, usize) = match u32::from_be_bytes([b[0], b[1], b[2], b[3]]) {
            0 => (b.len() as u64, 8),
            1 => match b.get(8..16) {
                Some(s) => {
                    let mut v = [0u8; 8];
                    v.copy_from_slice(s);
                    (u64::from_be_bytes(v), 16)
                }
                None => {
                    self.rest = &[];
                    return Some(Err(format!(
                        "the header of box '{}' is cut short",
                        shown(&name)
                    )));
                }
            },
            n => (u64::from(n), 8),
        };
        if size < header as u64 || size > b.len() as u64 {
            self.rest = &[];
            return Some(Err(format!(
                "box '{}' claims {size} bytes, its parent has {} left",
                shown(&name),
                b.len()
            )));
        }
        // `size` ≤ `b.len()`, a `usize`, by the check above.
        let size = usize::try_from(size).unwrap_or(b.len());
        self.rest = &b[size..];
        Some(Ok((name, &b[header..size])))
    }
}

fn boxes(b: &[u8]) -> Boxes<'_> {
    Boxes { rest: b }
}

fn shown(t: &[u8]) -> String {
    String::from_utf8_lossy(t).escape_default().to_string()
}

fn u16_at(b: &[u8], at: usize, what: &[u8; 4]) -> Result<u16, String> {
    b.get(at..at + 2)
        .map(|s| u16::from_be_bytes([s[0], s[1]]))
        .ok_or_else(|| format!("box '{}' is cut short", shown(what)))
}

fn u32_at(b: &[u8], at: usize, what: &[u8; 4]) -> Result<u32, String> {
    b.get(at..at + 4)
        .map(|s| u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
        .ok_or_else(|| format!("box '{}' is cut short", shown(what)))
}

/// `count` entries of at least `entry` bytes each fit in the `left` bytes after the count.
fn fits(what: &[u8; 4], count: u64, entry: u64, left: usize) -> Result<(), String> {
    match count.checked_mul(entry) {
        Some(need) if need <= left as u64 => Ok(()),
        _ => Err(format!(
            "box '{}' claims {count} entries of at least {entry} bytes, it holds {left} bytes for them",
            shown(what)
        )),
    }
}

/// A full box's payload after its version and flags, with its version.
fn full_of<'a>(b: &'a [u8], what: &[u8; 4]) -> Result<(u8, &'a [u8]), String> {
    full(b).map_err(|_| format!("box '{}' is cut short", shown(what)))
}

/// What a walk does with each child: its type and payload.
type Deeper<'a> = &'a mut dyn FnMut(&[u8; 4], &[u8]) -> Result<(), String>;

/// Every child of `b` fits in it, and each is passed to `deeper`.
fn walk(b: &[u8], deeper: Deeper<'_>) -> Result<(), String> {
    for child in boxes(b) {
        let (name, payload) = child?;
        deeper(&name, payload)?;
    }
    Ok(())
}

/// The top-level boxes of a movie as `mp4parse::read_mp4` reads them: the movie box.
pub fn movie(top: &[u8]) -> Result<(), String> {
    walk(top, &mut |name, b| match name {
        b"moov" => moov(b),
        _ => Ok(()),
    })
}

/// The top-level boxes of a photo as `mp4parse::read_avif` reads them: the `meta` box, and the movie box of an image
/// sequence.
pub fn photo(top: &[u8]) -> Result<(), String> {
    walk(top, &mut |name, b| match name {
        b"meta" => meta(b),
        b"moov" => moov(b),
        _ => Ok(()),
    })
}

fn moov(b: &[u8]) -> Result<(), String> {
    walk(b, &mut |name, b| match name {
        b"trak" => trak(b),
        b"pssh" => pssh(b),
        _ => Ok(()),
    })
}

fn trak(b: &[u8]) -> Result<(), String> {
    walk(b, &mut |name, b| match name {
        b"edts" => walk(b, &mut |name, b| match name {
            b"elst" => elst(b),
            _ => Ok(()),
        }),
        b"mdia" => walk(b, &mut |name, b| match name {
            b"minf" => walk(b, &mut |name, b| match name {
                b"stbl" => walk(b, &mut stbl_child),
                _ => Ok(()),
            }),
            _ => Ok(()),
        }),
        b"tref" => walk(b, &mut |_, _| Ok(())),
        _ => Ok(()),
    })
}

/// One table of a sample table box (ISO/IEC 14496-12 §8.5–§8.7), by its smallest entry.
fn stbl_child(name: &[u8; 4], b: &[u8]) -> Result<(), String> {
    let entry: u64 = match name {
        b"stts" | b"co64" | b"ctts" => 8,
        b"stco" | b"stss" => 4,
        b"stsc" => 12,
        b"stsd" => return stsd(b),
        b"stsz" => return stsz(b),
        _ => return Ok(()),
    };
    let (_, body) = full_of(b, name)?;
    let count = u32_at(body, 0, name)?;
    fits(name, u64::from(count), entry, body.len() - 4)
}

/// Sample descriptions: each is a box of at least a header, and `mp4parse` reads the first `count` of them.
fn stsd(b: &[u8]) -> Result<(), String> {
    let (_, body) = full_of(b, b"stsd")?;
    let count = u32_at(body, 0, b"stsd")?;
    let entries = &body[4..];
    fits(b"stsd", u64::from(count), 8, entries.len())?;
    for entry in boxes(entries).take(usize::try_from(count).unwrap_or(usize::MAX)) {
        entry?;
    }
    Ok(())
}

/// Sample sizes: a table of 4-byte sizes only when the size is not the same for every sample.
fn stsz(b: &[u8]) -> Result<(), String> {
    let (_, body) = full_of(b, b"stsz")?;
    let sample_size = u32_at(body, 0, b"stsz")?;
    let count = u32_at(body, 4, b"stsz")?;
    if sample_size != 0 {
        return Ok(());
    }
    fits(b"stsz", u64::from(count), 4, body.len() - 8)
}

/// The edit list: 12 bytes an entry in version 0, 20 in version 1.
fn elst(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"elst")?;
    let count = u32_at(body, 0, b"elst")?;
    let entry = if version == 1 { 20 } else { 12 };
    fits(b"elst", u64::from(count), entry, body.len() - 4)
}

/// A protection system header: 16-byte key IDs (version 1 and later), then data of a stated size.
fn pssh(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"pssh")?;
    let mut at = 16;
    if version > 0 {
        let count = u32_at(body, at, b"pssh")?;
        at += 4;
        let left = body.len().saturating_sub(at);
        fits(b"pssh", u64::from(count), 16, left)?;
        // `fits` bounds count × 16 by `left`.
        at += usize::try_from(count)
            .unwrap_or(usize::MAX)
            .saturating_mul(16);
    }
    let size = u32_at(body, at, b"pssh")?;
    fits(b"pssh", u64::from(size), 1, body.len() - at - 4)
}

/// A photo's `meta` box (ISO/IEC 14496-12 §8.11, ISO/IEC 23008-12 §9) as `mp4parse::read_avif` reads it.
fn meta(b: &[u8]) -> Result<(), String> {
    let (_, body) = full_of(b, b"meta")?;
    walk(body, &mut |name, b| match name {
        b"iinf" => iinf(b),
        b"iloc" => iloc(b),
        b"iref" => iref(b),
        b"iprp" => walk(b, &mut |name, b| match name {
            b"ipco" => walk(b, &mut |_, _| Ok(())),
            b"ipma" => ipma(b),
            _ => Ok(()),
        }),
        _ => Ok(()),
    })
}

/// Item information: a 16-bit (version 0) or 32-bit count of item entries, each a full box of at least 12 bytes.
fn iinf(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"iinf")?;
    let (count, entries) = match version {
        0 => (u64::from(u16_at(body, 0, b"iinf")?), &body[2..]),
        1 => (u64::from(u32_at(body, 0, b"iinf")?), &body[4..]),
        // `mp4parse` refuses another version before it reads the count.
        _ => return Ok(()),
    };
    fits(b"iinf", count, 12, entries.len())?;
    walk(entries, &mut |_, _| Ok(()))
}

/// Item locations: each item has its ID, construction method (version 1, 2), data reference, base offset, extent
/// count and at least one extent, with the field sizes the box states.
fn iloc(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"iloc")?;
    let sizes = u16_at(body, 0, b"iloc")?;
    let nibble = |shift: u16| u64::from((sizes >> shift) & 0xF);
    let (offset_size, length_size, base_offset_size) = (nibble(12), nibble(8), nibble(4));
    let index_size = if version == 0 { 0 } else { nibble(0) };
    let (count, id, items) = match version {
        0 | 1 => (u64::from(u16_at(body, 2, b"iloc")?), 2, &body[4..]),
        2 => (u64::from(u32_at(body, 2, b"iloc")?), 4, &body[6..]),
        // `mp4parse` refuses another version before it reads the count.
        _ => return Ok(()),
    };
    let method = if version == 0 { 0 } else { 2 };
    let item = id + method + 2 + base_offset_size + 2 + index_size + offset_size + length_size;
    fits(b"iloc", count, item, items.len())
}

/// Item references (version 0: 16-bit item IDs, 1: 32-bit): each reference box names an item, then a 16-bit count of
/// the items it refers to.
fn iref(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"iref")?;
    let id: usize = if version == 0 { 2 } else { 4 };
    walk(body, &mut |name, r| {
        let count = u16_at(r, id, name)?;
        fits(
            name,
            u64::from(count),
            id as u64,
            r.len().saturating_sub(id + 2),
        )
    })
}

/// Item property associations: each entry has an item ID (16-bit in version 0) and an 8-bit association count.
fn ipma(b: &[u8]) -> Result<(), String> {
    let (version, body) = full_of(b, b"ipma")?;
    let count = u32_at(body, 0, b"ipma")?;
    let entry = if version == 0 { 3 } else { 5 };
    fits(b"ipma", u64::from(count), entry, body.len() - 4)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::tests::bx;

    fn full_box(name: &[u8; 4], version: u8, payload: &[u8]) -> Vec<u8> {
        let mut p = vec![version, 0, 0, 0];
        p.extend_from_slice(payload);
        bx(name, &p)
    }

    /// A movie whose only track's sample table holds `table`.
    fn movie_with(table: &[u8]) -> Vec<u8> {
        let stbl = bx(b"stbl", table);
        let minf = bx(b"minf", &stbl);
        let mdia = bx(b"mdia", &minf);
        let trak = bx(b"trak", &mdia);
        bx(b"moov", &trak)
    }

    /// A table: its count, then `entries` bytes.
    fn table(name: &[u8; 4], version: u8, count: u32, entries: usize) -> Vec<u8> {
        let mut p = count.to_be_bytes().to_vec();
        p.resize(4 + entries, 0);
        full_box(name, version, &p)
    }

    #[test]
    fn every_sample_table_is_held_to_its_bytes() {
        for (name, entry) in [
            (b"stts", 8),
            (b"stsc", 12),
            (b"stco", 4),
            (b"co64", 8),
            (b"stss", 4),
            (b"ctts", 8),
            (b"stsd", 8),
        ] {
            let ok = movie_with(&table(name, 0, 3, 3 * entry));
            assert_eq!(movie(&ok), Ok(()), "{}", shown(name));
            let bad = movie_with(&table(name, 0, 4, 3 * entry));
            let why = movie(&bad).unwrap_err();
            assert!(
                why.contains(&format!("'{}' claims 4 entries", shown(name))),
                "{why}"
            );
            let huge = movie_with(&table(name, 0, u32::MAX, 3 * entry));
            assert!(movie(&huge).is_err(), "{}", shown(name));
        }
    }

    #[test]
    fn sample_sizes_count_only_without_a_common_size() {
        let stsz = |size: u32, count: u32, entries: usize| {
            let mut p = size.to_be_bytes().to_vec();
            p.extend_from_slice(&count.to_be_bytes());
            p.resize(8 + entries, 0);
            movie_with(&full_box(b"stsz", 0, &p))
        };
        assert_eq!(movie(&stsz(0, 2, 8)), Ok(()));
        assert!(
            movie(&stsz(0, 3, 8))
                .unwrap_err()
                .contains("'stsz' claims 3")
        );
        // One size for every sample: no table follows, any count is fine
        assert_eq!(movie(&stsz(512, u32::MAX, 0)), Ok(()));
    }

    #[test]
    fn the_edit_list_counts_by_its_version() {
        let in_trak = |elst: Vec<u8>| bx(b"moov", &bx(b"trak", &bx(b"edts", &elst)));
        assert_eq!(movie(&in_trak(table(b"elst", 0, 2, 24))), Ok(()));
        assert!(movie(&in_trak(table(b"elst", 1, 2, 24))).is_err());
        assert_eq!(movie(&in_trak(table(b"elst", 1, 2, 40))), Ok(()));
    }

    #[test]
    fn key_ids_and_data_of_a_protection_header_are_held_to_its_bytes() {
        let pssh = |version: u8, kids: u32, kid_bytes: usize, data: u32, data_bytes: usize| {
            let mut p = vec![0u8; 16];
            if version > 0 {
                p.extend_from_slice(&kids.to_be_bytes());
                p.resize(p.len() + kid_bytes, 0);
            }
            p.extend_from_slice(&data.to_be_bytes());
            p.resize(p.len() + data_bytes, 0);
            bx(b"moov", &full_box(b"pssh", version, &p))
        };
        assert_eq!(movie(&pssh(1, 2, 32, 5, 5)), Ok(()));
        assert!(movie(&pssh(1, 3, 32, 5, 5)).is_err());
        assert!(movie(&pssh(0, 0, 0, 6, 5)).is_err());
        assert!(movie(&pssh(1, u32::MAX, 32, 0, 0)).is_err());
    }

    #[test]
    fn a_box_running_past_its_parent_is_refused_and_padding_is_not() {
        let mut stts = table(b"stts", 0, 0, 0);
        // The box claims 64 bytes more than the sample table holds
        let claimed = stts.len() as u32 + 64;
        stts[..4].copy_from_slice(&claimed.to_be_bytes());
        let why = movie(&movie_with(&stts)).unwrap_err();
        assert!(why.contains("'stts' claims"), "{why}");
        // Four bytes after the last box (a QuickTime terminator) end the walk, as they end `mp4parse`'s
        let mut padded = table(b"stts", 0, 0, 0);
        padded.extend_from_slice(&[0; 4]);
        assert_eq!(movie(&movie_with(&padded)), Ok(()));
        // A box that only a photo reads is not looked into in a movie
        let meta = full_box(b"meta", 0, &table(b"iinf", 1, u32::MAX, 0));
        assert_eq!(movie(&meta), Ok(()));
        assert!(photo(&meta).is_err());
    }

    #[test]
    fn the_item_boxes_of_a_photo_are_held_to_their_bytes() {
        let meta = |child: Vec<u8>| full_box(b"meta", 0, &child);
        // Item information: 16-bit count in version 0, 32-bit in version 1; an entry is at least 12 bytes
        let iinf0 = |count: u16, bytes: usize| {
            let mut p = count.to_be_bytes().to_vec();
            for _ in 0..bytes / 12 {
                p.extend_from_slice(&full_box(b"infe", 2, &[0; 4]));
            }
            meta(full_box(b"iinf", 0, &p))
        };
        assert_eq!(photo(&iinf0(2, 24)), Ok(()));
        assert!(
            photo(&iinf0(3, 24))
                .unwrap_err()
                .contains("'iinf' claims 3")
        );
        assert!(photo(&meta(table(b"iinf", 1, u32::MAX, 0))).is_err());
        // Item locations, version 1, 4-byte offsets and lengths, no base offset or index: 2+2+2+0+2+0+4+4 = 16
        let iloc = |count: u16, bytes: usize| {
            let mut p = 0x4400u16.to_be_bytes().to_vec();
            p.extend_from_slice(&count.to_be_bytes());
            p.resize(p.len() + bytes, 0);
            meta(full_box(b"iloc", 1, &p))
        };
        assert_eq!(photo(&iloc(2, 32)), Ok(()));
        assert!(photo(&iloc(3, 32)).unwrap_err().contains("'iloc' claims 3"));
        // Associations: 3 bytes an entry at least in version 0, 5 in version 1
        let ipma = |version: u8, count: u32, bytes: usize| {
            meta(bx(
                b"iprp",
                &[bx(b"ipco", &[]), table(b"ipma", version, count, bytes)].concat(),
            ))
        };
        assert_eq!(photo(&ipma(0, 2, 6)), Ok(()));
        assert!(
            photo(&ipma(1, 2, 6))
                .unwrap_err()
                .contains("'ipma' claims 2")
        );
        // References: a 16-bit count of 16-bit item IDs (version 0)
        let iref = |count: u16, ids: usize| {
            let mut p = 1u16.to_be_bytes().to_vec();
            p.extend_from_slice(&count.to_be_bytes());
            p.resize(p.len() + ids * 2, 0);
            meta(full_box(b"iref", 0, &bx(b"dimg", &p)))
        };
        assert_eq!(photo(&iref(3, 3)), Ok(()));
        assert!(photo(&iref(4, 3)).unwrap_err().contains("'dimg' claims 4"));
    }
}
