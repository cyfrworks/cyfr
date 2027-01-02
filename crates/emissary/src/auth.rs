// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The doors a browser is given a session by, and the one a person comes
//! back from an account's provider by.
//!
//! Each of the first is asked twice by the home's own page: for what to
//! sign, and then with what was signed. An account signs in by its key
//! alone, sets the home up by the home's one token beside it, or comes in
//! by an invitation's code beside it. To open a browser session, a device
//! unlocks it at the home and hands the browser one ticket to redeem.
//! Sanctum decides each admission, and a cookie no script reads holds the session.

use std::time::Duration;

use hyper::header::{CACHE_CONTROL, SET_COOKIE};
use hyper::{Request, StatusCode};
use prima::device::unlock::COMPLETE_FORM;
use prima::device::whose::Question;
use prima::identity::grammar::Home as Address;
use prima::link::PeerKey;
use prima::secret::Secret;
use prima::teller::GrantCode;
use prima::{AdmissionEntry, Class, GateRejection, Refusal};
use sanctum::{CameBack, NewSession, People, SignInAnswer};
use serde::Deserialize;

use crate::Home;
use crate::asking::Asking;
use crate::io::Arriving;
use crate::serve::{
    Answer, Arrived, BODY_WITHIN, NOT_JSON, Nothing, body, body_of, json, object, said, surface,
    with,
};
use crate::site::{self, ANOTHER_ORIGIN};

/// The most a door's body spans.
const MAX_DOOR_BYTES: usize = 64 * 1024;
/// What a device's browser posts its ticket as.
const FORM: &str = "application/x-www-form-urlencoded";

const NOT_A_FORM: Refusal = surface(
    Class::InvalidArgument,
    "form_unreadable",
    "The form couldn't be read.",
);

const NO_QUESTION: Refusal = surface(
    Class::InvalidArgument,
    "question_unreadable",
    "This request doesn't ask which CYFR this is.",
);

/// What a door is asked: for what to sign, and whether the computer is the asker's,
/// or with what was signed and what its account brings beside it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Asked {
    /// Said as what to sign is asked for: the computer isn't whoever's who asks.
    #[serde(default, deserialize_with = "prima::op::present")]
    borrowed: Option<bool>,
    #[serde(default, deserialize_with = "prima::op::present")]
    signed: Option<String>,
    /// The home's setup token.
    #[serde(default, deserialize_with = "prima::op::present")]
    token: Option<String>,
    /// An invitation's code.
    #[serde(default, deserialize_with = "prima::op::present")]
    code: Option<String>,
}

#[derive(serde::Serialize)]
struct ToSign {
    request: String,
}

/// Whoever comes to a door from where `arrived` says.
fn people(home: &Home, arrived: Arrived) -> People {
    home.sanctum.people().at(arrived.client)
}

/// The answer that has the browser at `origin` keep the session it was given: for what is
/// left of that, or until it is closed for one that is passing.
fn opened(home: &Home, session: &NewSession, origin: &str) -> Result<Answer, GateRejection> {
    let now = home.sanctum.store().now().0;
    let left = session.expires_at.0.saturating_sub(now);
    let lasts = (!session.is_passing).then(|| Duration::from_millis(left));
    let cookie = site::keeps(&session.token, lasts, origin).ok_or(ANOTHER_ORIGIN)?;
    let mut answer = said(&Nothing {});
    answer.headers_mut().insert(SET_COOKIE, cookie);
    Ok(answer)
}

/// Shows whoever asks which home this is (`device::whose`), by what they
/// `asked`, at the home's `address` and through the installation `peer` or none.
/// It is asked at the beginning of every connection of a device's.
pub(crate) async fn whose(
    home: &Home,
    address: &str,
    peer: Option<PeerKey>,
    asked: &str,
) -> Result<Answer, GateRejection> {
    let question = Question::asked_by(asked)
        .zip(Address::parse(address))
        .and_then(|((nonce, reads), address)| Question::new(address, peer, nonce, reads));
    let question = question.ok_or(NO_QUESTION)?;
    let answer = home.sanctum.home_proof().answer(&question).await?;
    let answer = json(StatusCode::OK, prima::json::write(&answer.to_json()));
    Ok(with(answer, CACHE_CONTROL, "no-store"))
}

