// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much memory what a person ran took.
//!
//! A home's Locus counts it, and each of its roles is asked every so often
//! for what it counted since, and answers nothing of what is another home's.
//! What a page of a report says and how far the report was read are one
//! commit, made only if nobody read on from the same place meanwhile: a page
//! is counted once, and one that is lost is asked for again.
//!
//! The counters are rows of the home's own, each with its athanor. When one
//! comes nobody asks for anything, and what it counts may be over, so there
//! is no right to enter that person's rows by. An administrator, who reads of
//! everyone's use, has none either. Whoever reads their own enters their
//! athanor first, and reads that one's alone.

use std::collections::BTreeMap;
use std::future::poll_fn;
use std::sync::Arc;
use std::task::Poll;
use std::time::Duration;

use arca::{
    Consumer, ConsumerSpec, Delivered, HomeRead, HomeTx, Lane, Reaction, Record, Row, ScopedRead,
    StoreError, Value, WriteTx,
};
use prima::json::MAX_SAFE_INTEGER;
use prima::locus::pool::HolderKind;
use prima::task::{BoxFuture, Exit, Work};
use prima::{AthanorId, PersonId, Refusal, ScopeId};
use sanctum::{ATHANOR_MADE, AthanorMade, Sanctum};

use crate::Opus;
use crate::core::usage::{
    Days, MAX_COUNTERS, Page, Place, Use, day_at, follow, kept, told_together, whole_days,
};
use crate::loci::rows::disk;
use crate::locus::pool::{self, By, Report, Role};
use crate::tables::{
    ADD_ATHANOR, ADD_REPORT, ADD_USE, CURSORS, GIVEN_UP, HAS_ATHANOR, OpusTables, RAISE_USE,
    READ_TO, SET_REPORT, SWEEP_USE, USE_OF_EACH, USE_OF_ONE, USE_OF_OTHERS, USES_OF_A_DAY,
};

/// How often each role is asked.
const POLL_EVERY: Duration = Duration::from_secs(5);
/// How long one role is read on at a time, however much it has: the others
/// have their turn, and it goes on at the next.
const POLL_WITHIN: Duration = Duration::from_secs(30);
/// The most pages of one role read at a time: all it can have at once.
const MAX_PAGES: u64 = MAX_COUNTERS.div_ceil(pool::MAX_COUNTERS as u64);
/// How many rows of old days go in one commit: nobody else writes while they
/// do.
const SWEPT: u64 = 1_000;
/// The most rows one answer has of anyone's use.
const MOST: usize = 500;

/// A row that does not read as what was written there.
const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_usage",
};

pub struct Usage<'o> {
    pub(crate) opus: &'o Opus,
}

/// Writes down each athanor the home makes and whose it is: its work may be
/// counted from then on. No row of it is entered. Of one that is erased by the
/// time this hears of it nothing is.
pub(crate) struct Counted(pub(crate) Arc<Sanctum>);

impl Consumer for Counted {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.usage",
        subscribes: &[ATHANOR_MADE],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "The runs of a new athanor are not counted, and none is let go of in its time.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        if let Some(ScopeId::Athanor(made)) = record.scope()
            && self.0.reactions().is_there(tx, record)?
        {
            let AthanorMade { person } = record.read()?;
            counts(&tx.home(), made, person)?;
        }
        Ok(Reaction::Done)
    }
}

type Home<'t, 'x> = HomeTx<'t, 'x, OpusTables>;

fn natural(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// What is stored of a number. Every one here is far below the most a row
/// holds, but for a day somebody asks for, which no row is of.
fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

struct Count(u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        natural(row, "n").map(Self)
    }
}

impl Record for Place {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            boot: row.text("boot")?.to_owned(),
            seen: natural(row, "seen")?,
        })
    }
}

/// The work of `athanor`, which this home has and which is `person`'s, is
/// counted.
pub(crate) fn counts(
    home: &Home<'_, '_>,
    athanor: AthanorId,
    person: PersonId,
) -> Result<(), StoreError> {
    if !has(home, athanor)? {
        let (athanor, person) = (athanor.to_string(), person.to_string());
        let row = [
            ("athanor_id", Value::Text(&athanor)),
            ("person_id", Value::Text(&person)),
        ];
        home.run(ADD_ATHANOR, row)?;
    }
    Ok(())
}

fn has(home: &Home<'_, '_>, athanor: AthanorId) -> Result<bool, StoreError> {
    let athanor = athanor.to_string();
    let found: Option<Count> = home.one(HAS_ATHANOR, [("athanor_id", Value::Text(&athanor))])?;
    Ok(found.is_some_and(|found| found.0 > 0))
}

