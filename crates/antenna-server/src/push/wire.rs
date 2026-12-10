// SPDX-License-Identifier: AGPL-3.0-only
//! The CBOR bodies of the gateway API (MAILBOX §6.3, `/push/v1/`), parsed strictly like the mailbox API's
//! ([`crate::wire`]): unknown fields and trailing bytes are `bad_request`, and every value is checked here, so the
//! handlers only see well-formed ones.

use serde::{Deserialize, Serialize};
use serde_bytes::ByteBuf;

use crate::error::{Error, Result};
use crate::wire::{InfoPow, Pow};

/// The gateway protocol version (`v` in every request, `/push/v1/`).
pub const VERSION: u64 = 1;

/// The longest device token or endpoint the gateway takes (§6.3: ≤ 512 bytes).
pub const TOKEN_MAX: usize = 512;

/// The longest app identifier (a bundle id or a package name).
pub const APP_MAX: usize = 255;

/// The most handles one `handles` call issues (§6.3).
pub const HANDLES_MAX: u64 = 64;

/// The bytes of a verification code (§6.3: the first 16 bytes of the HMAC).
pub const CODE_LEN: usize = 16;

/// Apple Push Notification service, production: what TestFlight and App Store builds receive.
pub const APNS: &str = "apns";

/// Apple Push Notification service, the sandbox: what a development build (Xcode, `aps-environment` `development`)
/// receives. Not in MAILBOX §6.3's first draft, which wrote only `apns`: a device token of one environment is refused
/// by the other (`BadDeviceToken`), so the platform says which one (D-163).
pub const APNS_SANDBOX: &str = "apns-sandbox";

/// UnifiedPush (MAILBOX §6.5, D-169): the token is the endpoint URL the app got from its distributor, and the push is
/// encrypted for the app's Web Push keys (RFC 8291).
pub const UP: &str = "up";

/// `webpush-keys = { "p256dh": bstr .size 65, "auth": bstr .size 16 }`: the app's Web Push keys, only for `up`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WebPushKeys {
    /// The app's P-256 public key, uncompressed (`0x04 ‖ x ‖ y`).
    pub p256dh: ByteBuf,
    /// The authentication secret (RFC 8291 §3.2).
    pub auth: ByteBuf,
}

impl WebPushKeys {
    /// The sizes of RFC 8291 and a point on P-256 (the encryption needs one; refused here, before anything is
    /// sealed).
    fn check(&self) -> Result<()> {
        if self.p256dh.len() != 65
            || self.auth.len() != 16
            || web_push_native::p256::PublicKey::from_sec1_bytes(&self.p256dh).is_err()
        {
            return Err(Error::bad(
                "k: UnifiedPush needs p256dh (an uncompressed P-256 point, 65 bytes) and auth (16 bytes)",
            ));
        }
        Ok(())
    }
}

/// What a handle seals (§6.3): the push target of one device.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    /// The platform: [`APNS`], [`APNS_SANDBOX`], [`UP`] (`fcm` is not served).
    pub p: String,
    /// The device token (APNs: hex) or the UnifiedPush endpoint.
    pub t: String,
    /// The Web Push keys of a UnifiedPush target.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub k: Option<WebPushKeys>,
    /// The bundle id or package name the push goes to.
    pub app: String,
    /// The Unix day after which the handle is refused.
    pub exp: u64,
    /// The device's PushKit VoIP token (lower-case hex), for a call's wake (D-209): only in the handles a device asked
    /// for with it, and only for APNs. A gateway before D-209 never issued such a handle.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub v: Option<String>,
}

/// The device a request names: platform, token, keys, app (the body of `verify` and the first fields of `handles`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Device {
    /// The platform.
    pub p: String,
    /// The token.
    pub t: String,
    /// Web Push keys (only for `up`).
    pub k: Option<WebPushKeys>,
    /// The app.
    pub app: String,
}

