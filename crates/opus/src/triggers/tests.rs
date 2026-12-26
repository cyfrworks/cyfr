// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What becomes of a time that is due, whoever looks for it and whatever
//! happens meanwhile, and of what a right that changed had started.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::testkit::{Clock, by_hand, delivered, opening_in, read_by_hand};
use arca::{
    AthanorRead, Consumer, Delivery, LeaseKeeper, OutboxRecord, Reaction, RecordKind, Store,
};
use compendium::testkit::FakeBuilds;
use compendium::{Compendium, Shipped};
use prima::locus::worker::Root;
use prima::{AthanorId, Catalog, Operation, PersonId, Revision, ScopeId, Secret, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::testing::{AllowGate, NoQuota, Parts, Rights, athanor_of, people, person, resident};
use sanctum::{
    Admitted, Execution, ExecutionFences, Foundation, RawCall, STANDING_CHANGED, Sanctum,
    StandingChange, StandingChanged,
};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::*;
use crate::ops::{
    FeedSet, FeedSetAnswer, ScheduleDelete, ScheduleList, ScheduleListAnswer, ScheduleSet,
    ScheduleSetAnswer,
};
use crate::runs::{RunState, RunView};
use crate::tables::{ADD_FEED, ADD_SCHEDULE, ADD_WEBHOOK, RESULTS, SLUG};
use crate::testkit::Hosts;
use crate::{EgressPolicy, LocusEndpoint, RUN_ENDED, Received};

const MINUTE: u64 = 60_000;
const HTTP: &str = "r:local.http";

/// A run's fence as the Gate asks for it, as a home wires it.
struct RunFences;

impl ExecutionFences for RunFences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => crate::ports::Fences.holds(rows, run, attempt),
            Execution::Turn { .. } => Ok(false),
        }
    }
}

/// A folder of a home's own, gone with the test.
struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-triggers-{}-{nth}", std::process::id());
        Self(std::env::temp_dir().join(name))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A home whose first person holds the shipped entries, on a clock the test
/// holds. Nothing listens where its worker service should be, and nothing it
/// does by itself is started.
pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) opus: Opus,
    clock: Clock,
    rights: Rights,
    me: PersonId,
}

fn parts(clock: &Clock) -> Parts {
    let catalog = compendium::ops::declare(sanctum::ops::declare(Catalog::default()));
    let parts = Parts {
        clock: clock.clone(),
        catalog: crate::ops::declare(catalog),
        entries: Arc::new(compendium::ports::Facts),
        fences: Arc::new(RunFences),
        ..Parts::default()
    };
    parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN])
}

impl Home {
    async fn of(sanctum: Sanctum, clock: Clock, rights: Rights, fill: bool) -> Self {
        let (sanctum, me) = (Arc::new(sanctum), people().seated[0]);
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(sanctum.clone(), builds, quota, Vec::new());
        let compendium = Arc::new(compendium);
        if fill {
            let shipped = Shipped::all(&compendium::testkit::seed_folder()).unwrap();
            let filled = compendium::testkit::fill(&compendium, athanor_of(me), &shipped);
            filled.await.unwrap();
        }
        let endpoint = LocusEndpoint {
            worker: "http://127.0.0.1:1".to_owned(),
            service: "wrk_test".to_owned(),
            host_api: "http://127.0.0.1:1".to_owned(),
            root: Root::new(Secret::new([7; 32])),
            egress: EgressPolicy::default(),
            builds: None,
            backends: None,
        };
        let opus = Hosts::default().opus(sanctum.clone(), compendium, endpoint);
        Self {
            sanctum,
            opus,
            clock,
            rights,
            me,
        }
    }

    /// One in memory, whose person's rows a consumer may enter.
    pub(crate) async fn open() -> Self {
        let home = Self::unknown().await;
        resident(&home.sanctum, home.me).await;
        home
    }

    /// The same where Sanctum's own rows have nobody: a consumer finds its
    /// person let in no more.
    async fn unknown() -> Self {
        let clock = arca::testkit::clock();
        let gate = AllowGate::default();
        let rights = gate.rights.clone();
        Self::of(gate.sanctum(parts(&clock)), clock, rights, true).await
    }

