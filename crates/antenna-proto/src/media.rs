// SPDX-License-Identifier: Apache-2.0
//! What a photo or video looks like, before it arrives (`docs/PROTOCOL.md` §27, feature `media/0`, D-165): the sender
//! of a camera photo or video tells the contact its shown size, a video's length and a small poster frame, so the
//! conversation shows the bubble at its size at once, while the original is still on its way or waits for the owner.
//!
//! The file itself travels unchanged as an ordinary file offer (§19); this message names it by the manifest's
//! `file_id`. It is a hint and never the file: the receiver shows the poster only as the pixels its own check rebuilt
//! from it (like a profile photo, §25), only for a contact at trust level 3 or above, and replaces it with the original
//! once the original is saved and checked. A wrong hint costs a wrong placeholder, never wrong content.

use serde::{Deserialize, Serialize};

/// Node feature: the contact understands [`MediaBody`]. A node without it refuses an unknown body, so the message goes
/// only to a node that has it; to any other node the file goes alone, as before.
pub const FEATURE_MEDIA: &str = "media/0";
/// The largest poster, in bytes.
pub const MAX_POSTER: usize = 32 * 1024;
/// The longest side of a poster the sender makes, in pixels.
pub const POSTER_SIDE: u32 = 320;
/// The largest width or height a photo or video may claim.
pub const MAX_SIDE: u32 = 65_536;
/// The longest video a message may claim: a day.
pub const MAX_DURATION_MS: u64 = 24 * 3600 * 1000;

/// Node feature: the contact understands the description of a voice message, a [`MediaBody`] with a
/// [`MediaBody::waveform`] (`docs/PROTOCOL.md` §27.3, D-165 as built 2026-12-01). A node with only [`FEATURE_MEDIA`]
/// refuses the unknown field, so such a description goes only to a node with this one; to any other node the voice
/// message goes as a file alone.
pub const FEATURE_MEDIA_VOICE: &str = "media-voice/0";
/// The most loudness samples a voice message's waveform has (the phone app sends 64).
pub const MAX_WAVEFORM: usize = 128;

/// Node feature: the contact understands a voice message's transcript, [`MediaBody::transcript`] (`docs/PROTOCOL.md`
/// §27.5, D-223; experimental on the sending side). A node with only [`FEATURE_MEDIA_VOICE`] refuses the unknown field,
/// so the description goes to it without the transcript, as before.
pub const FEATURE_MEDIA_TEXT: &str = "media-text/0";
/// The longest transcript, in bytes of UTF-8.
pub const MAX_TRANSCRIPT: usize = 8192;
/// The longest language tag of a transcript (BCP 47 allows 35 characters).
pub const MAX_LANG: usize = 35;

/// Node feature: this node's link store serves ranges of the files it offers to the contact, and it sends a video's
/// top-level box layout ([`MediaBoxes`]), so the contact can play the video before all of it has arrived (`docs/
/// PROTOCOL.md` §27.2, D-166). A node without it refuses the unknown body, so the message goes only to a node with it.
pub const FEATURE_MEDIA_RANGE: &str = "media-range/0";
/// The most boxes a layout names.
pub const MAX_BOXES: usize = 16;

/// `control` body `{"media_boxes": …}`: where the top-level boxes of the video `file_id` the side offered on this
/// link are (`ftyp`, `mdat`, `moov`), as the sender's own walk of the file found them. Only the side's link-root
/// authors it. A hint and never the file: the receiver finds the boxes itself by reading their headers from verified
/// chunks; a wrong hint costs a wasted range (PROTOCOL §27.2).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaBoxes {
    /// The manifest's `file_id` of the offer this describes.
    #[serde(with = "serde_bytes")]
    pub file_id: [u8; 16],
    /// The boxes, 1…[`MAX_BOXES`].
    pub boxes: Vec<MediaBox>,
}

/// One top-level box of a [`MediaBoxes`] layout.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaBox {
    /// Its four-character type, printable ASCII (`ftyp`, `mdat`, `moov`).
    #[serde(rename = "type")]
    pub kind: String,
    /// Where it starts in the file.
    pub offset: u64,
    /// Its size, header included (at least 8).
    pub size: u64,
}

