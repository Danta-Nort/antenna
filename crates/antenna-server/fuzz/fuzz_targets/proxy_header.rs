// SPDX-License-Identifier: AGPL-3.0-only
//! Drives `proxy::parse` with arbitrary bytes (D-161). Properties: no panic; an accepted header is never longer than
//! the bytes given or than the cap; a header the parser accepts parses again to the same answer from its own bytes
//! alone, so nothing after it was read; a `PROXY` answer re-encoded by `proxy::header` parses to the same address.
#![no_main]

use antenna_server::proxy;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Ok((src, len)) = proxy::parse(data) {
        assert!(len <= data.len());
        assert!(len <= proxy::FIXED_LEN + proxy::MAX_REST);
        assert_eq!(proxy::parse(&data[..len]).ok(), Some((src, len)));
        if let Some(src) = src {
            let again = proxy::header(src, src);
            assert_eq!(proxy::parse(&again).ok().and_then(|(s, _)| s), Some(src));
        }
    }
});