    /// The home in `folder`, which decides by its own rows.
    async fn in_folder(folder: &Path, clock: &Clock) -> (Self, LeaseKeeper) {
        let parts = parts(clock);
        let opening = opening_in(folder, None, &parts.domains(), clock);
        let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
        let is_new = opening.standing == arca::FileStanding::Fresh;
        let sanctum = Foundation::new(opening.store, opening.cap).open(parts.ports());
        if is_new {
            resident(&sanctum, people().seated[0]).await;
        }
        let home = Self::of(sanctum, clock.clone(), Rights::default(), is_new).await;
        (home, opening.lease)
    }

    pub(crate) fn athanor(&self) -> AthanorId {
        athanor_of(self.me)
    }

    pub(crate) fn store(&self) -> &Store {
        self.sanctum.store()
    }

    /// The call of `O` its person makes, let through.
    async fn admits<O: Operation>(&self, args: serde_json::Value) -> Admitted<O> {
        let (me, args) = (person(self.me), to_raw_value(&args).unwrap());
        let gate = self.sanctum.gate();
        gate.admit(&me, RawCall::new(args.into())).await.unwrap()
    }

    /// Sets a schedule, and says which it is and when it is due next.
    async fn sets(&self, args: serde_json::Value) -> Result<(StandingId, Option<u64>), Refusal> {
        let call = self.admits::<ScheduleSet>(args).await;
        let ScheduleSetAnswer::Set { schedule, next } = self.opus.schedules().set(call).await?;
        Ok((schedule, next))
    }

    async fn feeds(&self, args: serde_json::Value) -> Result<StandingId, Refusal> {
        let call = self.admits::<FeedSet>(args).await;
        let FeedSetAnswer::Set { feed, .. } = self.opus.feeds().set(call).await?;
        Ok(feed)
    }

