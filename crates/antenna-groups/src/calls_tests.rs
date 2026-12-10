// SPDX-License-Identifier: AGPL-3.0-only
//! The SFrame key schedule against RFC 9605's own numbers: the test vectors of Appendix C.3 (`derive_key_salt`) and
//! the KIDs of Figure 9 (§5.2).

use super::*;

fn unhex(s: &str) -> Vec<u8> {
    let s: String = s.split_whitespace().collect();
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("hex"))
        .collect()
}

/// RFC 9605 Appendix C.3: `(cipher_suite, sframe_key, sframe_salt)` for `kid = 0x123`,
/// `base_key = 000102…0f`.
const C3: &[(u16, &str, &str)] = &[
    (
        0x0001,
        "3f7d9a7c83ae8e1c8a11ae695ab59314 b367e359fadac7b9c46b2bc6f81f46e1 6b96f0811868d59402b7e870102720b3",
        "50b29329a04dc0f184ac3168",
    ),
    (
        0x0002,
        "e2ec5c797540310483b16bf6e7a570d2 a27d192fe869c7ccd8584a8d9dab9154 9fbe553f5113461ec6aa83bf3865553e",
        "e68ac8dd3d02fbcd368c5577",
    ),
    (
        0x0003,
        "2c5703089cbb8c583475e4fc461d97d1 8809df79b6d550f78eb6d50ffa80d892 11d57909934f46f5405e38cd583c69fe",
        "38c16e4f5159700c00c7f350",
    ),
    (
        0x0004,
        "d34f547f4ca4f9a7447006fe7fcbf768",
        "75234edefe07819026751816",
    ),
    (
        0x0005,
        "d3e27b0d4a5ae9e55df01a70e6d4d28d 969b246e2936f4b7a5d9b494da6b9633",
        "84991c167b8cd23c93708ec7",
    ),
];

#[test]
fn derive_key_salt_matches_the_rfc_9605_vectors() {
    let base_key = unhex("000102030405060708090a0b0c0d0e0f");
    for (suite, key, salt) in C3 {
        let s = SframeSuite::from_code(*suite).expect("suite");
        assert_eq!(s.code(), *suite);
        let k = derive_key_salt(s, 0x123, &base_key).expect("derive");
        assert_eq!(*k.key, unhex(key), "sframe_key of {suite:#06x}");
        assert_eq!(*k.salt, unhex(salt), "sframe_salt of {suite:#06x}");
        assert_eq!(k.key.len(), s.nk());
        assert_eq!(format!("{k:?}"), "SframeKeys(..)");
    }
    // Another KID gives another key: the KID is what separates the members who share one base_key
    let s = SframeSuite::Aes128GcmSha256_128;
    let a = derive_key_salt(s, 0x123, &base_key).expect("a");
    let b = derive_key_salt(s, 0x124, &base_key).expect("b");
    assert_ne!(*a.key, *b.key);
    assert_ne!(*a.salt, *b.salt);
    assert!(SframeSuite::from_code(0).is_err());
    assert!(SframeSuite::from_code(0xf000).is_err());
}

/// RFC 9605 Figure 9 (E = 4, S = 6).
#[test]
fn kids_match_the_rfc_9605_example() {
    for (context, index, epoch, want) in [
        (0, 3, 14, 0x3e),
        (0, 7, 14, 0x7e),
        (0, 20, 14, 0x14e),
        (0, 3, 15, 0x3f),
        (0, 5, 15, 0x5f),
        (2, 2, 16, 0x820),
        (3, 2, 16, 0xc20),
        (0, 33, 17, 0x211),
        (0, 51, 17, 0x331),
    ] {
        let k = kid(context, index, epoch, 6).expect("kid");
        assert_eq!(k, want, "context {context}, index {index}, epoch {epoch}");
        let p = split_kid(k, 6).expect("split");
        assert_eq!(
            p,
            KidParts {
                context,
                index,
                epoch_low: epoch % 16
            }
        );
    }
}

/// An index or a context that does not fit would give two senders one KID: refused.
#[test]
fn kids_that_would_collide_are_refused() {
    assert!(kid(0, 64, 1, 6).is_err(), "index 64 needs 7 bits");
    assert!(kid(0, 63, 1, 6).is_ok());
    assert!(
        kid(1 << 54, 0, 1, 6).is_err(),
        "context over 64 - 6 - 4 bits"
    );
    assert!(kid((1 << 54) - 1, 0, 1, 6).is_ok());
    assert!(kid(0, 1, 1, 0).is_err(), "a group of one has only index 0");
    assert!(kid(0, 0, 1, 33).is_err());
    assert_eq!(
        kid(0, u32::MAX, 0, 32).expect("32 bits"),
        u64::from(u32::MAX) << 4
    );
}

#[test]
fn index_bits_cover_the_tree_width() {
    for (width, bits) in [(1, 0), (2, 1), (3, 2), (4, 2), (5, 3), (64, 6), (65, 7)] {
        assert_eq!(index_bits(width), bits, "width {width}");
    }
}
