// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is learned from a message, a turn or a run, and writing it down.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{ScopedTx, StoreError, Value, WallTime};
use opus::{Origin, RunEnd, RunState, RunView};
use prima::json::{self, Value as Json};
use prima::{Refusal, Revision, ScopeSet};

use crate::tables::{
    ADD_ITEM, ADD_SOURCES, DROP_ITEM, DROP_SOURCES, DROP_VECTOR, FORGET, FORGOTTEN, FREE_NUMBER,
    ForgottenRow, HEARD, HEARD_LAST, ITEM, ItemRow, LAST_PLACE, LEARN_AGAIN, PlaceRow,
    SAME_SOURCES, SourcesRow, integer, json,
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
    /// Whether what it was learned from is still to be heard of again.
    waits: bool,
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
            waits: false,
        }
    }
}

impl Learned {
    /// What `turn` did, by the record of its end at `heard`. One that waits
    /// ends again, and one that has already is heard of again: the turn is at
    /// a later end by now than the one the record is of.
    pub(crate) fn of_turn(turn: CapturedTurn, heard: Revision) -> Self {
        Self {
            source: turn.id.to_string(),
            revision: turn.revision,
            kind: Kind::Turn,
            text: turn.text,
            source_scopes: turn.source_scopes,
            waits: turn.waits || turn.revision > heard,
        }
    }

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
            // Another run asked for it, and was told.
            Origin::Schedule | Origin::Webhook => run.parent.is_some(),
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
            waits: false,
        })
    }

    /// Writes it down in `rows`, to be published. What is there already at
    /// this revision or a later one stays as it is, and what was forgotten
    /// stays so. An empty message says nothing to remember.
    pub(crate) fn keep(self, rows: &impl ScopedTx, at: WallTime) -> Result<(), Refusal> {
        let source = ("source_event", Value::Text(&self.source));
        let forgotten: Option<ForgottenRow> = rows.one(FORGOTTEN, [source])?;
        if forgotten.is_some() {
            if !self.waits {
                rows.run(HEARD_LAST, [source])?;
            }
            return Ok(());
        }
        if self.text.trim().is_empty() {
            return Ok(());
        }
        let captured: String = self.text.chars().take(MAX_CHARS).collect();
        let revision = ("revision", integer(self.revision.0));
        let waits = ("waits", integer(self.waits.into()));
        let there: Option<ItemRow> = rows.one(ITEM, [source])?;
        if let Some(there) = there {
            if there.revision >= self.revision {
                rows.run(HEARD, [source, revision, waits])?;
                return Ok(());
            }
            let sources = numbered(rows, &self.source_scopes)?;
            let again = [
                source,
                ("captured", Value::Text(&captured)),
                ("sources", integer(sources)),
                revision,
                waits,
                ("at", integer(at.0)),
            ];
            rows.run(LEARN_AGAIN, again)?;
            rows.run(DROP_VECTOR, [source])?;
            rows.run(DROP_SOURCES, [("number", integer(there.sources))])?;
        } else {
            let last: Option<PlaceRow> = rows.one(LAST_PLACE, ())?;
            let sources = numbered(rows, &self.source_scopes)?;
            let row = [
                source,
                ("kind", Value::Text(self.kind.name())),
                ("place", integer(last.map_or(1, |last| last.0 + 1))),
                ("text", Value::Text("")),
                ("captured", Value::Text(&captured)),
                ("sources", integer(sources)),
                revision,
                waits,
                ("at", integer(at.0)),
            ];
            rows.run(ADD_ITEM, row)?;
        }
        Ok(())
    }
}

/// Forgets what was learned from `source`, and answers whether there was
/// anything. Where it is still to be heard of again, that it was forgotten is
/// kept until then.
pub(crate) fn forgets(rows: &impl ScopedTx, source: &str) -> Result<bool, Refusal> {
    let of = [("source_event", Value::Text(source))];
    let there: Option<ItemRow> = rows.one(ITEM, of)?;
    let Some(there) = there else {
        return Ok(false);
    };
    rows.run(DROP_VECTOR, of)?;
    rows.run(DROP_ITEM, of)?;
    rows.run(DROP_SOURCES, [("number", integer(there.sources))])?;
    if there.waits {
        rows.run(FORGET, of)?;
    }
    Ok(true)
}