    /// `f` in a transaction that holds the rows of its person.
    pub(crate) async fn among<T: Send + 'static>(
        &self,
        f: impl FnOnce(&AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> T {
        let athanor = self.athanor();
        let done = self.store().write(Lane::Control, move |tx| {
            f(&tx.athanor(&arca::testkit::athanor(tx, athanor)))
        });
        done.await.unwrap()
    }

    /// What is due by now, as a driver that looks finds it.
    async fn due(&self) -> Vec<Waits> {
        let now = self.clock.now().0;
        let due = self.store().read(move |tx| {
            let all = [
                ("now", stored(now)),
                ("due_at", stored(0)),
                ("standing_id", Value::Text("")),
            ];
            tx.home::<OpusTables>().many::<Waits>(DUE, all)
        });
        due.await.unwrap()
    }

    /// When `id` is due next.
    async fn next(&self, id: StandingId) -> Option<u64> {
        let found = self.among(move |rows| {
            let id = id.to_string();
            let id = [("standing_id", Value::Text(&id))];
            Ok(HomeRows::one::<Waits>(rows, DUE_OF, id)?)
        });
        found.await.map(|waits| waits.due_at)
    }

    /// Claims what is due and gives none of it out.
    async fn claims(&self) -> Vec<RunId> {
        let mut begun = Vec::new();
        for waits in self.due().await {
            begun.extend(self.claim(waits).await.map(|begun| begun.id));
        }
        begun
    }

    async fn claim(&self, waits: Waits) -> Option<Begun> {
        let opus = self.opus.clone();
        let claimed = self
            .store()
            .write(Lane::Normal, move |tx| claim(&opus, tx, &waits));
        claimed.await.unwrap()
    }

    /// Its person's runs, the last first.
    async fn runs(&self) -> Vec<RunView> {
        let listed = rows::Listed {
            before: None,
            entry: None,
            open: false,
            most: 50,
        };
        self.among(move |of| Ok(rows::views(of, &listed)?)).await
    }

    async fn state(&self, run: RunId) -> RunState {
        let view = self.among(move |of| Ok(rows::view(of, run)?)).await;
        view.unwrap().state
    }

    /// Ends `run` as its runner does, with what its function returned.
    async fn returns(&self, run: RunId, returned: serde_json::Value) {
        let returned = json::read(returned.to_string().as_bytes()).unwrap();
        let end = RunEnd::Completed(returned);
        let ended = self.among(move |rows| settle(rows, run, &end, Ending::GONE));
        assert!(ended.await);
    }

    /// Hands `consumer` a record of its person's athanor that `C` hears.
    async fn hears<C: Consumer>(
        &self,
        consumer: C,
        kind: RecordKind,
        payload: serde_json::Value,
    ) -> Reaction {
        let scope = Some(ScopeId::Athanor(self.athanor()));
        let heard = self.store().write(Lane::Control, move |tx| {
            let record = OutboxRecord {
                kind,
                source_id: "a test".to_owned(),
                source_revision: Revision(1),
                payload,
            };
            consumer.react(tx, &delivered(tx, scope, record))
        });
        heard.await.unwrap()
    }

    /// Tells Opus that `standing` changed, or its person's own place.
    async fn changed(&self, standing: Option<StandingId>, change: StandingChange) {
        let changed = json!(StandingChanged {
            person: self.me,
            standing,
            change,
        });
        let consumer = crate::standing::Changes(self.opus.clone());
        let heard = self.hears(consumer, STANDING_CHANGED, changed).await;
        assert_eq!(heard, Reaction::Done);
    }

    /// Hands `consumer` every record it is owed.
    async fn delivers<C: Consumer>(&self, consumer: C) -> usize {
        let consumer = Arc::new(consumer);
        for many in 0.. {
            match self.store().deliver(&consumer).await.unwrap() {
                Delivery::Idle => return many,
                Delivery::Passed(_) => {}
                other => panic!("{other:?}"),
            }
        }
        unreachable!("nothing is owed without end")
    }

    /// Has a schedule, a webhook or a feed of its person's, which starts
    /// `starts`, by its rows alone: nobody signed for it, and a schedule and
    /// a feed are due at once.
    async fn places(&self, kind: StandingKind, starts: serde_json::Value) -> StandingId {
        let (sanctum, athanor) = (self.sanctum.clone(), self.athanor());
        let placed = self.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            let rows = tx.athanor(&grant);
            let id = sanctum
                .standings()
                .mint(tx, &grant, schedules::ceiling(kind))?;
            let (named, starts) = (id.to_string(), starts.to_string());
            let (when, bound) = (every_minute().to_string(), bound().to_string());
            let entry = if starts.contains(HTTP) {
                Value::Text(HTTP)
            } else {
                Value::Null
            };
            let named = ("standing_id", Value::Text(&named));
            let now = Some(rows.now().0);
            match kind {
                StandingKind::Schedule => {
                    let row = [
                        named,
                        ("title", Value::Text("Fetch")),
                        ("due", Value::Text(&when)),
                        ("starts", Value::Text(&starts)),
                        ("entry", entry),
                        ("call_key", Value::Null),
                    ];
                    ScopedTx::run(&rows, ADD_SCHEDULE, row)?;
                    due_at(&rows, id, Kind::Schedule, now)?;
                }
                StandingKind::Feed => {
                    let row = [
                        named,
                        ("name", Value::Text("many")),
                        ("binding", Value::Text(&bound)),
                        ("entry", Value::Text(HTTP)),
                        ("version", Value::Text("r:local.http:2.0.4")),
                        ("result", Value::Null),
                        ("revision", Value::Null),
                        ("result_at", Value::Null),
                    ];
                    ScopedTx::run(&rows, ADD_FEED, row)?;
                    due_at(&rows, id, Kind::Feed, now)?;
                }
                _ => {
                    let sent = r#"{"header":"x-signature","delivery":"x-id"}"#;
                    let row = [
                        named,
                        ("slug", Value::Text("a-slug")),
                        ("title", Value::Text("Pushes")),
                        ("sent", Value::Text(sent)),
                        ("starts", Value::Text(&starts)),
                        ("entry", entry),
                        ("call_key", Value::Null),
                    ];
                    ScopedTx::run(&rows, ADD_WEBHOOK, row)?;
                    reached_at(&rows, id, "a-slug")?;
                }
            }
            Ok::<_, Refusal>(id)
        });
        placed.await.unwrap()
    }

    /// A webhook of its person's that starts a reagent.
    pub(crate) async fn webhook(&self) -> StandingId {
        self.places(StandingKind::Webhook, fetching()).await
    }

    /// Sends `id` to it, signed.
    async fn sends(&self, id: &str) -> Result<Received, Refusal> {
        let headers = [("X-Signature", "ab".repeat(32)), ("X-Id", id.to_owned())];
        let headers = headers.map(|(name, value)| (name.to_owned(), value));
        let webhooks = self.opus.webhooks();
        webhooks
            .receive("a-slug", b"{}".to_vec(), headers.into())
            .await
    }

    /// Whether whoever sends to the webhook's address finds it.
    async fn is_reached(&self) -> bool {
        let found = self.store().read(|tx| {
            let slug = [("slug", Value::Text("a-slug"))];
            tx.home::<OpusTables>().one::<Named>(SLUG, slug)
        });
        found.await.unwrap().is_some()
    }
}