/// Writes down how far the report of `role` was read.
fn read_to(home: &Home<'_, '_>, of: impl Into<Told>, place: &Place) -> Result<(), StoreError> {
    let Told { name, .. } = of.into();
    let read = || {
        [
            ("role", Value::Text(&name)),
            ("boot", Value::Text(&place.boot)),
            ("seen", stored(place.seen)),
        ]
    };
    if home.run(SET_REPORT, read())?.0 == 0 {
        home.run(ADD_REPORT, read())?;
    }
    Ok(())
}

/// The rows of one role of one Locus a page is written to, and what was looked up
/// of the home for it.
struct Counting<'c> {
    of: &'c Told,
    boot: &'c str,
    /// Whether that Locus is heard on each athanor that was looked up.
    heard: BTreeMap<AthanorId, bool>,
    /// How many rows each day that was looked up has of this role there.
    held: BTreeMap<u64, u64>,
}

impl Counting<'_> {
    /// Writes down one counter, over what it said before. A day has no more
    /// rows of a role than what counts there has counters at once: a Locus
    /// that says more is not believed, and what it says fills no disk.
    fn count(&mut self, home: &Home<'_, '_>, used: &Use) -> Result<(), StoreError> {
        let is_heard = match self.heard.get(&used.athanor) {
            Some(is_heard) => *is_heard,
            None => {
                let is_heard = has(home, used.athanor)? && self.of.has(home, used.athanor)?;
                self.heard.insert(used.athanor, is_heard);
                is_heard
            }
        };
        if !is_heard {
            return Ok(());
        }
        let athanor = used.athanor.to_string();
        let row = || {
            [
                ("athanor_id", Value::Text(&athanor)),
                ("day", stored(used.day)),
                ("role", Value::Text(&self.of.name)),
                ("boot", Value::Text(self.boot)),
                ("kind", Value::Text(used.kind.name())),
                ("subject", Value::Text(&used.subject)),
                ("amount", stored(used.amount)),
            ]
        };
        if home.run(RAISE_USE, row())?.0 > 0 {
            return Ok(());
        }
        let held = match self.held.get(&used.day) {
            Some(held) => *held,
            None => {
                let of = [
                    ("day", stored(used.day)),
                    ("role", Value::Text(&self.of.name)),
                ];
                let found: Option<Count> = home.one(USES_OF_A_DAY, of)?;
                found.map_or(0, |found| found.0)
            }
        };
        if held < MAX_COUNTERS {
            home.run(ADD_USE, row())?;
            self.held.insert(used.day, held + 1);
        }
        Ok(())
    }
}

/// Writes down what the role `of` counted since its start `boot`, of each athanor
/// this home has whose work is with that Locus.
pub(crate) fn writes(
    home: &Home<'_, '_>,
    of: impl Into<Told>,
    boot: &str,
    used: impl IntoIterator<Item = Use>,
) -> Result<(), StoreError> {
    let mut counting = Counting {
        of: &of.into(),
        boot,
        heard: BTreeMap::new(),
        held: BTreeMap::new(),
    };
    let mut used = used.into_iter();
    used.try_for_each(|used| counting.count(home, &used))
}

/// Whose report it is, as what it says and how far it was read are written down.
#[derive(Clone)]
pub(crate) struct Told {
    /// The node it is at, or none for the home's own Locus.
    node: Option<Arc<str>>,
    name: Arc<str>,
}

impl Told {
    /// That of `role` at the home's own Locus, or at a node's: each counts by
    /// itself.
    fn at(node: Option<&str>, role: Role) -> Self {
        let name = match node {
            None => role.name().into(),
            Some(node) => format!("{}@{node}", role.name()).into(),
        };
        let node = node.map(Arc::from);
        Self { node, name }
    }

    /// Whether the work of `athanor` is there. What a node has of one is written
    /// down before anything of it runs there, and stays written once its place was
    /// let go of. The home's own Locus is heard on everybody of the home.
    fn has(&self, home: &Home<'_, '_>, athanor: AthanorId) -> Result<bool, StoreError> {
        let Some(node) = self.node.as_deref() else {
            return Ok(true);
        };
        let disk = disk(home, athanor)?;
        Ok(disk.is_some_and(|disk| disk.node.as_deref() == Some(node)))
    }
}

impl From<Role> for Told {
    fn from(role: Role) -> Self {
        Self::at(None, role)
    }
}