impl MediaBoxes {
    /// The fields fit the format: 1…[`MAX_BOXES`] boxes, each a printable four-character type, a size of at least a
    /// header, an end that does not overflow. Whether they are where they say is for the receiver's own reading.
    pub fn valid(&self) -> bool {
        (1..=MAX_BOXES).contains(&self.boxes.len())
            && self.boxes.iter().all(|b| {
                b.kind.len() == 4
                    && b.kind.bytes().all(|c| (0x20..=0x7E).contains(&c))
                    && b.size >= 8
                    && b.offset.checked_add(b.size).is_some()
            })
    }
}

/// `control` body `{"media": …}`: the shown size of the file `file_id` the side offered on this link, a video's length
/// and its poster; for a voice message its length and waveform (§27.3). Only the side's link-root authors it, like a
/// picture (§25).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaBody {
    /// The manifest's `file_id` of the offer this describes.
    #[serde(with = "serde_bytes")]
    pub file_id: [u8; 16],
    /// Width as shown (the orientation applied), 1…[`MAX_SIDE`].
    pub width: u32,
    /// Height as shown, 1…[`MAX_SIDE`].
    pub height: u32,
    /// A video's length in milliseconds (≤ [`MAX_DURATION_MS`]); absent for a photo.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// The poster: a JPEG of at most [`MAX_POSTER`] bytes (a video's first frame, a photo made small).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub poster: Option<MediaPoster>,
    /// A voice message's waveform (§27.3, [`FEATURE_MEDIA_VOICE`]): 1…[`MAX_WAVEFORM`] loudness samples spread evenly
    /// over its length, 0 silence to 255 the loudest. A voice message has no picture: its width and height are 0,
    /// its length is given and it has no poster. Absent for a photo or video.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "serde_bytes")]
    pub waveform: Option<Vec<u8>>,
    /// The words of a voice message, as the sender's own device recognised them while it was recorded (§27.5,
    /// [`FEATURE_MEDIA_TEXT`]): only with a [`MediaBody::waveform`]. The sender's word, shown as plain text; absent
    /// for a photo or video, and for a voice message sent without text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript: Option<MediaTranscript>,
}

/// The transcript of a voice message (§27.5).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaTranscript {
    /// The settled words, 1…[`MAX_TRANSCRIPT`] bytes of UTF-8: no control characters but line breaks and tabs, no
    /// bidirectional overrides or isolates (as in a shown name).
    pub text: String,
    /// The language they were recognised in, a BCP 47 tag of 2…[`MAX_LANG`] characters (letters, digits, `-`).
    pub lang: String,
}

impl MediaTranscript {
    /// The fields fit the format: a non-empty text within its bound, without control characters but `\n` and `\t` and
    /// without bidirectional overrides, that is not only white space; a language tag of letters, digits and hyphens, starting with a letter.
    pub fn valid(&self) -> bool {
        (1..=MAX_TRANSCRIPT).contains(&self.text.len())
            && !self.text.trim().is_empty()
            && self
                .text
                .chars()
                .all(|c| c == '\n' || c == '\t' || !crate::profile::not_in_names(c))
            && (2..=MAX_LANG).contains(&self.lang.len())
            && self.lang.starts_with(|c: char| c.is_ascii_alphabetic())
            && self
                .lang
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
    }
}

impl std::fmt::Debug for MediaTranscript {
    // The words are message content: never in the logs (SPEC §13).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "MediaTranscript({} bytes, {})",
            self.text.len(),
            self.lang
        )
    }
}

/// A poster inside a media message.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaPoster {
    /// The JPEG, 1…[`MAX_POSTER`] bytes.
    #[serde(with = "serde_bytes")]
    pub jpeg: Vec<u8>,
}

impl std::fmt::Debug for MediaBody {
    // The poster's bytes never reach the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "MediaBody({}×{}, {:?} ms, poster: {:?} bytes, waveform: {:?} samples, transcript: {:?} bytes)",
            self.width,
            self.height,
            self.duration_ms,
            self.poster.as_ref().map(|p| p.jpeg.len()),
            self.waveform.as_ref().map(Vec::len),
            self.transcript.as_ref().map(|t| t.text.len())
        )
    }
}

impl std::fmt::Debug for MediaPoster {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "MediaPoster({} bytes)", self.jpeg.len())
    }
}

