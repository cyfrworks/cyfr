// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Gate wrote of each call.

use prima::op::CameTo;
use prima::task::BoxFuture;
use prima::{Actor, Catalog, Class, OpName, Refusal};

use crate::letting::LET_IN;
use crate::ops::decision::{Decision, DecisionActor, DecisionCameTo, DecisionListArgsOutcome};
use crate::ops::{DecisionHandlers, DecisionList, DecisionListAnswer};
use crate::rows::DecisionRow;
use crate::{Admitted, Sanctum};

/// How many decisions a page holds where its caller names no number.
const PAGE: u64 = 50;

/// How much of a refusal's sentence is told.
const WHY_CHARS: usize = 300;

/// What came of the call of `row`, which was `refused` or answered, as far as
/// its row says. One that the home refused did nothing. One that its owner
/// refused failed, and whether anything came of it before that is not said: a
/// release may be public by the time its signature is refused. Of one that may
/// have had its effect nobody knows, whoever says so, nor of one whose row says
/// no word of what it was answered.
fn came_to(row: &DecisionRow, refused: Option<Class>) -> DecisionCameTo {
    match refused {
        Some(Class::ConfirmationRequired) => DecisionCameTo::Unsigned,
        Some(Class::Uncertain) => DecisionCameTo::Unknown,
        _ if !row.admitted => DecisionCameTo::Refused,
        Some(_) => DecisionCameTo::Failed,
        None => row.came_to.map_or(DecisionCameTo::Unknown, |it| match it {
            CameTo::Done => DecisionCameTo::Done,
            CameTo::Begun => DecisionCameTo::Begun,
            CameTo::Asked => DecisionCameTo::Asked,
            CameTo::Nothing => DecisionCameTo::Nothing,
            CameTo::Failed => DecisionCameTo::Failed,
        }),
    }
}

/// What a decision's row says, without what was asked: who acted, what,
/// when, and how it ended.
fn decision(catalog: &Catalog, row: DecisionRow) -> Decision {
    let actor = row.actor.as_deref().map(serde_json::from_str::<Actor>);
    let actor = match actor {
        Some(Ok(Actor::Standing { .. })) => DecisionActor::Standing,
        Some(Ok(Actor::Run { .. })) => DecisionActor::Run,
        Some(Ok(Actor::Turn { .. })) => DecisionActor::Turn,
        Some(Ok(Actor::Person(_) | Actor::Home) | Err(_)) | None => DecisionActor::Person,
    };
    let refused = row.refusal.as_deref().map(serde_json::from_str::<Refusal>);
    let refused = refused.and_then(Result::ok);
    let class = refused.as_ref().map(|why| why.class);
    // By the word a refusal is written with.
    let word = class.and_then(|class| serde_json::to_value(class).ok());
    let name = OpName::parse(&row.named);
    let (of_its_own, called) = LET_IN;
    let title = name.and_then(|name| match catalog.operation(&name) {
        Some(operation) => Some(operation.title.to_owned()),
        None => (name.as_str() == of_its_own).then(|| called.to_owned()),
    });
    Decision {
        actor,
        admitted: row.admitted,
        at: row.at,
        came_to: came_to(&row, class),
        class: word.and_then(|word| Some(word.as_str()?.to_owned())),
        decision: row.place,
        ended_at: row.ended_at,
        more: (row.more > 0).then_some(row.more),
        operation: row.named,
        title,
        why: refused
            .map(|why| why.message.chars().take(WHY_CHARS).collect())
            .filter(|why: &String| !why.is_empty()),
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
            let whose = (call.person(), call.found().through, tx.now().0);
            let listed = rows.decisions_before(whose, before, of, limit)?;
            let decisions = listed.into_iter();
            let decisions = decisions.map(|row| decision(&core.catalog, row)).collect();
            Ok(DecisionListAnswer::Decisions { decisions })
        }))
    }
}

#[cfg(test)]
mod tests {
    use prima::PersonId;
    use prima::digest::Digest;

    use super::*;

    #[test]
    fn what_came_of_a_call_is_what_its_row_says_and_no_more() {
        let row = |admitted, came_to| DecisionRow {
            id: 1,
            person: PersonId::mint(1, [1; 10]),
            place: 1,
            actor: None,
            named: "entry.publish".to_owned(),
            stream: false,
            scope: None,
            digest: Digest::of(b""),
            bytes: 0,
            idem: None,
            keyed: false,
            admitted,
            refusal: None,
            at: 1,
            ended_at: Some(2),
            answer_bytes: 0,
            came_to,
            read_scopes: None,
            more: 0,
            card: None,
        };
        use DecisionCameTo::{Asked, Begun, Done, Failed, Nothing, Refused, Unknown, Unsigned};
        for (admitted, answered, refused, expected) in [
            (true, Some(CameTo::Done), None, Done),
            (true, Some(CameTo::Begun), None, Begun),
            (true, Some(CameTo::Asked), None, Asked),
            (true, Some(CameTo::Nothing), None, Nothing),
            (true, Some(CameTo::Failed), None, Failed),
            (true, None, None, Unknown),
            (true, None, Some(Class::Unavailable), Failed),
            (true, None, Some(Class::NotFound), Failed),
            (true, None, Some(Class::Uncertain), Unknown),
            (false, None, Some(Class::Uncertain), Unknown),
            (false, None, Some(Class::NotFound), Refused),
            (false, None, None, Refused),
            (false, None, Some(Class::ConfirmationRequired), Unsigned),
        ] {
            let row = row(admitted, answered);
            assert_eq!(came_to(&row, refused), expected, "{answered:?} {refused:?}");
        }
    }
}