/// How far a role's report is read once a page of it is written down.
#[derive(Debug, PartialEq, Eq)]
struct Went {
    place: Place,
    /// Whether there is more after it.
    more: bool,
}

impl Usage<'_> {
    /// How far the report of `of` was read, if it ever was.
    async fn place(&self, of: impl Into<Told>) -> Result<Option<Place>, StoreError> {
        let Told { name, .. } = of.into();
        let read = self.opus.sanctum.store().read(move |tx| {
            let home = tx.home::<OpusTables>();
            home.one(READ_TO, [("role", Value::Text(&name))])
        });
        read.await
    }

    /// Writes down `report`, the page of `role` that was asked for from
    /// `asked`, and how far that is. None when somebody read on from there
    /// meanwhile: they wrote down what is in it, and nothing is written.
    async fn keep(
        &self,
        of: impl Into<Told>,
        asked: Option<Place>,
        report: Report,
    ) -> Result<Option<Went>, StoreError> {
        let Report {
            boot,
            counters,
            more,
        } = report;
        let last = counters.last().map(|counter| counter.rev);
        let (place, more, counters) = match follow(asked.as_ref(), &boot, last) {
            Page::Next(place) => (place, more, counters),
            Page::Anew(place) => (place, true, Vec::new()),
        };
        if asked.as_ref() == Some(&place) {
            // It leads no further, whatever it says there is after it.
            return Ok(Some(Went { place, more: false }));
        }
        let store = self.opus.sanctum.store();
        let (this, of) = (store.home(), of.into());
        let written = store.write(Lane::Normal, move |tx| {
            let home = tx.home::<OpusTables>();
            let there: Option<Place> = home.one(READ_TO, [("role", Value::Text(&of.name))])?;
            if there != asked {
                return Ok(None);
            }
            let days = Days::kept(day_at(tx.now().0));
            let used = counters.iter().filter_map(|it| kept(it, this, days));
            writes(&home, of.clone(), &boot, used)?;
            read_to(&home, of, &place)?;
            Ok::<_, StoreError>(Some(Went { place, more }))
        });
        written.await
    }

    /// Reads on the report of `role`, which is asked `by`, page after page, until it
    /// has no more or as much as one turn reads. What is not read is read at
    /// the next: from a role that does not answer, and in a home that cannot
    /// write.
    async fn read_on(&self, node: Option<&str>, role: Role, by: &By<'_>) {
        let of = Told::at(node, role);
        let Ok(mut place) = self.place(of.clone()).await else {
            return;
        };
        for _ in 0..MAX_PAGES {
            let after = place.as_ref().map_or(0, |place| place.seen);
            let Some(report) = by.ask(role, after).await else {
                return;
            };
            match self.keep(of.clone(), place, report).await {
                Ok(Some(Went { place: to, more })) if more => place = Some(to),
                Ok(_) | Err(_) => return,
            }
        }
    }

    /// Asks each of `reporters`, of the Locus of `node` or the home's own, once
    /// for all it counted since it was last asked: a role, and how it is.
    pub(crate) async fn poll(&self, node: Option<&str>, reporters: &[(Role, By<'_>)]) {
        for (role, by) in reporters {
            // Every page is a commit of its own, so nothing is undone.
            let read = self.read_on(node, *role, by);
            drop(tokio::time::timeout(POLL_WITHIN, read).await);
        }
    }

    /// Lets go of the days that were kept long enough when it is `today`.
    async fn sweep(&self, today: u64) -> Result<(), StoreError> {
        let first = Days::kept(today).first;
        loop {
            let swept = self.opus.sanctum.store().write(Lane::Control, move |tx| {
                let batch = [("day", stored(first)), ("most", stored(SWEPT))];
                tx.home::<OpusTables>().run(SWEEP_USE, batch)
            });
            if swept.await?.0 < SWEPT {
                return Ok(());
            }
        }
    }
}

impl Opus {
    /// Asks every role of each Locus of the home for what it counted, every so
    /// often until `token` is cancelled, and lets go of old days as each day
    /// begins.
    pub(crate) fn reads_usage(&self) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            Box::pin(async move {
                let mut swept = None;
                // Each Locus is read on beside the others, and one that is slow to
                // answer keeps none of them waiting.
                let mut reads: BTreeMap<Option<String>, BoxFuture<'_, ()>> = BTreeMap::new();
                loop {
                    let round = async {
                        let today = day_at(opus.sanctum.store().now().0);
                        if swept != Some(today) && opus.usage().sweep(today).await.is_ok() {
                            swept = Some(today);
                        }
                        for locus in opus.loci.all() {
                            let reads = reads.entry(locus.node().map(str::to_owned));
                            reads.or_insert_with(|| {
                                let usage = opus.usage();
                                Box::pin(async move {
                                    usage.poll(locus.node(), &locus.reporters()).await;
                                })
                            });
                        }
                        let read = poll_fn(|cx| {
                            reads.retain(|_, read| read.as_mut().poll(cx).is_pending());
                            Poll::<()>::Pending
                        });
                        drop(tokio::time::timeout(POLL_EVERY, read).await);
                    };
                    tokio::select! {
                        () = token.cancelled() => return Exit::Done,
                        () = round => {}
                    }
                }
            })
        })
    }
}

