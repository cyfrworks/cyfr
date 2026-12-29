// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are a message of the carried Locus wires or are refused: a
//! worker's request and answer, an assignment and the keys of its attempt,
//! a runner's call and its frames, an authority, a pool's account, an
//! instance's name, a frame of a home's stream and whom it takes for its
//! Locus. What is read under a key was written under it, and is
//! written again to what reads the same.
//!
//! The input's first 32 bytes are the key, its next 12 a nonce, and the
//! rest is the message: one a writer made is replayed beside its key.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::locus::host_api::{self, Callback, Frame, FrameRefusal, Frames};
use prima::locus::worker::{
    self, Assignment, Token, TokenRefusal, open_attempt_keys, seal_attempt_keys,
};
use prima::locus::identity::Identities;
use prima::locus::stream::{self, End, HEAD_BYTES, Head, Ledger};
use prima::locus::{authority, envelope, instance, pool};
use prima::mac::Key;
use prima::seal::IV_BYTES;
use prima::{Secret, b64, json};

const CALL: &str = "call";

/// A frame that is read under `key` was sealed under it: another key
/// refuses it, and written again in its place it reads as itself.
fn frame(key: &Key, another: &Key, iv: &[u8; IV_BYTES], bytes: &[u8]) {
    let Ok(read) = Frames::new(key, CALL).read(bytes) else {
        return;
    };
    assert_eq!(
        Frames::new(another, CALL).read(bytes),
        Err(FrameRefusal::Unsealable)
    );
    let written = Frames::new(key, CALL)
        .write(&read, iv)
        .expect("a frame that was read is written");
    assert_eq!(Frames::new(key, CALL).read(&written[4..]), Ok(read));
}

/// An answer of the input's own bytes, written and read in order, and its
/// first frame refused once a bit of its tag is changed.
fn answer(key: &Key, iv: &[u8; IV_BYTES], bytes: &[u8]) {
    let (mut writer, mut reader) = (Frames::new(key, CALL), Frames::new(key, CALL));
    let head = Frame::Head {
        status: 200,
        headers: vec![("content-type".to_owned(), "text/plain".to_owned())],
    };
    for (place, frame) in [head, Frame::Chunk(bytes.to_vec()), Frame::End]
        .into_iter()
        .enumerate()
    {
        // Each frame under a nonce of its own.
        let mut its_iv = *iv;
        its_iv[0] ^= u8::try_from(place).expect("three frames");
        let Ok(written) = writer.write(&frame, &its_iv) else {
            // A chunk past the bound, which no frame carries.
            return;
        };
        let (length, sealed) = written.split_at(4);
        assert_eq!(
            length,
            u32::try_from(sealed.len())
                .expect("a frame's length")
                .to_be_bytes()
        );
        if place == 0 {
            let mut forged = b64::decode_url(&String::from_utf8_lossy(&sealed[1..]))
                .expect("a sealed frame is base64");
            forged[IV_BYTES] ^= 1;
            let forged = [&sealed[..1], b64::encode_url(&forged).as_bytes()].concat();
            assert_eq!(
                Frames::new(key, CALL).read(&forged),
                Err(FrameRefusal::Unsealable)
            );
        }
        assert_eq!(reader.read(sealed), Ok(frame));
    }
    assert!(writer.done() && reader.done());
}

/// A token is an assignment or is refused, whoever signed it. One that
/// verifies under `key` verifies under no other, and an assignment signed
/// again reads back as itself.
fn assignment(key: &Key, another: &Key, text: &str) {
    let token = Token::from_wire(text.to_owned());
    let Ok(read) = Assignment::read(&token) else {
        assert!(Assignment::verify(&token, key, 0).is_err());
        return;
    };
    if let Ok(verified) = Assignment::verify(&token, key, read.claim_by) {
        assert!(verified == read);
        assert!(Assignment::verify(&token, another, read.claim_by) == Err(TokenRefusal::BadMac));
        if let Some(late) = read.claim_by.checked_add(1) {
            assert!(Assignment::verify(&token, key, late) == Err(TokenRefusal::ClaimExpired));
        }
    }
    if let Ok(signed) = read.sign(key) {
        // What is signed is the assignment's canonical bytes, which spell a
        // number one way: a `0.0` that was read is signed as `0`. So the
        // token is held to the token it reads back and signs again to, not
        // to the assignment it was made from.
        let verified = Assignment::verify(&signed, key, read.claim_by);
        let again = verified.expect("what the key signed verifies under it");
        assert!(Assignment::read(&signed).is_ok_and(|unverified| unverified == again));
        assert!(again.sign(key).is_ok_and(|resigned| resigned == signed));
        assert!(Assignment::verify(&signed, another, read.claim_by) == Err(TokenRefusal::BadMac));
    }
}

