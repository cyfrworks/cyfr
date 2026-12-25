// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are a message of the carried Locus wires or are refused: a
//! worker's request and answer, a runner's call and its frames, an
//! authority, a pool's account and an instance's name.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::Secret;
use prima::json;
use prima::locus::host_api::{self, Callback, Frames};
use prima::locus::{authority, envelope, instance, pool, worker};

fuzz_target!(|bytes: &[u8]| {
    let _ = envelope::read_request(bytes);
    let _ = envelope::read_answer(bytes);
    for callback in Callback::ALL {
        if let Ok(args) = host_api::read_call(callback, bytes) {
            let _ = host_api::read_attach(&args);
            let _ = host_api::read_renew(&args);
            let _ = host_api::read_take_rate(&args);
            let _ = host_api::read_fetch_artifact(&args);
            let _ = host_api::read_push_deltas(&args);
            let _ = host_api::read_record_denial(&args);
            let _ = host_api::read_outcome(callback, &args);
            let _ = host_api::read_egress_pin(&args);
            let _ = host_api::read_attached_fetch(&args);
            let _ = host_api::read_runner_exited(&args);
        }
    }
    for status in [200, 401, 409, 503] {
        let _ = worker::read_dispatched(status, bytes);
        let _ = worker::read_reported(status, bytes);
    }
    // Nothing the fuzzer wrote is a frame sealed under this key.
    let seal = Secret::new([7; 32]);
    assert!(Frames::new(&seal, "call").read(bytes).is_err());

    if let Ok(text) = std::str::from_utf8(bytes) {
        let _ = authority::parse_duration(text);
        let _ = envelope::base_url(text);
        let _ = envelope::host_url(text);
        let _ = Callback::from_name(text);
        let _ = Callback::from_route(text);
        if let Ok((home, local)) = instance::decode(text) {
            assert_eq!(instance::encode(home, local).as_deref(), Ok(text));
        }
        if let Ok((home, local)) = instance::decode_folder(text) {
            assert_eq!(instance::encode_folder(home, local).as_deref(), Ok(text));
        }
    }
    if let Ok(document) = json::read_carried(bytes) {
        let _ = authority::Authority::read(&document);
        let _ = pool::Held::read(&document);
        let _ = worker::Status::read(&document);
    }
});