/// How much one kind of work took on one day.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Took {
    pub(crate) day: u64,
    pub(crate) kind: HolderKind,
    /// The name its person gave the program it is of, for as long as they
    /// have that program.
    pub(crate) program: Option<String>,
    pub(crate) amount: u64,
}

/// How much of one kind of work of one person took on one day.
struct Each(PersonId, Took);

/// How much a day took in all, and of how many people.
struct Together {
    day: u64,
    amount: u64,
    people: u64,
}

fn kind(row: &Row<'_>) -> Result<HolderKind, StoreError> {
    let name = row.text("kind")?;
    let kind = HolderKind::ALL.into_iter().find(|it| it.name() == name);
    kind.ok_or(CORRUPT)
}

/// A sum, or the most a wire's numbers go to.
fn amount(row: &Row<'_>) -> Result<u64, StoreError> {
    Ok(natural(row, "amount")?.min(MAX_SAFE_INTEGER))
}

impl Record for Took {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            day: natural(row, "day")?,
            kind: kind(row)?,
            program: match row.get("program")? {
                Value::Null => None,
                Value::Text(name) => Some(name.to_owned()),
                _ => return Err(CORRUPT),
            },
            amount: amount(row)?,
        })
    }
}

impl Record for Each {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let person = PersonId::parse(row.text("person_id")?).map_err(|_| CORRUPT)?;
        let took = Took {
            day: natural(row, "day")?,
            kind: kind(row)?,
            program: None,
            amount: amount(row)?,
        };
        Ok(Self(person, took))
    }
}

impl Record for Together {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            day: natural(row, "day")?,
            amount: amount(row)?,
            people: natural(row, "people")?,
        })
    }
}

/// What the work of the athanor of `rows` took on `days`, the last day first
/// and of a day the most first: whole days, as many as one answer has.
pub(crate) fn of_one(rows: &impl ScopedRead, days: Days) -> Result<Vec<Took>, StoreError> {
    let athanor = rows.scope().to_string();
    let of = [
        ("athanor_id", Value::Text(&athanor)),
        ("first", stored(days.first)),
        ("last", stored(days.last)),
        ("most", stored(MOST as u64 + 1)),
    ];
    let took = rows.many(USE_OF_ONE, of)?;
    Ok(whole_days(took, |took: &Took| took.day, MOST))
}

/// What the work of everyone but `me` took on each of `days` in all, where
/// that is of two of them or more.
pub(crate) fn of_others(
    home: &HomeRead<'_, '_, OpusTables>,
    me: ScopeId,
    days: Days,
) -> Result<Vec<(u64, u64)>, StoreError> {
    let me = me.to_string();
    let of = [
        ("athanor_id", Value::Text(&me)),
        ("first", stored(days.first)),
        ("last", stored(days.last)),
    ];
    let totals = home.many(USE_OF_OTHERS, of)?.into_iter();
    let told = |it: Together| Some((it.day, told_together(it.amount, it.people)?));
    Ok(totals.filter_map(told).collect())
}

/// What the work of everyone but `me` took on `days`, by whose it is and its
/// kind, in the order and as much as `of_one`: for an administrator of the
/// home alone, who is told no program's name. That is in rows of its
/// person's, which nobody enters for being an administrator.
pub(crate) fn of_each(
    home: &HomeRead<'_, '_, OpusTables>,
    me: ScopeId,
    days: Days,
) -> Result<Vec<(PersonId, Took)>, StoreError> {
    let me = me.to_string();
    let of = [
        ("athanor_id", Value::Text(&me)),
        ("first", stored(days.first)),
        ("last", stored(days.last)),
        ("most", stored(MOST as u64 + 1)),
    ];
    let took = whole_days(home.many(USE_OF_EACH, of)?, |Each(_, took)| took.day, MOST);
    Ok(took.into_iter().map(|Each(of, took)| (of, took)).collect())
}

#[cfg(test)]
pub(crate) mod tests;
