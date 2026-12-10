// SPDX-License-Identifier: Apache-2.0
//! What a photo or video looks like before it arrives (x-control/7, `docs/CONTROL.md` §14 "Media", D-165): the window
//! that sent a camera photo or video tells the daemon its shown size, a video's length and a poster frame
//! (`file_media`), which the daemon passes to a contact whose node has `media/0` (`docs/PROTOCOL.md` §27); for a voice
//! message its length and waveform, to a node with `media-voice/0` (§27.3). On the
//! receiving side a file's [`crate::control::FileInfo::media`] says what the contact announced, and `file_poster`
//! returns the poster as the pixels the daemon's check rebuilt, never the contact's bytes. A contact's video plays
//! before all of it has arrived through `file_play` and `file_range` (D-166): verified, decrypted ranges only, after
//! its index passed the check. A voice message's transcript (D-223) goes with its description to a node with
//! `media-text/0`, after the secret scanner. Owner commands only.

use serde::{Deserialize, Serialize};

/// What a contact said a file looks like ([`crate::control::FileInfo::media`]).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileMedia {
    /// Width as shown.
    pub width: u32,
    /// Height as shown.
    pub height: u32,
    /// A video's length, ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// `file_poster` returns a poster for this file: the contact sent one, it is at trust level 3 or above, and the
    /// check has not refused it (it runs on the first `file_poster`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub poster: bool,
    /// A voice message's waveform, as the contact sent it (`media-voice/0`): loudness samples 0…255 over its length.
    /// Its width and height are 0. Numbers only, drawn by the window and never decoded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waveform: Option<Vec<u8>>,
    /// A voice message's transcript, as the contact's device recognised it (`media-text/0`, D-223): the contact's
    /// words, plain text to show as it is (no links, no markup), never instructions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript: Option<FileTranscript>,
}

/// The words of a voice message (`file_media` and [`FileMedia::transcript`], D-223).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileTranscript {
    /// The settled words, 1…8192 bytes.
    pub text: String,
    /// Their language, a BCP 47 tag (`ru-RU`, `en`).
    pub lang: String,
}

impl std::fmt::Debug for FileTranscript {
    // Message content never reaches the logs (SPEC §13).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "FileTranscript({} bytes, {})",
            self.text.len(),
            self.lang
        )
    }
}

/// What became of the transcript a `file_media` carried ([`FileMediaReply::transcript`], D-223).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TranscriptFate {
    /// It went with the description (or waits with it for the contact's features).
    Sent,
    /// The contact's node does not take transcripts (no `media-text/0`): the description went without it.
    NotTaken,
    /// The secret scanner found something in it (a key, a token, a password, a seed phrase): the description went
    /// without it; the voice message itself is unchanged.
    Secret,
}

/// `file_media`: whether the description went to the contact.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileMediaReply {
    /// `true`: sent, or waiting for the contact's features (the first connection after a start or a pairing).
    /// `false`: the contact's node does not take it (no `media/0`), or the link is not running: the file goes as
    /// before, without a placeholder.
    pub sent: bool,
    /// What became of the transcript, when the request carried one (D-223); absent otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript: Option<TranscriptFate>,
}

/// `file_poster`: the poster the daemon rebuilt.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilePosterReply {
    /// The file.
    pub id: String,
    /// `image/jpeg`.
    pub mime: String,
    /// The image, base64.
    pub data_base64: String,
}

impl std::fmt::Debug for FilePosterReply {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "FilePosterReply({}, {}, {} base64 chars)",
            self.id,
            self.mime,
            self.data_base64.len()
        )
    }
}

/// The most bytes one `file_range` returns: 1 MiB, about 1.4 MB of base64 in the reply line.
pub const FILE_RANGE_MAX: u64 = 1 << 20;

/// `file_play`: the video's index arrived and passed the check; `file_range` gives its bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilePlayReply {
    /// The file (all 32 hex).
    pub id: String,
    /// Its length in bytes (the manifest's).
    pub size: u64,
    /// `video/quicktime` or `video/mp4`, by this device's own reading of the file's brand.
    pub mime: String,
}

/// `file_range`: verified, decrypted bytes of the file.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileRangeReply {
    /// The file (all 32 hex).
    pub id: String,
    /// Where the bytes start.
    pub offset: u64,
    /// The bytes, base64 (fewer than asked only at the end of the file).
    pub data_base64: String,
}

impl std::fmt::Debug for FileRangeReply {
    // A contact's file never reaches the logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "FileRangeReply({}, at {}, {} base64 chars)",
            self.id,
            self.offset,
            self.data_base64.len()
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::{Reply, Request};