/// One of the three doors an account signs at, which `entry` says. The page
/// that asks is the home's own, at `origin`.
pub(crate) async fn door(
    home: &Home,
    arrived: Arrived,
    origin: String,
    entry: AdmissionEntry,
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    let body = body(request, MAX_DOOR_BYTES).await?;
    let Asked {
        borrowed,
        signed,
        token,
        code,
    } = object(&body)?;
    let people = people(home, arrived);
    let Some(signed) = signed else {
        // Whoever asks what to sign brings nothing yet.
        if token.is_some() || code.is_some() {
            return Err(NOT_JSON.into());
        }
        let people = people.borrowing(borrowed.unwrap_or_default());
        let request = people.challenge(&origin).await?.request;
        return Ok(said(&ToSign { request }));
    };
    // The home knows that of what it asked.
    if borrowed.is_some() {
        return Err(NOT_JSON.into());
    }
    let answer = SignInAnswer {
        signed,
        origin: origin.clone(),
        ingress: arrived.ingress,
    };
    // Each door takes what is its own to take, and nothing of another's.
    let session = match (entry, token, code) {
        (AdmissionEntry::SignIn, None, None) => people.sign_in(answer).await?,
        (AdmissionEntry::Setup, Some(token), None) => {
            people.setup(answer, &Secret::new(token)).await?
        }
        (AdmissionEntry::Invite, None, Some(code)) => {
            people.join(answer, &Secret::new(code)).await?
        }
        _ => return Err(NOT_JSON.into()),
    };
    opened(home, &session, &origin)
}

/// The ticket a form holds: the one field of that name, as it was typed.
/// What a form's other field holds is not read, and a form of any other
/// field is none.
fn ticket_of(form: &[u8]) -> Option<Secret<String>> {
    let form = std::str::from_utf8(form).ok()?;
    let mut ticket = None;
    for field in form.split('&') {
        let (name, value) = field.split_once('=')?;
        if !COMPLETE_FORM.contains(&name) {
            return None;
        }
        // A ticket is written in characters a form sends as they are.
        let plain = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_');
        if name == "ticket" && (ticket.is_some() || !value.bytes().all(plain)) {
            return None;
        }
        if name == "ticket" {
            ticket = Some(value);
        }
    }
    ticket.map(|ticket| Secret::new(ticket.to_owned()))
}

/// Redeems the device's one-use ticket from the home's browser page at
/// `origin` and sets the session cookie.
pub(crate) async fn unlock(
    home: &Home,
    arrived: Arrived,
    origin: String,
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    let form = body_of(request, FORM, (MAX_DOOR_BYTES, BODY_WITHIN)).await?;
    let ticket = ticket_of(&form).ok_or(NOT_A_FORM)?;
    let devices = home.sanctum.devices().at(arrived.client);
    let session = devices.redeem(&ticket, &origin, arrived.ingress).await?;
    opened(home, &session, &origin)
}

/// What a person came back from their provider's page with, as the home's
/// own page posts it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Back {
    state: String,
    code: GrantCode,
}

/// Connects the account a person authorized at their provider. Whoever
/// posts what they came back with is that person, in the session that asked:
/// the grant is that session's alone to spend, and Sanctum holds it to that.
/// Nothing of it is kept here, and its code is said nowhere.
pub(crate) async fn came_back(
    home: &Home,
    asking: &Asking,
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    let caller = asking.caller(&home.sanctum).await?;
    let body = body(request, MAX_DOOR_BYTES).await?;
    let Back { state, code } = object(&body)?;
    let (vault, came) = (home.sanctum.vault(), CameBack { state, code });
    vault.connect(&caller, came, &*home.site.addresses).await?;
    Ok(said(&Nothing {}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_form_holds_its_one_ticket_and_no_field_of_another_form() {
        let ticket = "kWv9JM-SnFKinXOrSQ1Vln_O2Arkef-2GgvR8NdiTd4";
        let held = |form: &str| ticket_of(form.as_bytes()).is_some();
        assert!(held(&format!("ticket={ticket}")));
        assert!(held(&format!("_csrf_token=x%2By&ticket={ticket}")));
        assert!(held(&format!("ticket={ticket}&_csrf_token=")));
        for form in [
            String::new(),
            "ticket".to_owned(),
            "_csrf_token=x".to_owned(),
            format!("ticket={ticket}&ticket={ticket}"),
            format!("ticket={ticket}&next=%2F"),
            format!("ticket={ticket}&"),
            format!("ticket={ticket}%3D"),
            format!("ticket={}+{}", &ticket[..4], &ticket[4..]),
        ] {
            assert!(!held(&form), "{form}");
        }
    }
}