impl Device {
    /// Checks the shape: a known platform name, an APNs token of hex digits, a UnifiedPush endpoint URL, an app
    /// identifier of printable ASCII, Web Push keys only for `up` and of the right sizes. Returns the token in the
    /// form the gateway keys the device by: an APNs token in lower-case hex, so `AB…` and `ab…` are one device; an
    /// endpoint normalized as a URL (lower-case scheme and host, no default port), so are two spellings of it.
    fn check(p: &str, t: &str, k: Option<&WebPushKeys>, app: &str) -> Result<String> {
        if !matches!(p, APNS | APNS_SANDBOX | "fcm" | UP) {
            return Err(Error::bad("p: unknown platform"));
        }
        if t.is_empty()
            || t.len() > TOKEN_MAX
            || !t.is_ascii()
            || t.chars().any(|c| c.is_ascii_control())
        {
            return Err(Error::bad("t: 1 to 512 printable ASCII bytes"));
        }
        if matches!(p, APNS | APNS_SANDBOX) && !apns_token(t) {
            return Err(Error::bad("t: an APNs token is hex"));
        }
        check_app(app)?;
        match (p, k) {
            (UP, Some(k)) => k.check()?,
            (UP, None) => {
                return Err(Error::bad(
                    "k: UnifiedPush needs p256dh (65 bytes) and auth (16 bytes)",
                ));
            }
            (_, Some(_)) => return Err(Error::bad("k: only for UnifiedPush")),
            (_, None) => {}
        }
        match p {
            APNS | APNS_SANDBOX => Ok(t.to_ascii_lowercase()),
            UP => super::up::endpoint_shape(t, TOKEN_MAX),
            _ => Ok(t.to_owned()),
        }
    }
}

/// An APNs device token or PushKit token: hex digits, an even number of them, at most [`TOKEN_MAX`].
fn apns_token(t: &str) -> bool {
    !t.is_empty()
        && t.len() <= TOKEN_MAX
        && t.len().is_multiple_of(2)
        && t.chars().all(|c| c.is_ascii_hexdigit())
}

/// The body of `verify`: `CBOR({ "v": 1, "p", "t", ? "k", "app", ? "r" })`; its transmitted bytes are what the proof of
/// work covers.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VerifyBody {
    /// Protocol version, 1.
    pub v: u64,
    /// The platform.
    pub p: String,
    /// The token.
    pub t: String,
    /// Web Push keys.
    #[serde(default)]
    pub k: Option<WebPushKeys>,
    /// The app.
    pub app: String,
    /// 16 random bytes, so a device that asks again within the proof's window (an app started twice) does a fresh
    /// proof rather than replay a spent one (not in MAILBOX §6.3's first draft, D-163).
    #[serde(default)]
    pub r: Option<ByteBuf>,
}

impl VerifyBody {
    /// Checks the version and the device.
    pub fn check(self) -> Result<Device> {
        check_version(self.v)?;
        if self.r.as_ref().is_some_and(|r| r.len() != 16) {
            return Err(Error::bad("r: 16 bytes"));
        }
        let t = Device::check(&self.p, &self.t, self.k.as_ref(), &self.app)?;
        Ok(Device {
            p: self.p,
            t,
            k: self.k,
            app: self.app,
        })
    }
}

/// `verify-req = { "req": bstr, "pow": pow }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VerifyReq {
    /// The CBOR of [`VerifyBody`], exactly as sent.
    pub req: ByteBuf,
    /// The proof of work over `req`; absent means `pow_required`.
    #[serde(default)]
    pub pow: Option<Pow>,
}

