// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any document is an entry of an account's log, an account, a key or a
//! message of signing in, or is refused, and no log makes an account
//! without a signature that verifies.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{
    DeviceAnswer, NewPasskey, PageAnswer, PasskeyAnswer, Request, parse_fragment,
};
use prima::identity::{Entry, Identifier, Key, State, Verifier};
use prima::json;

/// Whether every signature verifies.
struct Says(bool);

impl Verifier for Says {
    fn ed25519(&self, _key: &[u8; 32], _message: &[u8], _signature: &[u8; 64]) -> bool {
        self.0
    }

    fn es256(&self, _key: &[u8; 65], _message: &[u8], _signature: &[u8]) -> bool {
        self.0
    }
}

fuzz_target!(|bytes: &[u8]| {
    if let Ok(text) = std::str::from_utf8(bytes) {
        if let Some(home) = Home::parse(text) {
            assert_eq!(home.as_str(), text);
            let _ = home.host();
        }
        if let Some(address) = Address::parse(text) {
            assert_eq!(address.as_str(), text);
        }
        if let Some(identifier) = Identifier::parse(text) {
            assert_eq!(identifier.to_string(), text);
        }
        let _ = Identifier::from_user_id(text);
        let _ = parse_fragment(text);
    }
    let Ok(document) = json::read(bytes) else {
        return;
    };
    let _ = Key::read(&document);
    let _ = Entry::read(&document);
    let _ = State::read(&document);
    let _ = Request::read(&document);
    let _ = PasskeyAnswer::read(&document);
    let _ = DeviceAnswer::read(&document);
    let _ = NewPasskey::read(&document);
    let _ = PageAnswer::read(&document);
    // The document as a log, or as its one entry.
    let log = document
        .as_list()
        .unwrap_or(std::slice::from_ref(&document));
    // With every signature refused no log is followed past its first
    // entry's own, and with every one taken it is followed as far as its
    // entries hold together.
    assert!(State::walk(log, &Says(false)).is_err());
    if let Ok(state) = State::walk(log, &Says(true)) {
        let _ = state.extend(&document, &Says(true));
    }
});