fn fetching() -> serde_json::Value {
    let input = json!({ "url": "https://example.com/" });
    json!({ "reagent": { "entry": HTTP, "function": "api#fetch", "input": input } })
}

fn noting() -> serde_json::Value {
    json!({ "thread": { "thread": ThreadId::mint(1, [1; 10]), "note": "Good morning" } })
}

fn fetches(when: serde_json::Value) -> serde_json::Value {
    json!({ "title": "Fetch", "when": when, "starts": fetching() })
}

fn every_minute() -> serde_json::Value {
    json!({ "cron": { "expression": "* * * * *", "zone": 0 } })
}

/// A feed of a number.
fn counts(name: &str, minutes: u64) -> serde_json::Value {
    json!({
        "name": name,
        "label": "How many",
        "entry": HTTP,
        "function": "api#fetch",
        "input": {},
        "shape": { "type": "object", "fields": { "n": { "type": "integer" } }, "required": ["n"] },
        "every_minutes": minutes,
    })
}

#[tokio::test]
async fn a_fire_is_claimed_once_by_two_that_look_at_the_same_time() {
    let home = Home::open().await;
    let (id, next) = home.sets(fetches(every_minute())).await.unwrap();
    let due = next.unwrap();
    assert_eq!(due % MINUTE, 0);
    assert!(home.due().await.is_empty());
    home.clock.advance_ms(due - home.clock.now().0);
    // Both found it due before either claimed it.
    let (one, other) = (home.due().await, home.due().await);
    assert_eq!((one.len(), &one), (1, &other));
    let (first, second) = tokio::join!(home.claim(one[0].clone()), home.claim(other[0].clone()));
    let run = first.unwrap().id;
    assert!(second.is_none());
    let runs = home.runs().await;
    assert_eq!(runs.len(), 1);
    assert_eq!((runs[0].id, runs[0].origin), (run, Origin::Schedule));
    assert_eq!(runs[0].standing, Some(id));
    assert_eq!(home.next(id).await, Some(due + MINUTE));
}

/// The home is ended after the fire committed and before its run was given
/// out. The next opening ends that run, says so, and fires that time no
/// more.
#[tokio::test]
async fn a_fire_whose_run_was_not_given_out_is_not_fired_again() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let id = home.places(StandingKind::Schedule, fetching()).await;
    let due = home.clock.now().0;
    let claimed = home.claims().await;
    let [run] = claimed[..] else {
        panic!("one was due: {claimed:?}");
    };
    assert_eq!(home.state(run).await, RunState::Admitted);
    drop(home);
    lease.release().await.unwrap();

    let (home, _lease) = Home::in_folder(&folder.0, &clock).await;
    let mut ended = home.store().signal(RUN_ENDED);
    ended.mark_unchanged();
    home.opus.settle().await.unwrap();
    let RunState::Ended(RunEnd::Failed(why)) = home.state(run).await else {
        panic!("it ended");
    };
    assert_eq!(why.reason.as_str(), "opening_gone");
    assert!(ended.has_changed().unwrap());
    // Whoever looks again finds nothing until the next minute.
    let next = home.opus.starts_due().await.unwrap();
    assert_eq!(home.next(id).await, Some(next));
    assert!(next > due && next <= due + MINUTE);
    assert_eq!(home.runs().await.len(), 1);
    clock.advance_ms(MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(home.runs().await.len(), 2);
}