/// `handles-req = { "v": 1, "p", "t", ? "k", "app", "code": bstr .size 16, "count": uint, ? "voip": tstr }`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HandlesReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The platform.
    pub p: String,
    /// The token.
    pub t: String,
    /// Web Push keys.
    #[serde(default)]
    pub k: Option<WebPushKeys>,
    /// The app.
    pub app: String,
    /// The code the verification push carried.
    pub code: ByteBuf,
    /// How many handles, 1 to [`HANDLES_MAX`].
    pub count: u64,
    /// The device's PushKit VoIP token (hex), sealed into these handles beside `t` so a call wakes it (D-209); APNs
    /// only. An older gateway refuses the field (`bad_request`), and its `info` does not say `voip`.
    #[serde(default)]
    pub voip: Option<String>,
}

/// A checked [`HandlesReq`].
#[derive(Debug)]
pub struct Handles {
    /// The device.
    pub dev: Device,
    /// The code of its verification push.
    pub code: [u8; CODE_LEN],
    /// How many handles.
    pub count: u64,
    /// The VoIP token, lower-case hex.
    pub voip: Option<String>,
}

impl HandlesReq {
    /// Checks the version, the device, the code's size, the count and the VoIP token.
    pub fn check(self) -> Result<Handles> {
        check_version(self.v)?;
        let t = Device::check(&self.p, &self.t, self.k.as_ref(), &self.app)?;
        let code = <[u8; CODE_LEN]>::try_from(self.code.as_slice())
            .map_err(|_| Error::bad("code: 16 bytes"))?;
        if !(1..=HANDLES_MAX).contains(&self.count) {
            return Err(Error::bad("count: 1 to 64"));
        }
        let voip = match self.voip {
            None => None,
            Some(_) if !matches!(self.p.as_str(), APNS | APNS_SANDBOX) => {
                return Err(Error::bad("voip: only for APNs"));
            }
            Some(v) if !apns_token(&v) => return Err(Error::bad("voip: the PushKit token in hex")),
            Some(v) => Some(v.to_ascii_lowercase()),
        };
        let dev = Device {
            p: self.p,
            t,
            k: self.k,
            app: self.app,
        };
        Ok(Handles {
            dev,
            code,
            count: self.count,
            voip,
        })
    }
}

/// `handles-resp = { "handles": [* bstr], "exp": uint }`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HandlesResp {
    /// The handles, each sealed with a fresh salt.
    pub handles: Vec<ByteBuf>,
    /// The Unix day after which they are refused.
    pub exp: u64,
}

/// `wake-req = { "v": 1, "handle": bstr, ? "call": true }`.
#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct WakeReq {
    /// Protocol version, 1.
    pub v: u64,
    /// The handle a mailbox keeps as its push target.
    pub handle: ByteBuf,
    /// A call rings (D-209): a VoIP push when the handle carries a VoIP token, the usual wake otherwise. Absent when
    /// false, so a plain wake is the same bytes as before; a gateway before D-209 refuses it, and the mailbox server
    /// then asks again without it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub call: bool,
}

impl WakeReq {
    /// Checks the version and the handle's size (MAILBOX §4.6: 49 to 1024 bytes).
    pub fn check(&self) -> Result<()> {
        check_version(self.v)?;
        if !(49..=1024).contains(&self.handle.len()) {
            return Err(Error::bad("handle: 49 to 1024 bytes"));
        }
        Ok(())
    }
}

/// `GET /push/v1/info`.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PushInfo {
    /// Gateway protocol versions: `[1]`.
    pub v: Vec<u64>,
    /// The platforms this gateway wakes ([`APNS`], [`APNS_SANDBOX`], [`UP`]).
    pub platforms: Vec<String>,
    /// The apps it wakes (bundle ids).
    pub apps: Vec<String>,
    /// The proof of work `verify` needs.
    pub pow: InfoPow,
    /// It takes a VoIP token in `handles` and rings a call with a VoIP push (D-209). Absent from gateways before it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub voip: bool,
}

/// An app identifier: a bundle id or a package name, of letters, digits, `.`, `-` and `_`.
pub fn check_app(app: &str) -> Result<()> {
    if app.is_empty()
        || app.len() > APP_MAX
        || !app
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
    {
        return Err(Error::bad("app: a bundle id or package name"));
    }
    Ok(())
}

