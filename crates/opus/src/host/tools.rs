// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations a run calls, each admitted at the Gate as its own call: on
//! the `run` plane, for the run's person and by the attempt that is open.

use compendium::Runnable;
use prima::json::{self, Members};
use prima::locus::host_api::Callback;
use prima::task::Token;
use prima::{Class, GateRejection, OpName};
use sanctum::{Answered, Caller, RawCall, RunClaim};
use serde_json::value::RawValue;

use super::children::holds_one;
use super::{CALL_WITHIN, Of, answered, denied, unread};
use crate::core::budget::Kind;
use crate::locus::calls::{Tool, read_tool_call};
use crate::locus::host::Answer;
use crate::rows::Known;
use crate::{Opus, rows};

/// The operations a manifest says its reagent calls, by their names.
pub(crate) trait Declares: Send + Sync {
    fn tools(&self, runnable: &Runnable) -> Vec<OpName>;
}

/// What a manifest says itself. The ones this home reads name reagents and
/// no operation, so that a run calls none.
pub(crate) struct Manifests;

impl Declares for Manifests {
    fn tools(&self, _runnable: &Runnable) -> Vec<OpName> {
        Vec::new()
    }
}

/// What a guest is told of a call that was refused, or none where nobody can
/// say whether it was done.
fn refused(why: &GateRejection) -> Option<Answer> {
    let refusal = why.refusal();
    let kind = match refusal.class {
        Class::Uncertain => return None,
        Class::InvalidArgument => "invalid_argument",
        Class::RateLimited => "resource_limit",
        Class::Unauthenticated
        | Class::Forbidden
        | Class::ConfirmationRequired
        | Class::SetupRequired => "tool_denied",
        Class::NotFound
        | Class::Conflict
        | Class::Stale
        | Class::NotOwner
        | Class::Unavailable
        | Class::Corrupt
        | Class::Timeout
        | Class::Cancelled
        | Class::Internal => "dispatch_error",
    };
    Some(Answer::guest(kind, &refusal.message))
}

impl Opus {
    /// Calls an operation the run's manifest names, and answers what it
    /// answered once the run is written down as having read what that drew
    /// on. A run that is `gone` waits for no answer.
    pub(super) async fn tool_call(&self, of: Of, args: &Members, gone: &Token) -> Answer {
        let Some(tool) = read_tool_call(args) else {
            return unread();
        };
        let Tool { name, action, args } = tool;
        let until = tokio::time::Instant::now() + CALL_WITHIN;
        let Some(name) = OpName::parse(&format!("{name}.{action}")) else {
            return Answer::guest("invalid_argument", "There is no operation of that name.");
        };
        let raw = RawValue::from_string(json::write(&args)).ok();
        let Some(raw) = raw.filter(|_| args.as_object().is_some()) else {
            let message = "An operation is called with its arguments by name.";
            return Answer::guest("invalid_argument", message);
        };
        let (at, declares, called) = (of.clone(), self.declares.clone(), name.clone());
        let admitted = self.step(move |tx| {
            let live = at.live(tx, false)?;
            if live.holder {
                return answered(holds_one());
            }
            if !declares.tools(&live.runnable(&at)?).contains(&called) {
                denied(&live, "tool_undeclared")?;
                let message = format!("The manifest does not name {called}.");
                return answered(Answer::guest("tool_denied", &message));
            }
            let holder = at.run.to_string();
            if !rows::hold(&live.rows, live.run.root, Kind::ToolCalls, &holder)? {
                let message = "The run calls as many tools as it may, or has called all it may.";
                return answered(Answer::guest("resource_limit", message));
            }
            // From here on it may be done, whatever becomes of whoever asked.
            rows::posted(
                &live.rows,
                at.run,
                &at.post(Callback::ToolCall),
                Known::Sent,
            )?;
            let (person, standing) = (live.attempt.person, live.attempt.standing);
            Ok(RunClaim::new(at.run, at.fence, person, standing))
        });
        let claim = match tokio::time::timeout_at(until, admitted).await {
            Ok(Ok(claim)) => claim,
            Ok(Err(answer)) => return answer,
            Err(_) => return Answer::Unsure,
        };
        let caller = Caller::Run(claim);
        let call = RawCall::new(raw.into());
        let outcome = tokio::select! {
            outcome = self.sanctum.gate().dispatch(&caller, name, call) => Some(outcome),
            () = tokio::time::sleep_until(until) => None,
            () = gone.cancelled() => None,
        };
        let (told, read) = match outcome {
            Some(Ok(done)) => {
                let read = done.read.clone();
                (Some(Ok(done)), read)
            }
            Some(Err(why)) => (refused(&why).map(Err), why.read().clone()),
            None => (None, prima::ScopeSet::new()),
        };
        self.tool_answered(of, told, read).await
    }

    /// Writes down what came of a tool's call and gives its place back. What
    /// it was told is the run's only once the run is written down as having
    /// read all that was told from, `read`. Where that cannot be written, or
    /// nobody can say what came of the call, it is answered nothing: what it
    /// did stands, and a refusal would say that it did not.
    async fn tool_answered(
        &self,
        of: Of,
        told: Option<Result<Answered, Answer>>,
        read: prima::ScopeSet,
    ) -> Answer {
        let known = if told.is_some() {
            Known::Answered
        } else {
            Known::Unknown
        };
        let written = self.step(move |tx| {
            let live = of.live(tx, false)?;
            rows::reads(&live.rows, &live.run, &read)?;
            rows::posted(&live.rows, of.run, &of.post(Callback::ToolCall), known)?;
            let holder = of.run.to_string();
            rows::give_back(&live.rows, live.run.root, Kind::ToolCalls, &holder)?;
            Ok(())
        });
        match (written.await, told) {
            (Err(gone @ Answer::Refused { error, .. }), _) if error != "unavailable" => gone,
            (Ok(()), Some(Ok(done))) => match json::read(done.get().as_bytes()) {
                Ok(answer) => Answer::Ok(answer),
                Err(_) => Answer::Unsure,
            },
            (Ok(()), Some(Err(refused))) => refused,
            (Ok(()), None) | (Err(_), _) => Answer::Unsure,
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::json::Value;
    use prima::testkit::vectors;
    use prima::{Reason, Refusal};

    use super::*;

    /// Whatever a call is refused for, its guest is told by a kind of its
    /// own, and never that a call was refused that may have been done.
    #[test]
    fn a_refused_call_is_of_a_kind_its_guest_knows() {
        let kinds = vectors("guest_error").texts("invoke_types");
        for class in Class::ALL {
            let why = Refusal::new(class, Reason::new("as_told"), "No.");
            match refused(&why.into()) {
                None => assert_eq!(class, Class::Uncertain),
                Some(Answer::Refused { error, fields }) => {
                    assert_eq!(error, "guest_error");
                    let kind = fields.get("type").and_then(Value::as_text).unwrap();
                    assert!(kinds.contains(&kind), "{class:?}: {kind}");
                }
                Some(_) => panic!("{class:?}"),
            }
        }
    }
}
