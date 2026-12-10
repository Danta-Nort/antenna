// SPDX-License-Identifier: AGPL-3.0-only
//! What a video's or a voice message's tracks are, read from its movie box: whether they have the plain shape every
//! recorder of ours writes (H.264 or HEVC video, AAC or Opus sound). The check reports it as
//! [`crate::report::CheckReport::plain_tracks`]; the node takes a contact's file of a call recording into the recording
//! only when it is plain, because the app decodes that file by itself to compose the recording's video, on the
//! Mac in its own process (D-176, D-226).
//!
//! [`crate::media`] parses the movie box with `mp4parse`, which accepts any codec: a track's sample description of a
//! codec it does not know is skipped, and HEVC is one of them. The OS's media framework then opens whatever it has a
//! decoder for (ProRes, Motion JPEG, MPEG-4 Part 2, H.263, MP3, ALAC, PCM, timed text…), each a parser of its own that
//! none of our recorders ever feeds. This step reads, for every track (`trak`), its handler (`mdia/hdlr`) and its
//! sample descriptions (`mdia/minf/stbl/stsd`), and says the tracks are not plain when:
//! - a track is neither video (`vide`) nor sound (`soun`), or there is more than one of either, or none at all;
//! - a track has other than exactly one sample description;
//! - a video track's codec is not in [`VIDEO_CODECS`], or its frame is wider or taller than [`MAX_SIDE`] (or zero);
//! - a sound track's codec is not in [`AUDIO_CODECS`], or `mp4parse` does not read it as AAC or Opus (an `mp4a`
//!   description may carry MP3 or another MPEG-4 audio object).
//!
//! It only reads; it never rewrites the file. It is our own reading of ISO/IEC 14496-12 §8.4 and §8.5 and of QuickTime's
//! sample descriptions, small on purpose, with a negative test for each rule below.

use crate::photo_items::{Child, children, full};

/// Video codecs our recorders write: H.264 (`avc1`, `avc3`) and HEVC (`hvc1`, `hev1`), the hardware encoders of every
/// phone and Mac (RECORDING §2).
pub const VIDEO_CODECS: &[&[u8; 4]] = &[b"avc1", b"avc3", b"hvc1", b"hev1"];

/// Sound codecs: AAC in `mp4a` (every recorder of ours), and Opus.
pub const AUDIO_CODECS: &[&[u8; 4]] = &[b"mp4a", b"Opus"];

/// The widest or tallest frame of a plain video: 4K. Our recorders write at most the camera's 1080p.
pub const MAX_SIDE: u16 = 4096;

fn shown(t: &[u8]) -> String {
    String::from_utf8_lossy(t).escape_default().to_string()
}

/// The first child named `name` of the boxes laid end to end in `b`.
fn child<'a>(b: &'a [u8], name: &[u8; 4]) -> Result<Option<&'a [u8]>, String> {
    Ok(children(b)?
        .into_iter()
        .find(|(n, _)| n == name)
        .map(|(_, p)| p))
}

/// One track's handler type and its sample descriptions (type and payload).
fn track(trak: &[u8]) -> Result<([u8; 4], Vec<Child<'_>>), String> {
    let mdia = child(trak, b"mdia")?.ok_or("a track has no media box")?;
    let hdlr = child(mdia, b"hdlr")?.ok_or("a track has no handler")?;
    // After version and flags: pre_defined (QuickTime: the component type), then the handler type.
    let (_, h) = full(hdlr)?;
    let t = h.get(4..8).ok_or("a handler is cut short")?;
    let handler = [t[0], t[1], t[2], t[3]];
    let stsd = child(mdia, b"minf")?
        .map(|m| child(m, b"stbl"))
        .transpose()?
        .flatten()
        .map(|s| child(s, b"stsd"))
        .transpose()?
        .flatten()
        .ok_or("a track has no sample descriptions")?;
    let (_, body) = full(stsd)?;
    let c = body
        .get(..4)
        .ok_or("the sample descriptions are cut short")?;
    let count = u32::from_be_bytes([c[0], c[1], c[2], c[3]]);
    let entries = children(&body[4..])?;
    if count != 1 || entries.len() != 1 {
        return Err(format!("a track has {count} sample descriptions, not one"));
    }
    Ok((handler, entries))
}

