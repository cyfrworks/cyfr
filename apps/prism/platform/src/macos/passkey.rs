// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Mac's own window for a passkey of the account pages' site, one that there
//! is or a new one (`swift/Passkey.swift`).

use std::sync::Arc;

use prism_host::passkeys::{Ask, Given, Made, Make, Passkeys, ROOM_PX, Ungiven};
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
        elsewhere: bool,
        room: u32,
        answered: Answered,
    );
    fn prism_passkey_make(
        number: u64,
        site: *const u8,
        site_length: usize,
        challenge: *const u8,
        challenge_length: usize,
        user: *const u8,
        user_length: usize,
        name: *const u8,
        name_length: usize,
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
            ask.elsewhere,
            ROOM_PX,
            answered,
        );
    })
}

#[expect(unsafe_code, reason = "AuthenticationServices is Swift's to call here")]
fn makes(make: &Make) -> Prompt {
    // SAFETY: it reads the bytes of all four before it returns.
    Prompt::up(|number, answered| unsafe {
        prism_passkey_make(
            number,
            make.site.as_ptr(),
            make.site.len(),
            make.challenge.as_ptr(),
            make.challenge.len(),
            make.user_id.as_ptr(),
            make.user_id.len(),
            make.name.as_ptr(),
            make.name.len(),
            ROOM_PX,
            answered,
        );
    })
}

/// The parts there are, which are so many, each after its length in four bytes, the
/// first byte the highest.
fn parts<const MANY: usize>(mut bytes: &[u8]) -> Option<[Vec<u8>; MANY]> {
    let mut parts = [const { Vec::new() }; MANY];
    for part in &mut parts {
        let (length, rest) = bytes.split_first_chunk::<4>()?;
        let length = usize::try_from(u32::from_be_bytes(*length)).ok()?;
        let (own, rest) = rest.split_at_checked(length)?;
        *part = own.to_vec();
        bytes = rest;
    }
    bytes.is_empty().then_some(parts)
}

/// What came of the window, as Swift says it. An answer that is not whole went wrong, and
/// one that lacks a part is not, but for what `may_lack` names by its place.
fn came<const MANY: usize>(
    word: i32,
    with: &[u8],
    may_lack: Option<usize>,
) -> Result<[Vec<u8>; MANY], Ungiven> {
    match word {
        0 => {
            let parts = parts(with).ok_or(Ungiven::Failed)?;
            let mut each = parts.iter().enumerate();
            let is_whole = each.all(|(at, part)| !part.is_empty() || may_lack == Some(at));
            is_whole.then_some(parts).ok_or(Ungiven::Failed)
        }
        1 => Err(Ungiven::Closed),
        2 => Err(Ungiven::Nothing),
        _ => Err(Ungiven::Failed),
    }
}

/// A passkey may keep nothing of whose it is.
fn given(word: i32, with: &[u8]) -> Result<Given, Ungiven> {
    let [
        credential_id,
        user_id,
        authenticator_data,
        client_data,
        signature,
    ] = came(word, with, Some(1))?;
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

fn made(word: i32, with: &[u8]) -> Result<Made, Ungiven> {
    let [credential_id, attestation, client_data] = came(word, with, None)?;
    Ok(Made {
        credential_id,
        attestation,
        client_data,
    })
}

impl Passkeys for Window {
    fn ask<'a>(&'a self, ask: &'a Ask) -> BoxFuture<'a, Result<Given, Ungiven>> {
        Box::pin(async move {
            let answer = asks(ask).await;
            given(answer.word, &answer.with)
        })
    }

    fn make<'a>(&'a self, make: &'a Make) -> BoxFuture<'a, Result<Made, Ungiven>> {
        Box::pin(async move {
            let answer = makes(make).await;
            made(answer.word, &answer.with)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// As Swift writes them one after another.
    fn of(parts: &[&[u8]]) -> Vec<u8> {
        let each = parts.iter().flat_map(|part| {
            let length = u32::try_from(part.len()).unwrap().to_be_bytes();
            [length.as_slice(), part].concat()
        });
        each.collect()
    }

    #[test]
    fn what_a_passkey_signed_is_read_in_its_five_parts() {
        let long = [7; 300];
        let all = of(&[b"id", b"", &long, b"client", b"sig"]);
        let read = given(0, &all).unwrap();
        assert_eq!(
            (&read.credential_id[..], read.user_id.len()),
            (&b"id"[..], 0)
        );
        assert_eq!(read.assertion.authenticator_data, long);
        assert_eq!(read.assertion.client_data, b"client");
        assert_eq!(read.assertion.signature, b"sig");
    }

    #[test]
    fn a_passkey_that_was_made_is_read_in_its_three_parts() {
        let long = [7; 300];
        let read = made(0, &of(&[b"id", &long, b"client"])).unwrap();
        assert_eq!(read.credential_id, b"id");
        assert_eq!(read.attestation, long);
        assert_eq!(read.client_data, b"client");
    }

    /// The Mac may have none of it to give, which is no passkey to go by.
    #[test]
    fn an_answer_that_lacks_a_part_went_wrong() {
        for missing in 0..5 {
            let mut signed: [&[u8]; 5] = [b"id", b"whose", b"data", b"client", b"sig"];
            signed[missing] = b"";
            assert_eq!(given(0, &of(&signed)).is_ok(), missing == 1, "{missing}");
            let mut new: [&[u8]; 3] = [b"id", b"made", b"client"];
            if let Some(part) = new.get_mut(missing) {
                *part = b"";
                assert_eq!(made(0, &of(&new)), Err(Ungiven::Failed), "{missing}");
            }
        }
    }

    /// Cut anywhere, with more than there is to it, or of the other question.
    #[test]
    fn an_answer_that_is_not_whole_went_wrong() {
        let signed = of(&[b"id", b"whose", b"data", b"client", b"sig"]);
        let new = of(&[b"id", b"made", b"client"]);
        for cut in 0..signed.len() {
            assert_eq!(given(0, &signed[..cut]), Err(Ungiven::Failed), "{cut}");
        }
        for cut in 0..new.len() {
            assert_eq!(made(0, &new[..cut]), Err(Ungiven::Failed), "{cut}");
        }
        assert!(given(0, &[signed.as_slice(), &[0]].concat()).is_err());
        assert!(made(0, &[new.as_slice(), &[0]].concat()).is_err());
        assert!(given(0, &new).is_err() && made(0, &signed).is_err());
    }

    /// That there is none is said by its own word alone.
    #[test]
    fn a_window_that_was_closed_is_told_from_none_and_from_what_went_wrong() {
        for (word, why) in [
            (1, Ungiven::Closed),
            (2, Ungiven::Nothing),
            (3, Ungiven::Failed),
            (4, Ungiven::Failed),
            (-1, Ungiven::Failed),
        ] {
            assert_eq!(given(word, &[]), Err(why));
            assert_eq!(made(word, &[]), Err(why));
        }
    }

    /// This very test was signed for no site.
    #[test]
    fn a_program_that_was_not_signed_for_the_site_has_no_such_window() {
        assert!(passkeys("cyfr.run").is_none());
    }
}
