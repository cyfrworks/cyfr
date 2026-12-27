// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is learned from a message, a turn or a run, and writing it down.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{ScopedTx, Value, WallTime};
use opus::{Origin, RunEnd, RunState, RunView};
use prima::json::{self, Value as Json};
use prima::{Refusal, Revision, ScopeSet};

use crate::tables::{
    ADD_ITEM, ADD_SOURCES, DROP_VECTOR, FORGOTTEN, ForgottenRow, ITEM, ItemRow, LAST_PLACE,
    LAST_SOURCES, LEARN_AGAIN, PlaceRow, SAME_SOURCES, SourcesRow, integer, json,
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
    ///
    /// Of a run somebody waited for, only that it did not do what was asked:
    /// what it did they were told, and that is remembered from what was said.
    /// Of a schedule's or a webhook's, what it returned too, which nobody was
    /// told. A feed's values are Opus's to keep, the latest of each.
    pub(crate) fn of_run(run: RunView) -> Option<Self> {
        let RunState::Ended(end) = &run.state else {
            return None;
        };
        let waited_for = match run.origin {
            Origin::Interactive | Origin::Programmatic => true,
            Origin::Schedule | Origin::Webhook => false,
            Origin::Feed => return None,
        };
        let came_to = match end {
            RunEnd::Completed(_) | RunEnd::Stopped if waited_for => return None,
            RunEnd::Completed(returned) => format!("returned: {}", returned_text(returned)),
            RunEnd::Stopped => "was stopped.".to_owned(),
            RunEnd::Failed(why) => format!("failed: {}", why.message),
            RunEnd::Lapsed => "stopped: nobody was there to allow it.".to_owned(),
            RunEnd::Uncertain => "may or may not have been done.".to_owned(),
        };
        let text = format!("{} {} {came_to}", run.entry, run.function);
        Some(Self {
            source: run.id.to_string(),
            revision: Revision(1),
            kind: Kind::Run,
            text,
            source_scopes: run.read_scopes,
        })
    }

    /// Writes it down in `rows`, to be published. What is there already at
    /// this revision or a later one stays as it is, and what was forgotten
    /// stays so. An empty message says nothing to remember.
    pub(crate) fn keep(self, rows: &impl ScopedTx, at: WallTime) -> Result<(), Refusal> {
        if self.text.trim().is_empty() {
            return Ok(());
        }
        let captured: String = self.text.chars().take(MAX_CHARS).collect();
        let source = ("source_event", Value::Text(&self.source));
        let forgotten: Option<ForgottenRow> = rows.one(FORGOTTEN, [source])?;
        if forgotten.is_some() {
            return Ok(());
        }
        let there: Option<ItemRow> = rows.one(ITEM, [source])?;
        let sources = numbered(rows, &self.source_scopes)?;
        if there.is_some() {
            let again = [
                source,
                ("captured", Value::Text(&captured)),
                ("sources", integer(sources)),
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
                ("sources", integer(sources)),
                ("revision", integer(self.revision.0)),
                ("at", integer(at.0)),
            ];
            rows.run(ADD_ITEM, row)?;
        }
        Ok(())
    }
}

/// The number of the set `scopes` in `rows`, which has one from here on.
fn numbered(rows: &impl ScopedTx, scopes: &ScopeSet) -> Result<u64, Refusal> {
    let text = json(scopes)?;
    let of = ("source_scopes", Value::Text(&text));
    let there: Option<SourcesRow> = rows.one(SAME_SOURCES, [of])?;
    if let Some(there) = there {
        return Ok(there.number);
    }
    let last: Option<SourcesRow> = rows.one(LAST_SOURCES, ())?;
    let number = last.map_or(1, |last| last.number + 1);
    rows.run(ADD_SOURCES, [("number", integer(number)), of])?;
    Ok(number)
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

    fn text(origin: Origin, end: RunEnd) -> Option<String> {
        Learned::of_run(run(origin, RunState::Ended(end))).map(|it| it.text)
    }

    fn said(what: &str) -> Option<String> {
        Some(format!("r:local.weather:1.0.0 today {what}"))
    }

    /// Whoever asked for a run was told what it returned, and that is
    /// remembered from what was said. Nobody was told of a schedule's.
    #[test]
    fn what_a_run_returned_is_kept_where_nobody_waited_for_it() {
        let returned = || RunEnd::Completed(Json::Text("Rain at noon".to_owned()));
        for waited_for in [Origin::Interactive, Origin::Programmatic] {
            assert_eq!(text(waited_for, returned()), None);
            assert_eq!(text(waited_for, RunEnd::Stopped), None);
        }
        for unattended in [Origin::Schedule, Origin::Webhook] {
            let told = said("returned: Rain at noon");
            assert_eq!(text(unattended, returned()), told);
            assert_eq!(text(unattended, RunEnd::Stopped), said("was stopped."));
        }
        let long = RunEnd::Completed(Json::Text("é".repeat(MAX_RETURNED_CHARS + 1)));
        let kept = text(Origin::Schedule, long).unwrap();
        assert_eq!(kept.matches('é').count(), MAX_RETURNED_CHARS);
    }

    #[test]
    fn that_a_run_did_not_do_what_was_asked_is_kept_of_all_but_a_feeds() {
        let why = Refusal::new(Class::Timeout, Reason::new("late"), "It took too long.");
        let ends = [
            (RunEnd::Failed(why), "failed: It took too long."),
            (RunEnd::Lapsed, "stopped: nobody was there to allow it."),
            (RunEnd::Uncertain, "may or may not have been done."),
        ];
        for (end, what) in ends {
            for origin in [
                Origin::Interactive,
                Origin::Programmatic,
                Origin::Schedule,
                Origin::Webhook,
            ] {
                assert_eq!(text(origin, end.clone()), said(what));
            }
            assert_eq!(text(Origin::Feed, end), None);
        }
        let value = RunEnd::Completed(Json::Text("21".to_owned()));
        assert_eq!(text(Origin::Feed, value), None);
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