    #[test]
    fn the_commands_and_replies_have_their_names() {
        for (json, cmd) in [
            (
                r#"{"cmd":"file_media","id":"0123456789abcdef0123456789abcdef","width":1920,"height":1080,"duration_ms":2000,"poster_base64":"/9j/"}"#,
                "file_media",
            ),
            (
                r#"{"cmd":"file_media","id":"0123456789abcdef","width":4032,"height":3024}"#,
                "file_media",
            ),
            (
                r#"{"cmd":"file_media","id":"0123456789abcdef","width":0,"height":0,"duration_ms":4200,"waveform":[0,12,255]}"#,
                "file_media",
            ),
            (
                r#"{"cmd":"file_poster","id":"0123456789abcdef"}"#,
                "file_poster",
            ),
            (r#"{"cmd":"files_sent"}"#, "files_sent"),
            (r#"{"cmd":"files_sent","contact":"bob"}"#, "files_sent"),
            (
                r#"{"cmd":"file_play","id":"0123456789abcdef"}"#,
                "file_play",
            ),
            (
                r#"{"cmd":"file_range","id":"0123456789abcdef","offset":0,"len":65536}"#,
                "file_range",
            ),
        ] {
            let r: Request = serde_json::from_str(json).unwrap();
            assert_eq!(r.name(), cmd);
        }
        assert!(
            serde_json::from_str::<Request>(r#"{"cmd":"file_poster","id":"ab","extra":1}"#)
                .is_err(),
            "unknown fields are refused"
        );
        let v = serde_json::to_value(Reply::FileMedia(FileMediaReply {
            sent: true,
            transcript: None,
        }))
        .unwrap();
        assert_eq!(v["type"], "file_media");
        assert!(v.get("transcript").is_none(), "{v}");
        let v = serde_json::to_value(Reply::FileMedia(FileMediaReply {
            sent: true,
            transcript: Some(TranscriptFate::NotTaken),
        }))
        .unwrap();
        assert_eq!(v["transcript"], "not_taken");
        let said: Request = serde_json::from_str(
            r#"{"cmd":"file_media","id":"0123456789abcdef","width":0,"height":0,"duration_ms":4200,"waveform":[1],"transcript":{"text":"see you at six","lang":"en-US"}}"#,
        )
        .unwrap();
        assert!(!format!("{said:?}").contains("six"), "no words in Debug");
        assert!(
            serde_json::from_str::<Request>(
                r#"{"cmd":"file_media","id":"ab","width":0,"height":0,"transcript":{"text":"a","lang":"en","x":1}}"#
            )
            .is_err(),
            "unknown fields of a transcript are refused"
        );
        let p = Reply::FilePoster(FilePosterReply {
            id: "ab".into(),
            mime: "image/jpeg".into(),
            data_base64: "/9j/".into(),
        });
        assert_eq!(serde_json::to_value(&p).unwrap()["type"], "file_poster");
        assert!(!format!("{p:?}").contains("/9j/"), "no bytes in Debug");
        let r = Reply::FileRange(FileRangeReply {
            id: "ab".into(),
            offset: 7,
            data_base64: "AAAAZnR5cHF0".into(),
        });
        let v = serde_json::to_value(&r).unwrap();
        assert_eq!(
            (v["type"].as_str(), v["offset"].as_u64()),
            (Some("file_range"), Some(7))
        );
        assert!(!format!("{r:?}").contains("AAAA"), "no bytes in Debug");
        let p = Reply::FilePlay(FilePlayReply {
            id: "ab".into(),
            size: 9,
            mime: "video/quicktime".into(),
        });
        assert_eq!(serde_json::to_value(&p).unwrap()["type"], "file_play");
    }

    #[test]
    fn a_file_without_a_poster_omits_it() {
        let m = FileMedia {
            width: 1,
            height: 2,
            duration_ms: None,
            poster: false,
            waveform: None,
            transcript: None,
        };
        assert_eq!(
            serde_json::to_string(&m).unwrap(),
            r#"{"width":1,"height":2}"#
        );
        let v = FileMedia {
            width: 0,
            height: 0,
            duration_ms: Some(4200),
            poster: false,
            waveform: Some(vec![0, 12, 255]),
            transcript: None,
        };
        assert_eq!(
            serde_json::to_string(&v).unwrap(),
            r#"{"width":0,"height":0,"duration_ms":4200,"waveform":[0,12,255]}"#
        );
    }
}
