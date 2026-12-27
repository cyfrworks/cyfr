// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is learned from a message, a turn or a run, and writing it down.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{ScopedTx, Value, WallTime, WriteTx};
use opus::{Origin, RunEnd, RunState, RunView};
use prima::json::{self, Value as Json};
use prima::{Refusal, Revision, ScopeId, ScopeSet};

use crate::tables::{
    ADD_ITEM, ADD_THREAD, AquaMemoryTables, DROP_VECTOR, ITEM, ItemRow, LAST_PLACE, LEARN_AGAIN,
    PlaceRow, THREAD, ThreadRow, integer, json,
};

/// The most characters kept of anything. A message has no more.
pub(crate) const MAX_CHARS: usize = 32_768;
/// How much is kept of what a run nobody waited for returned.
const MAX_RETURNED_CHARS: usize = 2_000;

/// What something was learned from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A person said it.
    Person,
    /// Somebody's Aqua said it, or was told it by the home.
    Aqua,
    /// What a turn did.
    Turn,
    /// What a run came to.
    Run,
}

impl Kind {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::Aqua => "aqua",
            Self::Turn => "turn",
            Self::Run => "run",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        let all = [Self::Person, Self::Aqua, Self::Turn, Self::Run];
        all.into_iter().find(|kind| kind.name() == name)
    }
}

/// One thing to remember, as it was captured.
pub(crate) struct Learned {
    /// The id of what it was learned from.
    source: String,
    revision: Revision,
    kind: Kind,
    text: String,
    source_scopes: ScopeSet,
}

prima::lengths_only! { Learned { text } }

impl From<CapturedMessage> for Learned {
    fn from(message: CapturedMessage) -> Self {
        Self {
            source: message.id.to_string(),
            revision: message.revision,
            kind: if message.kind == MessageKind::Person {
                Kind::Person
            } else {
                Kind::Aqua
            },
            text: message.text,
            source_scopes: message.source_scopes,
        }
    }
}

impl From<CapturedTurn> for Learned {
    fn from(turn: CapturedTurn) -> Self {
        Self {
            source: turn.id.to_string(),
            revision: turn.revision,
            kind: Kind::Turn,
            text: turn.text,
            source_scopes: turn.source_scopes,
        }
    }
}

impl Learned {
    /// What `run` came to, once it has ended. It ends once, so there is one
    /// revision of it.
    pub(crate) fn of_run(run: RunView) -> Option<Self> {
        let RunState::Ended(end) = &run.state else {
            return None;
        };
        let what = format!("{} {}", run.entry, run.function);
        let text = match end {
            RunEnd::Completed(returned) if is_unattended(run.origin) => {
                format!("{what} returned: {}", returned_text(returned))
            }
            RunEnd::Completed(_) => format!("{what} was done."),
            RunEnd::Failed(why) => format!("{what} failed: {}", why.message),
            RunEnd::Stopped => format!("{what} was stopped."),
            RunEnd::Lapsed => format!("{what} stopped: nobody was there to allow it."),
            RunEnd::Uncertain => format!("{what} may or may not have been done."),
        };
        Some(Self {
            source: run.id.to_string(),
            revision: Revision(1),
            kind: Kind::Run,
            text,
            source_scopes: run.read_scopes,
        })
    }

    /// Writes it down in `rows`, to be published. What is there already at
    /// this revision or a later one stays as it is. An empty message says
    /// nothing to remember.
    pub(crate) fn keep(
        self,
        tx: &WriteTx<'_>,
        rows: &impl ScopedTx,
        at: WallTime,
    ) -> Result<(), Refusal> {
        if self.text.trim().is_empty() {
            return Ok(());
        }
        let captured: String = self.text.chars().take(MAX_CHARS).collect();
        let scopes = json(&self.source_scopes)?;
        let source = ("source_event", Value::Text(&self.source));
        let there: Option<ItemRow> = rows.one(ITEM, [source])?;
        if there.is_some() {
            let again = [
                source,
                ("captured", Value::Text(&captured)),
                ("source_scopes", Value::Text(&scopes)),
                ("revision", integer(self.revision.0)),
                ("at", integer(at.0)),
            ];
            if rows.run(LEARN_AGAIN, again)?.0 == 0 {
                return Ok(());
            }
            rows.run(DROP_VECTOR, [source])?;
        } else {
            let last: Option<PlaceRow> = rows.one(LAST_PLACE, ())?;
            let row = [
                source,
                ("kind", Value::Text(self.kind.name())),
                ("place", integer(last.map_or(1, |last| last.0 + 1))),
                ("text", Value::Text("")),
                ("captured", Value::Text(&captured)),
                ("source_scopes", Value::Text(&scopes)),
                ("revision", integer(self.revision.0)),
                ("at", integer(at.0)),
            ];
            rows.run(ADD_ITEM, row)?;
        }
        let own = rows.scope();
        for scope in self.source_scopes.iter().chain([&own]) {
            note(tx, *scope)?;
        }
        Ok(())
    }
}

