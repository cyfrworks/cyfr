// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What lets a tool be used: a person who uses one themselves is asked
//! nothing, and whoever acts for them, a turn or a run, has them asked.
//!
//! It is decided of exactly what would be sent: this server's tool as it is
//! declared now, with these arguments. An answer that stands is Sanctum's to
//! find, and is of the tool as it is declared, whatever it is called with.
//! Where none does the person is asked on a card and nothing is sent: whoever
//! called calls once more after a yes.
//!
//! It is looked at first, and nothing is kept of a yes that is found then.
//! What the use waits for comes after that: a place at the teller, a server
//! that is greeted, a program that starts. The yes is used in the last
//! transaction there is before the use goes out, and one that was taken back
//! by then has it go nowhere.

use std::sync::{Arc, OnceLock};

use arca::{AthanorGrant, Lane, ScopedRead, StoreError, WriteTx};
use prima::json::Value;
use prima::{CardId, Class, Reason, Refusal};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::{Admitted, Execution};

use super::reach::Whose;
use super::rows::Server;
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

/// The answer that let a use go out was taken back, or used by another, while
/// the use waited.
pub(super) const LEAVE_OVER: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("tool_leave_over"),
    "This was not allowed any more as it was about to be done, and was not done. Ask for it \
     again.",
);

/// What is decided of one use of a tool.
enum Leave {
    /// It may go out, by the answer to this number.
    Given(u64),
    /// Its person is asked, on this card.
    Asked(CardId),
}

/// One use of a tool, on its way to a server.
pub(super) struct Using {
    pub(super) op: Arc<Admitted<ToolserverCall>>,
    pub(super) tool: Declared,
    /// The number of the answer it used, once it did.
    used: Arc<OnceLock<u64>>,
}

/// How a look at an answer ends. What it found is kept only where somebody is
/// asked.
enum Looked {
    Given,
    Failed(Refusal),
}

impl From<Refusal> for Looked {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

impl From<StoreError> for Looked {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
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

impl Using {
    pub(super) fn new(op: Arc<Admitted<ToolserverCall>>, tool: Declared) -> Self {
        let used = Arc::default();
        Self { op, tool, used }
    }

    /// Whether it may go to `server` as things are. Its person is asked where
    /// they have not said, and this is the card.
    pub(super) async fn asks(
        self: &Arc<Self>,
        opus: &Opus,
        server: &Server,
    ) -> Result<Option<CardId>, Refusal> {
        let Some(execution) = self.op.execution() else {
            return Ok(None);
        };
        let (of, server) = (self.clone(), server.clone());
        let (whose, by) = (Whose::Call(self.clone()), opus.clone());
        let looked = opus.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = whose.stands(&by, tx, &server)?;
            match of.leave(&by, tx, &owner, execution)? {
                Leave::Given(_) => Err(Looked::Given),
                Leave::Asked(card) => Ok(card),
            }
        });
        match looked.await {
            Ok(card) => Ok(Some(card)),
            Err(Looked::Given) => Ok(None),
            Err(Looked::Failed(why)) => Err(why),
        }
    }

    /// It goes out as `tx` commits: the answer that lets it is used by it. It
    /// uses one once, wherever it has to be handed over again that nobody
    /// was given.
    pub(super) fn goes<'x>(
        &self,
        opus: &Opus,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
    ) -> Result<(), Refusal> {
        let Some(execution) = self.op.execution() else {
            return Ok(());
        };
        let Leave::Given(number) = self.leave(opus, tx, owner, execution)? else {
            return Err(LEAVE_OVER);
        };
        let used = self.used.clone();
        tx.after_commit(move || {
            // Handed over again it is the same answer.
            let _ = used.set(number);
        });
        Ok(())
    }

    fn leave<'x>(
        &self,
        opus: &Opus,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        execution: Execution,
    ) -> Result<Leave, Refusal> {
        let rows = &tx.athanor(owner);
        let (fence, manifest, run) = match execution {
            // A turn is its person's Aqua.
            Execution::Turn { fence, .. } => (fence, asking::aqua(rows.scope()), None),
            Execution::Run { run, attempt } => {
                let run = crate::rows::run(rows, run)?.ok_or(RUN_GONE)?;
                let runnable = opus.compendium.entries().runnable(rows, &run.entry)?;
                (attempt, runnable.manifest, Some(run))
            }
        };
        let (args, by, cards) = (self.op.args(), self.op.actor(), opus.sanctum.cards());
        // A yes to one use that this one used already is still its own.
        if let Some(used) = self.used.get()
            && cards.is_used_up(tx, by, fence, *used)?
        {
            return Ok(Leave::Given(*used));
        }
        let arguments = args.arguments.value();
        let digest = tools::use_of(&args.server, &self.tool, arguments);
        let number = asking::number(digest, |it| cards.is_used_up(tx, by, fence, it))?;
        let line = Line {
            by,
            fence,
            number,
            manifest,
            entry: run.as_ref().map(|run| run.entry.clone()),
            digest,
            kind: LineKind::Tool {
                server: Some(args.server.clone()),
                tool: args.tool.clone(),
            },
            facts: facts(arguments),
        };
        match cards.check(tx, line)? {
            Checked::Allowed(_) => Ok(Leave::Given(number)),
            Checked::Refused(why) => Err(why),
            Checked::Asked(card) => {
                // Of a run nobody watches the card is left for its person,
                // and nothing of what began it goes on without the answer.
                if let Some(run) = run.filter(|run| !run.origin.is_watched()) {
                    cards.leave(tx, card)?;
                    for id in [run.id, run.root] {
                        settle(rows, id, &RunEnd::Lapsed, Ending::HERE)?;
                    }
                }
                Ok(Leave::Asked(card))
            }
        }
    }
}
