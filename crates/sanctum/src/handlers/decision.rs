// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Gate wrote of each call.

use prima::task::BoxFuture;
use prima::{Actor, Catalog, Class, OpName, Refusal};

use crate::ops::decision::{Decision, DecisionActor, DecisionCameTo, DecisionListArgsOutcome};
use crate::ops::{DecisionHandlers, DecisionList, DecisionListAnswer};
use crate::rows::DecisionRow;
use crate::{Admitted, Sanctum};

/// How many decisions a page holds where its caller names no number.
const PAGE: u64 = 50;

/// How much of a refusal's sentence is told.
const WHY_CHARS: usize = 300;

/// What came of the call of `row`, which was `refused` or answered, as far as
/// its row says. An answer may be that nothing was done: that what it was to
/// change is another by now, that its person is asked first, or that there was
/// nowhere to do it. Of a call that never ended, and of one that may have had
/// its effect, nobody knows.
fn came_to(row: &DecisionRow, refused: Option<Class>) -> DecisionCameTo {
    let has_ended = row.ended_at.is_some() && (row.more == 0 || row.answered.is_some());
    match refused {
        Some(Class::ConfirmationRequired) => DecisionCameTo::Unsigned,
        _ if !row.admitted => DecisionCameTo::Refused,
        Some(Class::Uncertain) => DecisionCameTo::Unknown,
        Some(_) => DecisionCameTo::Undone,
        None if !has_ended => DecisionCameTo::Unknown,
        None => match (row.named.as_str(), row.answered.as_deref()) {
            (_, Some("asked" | "changed" | "unpublished")) | ("card.act", Some("refused")) => {
                DecisionCameTo::Undone
            }
            _ => DecisionCameTo::Done,
        },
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
    let name = OpName::parse(&row.named).ok();
    let title = name.and_then(|name| Some(catalog.operation(&name)?.title.to_owned()));
    Decision {
        actor,
        admitted: row.admitted,
        at: row.at,
        came_to: came_to(&row, class),
        class: word.and_then(|word| Some(word.as_str()?.to_owned())),
        decision: row.id,
        ended_at: row.ended_at,
        more: (row.more > 0).then_some(row.more),
        operation: row.named,
        title,
        why: refused.map(|why| why.message.chars().take(WHY_CHARS).collect()),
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

    /// A call that was let in and answered, or that ended in a refusal, says
    /// it was done only where it was.
    #[test]
    fn what_came_of_a_call_is_what_its_row_says_and_no_more() {
        let row = |named: &str, admitted, answered: Option<&str>| DecisionRow {
            id: 1,
            person: PersonId::mint(1, [1; 10]),
            actor: None,
            named: named.to_owned(),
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
            answered: answered.map(str::to_owned),
            read_scopes: None,
            more: 0,
        };
        use DecisionCameTo::{Done, Refused, Undone, Unknown, Unsigned};
        for (named, admitted, answered, refused, expected) in [
            ("entry.publish", true, Some("published"), None, Done),
            ("entry.publish", true, Some("unpublished"), None, Undone),
            ("entry.publish", true, Some("asked"), None, Undone),
            ("crew.set", true, Some("changed"), None, Undone),
            ("card.act", true, Some("refused"), None, Undone),
            ("pairing.settle", true, Some("refused"), None, Done),
            ("vault.put", true, None, Some(Class::Conflict), Undone),
            ("vault.put", true, None, Some(Class::Uncertain), Unknown),
            ("vault.put", false, None, Some(Class::RateLimited), Refused),
            (
                "vault.put",
                false,
                None,
                Some(Class::ConfirmationRequired),
                Unsigned,
            ),
        ] {
            let row = row(named, admitted, answered);
            assert_eq!(came_to(&row, refused), expected, "{named} {answered:?}");
        }
        // One whose ending was never written, and those of its kind that were
        // only counted.
        let going = DecisionRow {
            ended_at: None,
            ..row("run.stop", true, None)
        };
        let counted = DecisionRow {
            more: 3,
            ..row("run.stop", true, None)
        };
        for row in [going, counted] {
            assert_eq!(came_to(&row, None), Unknown);
        }
        let counted = DecisionRow {
            more: 3,
            ..row("run.stop", true, Some("ended"))
        };
        assert_eq!(came_to(&counted, None), Done);
    }
}