#[tokio::test]
async fn what_was_missed_is_one_fire_and_a_clock_that_is_set_back_brings_none_again() {
    let home = Home::open().await;
    let (id, next) = home.sets(fetches(every_minute())).await.unwrap();
    // Three days with nobody there, or a clock that was set forward.
    let days = 3 * 24 * 60 * MINUTE;
    home.clock.advance_ms(days);
    assert_eq!(home.claims().await.len(), 1);
    assert!(home.claims().await.is_empty());
    let ahead = home.next(id).await.unwrap();
    assert!(ahead > next.unwrap() + days - 2 * MINUTE);

    // It is set right, and waits for no time that is three days away.
    home.clock.set_back_ms(days);
    let now = home.clock.now().0;
    assert_eq!(home.next(id).await, Some(ahead));
    home.opus.set_right().await.unwrap();
    assert_eq!(home.next(id).await, next);
    // What its one fire stood for comes again, and is fired no more: not
    // the time it was due at, and none of those it passed over.
    for minute in 1..=5 {
        home.clock.advance_ms(MINUTE);
        assert!(home.claims().await.is_empty(), "{minute}");
        assert_eq!(home.next(id).await, Some(next.unwrap() + minute * MINUTE));
    }
    home.clock.advance_ms(ahead - home.clock.now().0);
    assert!(home.clock.now().0 > now);
    assert!(home.claims().await.is_empty());
    // Past it there are new ones.
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(home.runs().await.len(), 2);

    // One that was found due before the clock was set back is not claimed.
    home.clock.advance_ms(MINUTE);
    let [found] = &home.due().await[..] else {
        panic!("it is due");
    };
    home.clock.set_back_ms(MINUTE);
    assert!(home.claim(found.clone()).await.is_none());
    assert_eq!(home.next(id).await, Some(found.due_at));
}

/// A time that was set once is due once, whatever its clock does after.
#[tokio::test]
async fn a_single_time_is_fired_once_and_is_over() {
    let home = Home::open().await;
    let at = home.clock.now().0 + MINUTE;
    let once = json!({ "at": at });
    let (id, next) = home.sets(fetches(once.clone())).await.unwrap();
    assert_eq!(next, Some(at));
    home.clock.advance_ms(10 * MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(home.next(id).await, None);
    home.clock.set_back_ms(10 * MINUTE);
    home.opus.set_right().await.unwrap();
    home.clock.advance_ms(MINUTE);
    assert!(home.claims().await.is_empty());

    // It may be called something else, and set for no time that has passed.
    home.clock.advance_ms(MINUTE);
    let with = |when: serde_json::Value| {
        let mut args = fetches(when);
        args["schedule"] = json!(id);
        args["title"] = json!("Fetched");
        args
    };
    assert_eq!(home.sets(with(once)).await, Ok((id, None)));
    let passed = home.sets(with(json!({ "at": at - MINUTE }))).await;
    assert_eq!(passed.unwrap_err().reason.as_str(), "schedule_never");
}

/// A standing that does not act fires nothing: whoever finds that out takes
/// it off the list, and it is due again once it is given back, at no time
/// that passed meanwhile.
#[tokio::test]
async fn one_that_does_not_act_is_due_nothing_until_it_is_given_back() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    let suspends = |back: bool| {
        let (sanctum, athanor) = (home.sanctum.clone(), home.athanor());
        home.store().write(Lane::Control, move |tx| {
            let (grant, standings) = (arca::testkit::athanor(tx, athanor), sanctum.standings());
            if back {
                standings.reenable(tx, &grant, id, None)
            } else {
                standings.suspend(tx, &grant, id)
            }
        })
    };
    suspends(false).await.unwrap();
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.due().await.len(), 1);
    assert!(home.claims().await.is_empty());
    assert_eq!(home.next(id).await, None);
    assert!(home.runs().await.is_empty());

    home.clock.advance_ms(10 * MINUTE);
    suspends(true).await.unwrap();
    home.changed(Some(id), StandingChange::Reenabled).await;
    let next = home.next(id).await.unwrap();
    assert!(next > home.clock.now().0);
    assert!(home.claims().await.is_empty());
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.claims().await.len(), 1);
}

#[tokio::test]
async fn what_a_standing_started_ends_with_it_and_nothing_else_does() {
    let home = Home::open().await;
    let (one, _) = home.sets(fetches(every_minute())).await.unwrap();
    let (other, _) = home.sets(fetches(every_minute())).await.unwrap();
    let webhook = home.webhook().await;
    home.clock.advance_ms(MINUTE);
    let claimed = home.claims().await;
    let runs = home.runs().await;
    let of = |id| runs.iter().find(|run| run.standing == Some(id)).unwrap().id;
    assert_eq!(claimed.len(), 2);
    let stopped = RunState::Ended(RunEnd::Stopped);

    home.changed(Some(one), StandingChange::Suspended).await;
    assert_eq!(home.state(of(one)).await, stopped);
    assert_eq!(home.state(of(other)).await, RunState::Admitted);
    assert_eq!(home.next(one).await, None);
    assert!(home.next(other).await.is_some() && home.is_reached().await);

    home.changed(Some(webhook), StandingChange::Suspended).await;
    assert!(!home.is_reached().await);
    home.changed(Some(webhook), StandingChange::Reenabled).await;
    assert!(home.is_reached().await);

    // One that was ended for good is kept no more, and comes back for
    // nothing.
    home.changed(Some(one), StandingChange::Revoked).await;
    home.changed(Some(webhook), StandingChange::Revoked).await;
    assert!(!home.is_reached().await);
    let left = home.admits::<ScheduleList>(json!({})).await;
    let ScheduleListAnswer::Triggers { triggers, .. } =
        home.opus.schedules().list(left).await.unwrap();
    assert_eq!(
        triggers.iter().map(|it| it.trigger).collect::<Vec<_>>(),
        [other]
    );
    home.changed(Some(one), StandingChange::Reenabled).await;
    assert_eq!(home.next(one).await, None);
}

