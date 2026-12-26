// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Gate wrote of each call.

use prima::task::BoxFuture;
use prima::{Actor, Refusal};

use crate::ops::decision::{Decision, DecisionActor, DecisionListArgsOutcome};
use crate::ops::{DecisionHandlers, DecisionList, DecisionListAnswer};
use crate::rows::DecisionRow;
use crate::{Admitted, Sanctum};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[];

/// How many decisions a page holds where its caller names no number.
const PAGE: u64 = 50;

/// What a decision's row says, without what was asked: who acted, what,
/// when, and how it ended.
fn decision(row: DecisionRow) -> Decision {
    let actor = row.actor.as_deref().map(serde_json::from_str::<Actor>);
    let actor = match actor {
        Some(Ok(Actor::Standing { .. })) => DecisionActor::Standing,
        Some(Ok(Actor::Run { .. })) => DecisionActor::Run,
        Some(Ok(Actor::Turn { .. })) => DecisionActor::Turn,
        Some(Ok(Actor::Person(_) | Actor::Home) | Err(_)) | None => DecisionActor::Person,
    };
    // The class of the refusal, by the word a refusal is written with.
    let refused = row.refusal.as_deref().map(serde_json::from_str);
    let refused: Option<serde_json::Value> = refused.and_then(Result::ok);
    let class = refused.and_then(|why| Some(why.get("class")?.as_str()?.to_owned()));
    Decision {
        actor,
        admitted: row.admitted,
        at: row.at,
        class,
        decision: row.id,
        ended_at: row.ended_at,
        operation: row.named,
    }
}

impl DecisionHandlers for Sanctum {
    fn list(
        &self,
        call: Admitted<DecisionList>,
    ) -> BoxFuture<'_, Result<DecisionListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let args = call.args();
            let admitted = args.outcome.as_ref().map(|outcome| match outcome {
                DecisionListArgsOutcome::Admitted => true,
                DecisionListArgsOutcome::Refused => false,
            });
            let before = args.before.unwrap_or(u64::MAX);
            let of = (args.operation.as_deref(), admitted);
            let limit = args.limit.unwrap_or(PAGE);
            let rows = core.rows(tx);
            let listed = rows.decisions_before(call.person(), before, of, limit)?;
            let decisions = listed.into_iter().map(decision).collect();
            Ok(DecisionListAnswer::Decisions { decisions })
        }))
    }
}