fn check_version(v: u64) -> Result<()> {
    if v == VERSION {
        Ok(())
    } else {
        Err(Error::bad(format!("unsupported version {v}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dev(p: &str, t: &str, app: &str) -> Result<String> {
        Device::check(p, t, None, app)
    }

    fn up_keys() -> WebPushKeys {
        use web_push_native::p256::elliptic_curve::sec1::ToEncodedPoint;
        let public = web_push_native::p256::SecretKey::from_slice(&[9u8; 32])
            .unwrap()
            .public_key();
        WebPushKeys {
            p256dh: ByteBuf::from(public.to_encoded_point(false).as_bytes().to_vec()),
            auth: ByteBuf::from(vec![1; 16]),
        }
    }

    #[test]
    fn devices_are_checked_by_shape() {
        let token = "ab".repeat(32);
        assert!(dev(APNS, &token, "com.example.app").is_ok());
        assert!(dev(APNS_SANDBOX, &token.to_uppercase(), "com.example.app").is_ok());
        assert!(dev("sms", &token, "com.example.app").is_err());
        assert!(dev(APNS, "xyz", "com.example.app").is_err());
        assert!(dev(APNS, "abc", "com.example.app").is_err());
        assert!(dev(APNS, &"a".repeat(514), "com.example.app").is_err());
        assert!(dev(APNS, &token, "com example").is_err());
        assert!(dev(APNS, &token, "").is_err());
        let keys = up_keys();
        assert!(Device::check(APNS, &token, Some(&keys), "com.example.app").is_err());
        assert!(
            Device::check(
                "up",
                "https://push.example.com/x",
                Some(&keys),
                "org.example"
            )
            .is_ok()
        );
        assert!(Device::check("up", "https://push.example.com/x", None, "org.example").is_err());
    }

    #[test]
    fn unifiedpush_endpoints_and_keys_are_checked_by_shape() {
        let keys = up_keys();
        let up = |t: &str, k: &WebPushKeys| Device::check(UP, t, Some(k), "org.example.app");
        assert_eq!(
            up("HTTPS://Push.Example.com:443/upAbC?up=1", &keys).unwrap(),
            "https://push.example.com/upAbC?up=1"
        );
        for bad in [
            "push.example.com/x",
            "https://user:pw@push.example.com/x",
            "https://push.example.com/x#f",
            "https://push.example.com/a b",
            "ftp://push.example.com/x",
            "https:///x",
        ] {
            assert!(up(bad, &keys).is_err(), "{bad}");
        }
        assert!(
            up(
                &format!("https://push.example.com/{}", "a".repeat(500)),
                &keys
            )
            .is_err()
        );
        // The sizes are exact, and p256dh a point on the curve in uncompressed form
        let t = "https://push.example.com/x";
        let mut short = keys.clone();
        short.p256dh.pop();
        assert!(up(t, &short).is_err());
        let mut compressed = keys.clone();
        compressed.p256dh = ByteBuf::from(keys.p256dh[..33].to_vec());
        compressed.p256dh[0] = 2;
        assert!(up(t, &compressed).is_err());
        let mut off_curve = keys.clone();
        off_curve.p256dh[64] ^= 1;
        assert!(up(t, &off_curve).is_err());
        let mut auth = keys.clone();
        auth.auth.push(0);
        assert!(up(t, &auth).is_err());
        let zeros = WebPushKeys {
            p256dh: ByteBuf::from(vec![4; 65]),
            auth: ByteBuf::from(vec![1; 16]),
        };
        assert!(up(t, &zeros).is_err());
    }

    #[test]
    fn an_apns_token_is_keyed_in_lower_case() {
        let body = VerifyBody {
            v: 1,
            p: APNS.into(),
            t: "ABCDEF".into(),
            k: None,
            app: "com.example.app".into(),
            r: None,
        };
        assert_eq!(body.check().unwrap().t, "abcdef");
    }
}
