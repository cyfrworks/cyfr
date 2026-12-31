// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A page that the Mac's person signs in at, in a browser of their own, and
//! the link that brings them back (`swift/Session.swift`).

use prism_host::links::{SCHEME, Sessions};
use prism_host::prima::task::BoxFuture;

use super::prompt::{Answered, Prompt};

#[expect(unsafe_code, reason = "AuthenticationServices is Swift's to call here")]
unsafe extern "C" {
    fn prism_session_ask(
        number: u64,
        page: *const u8,
        page_length: usize,
        scheme: *const u8,
        scheme_length: usize,
        answered: Answered,
    );
}

pub struct Browser;

#[expect(unsafe_code, reason = "AuthenticationServices is Swift's to call here")]
fn visit(page: &str) -> Prompt {
    // SAFETY: it reads the bytes of `page` and of `SCHEME` before it returns.
    Prompt::up(|number, answered| unsafe {
        prism_session_ask(
            number,
            page.as_ptr(),
            page.len(),
            SCHEME.as_ptr(),
            SCHEME.len(),
            answered,
        );
    })
}

impl Sessions for Browser {
    fn open<'a>(&'a self, address: &'a str) -> BoxFuture<'a, Option<String>> {
        Box::pin(async move {
            let answer = visit(address).await;
            let link = (answer.word == 0).then(|| String::from_utf8(answer.with.to_vec()));
            link?.ok()
        })
    }
}
