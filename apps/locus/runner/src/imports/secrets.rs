// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/secrets`: the credentials CYFR discloses to the run, each
//! asked for at its get.
//!
//! **`get`** asks CYFR for one field of a credential need the reagent's
//! manifest declares (`secret_get`), at every call: a guarded call under
//! its own number (`super::guarded`), so CYFR asks the person for each get
//! that no standing answer covers. CYFR answers the field's value, refuses
//! a field no declared need projects (`secret_denied`) or one of a need it
//! attaches to requests and never hands over (`disclosure_refused`) and
//! records the refusal itself, or the person's no (`line_denied`). A get
//! is never asked again: a lost answer is `uncertain`, the field perhaps
//! disclosed. The value is sealed to a key pair the runner drew for the
//! attempt (`crate::recipient`), so each get carries the pair's public half
//! and the Locus's word for it, which the attempt's service gives the first
//! time (`crate::subtree::Tree::vouched_for`); without it nothing is asked,
//! and the call is refused as one of an unavailable credential store. A name the contract bounds out
//! (`valid_field_name`) is refused unasked. The name is
//! the guest's, so no log line carries it, and each kind of line is
//! logged once an attempt (`crate::attempt::Host::note`).
//!
//! **`token`** is an access token CYFR dispenses through the attempt for a
//! provider, a guarded call too, which CYFR adds to the attempt's masking
//! set before it answers.
//!
//! CYFR's own refusal crosses as it is. A call it refuses by a bare word, or
//! that ended while the person was waited for, is `refused` as one of an
//! unavailable credential store: nothing was begun, and no answer of the
//! person's was used up. One that came to nothing after that is `failed`.

use prima::locus::host_api::Callback;
use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::secrets;
use super::{Error, Guest, Run, args, guarded, refused, run_of};
use crate::budget;
use crate::host::{Outcome, Reading};
use crate::words;

/// The longest field name a guest's read may name.
pub const MAX_FIELD_NAME_BYTES: usize = 256;

/// The longest provider name a token call carries.
pub const MAX_PROVIDER_BYTES: usize = 256;

/// The JSON text a call's `recipient` adds to its args: its names, a public
/// key of 87 characters and a signature of 86.
const RECIPIENT_TEXT_BYTES: usize = 256;

impl secrets::Host for Guest {}

impl<U: Send + 'static> secrets::HostWithStore<U> for HasSelf<Guest> {
    async fn get(
        accessor: &Accessor<U, Self>,
        name: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        let ask_no = run.ask_no();
        if !valid_field_name(&name) {
            run.host.note("a name that is no field name", || {
                format!(
                    "{} asked for a secret by a name that is no field name",
                    run.entry_ref
                )
            });
            return Ok(Err(refused(words::INVALID_KIND, words::FIELD_NAME)));
        }
        let call = args([
            ("ask_no", Value::from(ask_no)),
            ("field", Value::String(name)),
        ]);
        disclosed(&run, Callback::SecretGet, call, ask_no).await
    }

    async fn token(
        accessor: &Accessor<U, Self>,
        provider: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        let ask_no = run.ask_no();
        if provider.is_empty() || provider.len() > MAX_PROVIDER_BYTES {
            return Ok(Err(refused(
                words::INVALID_KIND,
                words::PROVIDER_NAME.to_owned(),
            )));
        }
        let call = args([
            ("ask_no", Value::from(ask_no)),
            ("provider", Value::String(provider)),
        ]);
        disclosed(&run, Callback::OauthToken, call, ask_no).await
    }
}

/// The guarded call `op` that discloses one text, a field's or a token's:
/// its permit and room taken now, in the import's first poll, and CYFR's
/// answer. Neither is asked again, so a lost answer is uncertain.
async fn disclosed(
    run: &Run,
    op: Callback,
    mut call: serde_json::Map<String, Value>,
    ask_no: u64,
) -> wasmtime::Result<Result<String, Error>> {
    let args_text = crate::wire::json_len(&call) + RECIPIENT_TEXT_BYTES;
    let room = budget::call_room(0, args_text as u64);
    let ticket = match run.ticket(false, room) {
        Ok(ticket) => ticket,
        Err(refusal) => return Ok(Err(refusal)),
    };
    if let Err(refusal) = ticket.admit(budget::SMALL_ANSWER_BYTES).await {
        return Ok(Err(refusal));
    }
    let public_key = run.host.caller().recipient.public_key();
    let (tree, control) = (&run.runner.tree, &run.runner.control);
    let word = tree.vouched_for(control, run.host.execution_id(), public_key);
    let Some(signature) = word.await else {
        run.host.note("a key nobody vouched for", || {
            format!(
                "{}'s key was not vouched for, and it is shown no credential",
                run.host.execution_id()
            )
        });
        return Ok(Err(unavailable()));
    };
    let recipient = args([
        ("public_key", Value::from(public_key)),
        ("signature", Value::from(signature)),
    ]);
    call.insert("recipient".to_owned(), Value::Object(recipient));
    let (outcome, _opening) = guarded(&run.host, op, &call, ask_no, &ticket).await?;
    Ok(match outcome {
        Outcome::Answered(Reading::Disclosed(value)) => Ok(value.to_string()),
        Outcome::Answered(Reading::GuestError {
            kind,
            message,
            remediation,
        }) => Err(super::invoke::cyfr_refusal(&kind, &message, remediation)),
        Outcome::Answered(Reading::Line {
            refusal: "line_denied",
            ..
        }) => Err(refused(words::LINE_DENIED_KIND, words::LINE_DENIED)),
        Outcome::Answered(Reading::Unanswered) => {
            Err(refused(words::CREDENTIALS_KIND, words::UNANSWERED))
        }
        Outcome::Answered(Reading::Refused(_) | Reading::Line { .. }) => Err(unavailable()),
        Outcome::Answered(Reading::Failed(message)) => {
            Err(super::failed(words::CREDENTIALS_KIND, message.as_str()))
        }
        Outcome::Uncertain => Err(super::uncertain(op)),
        _ => Err(super::failed(
            words::CREDENTIALS_KIND,
            words::CREDENTIALS_UNAVAILABLE,
        )),
    })
}

/// Nothing was asked, or CYFR began nothing of what was.
fn unavailable() -> Error {
    refused(words::CREDENTIALS_KIND, words::CREDENTIALS_UNAVAILABLE)
}

/// Whether CYFR reads `name` as a field's: 1 to 256 bytes of UTF-8 with no
/// control character.
pub fn valid_field_name(name: &str) -> bool {
    (1..=MAX_FIELD_NAME_BYTES).contains(&name.len()) && !name.chars().any(|c| c.is_ascii_control())
}