impl MediaBody {
    /// The fields fit the format: sizes in range, a length in range, a poster that starts as a JPEG and is not too
    /// large; a voice message with its waveform, its length, no size and no poster, and a transcript only there and
    /// only a valid one. Whether the poster's bytes are a picture at all is the receiver's check, not this.
    pub fn valid(&self) -> bool {
        if let Some(w) = &self.waveform {
            return (1..=MAX_WAVEFORM).contains(&w.len())
                && self.transcript.as_ref().is_none_or(MediaTranscript::valid)
                && self.width == 0
                && self.height == 0
                && self.poster.is_none()
                && self.duration_ms.is_some_and(|d| d <= MAX_DURATION_MS);
        }
        self.transcript.is_none()
            && (1..=MAX_SIDE).contains(&self.width)
            && (1..=MAX_SIDE).contains(&self.height)
            && self.duration_ms.is_none_or(|d| d <= MAX_DURATION_MS)
            && self.poster.as_ref().is_none_or(|p| {
                (3..=MAX_POSTER).contains(&p.jpeg.len()) && p.jpeg.starts_with(&[0xFF, 0xD8, 0xFF])
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::envelope::{Body, EnvelopeCore, MessageId, MessageType};
    use crate::{from_cbor, to_cbor};

    fn core(body: Body) -> EnvelopeCore {
        EnvelopeCore {
            salt: [2; 32],
            author: [3; 32],
            parents: vec![MessageId([4; 32])],
            lamport: 9,
            ts: 1_790_000_000_000,
            n: 3,
            kind: MessageType::Control,
            body,
            to: None,
            topic: None,
            urgent: None,
            reply: None,
            fwd: None,
        }
    }

    fn get<'a>(v: &'a ciborium::Value, k: &str) -> Option<&'a ciborium::Value> {
        v.as_map()?
            .iter()
            .find(|(kk, _)| kk.as_text() == Some(k))
            .map(|(_, v)| v)
    }

    fn video() -> MediaBody {
        MediaBody {
            file_id: [7; 16],
            width: 1920,
            height: 1080,
            duration_ms: Some(2000),
            poster: Some(MediaPoster {
                jpeg: vec![0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0xD9],
            }),
            waveform: None,
            transcript: None,
        }
    }

    fn voice() -> MediaBody {
        MediaBody {
            file_id: [8; 16],
            width: 0,
            height: 0,
            duration_ms: Some(4200),
            poster: None,
            waveform: Some((0..64).map(|i| (i * 4) as u8).collect()),
            transcript: None,
        }
    }

    fn words(text: &str, lang: &str) -> Option<MediaTranscript> {
        Some(MediaTranscript {
            text: text.into(),
            lang: lang.into(),
        })
    }

    #[test]
    fn a_transcript_round_trips_and_is_bounded() {
        let said = MediaBody {
            transcript: words("Meet at six\nby the door", "ru-RU"),
            ..voice()
        };
        assert!(said.valid());
        let c = core(Body::Media(said.clone()));
        let bytes = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), c);
        // PROTOCOL §27.5: "media": {…voice…, "transcript": {"text", "lang"}}
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let m = get(get(&v, "body").unwrap(), "media").unwrap();
        let t = get(m, "transcript").unwrap();
        assert_eq!(get(t, "lang").unwrap().as_text(), Some("ru-RU"));
        assert_eq!(t.as_map().unwrap().len(), 2);
        // Without a transcript the voice description is byte for byte the `media-voice/0` one
        let v: ciborium::Value = from_cbor(&to_cbor(&voice()).unwrap()).unwrap();
        assert!(get(&v, "transcript").is_none());
        // Two bytes a character: the bound is in bytes
        let at_cap = "é".repeat(MAX_TRANSCRIPT / 2);
        assert!(
            MediaBody {
                transcript: words(&at_cap, "ru"),
                ..voice()
            }
            .valid()
        );
        for bad in [
            // Only on a voice message
            MediaBody {
                transcript: words("hello", "en"),
                ..video()
            },
            MediaBody {
                transcript: words("hello", "en"),
                waveform: None,
                ..voice()
            },
            MediaBody {
                transcript: words("", "en"),
                ..voice()
            },
            MediaBody {
                transcript: words(" \n\t ", "en"),
                ..voice()
            },
            MediaBody {
                transcript: words(&format!("{at_cap}x"), "ru"),
                ..voice()
            },
            MediaBody {
                transcript: words("bell\u{7}", "en"),
                ..voice()
            },
            MediaBody {
                transcript: words("rtl\u{202E}", "en"),
                ..voice()
            },
            MediaBody {
                transcript: words("hello", "e"),
                ..voice()
            },
            MediaBody {
                transcript: words("hello", &"a".repeat(MAX_LANG + 1)),
                ..voice()
            },
            MediaBody {
                transcript: words("hello", "en_US"),
                ..voice()
            },
            MediaBody {
                transcript: words("hello", "1en"),
                ..voice()
            },
        ] {
            assert!(!bad.valid(), "{bad:?}");
        }
        // Unknown fields inside the transcript are refused like everywhere else
        let mut v: ciborium::Value = from_cbor(&to_cbor(&said.transcript).unwrap()).unwrap();
        if let ciborium::Value::Map(m) = &mut v {
            m.push((
                ciborium::Value::Text("confidence".into()),
                ciborium::Value::Integer(1.into()),
            ));
        }
        assert!(from_cbor::<MediaTranscript>(&to_cbor(&v).unwrap()).is_err());
    }

    #[test]
    fn an_older_node_refuses_a_description_with_a_transcript() {
        // What a `media-voice/0` node without `media-text/0` decodes: the same body without the field
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        #[allow(dead_code, reason = "only decoded")]
        struct Before {
            #[serde(with = "serde_bytes")]
            file_id: [u8; 16],
            width: u32,
            height: u32,
            duration_ms: Option<u64>,
            #[serde(default, with = "serde_bytes")]
            waveform: Option<Vec<u8>>,
        }
        assert!(from_cbor::<Before>(&to_cbor(&voice()).unwrap()).is_ok());
        let said = MediaBody {
            transcript: words("hello", "en"),
            ..voice()
        };
        assert!(from_cbor::<Before>(&to_cbor(&said).unwrap()).is_err());
    }

    #[test]
    fn the_words_never_reach_debug() {
        let s = format!(
            "{:?}",
            MediaBody {
                transcript: words("the code is 4417", "en"),
                ..voice()
            }
        );
        assert!(s.contains("transcript: Some(16) bytes"), "{s}");
        assert!(!s.contains("4417") && !s.contains("code"), "{s}");
    }

    #[test]
    fn a_voice_message_round_trips_with_its_waveform_as_bytes() {
        let c = core(Body::Media(voice()));
        let bytes = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), c);
        // PROTOCOL §27.3: "media": {"file_id", "width": 0, "height": 0, "duration_ms", "waveform": h'…'}
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let m = get(get(&v, "body").unwrap(), "media").unwrap();
        assert_eq!(get(m, "waveform").unwrap().as_bytes().unwrap().len(), 64);
        assert!(get(m, "poster").is_none());
        assert!(voice().valid());
        // A photo or video description has no waveform key at all, so a node with only `media/0` still reads it
        let v: ciborium::Value = from_cbor(&to_cbor(&video()).unwrap()).unwrap();
        assert!(get(&v, "waveform").is_none());
        for bad in [
            MediaBody {
                waveform: Some(vec![]),
                ..voice()
            },
            MediaBody {
                waveform: Some(vec![1; MAX_WAVEFORM + 1]),
                ..voice()
            },
            MediaBody {
                width: 640,
                height: 480,
                ..voice()
            },
            MediaBody {
                duration_ms: None,
                ..voice()
            },
            MediaBody {
                duration_ms: Some(MAX_DURATION_MS + 1),
                ..voice()
            },
            MediaBody {
                poster: video().poster,
                ..voice()
            },
        ] {
            assert!(!bad.valid(), "{bad:?}");
        }
        assert!(
            MediaBody {
                waveform: Some(vec![255; MAX_WAVEFORM]),
                ..voice()
            }
            .valid()
        );
    }

    #[test]
    fn a_media_message_round_trips_with_bytes_for_the_id_and_the_poster() {
        let c = core(Body::Media(video()));
        let bytes = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), c);
        // PROTOCOL §27: "body": {"media": {"file_id": h'…', "width", "height", "duration_ms", "poster": {"jpeg"}}}
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let m = get(get(&v, "body").unwrap(), "media").unwrap();
        assert!(get(m, "file_id").unwrap().is_bytes());
        assert!(get(get(m, "poster").unwrap(), "jpeg").unwrap().is_bytes());
        assert_eq!(get(&v, "type").unwrap().as_text(), Some("control"));
        // A photo: no length, and a message without a poster is only the size
        let photo = MediaBody {
            duration_ms: None,
            poster: None,
            ..video()
        };
        let bytes = to_cbor(&core(Body::Media(photo.clone()))).unwrap();
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let m = get(get(&v, "body").unwrap(), "media").unwrap();
        assert_eq!(m.as_map().unwrap().len(), 3);
        assert!(photo.valid());
    }

    #[test]
    fn the_fields_are_bounded() {
        assert!(video().valid());
        for bad in [
            MediaBody {
                width: 0,
                ..video()
            },
            MediaBody {
                height: MAX_SIDE + 1,
                ..video()
            },
            MediaBody {
                duration_ms: Some(MAX_DURATION_MS + 1),
                ..video()
            },
            MediaBody {
                poster: Some(MediaPoster { jpeg: vec![] }),
                ..video()
            },
            // Not a JPEG by its first bytes (a PNG)
            MediaBody {
                poster: Some(MediaPoster {
                    jpeg: vec![0x89, b'P', b'N', b'G'],
                }),
                ..video()
            },
            MediaBody {
                poster: Some(MediaPoster {
                    jpeg: [vec![0xFF, 0xD8, 0xFF], vec![0; MAX_POSTER]].concat(),
                }),
                ..video()
            },
        ] {
            assert!(!bad.valid(), "{bad:?}");
        }
        let at_cap = MediaBody {
            poster: Some(MediaPoster {
                jpeg: [vec![0xFF, 0xD8, 0xFF], vec![0; MAX_POSTER - 3]].concat(),
            }),
            ..video()
        };
        assert!(at_cap.valid());
    }

    #[test]
    fn unknown_fields_are_refused() {
        // A future field must come with a new feature, never inside this body (D-63, D-75).
        let mut v: ciborium::Value = from_cbor(&to_cbor(&video()).unwrap()).unwrap();
        if let ciborium::Value::Map(m) = &mut v {
            m.push((
                ciborium::Value::Text("hdr".into()),
                ciborium::Value::Bool(true),
            ));
        }
        let bytes = to_cbor(&v).unwrap();
        assert!(from_cbor::<MediaBody>(&bytes).is_err());
    }

    #[test]
    fn a_layout_round_trips_and_is_bounded() {
        let b = |kind: &str, offset, size| MediaBox {
            kind: kind.into(),
            offset,
            size,
        };
        let l = MediaBoxes {
            file_id: [7; 16],
            boxes: vec![
                b("ftyp", 0, 20),
                b("mdat", 28, 453_701),
                b("moov", 453_729, 3302),
            ],
        };
        assert!(l.valid());
        let c = core(Body::MediaBoxes(l.clone()));
        let bytes = to_cbor(&c).unwrap();
        assert_eq!(from_cbor::<EnvelopeCore>(&bytes).unwrap(), c);
        // PROTOCOL §27.2: "body": {"media_boxes": {"file_id": h'…', "boxes": [{"type", "offset", "size"}]}}
        let v: ciborium::Value = from_cbor(&bytes).unwrap();
        let m = get(get(&v, "body").unwrap(), "media_boxes").unwrap();
        assert!(get(m, "file_id").unwrap().is_bytes());
        let first = &get(m, "boxes").unwrap().as_array().unwrap()[0];
        assert_eq!(get(first, "type").unwrap().as_text(), Some("ftyp"));
        for bad in [
            vec![],
            vec![b("mdat", 0, 7)],
            vec![b("md", 0, 8)],
            vec![b("md\u{1}t", 0, 8)],
            vec![b("mdat", u64::MAX, 8)],
            vec![b("free", 0, 8); MAX_BOXES + 1],
        ] {
            assert!(
                !MediaBoxes {
                    file_id: [1; 16],
                    boxes: bad.clone()
                }
                .valid(),
                "{bad:?}"
            );
        }
        let mut v: ciborium::Value = from_cbor(&to_cbor(&l).unwrap()).unwrap();
        if let ciborium::Value::Map(m) = &mut v {
            m.push((
                ciborium::Value::Text("x".into()),
                ciborium::Value::Bool(true),
            ));
        }
        assert!(from_cbor::<MediaBoxes>(&to_cbor(&v).unwrap()).is_err());
    }

    #[test]
    fn the_poster_never_reaches_debug() {
        let s = format!("{:?}", video());
        assert!(s.contains("1920×1080") && s.contains("6"));
        assert!(!s.contains("255") && !s.contains("216"), "{s}");
    }
}