/// Nobody's rows are entered of a person who is let in no more. Their runs
/// end all the same, their worker service is told, and their own rows say so
/// once they are let in again.
#[tokio::test]
async fn everything_of_a_person_who_is_let_in_no_more_ends() {
    let home = Home::unknown().await;
    let (schedule, _) = home.sets(fetches(every_minute())).await.unwrap();
    let feed = home.feeds(counts("many", 5)).await.unwrap();
    home.webhook().await;
    home.clock.advance_ms(MINUTE);
    let runs = home.claims().await;
    assert_eq!(runs.len(), 2);
    home.rights.deny(home.me);
    let mut ended = home.store().signal(RUN_ENDED);
    ended.mark_unchanged();

    // The record of one standing alone stops nothing here: their own place
    // is gone, and its record does.
    home.changed(Some(schedule), StandingChange::Suspended)
        .await;
    assert_eq!(home.next(schedule).await, None);
    assert_eq!(home.state(runs[0]).await, RunState::Admitted);
    home.changed(None, StandingChange::Suspended).await;
    assert!(ended.has_changed().unwrap());
    assert_eq!(home.next(feed).await, None);
    assert!(!home.is_reached().await);
    for run in &runs {
        assert_eq!(home.state(*run).await, RunState::Ended(RunEnd::Stopped));
    }
    let unwritten = || home.among(|rows| Ok(rows::unwritten(rows)?.len()));
    let owed = || home.among(|rows| Ok(rows::owed(rows)?.len()));
    assert_eq!((unwritten().await, owed().await), (2, 2));

    resident(&home.sanctum, home.me).await;
    home.changed(None, StandingChange::Reenabled).await;
    assert_eq!(unwritten().await, 0);
    for run in &runs {
        assert_eq!(home.state(*run).await, RunState::Ended(RunEnd::Stopped));
    }
    // Nothing of theirs starts again by itself.
    assert_eq!(home.next(schedule).await, None);
}

#[tokio::test]
async fn whatever_starts_an_entry_is_paused_as_that_is_removed() {
    let home = Home::open().await;
    let (fetching, _) = home.sets(fetches(every_minute())).await.unwrap();
    let mut at_one = fetches(every_minute());
    at_one["starts"]["reagent"]["entry"] = json!("r:local.http:2.0.4");
    let (at_one, _) = home.sets(at_one).await.unwrap();
    let feed = home.feeds(counts("many", 5)).await.unwrap();
    let webhook = home.webhook().await;
    let note = json!({ "title": "Say it", "when": every_minute(), "starts": noting() });
    let (noting, _) = home.sets(note).await.unwrap();
    let removals = || crate::entry::Removals(home.opus.clone());

    // The record of one that was removed and is there again changes nothing.
    let removed = json!(compendium::EntryRemoved {
        entry: EntryRef::parse(HTTP).unwrap(),
        manifests: Vec::new(),
    });
    let heard = home.hears(removals(), compendium::ENTRY_REMOVED, removed);
    assert_eq!(heard.await, Reaction::Done);
    assert!(home.next(fetching).await.is_some());

    let call = home.admits::<compendium::ops::EntryRemove>(json!({ "entry": HTTP }));
    let entries = home.opus.compendium.entries();
    entries.remove(call.await).await.unwrap();
    // Found due before anybody heard, it starts nothing and is paused.
    home.clock.advance_ms(MINUTE);
    let due = home.due().await;
    let early = due.iter().find(|waits| waits.standing == fetching).unwrap();
    assert!(home.claim(early.clone()).await.is_none());
    assert_eq!(home.next(fetching).await, None);

    assert_eq!(home.delivers(removals()).await, 1);
    for paused in [fetching, at_one, feed] {
        assert_eq!(home.next(paused).await, None);
    }
    assert!(!home.is_reached().await);
    assert!(home.next(noting).await.is_some());
    let acts = |id| {
        let opus = home.opus.clone();
        home.store().write(Lane::Control, move |tx| {
            Ok::<_, Refusal>(acting(&opus, tx, id)?.is_some())
        })
    };
    for paused in [fetching, at_one, feed, webhook] {
        assert!(!acts(paused).await.unwrap());
    }
    assert!(acts(noting).await.unwrap());
    assert!(home.runs().await.is_empty());
}

