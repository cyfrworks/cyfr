// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What lets a tool be used: a person who uses one themselves is asked
//! nothing, and whoever acts for them, a turn or a run, has them asked.
//!
//! It is decided in the transaction that finds the server and the tool, and
//! of exactly what would be sent: this server's tool as it is declared now,
//! with these arguments. An answer that stands is Sanctum's to find, and is
//! of the tool as it is declared, whatever it is called with. Where none
//! does the person is asked on a card and nothing is sent: whoever called
//! calls once more after a yes.

use arca::{AthanorTx, ScopedRead, WriteTx};
use prima::json::Value;
use prima::{CardId, Class, Reason, Refusal};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::{Admitted, Execution};

use crate::core::asking;
use crate::core::tools::{self, Declared};
use crate::ops::ToolserverCall;
use crate::runs::{Ending, settle};
use crate::{Opus, RunEnd};

const RUN_GONE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("run_not_there"),
    "The run that asked for this is not there any more.",
);

/// What is decided of one use of a tool.
pub(super) enum Leave {
    Given,
    /// Its person is asked, on this card.
    Asked(CardId),
    Refused(Refusal),
}

/// What a card shows of a use beside its server and its tool, which are
/// Sanctum's to show: what the tool is called with, as an outsider wrote it.
fn facts(arguments: &Value) -> Vec<Fact> {
    let fact = |label: &str, value: String, untrusted| Fact {
        label: label.to_owned(),
        value,
        untrusted,
    };
    let (pieces, left) = tools::shown(arguments);
    let with = pieces.into_iter().map(|piece| fact("With", piece, true));
    let left = (left > 0).then(|| fact("Not shown", format!("{left} more characters"), false));
    with.chain(left).collect()
}

/// Whether `op` may use `tool`, as `tx` has both.
pub(super) fn leave(
    opus: &Opus,
    (tx, rows): (&WriteTx<'_>, &AthanorTx<'_, '_>),
    op: &Admitted<ToolserverCall>,
    tool: &Declared,
) -> Result<Leave, Refusal> {
    let Some(execution) = op.execution() else {
        return Ok(Leave::Given);
    };
    let (fence, manifest, run) = match execution {
        // A turn is its person's Aqua.
        Execution::Turn { fence, .. } => (fence, asking::aqua(rows.scope()), None),
        Execution::Run { run, attempt } => {
            let run = crate::rows::run(rows, run)?.ok_or(RUN_GONE)?;
            let runnable = opus.compendium.entries().runnable(rows, &run.entry)?;
            (attempt, runnable.manifest, Some(run))
        }
    };
    let (args, by, cards) = (op.args(), op.actor(), opus.sanctum.cards());
    let arguments = args.arguments.value();
    let digest = tools::use_of(&args.server, tool, arguments);
    let line = Line {
        by,
        fence,
        number: asking::number(digest, |it| cards.is_used_up(tx, by, fence, it))?,
        manifest,
        entry: run.as_ref().map(|run| run.entry.clone()),
        digest,
        kind: LineKind::Tool {
            server: Some(args.server.clone()),
            tool: args.tool.clone(),
        },
        facts: facts(arguments),
    };
    Ok(match cards.check(tx, line)? {
        Checked::Allowed(_) => Leave::Given,
        Checked::Refused(why) => Leave::Refused(why),
        Checked::Asked(card) => {
            // Of a run nobody watches the card is left for its person, and
            // nothing of what began it goes on without the answer.
            if let Some(run) = run.filter(|run| !run.origin.is_watched()) {
                cards.leave(tx, card)?;
                for id in [run.id, run.root] {
                    settle(rows, id, &RunEnd::Lapsed, Ending::HERE)?;
                }
            }
            Leave::Asked(card)
        }
    })
}
