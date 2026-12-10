// SPDX-License-Identifier: AGPL-3.0-only
//! The SFU of group calls (D-210; experimental): the node's own SFU (its URL, API key and secret) and the join tokens
//! it mints from them.
//!
//! The SFU (LiveKit server) admits a participant with a JWT signed with HMAC-SHA256 under the API secret (JWS HS256,
//! RFC 7515/7519), the scheme LiveKit defines for its access tokens. The node mints one per join, for exactly one room
//! and one identity, for a short time, with only the grants a participant needs: join that room, publish its camera and
//! microphone, subscribe. No name, no metadata, no admin, recording, data or room-listing grant: the SFU learns a
//! random room and a random identity, never a person. HMAC-SHA256 comes from aws-lc-rs, the audited library our TLS
//! uses; the JWT is only its encoding (no custom cryptography, SPEC §15). Like a relay grant (CALLS.md §4), the secret
//! lives in the node's encrypted store and is never shown, logged or sent.

use antenna_proto::control::code;
use antenna_proto::group_call::{valid_sfu_url, valid_sid};
use aws_lc_rs::hmac;
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};
use crate::store::Db;

const META_SFU: &str = "group_call_sfu";

/// How long a join token is accepted for a new connection. The SFU renews it over the signalling connection while the
/// participant stays (LiveKit sends a fresh token before the old one expires), so it only bounds a token that leaks.
pub const TOKEN_TTL_SECS: u64 = 15 * 60;
/// The longest API key and secret.
const MAX_KEY: usize = 128;
/// The shortest API secret: LiveKit refuses keys under 32 characters.
const MIN_SECRET: usize = 32;

/// The node's own SFU. Nothing here derives `Debug`: the secret stays out of the logs.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Sfu {
    /// The SFU's `wss://` URL.
    pub url: String,
    /// The API key (the token's issuer).
    pub key: String,
    /// The API secret the tokens are signed with.
    pub secret: String,
}

fn key_chars(s: &str) -> bool {
    s.bytes()
        .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
}

impl Sfu {
    /// A `wss://` URL, a key of 1…128 and a secret of 32…128 URL-safe characters.
    pub(crate) fn new(url: &str, key: &str, secret: &str) -> Result<Self> {
        if !valid_sfu_url(url)
            || key.is_empty()
            || key.len() > MAX_KEY
            || !key_chars(key)
            || secret.len() < MIN_SECRET
            || secret.len() > MAX_KEY
            || !key_chars(secret)
        {
            return Err(Error::bad_request(
                "an SFU needs a wss:// URL, an API key of 1 to 128 and a secret of 32 to 128 characters (letters, \
                 digits, - _ .)",
            ));
        }
        Ok(Sfu {
            url: url.to_owned(),
            key: key.to_owned(),
            secret: secret.to_owned(),
        })
    }

    /// From the store.
    pub(crate) fn load(db: &Db) -> Result<Option<Self>> {
        match db.meta_get(META_SFU)? {
            None => Ok(None),
            Some(s) => serde_json::from_str(&s)
                .map(Some)
                .map_err(|e| Error::internal(format!("the SFU in the database: {e}"))),
        }
    }

    /// To the store.
    pub(crate) fn save(&self, db: &Db) -> Result<()> {
        let s =
            serde_json::to_string(self).map_err(|e| Error::internal(format!("the SFU: {e}")))?;
        db.meta_set(META_SFU, &s)
    }

    /// Removes it from the store.
    pub(crate) fn remove(db: &Db) -> Result<()> {
        db.meta_delete(META_SFU)
    }

    /// A join token for `identity` in `room`, valid from `now` (Unix s) for [`TOKEN_TTL_SECS`]. Returns the token
    /// and its expiry.
    pub(crate) fn token(&self, room: &str, identity: &str, now: u64) -> Result<(String, u64)> {
        if !valid_sid(identity) || room.is_empty() || !room.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(Error::new(
                code::BAD_REQUEST,
                "a room and an identity in hex",
            ));
        }
        let exp = now.saturating_add(TOKEN_TTL_SECS);
        let claims = Claims {
            iss: &self.key,
            sub: identity,
            // A little before now: a device whose clock runs behind the SFU's would otherwise be refused
            nbf: now.saturating_sub(60),
            exp,
            video: Grants {
                room,
                room_join: true,
                can_publish: true,
                can_subscribe: true,
                can_publish_data: false,
                can_update_own_metadata: false,
                can_publish_sources: &["camera", "microphone"],
            },
        };
        Ok((sign_hs256(&self.secret, &claims)?, exp))
    }
}