/// The check of a movie's tracks: `top` holds the file's top-level boxes (at least its `moov`, as
/// [`crate::media::Layout::kept`] keeps them). `Err` says why its tracks are not plain.
pub fn check(top: &[u8]) -> Result<(), String> {
    let moov = child(top, b"moov")?.ok_or("there is no movie box")?;
    let (mut video, mut sound) = (0, 0);
    for (name, trak) in children(moov)? {
        if &name != b"trak" {
            continue;
        }
        let (handler, entries) = track(trak)?;
        let (codec, entry) = entries[0];
        match &handler {
            b"vide" => {
                video += 1;
                if !VIDEO_CODECS.contains(&&codec) {
                    return Err(format!("a video track's codec is '{}'", shown(&codec)));
                }
                // A visual sample entry (§12.1.3): reserved (6), data reference index (2), pre_defined and
                // reserved (16), then width and height.
                let s = entry
                    .get(24..28)
                    .ok_or("a video description is cut short")?;
                let (w, h) = (
                    u16::from_be_bytes([s[0], s[1]]),
                    u16::from_be_bytes([s[2], s[3]]),
                );
                if w == 0 || h == 0 || w > MAX_SIDE || h > MAX_SIDE {
                    return Err(format!("a video track's frame is {w}×{h}"));
                }
            }
            b"soun" => {
                sound += 1;
                if !AUDIO_CODECS.contains(&&codec) {
                    return Err(format!("a sound track's codec is '{}'", shown(&codec)));
                }
            }
            other => return Err(format!("it has a track of type '{}'", shown(other))),
        }
    }
    if video > 1 || sound > 1 || video + sound == 0 {
        return Err(format!("it has {video} video and {sound} sound tracks"));
    }
    // `mp4a` names MPEG-4 audio as a whole: AAC or Opus only, as `mp4parse` reads the description.
    let ctx = crate::media::read_movie(top).map_err(|e| format!("movie box: {e}"))?;
    for t in ctx
        .tracks
        .iter()
        .filter(|t| t.track_type == mp4parse::TrackType::Audio)
    {
        let plain = t.stsd.as_ref().is_some_and(|s| {
            s.descriptions.iter().all(|d| {
                matches!(
                    d,
                    mp4parse::SampleEntry::Audio(a)
                        if matches!(a.codec_type, mp4parse::CodecType::AAC | mp4parse::CodecType::Opus)
                )
            })
        });
        if !plain {
            return Err("a sound track is neither AAC nor Opus".into());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::tests::movie_file;

    fn fixture(file: &str) -> Vec<u8> {
        std::fs::read(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("tests/corpus/media")
                .join(file),
        )
        .expect("the media fixtures (tests/corpus/media)")
    }

    /// `data` with the first `from` replaced by `to` (the same length).
    fn retyped(data: &[u8], from: &[u8; 4], to: &[u8; 4]) -> Vec<u8> {
        let at = data
            .windows(4)
            .position(|w| w == from)
            .expect("the four bytes to replace");
        let mut out = data.to_vec();
        out[at..at + 4].copy_from_slice(to);
        out
    }

    fn not_plain(data: &[u8], why: &str) {
        match check(data) {
            Err(w) => assert!(w.contains(why), "{w}"),
            Ok(()) => panic!("expected not plain ({why})"),
        }
    }

    /// What our recorders and the camera write: HEVC or H.264 video with AAC sound, and AAC alone.
    #[test]
    fn a_recorders_tracks_are_plain() {
        for f in ["video-hdr.mov", "circle.mp4", "voice.m4a"] {
            assert_eq!(check(&fixture(f)), Ok(()), "{f}");
        }
        assert_eq!(check(&movie_file(None)), Ok(()));
        assert_eq!(check(&retyped(&movie_file(None), b"hvc1", b"avc3")), Ok(()));
    }

    /// A video of a codec none of our recorders writes (ProRes, Motion JPEG, MPEG-4 Part 2, H.263, AV1, VP9, an
    /// encrypted one) is not plain, whatever `mp4parse` made of it.
    #[test]
    fn a_video_track_of_another_codec_is_not_plain() {
        for c in [
            b"apcn", b"mjpa", b"jpeg", b"mp4v", b"s263", b"av01", b"vp09", b"encv",
        ] {
            not_plain(
                &retyped(&movie_file(None), b"hvc1", c),
                &format!("codec is '{}'", shown(c)),
            );
        }
        let camera = fixture("video-hdr.mov");
        not_plain(&retyped(&camera, b"hvc1", b"apch"), "codec is 'apch'");
    }

    /// A sound track of another codec (PCM, ALAC, AMR, MP3 by its own name or as MPEG-4 audio) is not plain.
    #[test]
    fn a_sound_track_of_another_codec_is_not_plain() {
        let voice = fixture("voice.m4a");
        for c in [b"lpcm", b"sowt", b"alac", b"samr", b".mp3"] {
            not_plain(
                &retyped(&voice, b"mp4a", c),
                &format!("codec is '{}'", shown(c)),
            );
        }
        // The decoder configuration's object type 0x40 (MPEG-4 audio) made 0x6B (MPEG-1 audio, MP3): still `mp4a`
        let at = voice
            .windows(4)
            .position(|w| w == b"esds")
            .expect("an esds box");
        let oti = voice[at..]
            .iter()
            .position(|b| *b == 0x40)
            .map(|i| at + i)
            .expect("the object type");
        let mut mp3 = voice.clone();
        mp3[oti] = 0x6B;
        not_plain(&mp3, "neither AAC nor Opus");
    }

    /// A track that is neither picture nor sound (timecode, timed metadata, text), a second video track, a second
    /// sound description, or no track at all: not plain.
    #[test]
    fn other_tracks_and_more_tracks_are_not_plain() {
        let camera = fixture("video-hdr.mov");
        for h in [b"tmcd", b"meta", b"text", b"sbtl", b"hint"] {
            not_plain(
                &retyped(&camera, b"soun", h),
                &format!("type '{}'", shown(h)),
            );
        }
        not_plain(&retyped(&camera, b"soun", b"vide"), "codec is 'mp4a'");
        let one = movie_file(None);
        let trak = one.windows(4).position(|w| w == b"trak").expect("a trak") - 4;
        let size =
            u32::from_be_bytes([one[trak], one[trak + 1], one[trak + 2], one[trak + 3]]) as usize;
        let moov = one.windows(4).position(|w| w == b"moov").expect("a moov") - 4;
        let mut two = one[..trak + size].to_vec();
        two.extend_from_slice(&one[trak..trak + size]);
        let grown = u32::try_from(one.len() - moov + size).expect("small");
        two[moov..moov + 4].copy_from_slice(&grown.to_be_bytes());
        not_plain(&two, "2 video and 0 sound");
        let stsd = one.windows(4).position(|w| w == b"stsd").expect("an stsd");
        let mut twice = one.clone();
        twice[stsd + 8..stsd + 12].copy_from_slice(&2u32.to_be_bytes());
        not_plain(&twice, "2 sample descriptions");
        not_plain(
            &crate::media::tests::ftyp(b"qt  ", &[b"qt  "]),
            "no movie box",
        );
    }

    /// A frame over 4K a side, or of no size, is not plain.
    #[test]
    fn a_video_frame_over_the_bound_is_not_plain() {
        let one = movie_file(None);
        let entry = one
            .windows(4)
            .position(|w| w == b"hvc1")
            .expect("the entry")
            + 4;
        for (w, h) in [(MAX_SIDE + 1, 48u16), (64, 8192), (0, 48)] {
            let mut big = one.clone();
            big[entry + 24..entry + 26].copy_from_slice(&w.to_be_bytes());
            big[entry + 26..entry + 28].copy_from_slice(&h.to_be_bytes());
            not_plain(&big, &format!("frame is {w}×{h}"));
        }
        let mut edge = one.clone();
        edge[entry + 24..entry + 26].copy_from_slice(&MAX_SIDE.to_be_bytes());
        edge[entry + 26..entry + 28].copy_from_slice(&MAX_SIDE.to_be_bytes());
        assert_eq!(check(&edge), Ok(()));
    }
}