/// What the feeds of a person kept: each one's name and result, in order.
async fn kept(home: &Home) -> Vec<(u64, String)> {
    struct Row(u64, String);
    impl Record for Row {
        fn read(row: &arca::Row<'_>) -> Read<Self> {
            let revision = number(row, "revision")?.ok_or(CORRUPT)?;
            Ok(Self(revision, row.text("result")?.to_owned()))
        }
    }
    let kept = home.among(|rows| {
        let all = [
            ("after", stored(0)),
            ("name", Value::Null),
            ("most", stored(50)),
        ];
        let kept: Vec<Row> = ScopedRead::many(rows, RESULTS, all)?;
        Ok(kept.into_iter().map(|row| (row.0, row.1)).collect())
    });
    kept.await
}

#[tokio::test]
async fn a_feed_keeps_the_last_result_that_holds_to_its_shape() {
    let home = Home::open().await;
    let feed = home.feeds(counts("many", 5)).await.unwrap();
    // It runs at once, and one at a time: whoever reads it waits for no
    // part of an hour.
    let [first] = home.claims().await[..] else {
        panic!("it is due as it is set");
    };
    home.clock.advance_ms(5 * MINUTE);
    assert!(home.claims().await.is_empty());
    let results = || crate::feeds::Results(home.opus.clone());
    home.returns(first, json!({ "n": 1 })).await;
    home.delivers(results()).await;
    assert_eq!(kept(&home).await, [(1, r#"{"value":{"n":1}}"#.to_owned())]);

    // What is of another shape is not kept, and the run stands as it ended.
    home.clock.advance_ms(5 * MINUTE);
    let [second] = home.claims().await[..] else {
        panic!("it is due again");
    };
    home.returns(second, json!({ "n": "two" })).await;
    home.delivers(results()).await;
    assert_eq!(kept(&home).await, [(1, r#"{"value":{"n":1}}"#.to_owned())]);
    let returned = json::read(br#"{"n":"two"}"#).unwrap();
    let ended = RunState::Ended(RunEnd::Completed(returned));
    assert_eq!(home.state(second).await, ended);

    // Set the same again, nothing changes.
    let due = home.next(feed).await;
    assert_eq!(home.feeds(counts("many", 5)).await, Ok(feed));
    assert_eq!((home.next(feed).await, kept(&home).await.len()), (due, 1));

    // Set otherwise, it is the same feed with nothing of the one before: the
    // run it had is stopped, and one that ended is not taken for its own.
    home.clock.advance_ms(5 * MINUTE);
    let [third] = home.claims().await[..] else {
        panic!("it is due again");
    };
    home.returns(third, json!({ "n": 3 })).await;
    assert_eq!(home.feeds(counts("many", 10)).await, Ok(feed));
    home.delivers(results()).await;
    assert_eq!(kept(&home).await, []);
    let [fourth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    assert_eq!(home.feeds(counts("many", 15)).await, Ok(feed));
    assert_eq!(home.state(fourth).await, RunState::Ended(RunEnd::Stopped));

    // A place is given once, though what had it is gone.
    let [fifth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.returns(fifth, json!({ "n": 5 })).await;
    home.delivers(results()).await;
    assert_eq!(kept(&home).await[0].0, 2);
    let call = home
        .admits::<ScheduleDelete>(json!({ "trigger": feed }))
        .await;
    home.opus.schedules().delete(call).await.unwrap();
    let again = home.feeds(counts("many", 5)).await.unwrap();
    assert_ne!(again, feed);
    let [sixth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.returns(sixth, json!({ "n": 6 })).await;
    home.delivers(results()).await;
    assert_eq!(kept(&home).await, [(3, r#"{"value":{"n":6}}"#.to_owned())]);
}

/// A note is told by a record that names whose it is and where it goes, and
/// says nothing its person wrote: whoever consumes it reads that.
#[tokio::test]
async fn a_notes_record_says_where_it_goes_and_never_what_it_says() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let schedule = home.places(StandingKind::Schedule, noting()).await;
    let webhook = home.places(StandingKind::Webhook, noting()).await;
    assert!(home.claims().await.is_empty());
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    assert_eq!(home.sends("d-1").await, Ok(Received::Already));
    let (opus, thread) = (home.opus.clone(), ThreadId::mint(1, [1; 10]));
    let read = home.among(move |rows| {
        let schedule = opus.schedules().note(rows, schedule)?;
        let webhook = opus.webhooks().note(rows, webhook)?;
        let another = opus.schedules().note(rows, StandingId::mint(1, [1; 10]))?;
        Ok([schedule, webhook, another])
    });
    let [one, other, none] = read.await;
    let said = Note {
        note: "Good morning".to_owned(),
        thread,
    };
    assert!(one.as_ref() == Some(&said) && other == one && none.is_none());
    drop(home);
    lease.release().await.unwrap();

    let sql = "SELECT kind, source_id, scope_id, payload FROM outbox
        WHERE kind LIKE 'opus.%' ORDER BY seq";
    let owed: Vec<Vec<String>> = read_by_hand(&folder.0, sql)
        .into_iter()
        .map(|row| row.into_iter().map(|(_, value)| value).collect())
        .collect();
    let (now, scope) = (clock.now().0, athanor_of(people().seated[0]).to_string());
    let of_it = prima::digest::Digest::of(b"d-1").hex();
    let expected = [
        [
            "opus.schedule.fired".to_owned(),
            format!("{schedule}/{now}"),
            scope.clone(),
            json!({ "schedule": schedule, "due_at": now, "thread": thread }).to_string(),
        ],
        [
            "opus.webhook.received".to_owned(),
            format!("{webhook}/{of_it}"),
            scope,
            json!({ "webhook": webhook, "thread": thread }).to_string(),
        ],
    ];
    assert_eq!(owed, expected);
}

/// Everything a person's triggers left, in a home in a file: each table has
/// something of them, and nothing once their athanor is erased.
#[tokio::test]
async fn nothing_is_left_of_what_started_by_itself_once_its_athanor_is_erased() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    for kind in [
        StandingKind::Schedule,
        StandingKind::Webhook,
        StandingKind::Feed,
    ] {
        home.places(kind, fetching()).await;
    }
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    let runs = home.claims().await;
    assert_eq!(runs.len(), 2);
    for run in runs {
        home.returns(run, json!({ "n": 1 })).await;
    }
    home.delivers(crate::feeds::Results(home.opus.clone()))
        .await;
    drop(home);
    lease.release().await.unwrap();

    let left = || -> Vec<(&str, u64)> {
        let tables = [
            "opus_schedules",
            "opus_fires",
            "opus_due",
            "opus_webhooks",
            "opus_slugs",
            "opus_deliveries",
            "opus_feeds",
            "opus_feed_results",
            "opus_runs",
            "opus_live",
        ];
        let count = |table| {
            let rows = read_by_hand(&folder.0, &format!("SELECT count(*) AS n FROM {table}"));
            (table, rows[0][0].1.parse().unwrap())
        };
        tables.into_iter().map(count).collect()
    };
    assert!(left().iter().all(|(_, rows)| *rows > 0), "{:?}", left());

    by_hand(&folder.0, "UPDATE sanctum_athanors SET state = 'purging'");
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let purge = || crate::purge::Purge(home.sanctum.clone());
    let gone = || home.hears(purge(), sanctum::ATHANOR_PURGING, json!({}));
    while gone().await == Reaction::More {}
    drop(home);
    lease.release().await.unwrap();
    assert!(left().iter().all(|(_, rows)| *rows == 0), "{:?}", left());
}

/// The binding of `counts`, as its row has it.
fn bound() -> serde_json::Value {
    let args = counts("many", 5);
    json!({
        "name": args["name"],
        "label": args["label"],
        "reference": args["entry"],
        "function": args["function"],
        "args": args["input"],
        "interval_minutes": args["every_minutes"],
        "result_shape": args["shape"],
        "actions": [],
    })
}