/// The claims of a LiveKit access token: exactly the grants a participant of a group call needs.
#[derive(Serialize)]
struct Claims<'a> {
    iss: &'a str,
    sub: &'a str,
    nbf: u64,
    exp: u64,
    video: Grants<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Grants<'a> {
    room: &'a str,
    room_join: bool,
    can_publish: bool,
    can_subscribe: bool,
    can_publish_data: bool,
    can_update_own_metadata: bool,
    can_publish_sources: &'a [&'a str],
}

/// JWS compact serialization with `{"alg":"HS256","typ":"JWT"}` (RFC 7515 §7.1, RFC 7519).
fn sign_hs256(secret: &str, claims: &impl Serialize) -> Result<String> {
    let b64 = data_encoding::BASE64URL_NOPAD;
    let header = b64.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let body = serde_json::to_vec(claims).map_err(|e| Error::internal(format!("token: {e}")))?;
    let input = format!("{header}.{}", b64.encode(&body));
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret.as_bytes());
    let sig = hmac::sign(&key, input.as_bytes());
    Ok(format!("{input}.{}", b64.encode(sig.as_ref())))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sfu() -> Sfu {
        Sfu::new("wss://sfu.example.com", "APIexample", &"s".repeat(32)).expect("sfu")
    }

    #[test]
    fn hs256_matches_an_independent_computation() {
        // Computed independently with Python's hmac and base64 modules: base64url(HMAC-SHA256(b"secret",
        // b"<header>.<body>")) after the two base64url parts, padding removed
        let t = sign_hs256("secret", &serde_json::json!({"sub": "x"})).expect("sign");
        assert_eq!(
            t,
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ4In0.TKECX_pF_bzlcgrzGibhwL3tklDD4LdEEzXVQCw00qY"
        );
    }

    #[test]
    fn a_token_names_one_room_and_one_identity_and_grants_nothing_else() {
        let (t, exp) = sfu()
            .token("ab".repeat(16).as_str(), "0123456789abcdef", 1_790_000_000)
            .expect("token");
        assert_eq!(exp, 1_790_000_000 + TOKEN_TTL_SECS);
        let parts: Vec<&str> = t.split('.').collect();
        assert_eq!(parts.len(), 3);
        let body: serde_json::Value = serde_json::from_slice(
            &data_encoding::BASE64URL_NOPAD
                .decode(parts[1].as_bytes())
                .expect("b64"),
        )
        .expect("json");
        assert_eq!(
            body,
            serde_json::json!({
                "iss": "APIexample",
                "sub": "0123456789abcdef",
                "nbf": 1_790_000_000u64 - 60,
                "exp": exp,
                "video": {
                    "room": "ab".repeat(16),
                    "roomJoin": true,
                    "canPublish": true,
                    "canSubscribe": true,
                    "canPublishData": false,
                    "canUpdateOwnMetadata": false,
                    "canPublishSources": ["camera", "microphone"],
                }
            })
        );
        // No name, metadata or admin grant ever (the SFU must not learn who calls)
        for absent in [
            "name",
            "metadata",
            "roomAdmin",
            "roomCreate",
            "roomList",
            "roomRecord",
            "hidden",
        ] {
            assert!(
                !parts[1].is_empty()
                    && !String::from_utf8_lossy(
                        &data_encoding::BASE64URL_NOPAD
                            .decode(parts[1].as_bytes())
                            .expect("b64")
                    )
                    .contains(absent)
            );
        }
        // An identity that is not a join's random one, or a room that is not hex, is refused
        assert!(sfu().token("ab", "Alice", 0).is_err());
        assert!(sfu().token("room name", "0123456789abcdef", 0).is_err());
    }

    #[test]
    fn an_sfu_needs_a_wss_url_and_a_long_secret() {
        assert!(Sfu::new("ws://sfu.example.com", "k", &"s".repeat(32)).is_err());
        assert!(Sfu::new("wss://sfu.example.com", "k", &"s".repeat(31)).is_err());
        assert!(Sfu::new("wss://sfu.example.com", "", &"s".repeat(32)).is_err());
        assert!(Sfu::new("wss://sfu.example.com", "k y", &"s".repeat(32)).is_err());
        assert!(Sfu::new("wss://sfu.example.com:7880", "k", &"s".repeat(32)).is_ok());
    }
}