/// Keeps in mind that a seat in `scope` is worth asking for, if it is a
/// shared thread.
fn note(tx: &WriteTx<'_>, scope: ScopeId) -> Result<(), Refusal> {
    let ScopeId::Shared(thread) = scope else {
        return Ok(());
    };
    let home = tx.home::<AquaMemoryTables>();
    let id = thread.to_string();
    let of = [("shared_thread_id", Value::Text(&id))];
    let there: Option<ThreadRow> = home.one(THREAD, of)?;
    if there.is_none() {
        home.run(ADD_THREAD, of)?;
    }
    Ok(())
}

/// Whether nobody waited for what a run returned. Of one that somebody asked
/// for, what they were told of it is remembered from what was said.
const fn is_unattended(origin: Origin) -> bool {
    match origin {
        Origin::Interactive | Origin::Programmatic => false,
        Origin::Schedule | Origin::Webhook | Origin::Feed => true,
    }
}

/// The beginning of what a function returned, as text.
fn returned_text(returned: &Json) -> String {
    let whole = match returned {
        Json::Text(text) => text.clone(),
        other => json::write(other),
    };
    whole.chars().take(MAX_RETURNED_CHARS).collect()
}

#[cfg(test)]
mod tests {
    use prima::{Class, EntryRef, Reason, RunId};

    use super::*;

    fn run(origin: Origin, state: RunState) -> RunView {
        RunView {
            id: RunId::mint(1, [1; 10]),
            entry: EntryRef::parse("r:local.weather:1.0.0").unwrap(),
            function: "today".to_owned(),
            state,
            origin,
            standing: None,
            parent: None,
            read_scopes: ScopeSet::new(),
            started_at: 1,
            ended_at: Some(2),
            uncertain_posts: Vec::new(),
        }
    }

    fn text(origin: Origin, end: RunEnd) -> String {
        Learned::of_run(run(origin, RunState::Ended(end)))
            .unwrap()
            .text
    }

    /// Whoever asked for a run was told what it returned, and that is
    /// remembered from what was said. Nobody was told of a schedule's.
    #[test]
    fn what_a_run_returned_is_kept_where_nobody_waited_for_it() {
        let returned = || RunEnd::Completed(Json::Text("Rain at noon".to_owned()));
        for watched in [Origin::Interactive, Origin::Programmatic] {
            let done = "r:local.weather:1.0.0 today was done.";
            assert_eq!(text(watched, returned()), done);
        }
        for unattended in [Origin::Schedule, Origin::Webhook, Origin::Feed] {
            let told = "r:local.weather:1.0.0 today returned: Rain at noon";
            assert_eq!(text(unattended, returned()), told);
        }
        let long = RunEnd::Completed(Json::Text("é".repeat(MAX_RETURNED_CHARS + 1)));
        let kept = text(Origin::Schedule, long);
        assert_eq!(kept.matches('é').count(), MAX_RETURNED_CHARS);
    }

    #[test]
    fn how_a_run_ended_is_said_whoever_asked_for_it() {
        let why = Refusal::new(Class::Timeout, Reason::new("late"), "It took too long.");
        for (end, said) in [
            (RunEnd::Failed(why), "failed: It took too long."),
            (RunEnd::Stopped, "was stopped."),
            (RunEnd::Lapsed, "stopped: nobody was there to allow it."),
            (RunEnd::Uncertain, "may or may not have been done."),
        ] {
            let said = format!("r:local.weather:1.0.0 today {said}");
            assert_eq!(text(Origin::Interactive, end), said);
        }
        assert!(Learned::of_run(run(Origin::Schedule, RunState::Running)).is_none());
    }

    #[test]
    fn every_kind_is_read_back_by_its_name() {
        for kind in [Kind::Person, Kind::Aqua, Kind::Turn, Kind::Run] {
            assert_eq!(Kind::from_name(kind.name()), Some(kind));
        }
        assert_eq!(Kind::from_name("note"), None);
    }
}
