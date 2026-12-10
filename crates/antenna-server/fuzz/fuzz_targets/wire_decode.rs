// SPDX-License-Identifier: AGPL-3.0-only
//! Feeds arbitrary bytes to every request body of MAILBOX §4.6 and to the checks that follow the decoding. The
//! property: no input panics, hangs or allocates without bound; a body that decodes and passes its check yields
//! well-formed values.
#![no_main]

use antenna_server::wire::{
    self, AckReq, CreateBody, CreateReq, DeleteReq, GetReq, PushReq, PushTarget, PutReq,
};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Ok(req) = wire::decode::<CreateReq>(data) {
        // The inner body is parsed from the transmitted bytes, as the handler does (mailbox.rs create).
        if let Ok(body) = wire::decode::<CreateBody>(&req.req) {
            if let Ok(c) = body.check() {
                assert_ne!(c.rid, c.wid);
            }
        }
    }
    // The inner body also directly, so the fuzzer reaches its checks without building a valid envelope first.
    if let Ok(body) = wire::decode::<CreateBody>(data) {
        if let Ok(c) = body.check() {
            assert_ne!(c.rid, c.wid);
        }
    }
    if let Ok(t) = wire::decode::<PushTarget>(data) {
        let _ = t.check();
    }
    if let Ok(r) = wire::decode::<PutReq>(data) {
        if let Ok(wcap) = r.check() {
            assert_eq!(wcap.as_slice(), r.wcap.as_slice());
        }
    }
    if let Ok(r) = wire::decode::<GetReq>(data) {
        for b in &r.boxes {
            let _ = wire::bytes32(&b.rcap, "rcap");
        }
    }
    if let Ok(r) = wire::decode::<AckReq>(data) {
        let _ = wire::rcap_of(r.v, &r.rcap);
    }
    if let Ok(r) = wire::decode::<DeleteReq>(data) {
        let _ = wire::rcap_of(r.v, &r.rcap);
    }
    if let Ok(r) = wire::decode::<PushReq>(data) {
        let _ = wire::rcap_of(r.v, &r.rcap);
        if let Some(t) = &r.target {
            let _ = t.check();
        }
    }
});
