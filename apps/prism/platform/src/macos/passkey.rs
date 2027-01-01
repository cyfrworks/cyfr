// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Mac's own window for a passkey of the account pages' site
//! (`swift/Passkey.swift`).

use std::sync::Arc;

use prism_host::passkeys::{Ask, Given, Passkeys, ROOM_PX, Ungiven};
use prism_host::prima::identity::web_authn::Assertion;
use prism_host::prima::task::BoxFuture;

use super::prompt::{Answered, Prompt};

#[expect(unsafe_code, reason = "AuthenticationServices is Swift's to call here")]
unsafe extern "C" {
    fn prism_passkey_is_given(site: *const u8, length: usize) -> bool;
    fn prism_passkey_ask(
        number: u64,
        site: *const u8,
        site_length: usize,
        challenge: *const u8,
        challenge_length: usize,
        by: *const u8,
        by_length: usize,
        room: u32,
        answered: Answered,
    );
}

struct Window;

/// The window, for a program that was signed to have the passkeys of `site`. To
/// any other the Mac gives none, whatever the site says.
#[expect(
    unsafe_code,
    reason = "what this was signed for is Swift's to read here"
)]
pub fn passkeys(site: &str) -> Option<Arc<dyn Passkeys>> {
    // SAFETY: it reads the bytes of `site` before it returns.
    let is_given = unsafe { prism_passkey_is_given(site.as_ptr(), site.len()) };
    is_given.then(|| Arc::new(Window) as Arc<dyn Passkeys>)
}

/// Where no passkey is named whichever its person picks is asked, which is said
/// by a name of no bytes: none has such a one.
#[expect(unsafe_code, reason = "AuthenticationServices is Swift's to call here")]
fn asks(ask: &Ask) -> Prompt {
    let (challenge, by) = (ask.challenge.as_bytes(), ask.by.as_deref().unwrap_or(&[]));
    // SAFETY: it reads the bytes of all three before it returns.
    Prompt::up(|number, answered| unsafe {
        prism_passkey_ask(
            number,
            ask.site.as_ptr(),
            ask.site.len(),
            challenge.as_ptr(),
            challenge.len(),
            by.as_ptr(),
            by.len(),
            ROOM_PX,
            answered,
        );
    })
}

/// The five parts there are, each after its length in four bytes, the first byte
/// the highest.
fn parts(mut bytes: &[u8]) -> Option<[Vec<u8>; 5]> {
    let mut parts: [Vec<u8>; 5] = Default::default();
    for part in &mut parts {
        let (length, rest) = bytes.split_first_chunk::<4>()?;
        let length = usize::try_from(u32::from_be_bytes(*length)).ok()?;
        let (own, rest) = rest.split_at_checked(length)?;
        *part = own.to_vec();
        bytes = rest;
    }
    bytes.is_empty().then_some(parts)
}

impl Passkeys for Window {
    fn ask<'a>(&'a self, ask: &'a Ask) -> BoxFuture<'a, Result<Given, Ungiven>> {
        Box::pin(async move {
            let answer = asks(ask).await;
            match answer.word {
                0 => {
                    let [
                        credential_id,
                        user_id,
                        authenticator_data,
                        client_data,
                        signature,
                    ] = parts(&answer.with).ok_or(Ungiven::Nothing)?;
                    Ok(Given {
                        credential_id,
                        user_id,
                        assertion: Assertion {
                            authenticator_data,
                            client_data,
                            signature,
                        },
                    })
                }
                1 => Err(Ungiven::Closed),
                _ => Err(Ungiven::Nothing),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_passkey_gave_is_read_in_its_five_parts() {
        let of = |parts: &[&[u8]]| {
            let each = parts.iter().flat_map(|part| {
                let length = u32::try_from(part.len()).unwrap().to_be_bytes();
                [length.as_slice(), part].concat()
            });
            each.collect::<Vec<u8>>()
        };
        let long = [7; 300];
        let given = of(&[b"id", b"", &long, b"client", b"sig"]);
        let read = parts(&given).unwrap();
        assert_eq!(read[0], b"id");
        assert_eq!((read[1].len(), &read[2][..]), (0, &long[..]));
        assert_eq!((&read[3][..], &read[4][..]), (&b"client"[..], &b"sig"[..]));
        assert_eq!(parts(&given[..given.len() - 1]), None);
        assert_eq!(parts(&[given.as_slice(), &[0]].concat()), None);
        assert_eq!(parts(&of(&[b"id", b"", b"", b""])), None);
    }

    /// This very test was signed for no site.
    #[test]
    fn a_program_that_was_not_signed_for_the_site_has_no_such_window() {
        assert!(passkeys("cyfr.run").is_none());
    }
}