/// The number of the set `scopes` in `rows`, which has one from here on.
fn numbered(rows: &impl ScopedTx, scopes: &ScopeSet) -> Result<u64, Refusal> {
    let text = json(scopes)?;
    let of = ("source_scopes", Value::Text(&text));
    let there: Option<SourcesRow> = rows.one(SAME_SOURCES, [of])?;
    if let Some(there) = there {
        return Ok(there.number);
    }
    let free: Option<PlaceRow> = rows.one(FREE_NUMBER, ())?;
    let number = free.ok_or(StoreError::Internal)?.0;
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
    use std::os::unix::fs::DirBuilderExt;

    use arca::Lane;
    use arca::testkit::{athanor, clock, opening_in, read_by_hand};
    use prima::{Class, EntryRef, Reason, RunId, SharedThreadId, TurnId};
    use sanctum::testing::{athanor_of, numbered, people};

    use super::*;
    use crate::testkit::{SAYS, drawn_from, message_of};
    use crate::{Meaning, publish};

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

    /// A home's file, which a test counts the rows of, and which goes with it
    /// however the test ends.
    struct File(std::path::PathBuf, arca::Store);

    impl Drop for File {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    impl File {
        fn new(name: &str) -> Self {
            let name = format!("aqua-memory-{name}-{}", std::process::id());
            let folder = std::env::temp_dir().join(name);
            let made = std::fs::DirBuilder::new().mode(0o700).create(&folder);
            made.unwrap();
            let domains = [sanctum::DOMAIN, SAYS, crate::DOMAIN];
            let opened = opening_in(&folder, None, &domains, &clock());
            Self(folder, opened.unwrap().store)
        }

        /// Does `what` in a person's own rows, and publishes what it left.
        async fn does(
            &self,
            what: impl FnOnce(&arca::AthanorTx<'_, '_>) -> Result<(), Refusal> + Send + 'static,
        ) {
            let done = self.1.write(Lane::Normal, move |tx| {
                let grant = athanor(tx, athanor_of(people().seated[0]));
                let rows = tx.athanor(&grant);
                what(&rows)?;
                publish::now(tx, &rows, Meaning::new("test", &[1.0]).as_ref())
            });
            done.await.unwrap();
        }

        /// How many things, meanings, sets and forgotten ones there are.
        fn counts(&self) -> [usize; 4] {
            ["items", "vectors", "sources", "forgotten"].map(|table| {
                let rows = format!("SELECT scope_id FROM aqua_memory_{table}");
                read_by_hand(&self.0, &rows).len()
            })
        }

        /// Hears of `turn` by the record of its end at `heard`.
        async fn hears(&self, turn: CapturedTurn, heard: u64) {
            let learned = Learned::of_turn(turn, Revision(heard));
            self.does(|rows| learned.keep(rows, AT)).await;
        }

        /// Forgets that turn, which is there.
        async fn forgets_turn(&self) {
            self.does(|rows| {
                assert!(forgets(rows, &TurnId::mint(1, [1; 10]).to_string())?);
                Ok(())
            })
            .await;
        }
    }

    const AT: WallTime = WallTime(1);

    fn threads(numbers: impl IntoIterator<Item = u64>) -> ScopeSet {
        let threads = numbers.into_iter();
        drawn_from(threads.map(|it| SharedThreadId::mint(1, numbered(it))))
    }

    fn turn_of(revision: u64, waits: bool, sources: ScopeSet) -> CapturedTurn {
        CapturedTurn {
            id: TurnId::mint(1, [1; 10]),
            revision: Revision(revision),
            text: "Called note.add.".to_owned(),
            source_scopes: sources,
            waits,
        }
    }

    /// As much is kept as there is to remember, however much there was.
    #[tokio::test]
    async fn nothing_is_kept_of_what_was_forgotten_and_has_ended() {
        const AT_ONCE: usize = 500;
        let file = File::new("ended");
        let numbers: Vec<u64> = (1..=3_000).collect();
        for some in numbers.chunks(AT_ONCE) {
            let some = some.to_vec();
            file.does(|rows| {
                some.into_iter().try_for_each(|number| {
                    let said = message_of(number, "said", threads([number]));
                    Learned::from(said).keep(rows, AT)
                })
            })
            .await;
        }
        assert_eq!(file.counts(), [3_000, 3_000, 3_000, 0]);
        // A turn that ended for good, from a set that something else is of.
        file.hears(turn_of(1, false, threads([1])), 1).await;
        assert_eq!(file.counts(), [3_001, 3_001, 3_000, 0]);
        for some in numbers.chunks(AT_ONCE) {
            let some = some.to_vec();
            file.does(|rows| {
                some.into_iter().try_for_each(|number| {
                    let id = message_of(number, "", ScopeSet::new()).id;
                    assert!(forgets(rows, &id.to_string())?);
                    Ok(())
                })
            })
            .await;
        }
        assert_eq!(file.counts(), [1, 1, 1, 0]);
        file.forgets_turn().await;
        assert_eq!(file.counts(), [0; 4]);
        // The next set is the first again.
        let said = message_of(1, "said", threads([7]));
        file.does(|rows| Learned::from(said).keep(rows, AT)).await;
        let number = read_by_hand(&file.0, "SELECT number FROM aqua_memory_sources");
        assert_eq!(number[0][0].1, "1");
    }

    /// Each new set has the least number that is free, wherever that is.
    #[tokio::test]
    async fn a_number_that_is_free_is_given_again() {
        let file = File::new("numbers");
        let keeps = async |number: u64| {
            let said = message_of(number, "said", threads([number]));
            file.does(move |rows| Learned::from(said).keep(rows, AT))
                .await;
        };
        let gives_up = async |number: u64| {
            let id = message_of(number, "", ScopeSet::new()).id.to_string();
            file.does(move |rows| forgets(rows, &id).map(drop)).await;
        };
        let numbers = || {
            let sql = "SELECT s.number FROM aqua_memory_items i
                JOIN aqua_memory_sources s ON s.number = i.sources ORDER BY i.place";
            let rows = read_by_hand(&file.0, sql).into_iter();
            rows.map(|row| row[0].1.clone())
                .collect::<Vec<_>>()
                .join(" ")
        };
        for number in 1..=5 {
            keeps(number).await;
        }
        assert_eq!(numbers(), "1 2 3 4 5");
        for number in [1, 3, 4] {
            gives_up(number).await;
        }
        for number in 6..=9 {
            keeps(number).await;
        }
        assert_eq!(numbers(), "2 5 1 3 4 6");
    }

    /// A set goes as the last thing of it is written from another.
    #[tokio::test]
    async fn a_set_that_nothing_is_written_from_goes() {
        let file = File::new("sets");
        file.hears(turn_of(1, true, threads([1])), 1).await;
        file.hears(turn_of(2, true, threads([1, 2])), 2).await;
        assert_eq!(file.counts(), [1, 1, 1, 0]);
        file.hears(turn_of(3, false, threads([1, 2])), 3).await;
        assert_eq!(file.counts(), [1, 1, 1, 0]);
    }

    /// That a turn was forgotten is kept until it is heard of for the last
    /// time, and no longer.
    #[tokio::test]
    async fn that_a_turn_was_forgotten_is_kept_while_it_waits() {
        let file = File::new("waits");
        file.hears(turn_of(1, true, threads([1])), 1).await;
        file.forgets_turn().await;
        assert_eq!(file.counts(), [0, 0, 0, 1]);
        file.hears(turn_of(2, true, threads([1])), 2).await;
        assert_eq!(file.counts(), [0, 0, 0, 1]);
        file.hears(turn_of(3, false, threads([1])), 3).await;
        assert_eq!(file.counts(), [0; 4]);
    }

    /// A turn is read as it is now, which may be past the end that the record
    /// is of. The record of that later end is still to come.
    #[tokio::test]
    async fn a_turn_that_ended_again_before_it_was_heard_of_is_heard_of_again() {
        let file = File::new("late");
        file.hears(turn_of(2, false, threads([1])), 1).await;
        file.forgets_turn().await;
        assert_eq!(file.counts(), [0, 0, 0, 1]);
        file.hears(turn_of(2, false, threads([1])), 2).await;
        assert_eq!(file.counts(), [0; 4]);
        // Forgotten once both were heard, there is nothing more to come.
        file.hears(turn_of(2, false, threads([1])), 1).await;
        file.hears(turn_of(2, false, threads([1])), 2).await;
        file.forgets_turn().await;
        assert_eq!(file.counts(), [0; 4]);
    }
}
