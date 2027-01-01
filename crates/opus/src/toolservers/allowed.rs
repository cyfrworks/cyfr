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

use arca::{AthanorGrant, Lane, ScopedRead, StoreError, Tx as _, WriteTx};
use prima::digest::Digest;
use prima::json;
use prima::{CardId, Class, Reason, Refusal};
use sanctum::asking;
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::{Admitted, Execution};

use super::reach::Whose;
use super::rows::Server;
use crate::core::tools::{self, Declared};
use crate::host::asked_until;
use crate::ops::ToolserverCall;
use crate::runs::{Ending, settle};
use crate::tables::OpusTables;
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
    /// They said no, or nothing in time, or it cannot be asked about.
    Refused(Refusal),
}

/// One use of a tool, on its way to a server.
pub(super) struct Using {
    pub(super) op: Arc<Admitted<ToolserverCall>>,
    pub(super) tool: Declared,
    /// How many steps of a run that are the same had been refused as this was first
    /// looked at: which step this is. One that was refused since may be this very one.
    began: OnceLock<u64>,
    /// The number of the answer it used, once it did.
    used: Arc<OnceLock<u64>>,
}

/// What a look at an answer found that is kept: who is asked, or that they said no.
enum Kept {
    Asked(CardId),
    Refused(Refusal),
}

/// How a look at an answer ends otherwise. Nothing of it is kept.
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

impl Using {
    pub(super) fn new(op: Arc<Admitted<ToolserverCall>>, tool: Declared) -> Self {
        Self {
            op,
            tool,
            began: OnceLock::new(),
            used: Arc::default(),
        }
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
                Leave::Asked(card) => Ok(Kept::Asked(card)),
                Leave::Refused(why) => Ok(Kept::Refused(why)),
            }
        });
        match looked.await {
            Ok(Kept::Asked(card)) => Ok(Some(card)),
            Ok(Kept::Refused(why)) => Err(why),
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
        let number = match self.leave(opus, tx, owner, execution)? {
            Leave::Given(number) => number,
            // Nothing of this transaction is kept. Whoever is told so looks again
            // (`asks`), and keeps what was refused.
            Leave::Asked(_) | Leave::Refused(_) => return Err(LEAVE_OVER),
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
        let (fence, code, run, until) = match execution {
            // A turn is its person's Aqua, and waits for them.
            Execution::Turn { fence, .. } => (fence, asking::aqua(rows.scope()), None, None),
            Execution::Run { run, attempt } => {
                let live = crate::rows::live(&tx.home::<OpusTables>(), run)?;
                let run = crate::rows::run(rows, run)?.ok_or(RUN_GONE)?;
                let runnable = run.runnable(&opus.compendium.entries(), rows)?;
                let deadline = live.and_then(|live| live.deadline);
                let own = tx.read_athanor(owner);
                let until = asked_until(&*opus.readers, &own, &run, deadline)?;
                (attempt, runnable.code, Some(run), until)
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
        // Each use of a run is a step of its own, though it is of the same: what it
        // was refused, and told so, is over, and is held against none that begins after
        // it. A turn asks the same once.
        let question = match &run {
            None => digest,
            Some(run) => {
                let refused = match self.began.get() {
                    Some(refused) => *refused,
                    None => {
                        let refused = crate::rows::refusals(rows, run.id, digest)?;
                        *self.began.get_or_init(|| refused)
                    }
                };
                Digest::of(format!("{digest}\n{refused}").as_bytes())
            }
        };
        let number = asking::number(question, |it| cards.is_used_up(tx, by, fence, it))?;
        let line = Line {
            by,
            fence,
            number,
            code,
            entry: run.as_ref().map(|run| run.entry.clone()),
            digest,
            kind: LineKind::Tool {
                server: args.server.clone(),
                tool: args.tool.clone(),
            },
            // Beside its server and its tool, which are Sanctum's to show.
            facts: Fact::whole("With", &json::write(arguments)),
            until,
        };
        let asked_by = run.as_ref().map(|run| run.id);
        let unwatched = run.filter(|run| !run.origin.is_watched());
        let checked = match &unwatched {
            None => cards.check(tx, line),
            Some(_) => cards.check_unwatched(tx, line),
        };
        match checked? {
            Checked::Allowed(_) => Ok(Leave::Given(number)),
            Checked::Refused(why) => {
                let is_unanswered = why.reason == sanctum::UNANSWERED;
                if let Some(run) = asked_by
                    && (is_unanswered || why.reason == sanctum::DENIED_BY_PERSON)
                {
                    // Once for the step, however many uses of it are told so.
                    let refused = crate::rows::refusals(rows, run, digest)?;
                    if self.began.get() == Some(&refused) {
                        crate::rows::refused(rows, run, digest, is_unanswered)?;
                    }
                }
                Ok(Leave::Refused(why))
            }
            Checked::Asked(card) => {
                // Of a run nobody watches the card waits for its person, and
                // nothing of what began it goes on without the answer.
                if let Some(run) = unwatched {
                    for id in [run.id, run.root] {
                        settle(rows, id, &RunEnd::Lapsed, Ending::HERE)?;
                    }
                }
                Ok(Leave::Asked(card))
            }
        }
    }
}
