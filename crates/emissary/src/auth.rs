// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The doors a browser is given a session by, and the one a person comes
//! back from an account's provider by.
//!
//! Each of the first is asked twice by the home's own page: for what to
//! sign, and then with what was signed. An account signs in by its key
//! alone, sets the home up by the home's one token beside it, or comes in
//! by an invitation's code beside it. A device's browser brings a ticket
//! its device was issued. Sanctum decides every one of them, and whoever is
//! let in is kept by a cookie no script reads.

use std::net::{IpAddr, SocketAddr};

use hyper::Request;
use hyper::body::Incoming;
use hyper::header::SET_COOKIE;
use opus::EgressPolicy;
use prima::secret::Secret;
use prima::task::BoxFuture;
use prima::teller::GrantCode;
use prima::{AdmissionEntry, Class, GateRejection, Reason, Refusal};
use sanctum::device::unlock::COMPLETE_FORM;
use sanctum::{Addresses, CameBack, NewSession, People, SignInAnswer};
use serde::Deserialize;

use crate::Home;
use crate::asking::Asking;
use crate::serve::{Answer, Arrived, NOT_JSON, Nothing, body, body_of, object, said, surface};
use crate::site::{self, ANOTHER_ORIGIN};

/// The most a door's body spans.
const MAX_DOOR_BYTES: usize = 64 * 1024;
/// What a device's browser posts its ticket as.
const FORM: &str = "application/x-www-form-urlencoded";

const NOT_A_FORM: Refusal = surface(
    Class::InvalidArgument,
    "form_unreadable",
    "The form does not read.",
);
const NOWHERE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("provider_unreached"),
    "The account's provider could not be reached.",
);

/// What a door is asked: for what to sign, or with what was signed and what
/// its account brings beside it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Asked {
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
    let people = home.sanctum.people().at(arrived.client);
    match arrived.peer() {
        Some(peer) => people.through(peer),
        None => people,
    }
}

/// The answer that has the page at `origin` keep the session it was given.
fn opened(session: &NewSession, origin: &str) -> Result<Answer, GateRejection> {
    let cookie = site::keeps(&session.token, origin).ok_or(ANOTHER_ORIGIN)?;
    let mut answer = said(&Nothing {});
    answer.headers_mut().insert(SET_COOKIE, cookie);
    Ok(answer)
}

/// One of the three doors an account signs at, which `entry` says. The page
/// that asks is the home's own, at `origin`.
pub(crate) async fn door(
    home: &Home,
    arrived: Arrived,
    origin: String,
    entry: AdmissionEntry,
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let body = body(request, MAX_DOOR_BYTES).await?;
    let Asked {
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
        let request = people.challenge(&origin).await?.request;
        return Ok(said(&ToSign { request }));
    };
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
    opened(&session, &origin)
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

/// Begins the session a device unlocked, for its browser, which posts the
/// ticket the device was issued from the home's own page at `origin`.
pub(crate) async fn unlock(
    home: &Home,
    arrived: Arrived,
    origin: String,
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let form = body_of(request, FORM, MAX_DOOR_BYTES).await?;
    let ticket = ticket_of(&form).ok_or(NOT_A_FORM)?;
    let devices = home.sanctum.devices().at(arrived.client);
    let session = devices.redeem(&ticket, &origin, arrived.ingress).await?;
    opened(&session, &origin)
}

/// What a person came back from their provider's page with, as the home's
/// own page posts it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Back {
    state: String,
    code: GrantCode,
}

/// Where a provider's name is found by this machine's own lookup, held to
/// the home's one rule of where a request may go.
struct Looked<'a>(&'a EgressPolicy);

impl Addresses for Looked<'_> {
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async move {
            let found: Vec<IpAddr> = match tokio::net::lookup_host((host, port)).await {
                Ok(found) => found.map(|at| at.ip()).collect(),
                Err(_) => Vec::new(),
            };
            let address = self.0.pick(host, found).ok_or(NOWHERE)?;
            Ok(SocketAddr::new(address, port))
        })
    }
}

/// Connects the account a person authorized at their provider. Whoever
/// posts what they came back with is that person, signed in: the grant is
/// theirs alone to spend, and Sanctum holds it to that. Nothing of it is
/// kept here, and its code is said nowhere.
pub(crate) async fn came_back(
    home: &Home,
    asking: &Asking,
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let caller = asking.caller(&home.sanctum).await?;
    let body = body(request, MAX_DOOR_BYTES).await?;
    let Back { state, code } = object(&body)?;
    let (vault, came) = (home.sanctum.vault(), CameBack { state, code });
    match &home.outside.addresses {
        Some(addresses) => vault.connect(&caller, came, &**addresses).await?,
        None => {
            let looked = Looked(&home.site.egress);
            vault.connect(&caller, came, &looked).await?
        }
    };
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