/// An attempt's keys open under the key they were sealed for and no other,
/// and seal again to what opens the same.
fn attempt_keys(key: &Key, another: &Key, iv: &[u8; IV_BYTES], text: &str) {
    let Ok((attempt, keys)) = open_attempt_keys(key, text) else {
        return;
    };
    assert!(open_attempt_keys(another, text).is_err());
    let again =
        seal_attempt_keys(key, &attempt, &keys, iv).expect("an attempt that was read is written");
    let (same, same_keys) = open_attempt_keys(key, &again).expect("and opens again");
    assert_eq!(same, attempt);
    assert!(same_keys.call.eq_ct(&keys.call) && same_keys.seal.eq_ct(&keys.seal));
}

/// The frames of a stream whose ends said these bytes, one after the other: a
/// frame that is read is written to the bytes it was read from, whatever an
/// end takes the other may say, and no more is ever open than may be.
fn streams(mut bytes: &[u8]) {
    let (mut home, mut locus) = (Ledger::new(End::Home), Ledger::new(End::Locus));
    while let Some((head, rest)) = bytes.split_first_chunk::<HEAD_BYTES>() {
        let Ok(read) = Head::read(head) else { return };
        let Some((payload, rest)) = rest.split_at_checked(read.bytes) else {
            return;
        };
        let Ok(frame) = stream::Frame::read(read, payload.to_vec()) else {
            return;
        };
        let written = frame.write().expect("a frame that was read is written");
        assert_eq!(written, [&head[..], payload].concat());
        // Whose turn it is to say something is no part of a frame: it is the
        // home's where the exchange is one the home may open.
        let by_home = frame.exchange() % 2 == 1;
        let (by, to) = if by_home {
            (&mut home, &mut locus)
        } else {
            (&mut locus, &mut home)
        };
        match (by.sends(&frame), to.takes(&frame)) {
            (Ok(()), Ok(_)) => {}
            (Err(own), Err(other)) => {
                assert_eq!(own, other);
                return;
            }
            (own, other) => panic!("one end has {own:?} of what the other has {other:?}"),
        }
        for end in [End::Home, End::Locus] {
            assert_eq!(home.count(end), locus.count(end));
            assert!(home.count(end) <= stream::MAX_EXCHANGES);
        }
        bytes = rest;
    }
}

fuzz_target!(|bytes: &[u8]| {
    let Some((key, rest)) = bytes.split_first_chunk::<32>() else {
        return;
    };
    let Some((iv, bytes)) = rest.split_first_chunk::<IV_BYTES>() else {
        return;
    };
    let (key, another) = (Secret::new(*key), Secret::new(key.map(|byte| !byte)));

    let _ = envelope::read_request(bytes);
    let _ = envelope::read_answer(bytes);
    for callback in Callback::ALL {
        if let Ok(args) = host_api::read_call(callback, bytes) {
            if let Some(token) = host_api::read_attach(&args) {
                assignment(&key, &another, token.as_str());
            }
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
    let _ = Identities::read(bytes);
    streams(bytes);
    frame(&key, &another, iv, bytes);
    answer(&key, iv, bytes);

    if let Ok(text) = std::str::from_utf8(bytes) {
        assignment(&key, &another, text);
        attempt_keys(&key, &another, iv, text);
        let _ = authority::parse_duration(text);
        let _ = envelope::base_url(text);
        let _ = Callback::from_name(text);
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
