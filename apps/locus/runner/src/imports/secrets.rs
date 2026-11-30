// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/secrets`: the credentials the run's grant discloses.
//!
//! **`get`** answers a field the run's attach answered. A field of an
//! entry the node's edge binds, which CYFR attaches to its requests and
//! never hands over, is refused as `disclosure_refused`; any other read
//! outside the fields attach answered, as outside the projection,
//! `secret_denied`. Either is reported to CYFR as a `record_denial`, which
//! CYFR audits for the attempt, before the guest is answered: the report
//! is a post, so it takes a permit and a room in the read's first poll,
//! and a read refused them is answered that refusal, unreported and
//! undecided. A report is never asked again, and the guest's answer does
//! not depend on its outcome. A name the contract bounds out
//! (`Prima.HostAPI.valid_field_name?/1`) is refused unreported. The name
//! is the guest's, so no log line carries it, and each kind of line is
//! logged once an attempt (`crate::attempt::Host::note`).
//!
//! **`token`** is an access token CYFR dispenses through the attempt for a
//! provider, which CYFR adds to the attempt's masking set before it
//! answers. CYFR's refusal crosses as it is; a call CYFR refuses otherwise
//! crosses as an unavailable credential store.

use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::secrets;
use super::{Error, Guest, args, ended, refused, run_of};
use crate::budget;
use crate::host::{Outcome, Reading};
use crate::words;

/// The longest field name a guest's read may report.
pub const MAX_FIELD_NAME_BYTES: usize = 256;

/// The longest provider name a token call carries.
pub const MAX_PROVIDER_BYTES: usize = 256;

impl secrets::Host for Guest {}

impl<U: Send + 'static> secrets::HostWithStore<U> for HasSelf<Guest> {
    async fn get(
        accessor: &Accessor<U, Self>,
        name: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        if let Some(value) = run.fields.get(&name) {
            return Ok(Ok(value.as_str().to_owned()));
        }
        let component = &run.component_ref;
        let (reason, sentence) = if run.attached.contains(&name) {
            (
                "disclosure_refused",
                format!(
                    "disclosure_refused: {name} is attached to requests by CYFR and never handed \
                     to {component}"
                ),
            )
        } else {
            (
                "secret_denied",
                format!("access-denied: {name} not granted to {component}"),
            )
        };
        if !valid_field_name(&name) {
            run.host.note("a name that is no field name", || {
                format!("{component} asked for a secret by a name that is no field name")
            });
            return Ok(Err(refused(reason, sentence)));
        }
        let report = args([
            ("message", Value::String(name)),
            ("type", Value::String(reason.to_owned())),
        ]);
        let room = budget::call_room(0, crate::wire::json_len(&report) as u64);
        let ticket = match run.ticket(false, room) {
            Ok(ticket) => ticket,
            Err(refusal) => return Ok(Err(refusal)),
        };
        if let Err(refusal) = ticket
            .admit(budget::answer_room(budget::SMALL_ANSWER_BYTES))
            .await
        {
            return Ok(Err(refusal));
        }
        run.host.note(reason, || {
            format!("{component} was refused a vault field ({reason})")
        });
        let outcome = run.host.post("record_denial", report, &ticket).await;
        ended("record_denial", &outcome)?;
        if !matches!(outcome, Outcome::Answered(_)) {
            run.host.note("an unanswered denial report", || {
                format!("{component}'s denial report was not answered")
            });
        }
        Ok(Err(refused(reason, sentence)))
    }

    async fn token(
        accessor: &Accessor<U, Self>,
        provider: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        if provider.is_empty() || provider.len() > MAX_PROVIDER_BYTES {
            return Ok(Err(refused(
                words::INVALID_KIND,
                words::PROVIDER_NAME.to_owned(),
            )));
        }
        let call = args([("provider", Value::String(provider))]);
        let room = budget::call_room(0, crate::wire::json_len(&call) as u64);
        let ticket = match run.ticket(false, room) {
            Ok(ticket) => ticket,
            Err(refusal) => return Ok(Err(refusal)),
        };
        if let Err(refusal) = ticket
            .admit(budget::answer_room(budget::SMALL_ANSWER_BYTES))
            .await
        {
            return Ok(Err(refusal));
        }
        let outcome = run.host.post("oauth_token", call, &ticket).await;
        ended("oauth_token", &outcome)?;
        Ok(match outcome {
            Outcome::Answered(Reading::Ok(token)) => match token.value() {
                Value::String(token) => Ok(token.clone()),
                _ => Err(unavailable()),
            },
            Outcome::Answered(Reading::GuestError {
                kind,
                message,
                remediation,
            }) => Err(super::invoke::cyfr_refusal(&kind, &message, remediation)),
            Outcome::Uncertain => Err(super::uncertain("oauth_token")),
            _ => Err(unavailable()),
        })
    }
}

fn unavailable() -> Error {
    super::failed(words::CREDENTIALS_KIND, words::CREDENTIALS_UNAVAILABLE)
}

/// `Prima.HostAPI.valid_field_name?/1`: 1 to 256 bytes of UTF-8 with no
/// control character.
pub fn valid_field_name(name: &str) -> bool {
    (1..=MAX_FIELD_NAME_BYTES).contains(&name.len()) && !name.chars().any(|c| c.is_ascii_control())
}
