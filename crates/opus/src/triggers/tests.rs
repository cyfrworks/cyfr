// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What becomes of a time that is due, whoever looks for it and whatever
//! happens meanwhile, and of what a right that changed had started.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

use arca::testkit::{Clock, by_hand, delivered, opening_in, read_by_hand};
use arca::{
    AthanorRead, Consumer, Delivery, LeaseKeeper, OutboxRecord, Reaction, RecordKind, Store,
};
use compendium::testkit::FakeBuilds;
use compendium::{Compendium, Shipped};
use prima::{
    AthanorId, Catalog, Operation, PersonId, Revision, ScopeId, ScopeSet, SharedThreadId, ThreadId,
};
use sanctum::authority::StandingKind;
use sanctum::testing::{
    AllowGate, NoQuota, Outside, Parts, Rights, athanor_of, people, person, resident,
};
use sanctum::{
    Admitted, Execution, ExecutionFences, Foundation, RawCall, STANDING_CHANGED, Sanctum,
    StandingChange, StandingChanged,
};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::*;
use crate::ops::{
    FeedDelete, FeedPause, FeedResume, FeedSet, FeedSetAnswer, ScheduleDelete, ScheduleList,
    ScheduleListAnswer, SchedulePause, ScheduleResume, ScheduleResumeAnswer, ScheduleSet,
    ScheduleSetAnswer, WebhookCreate,
};
use crate::rows;
use crate::runs::{RunState, RunView};
use crate::tables::{ADD_FEED, ADD_SCHEDULE, ADD_WEBHOOK, RESULTS, SET_SCHEDULE, SLUG};
use crate::testkit::Hosts;
use crate::testkit::locus::runtime::Runtime;
use crate::testkit::locus::worker::{SERVICE, root};
use crate::{LocusEndpoint, RUN_ENDED, Received};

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

/// A folder of a home's own, which goes with the test however it ends.
pub(crate) struct Folder(pub(crate) PathBuf);

impl Folder {
    pub(crate) fn new() -> Self {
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
#[derive(Clone)]
pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) opus: Opus,
    pub(crate) clock: Clock,
    rights: Rights,
    me: PersonId,
}

/// The shipped entries, read and checked once for every home.
pub(crate) fn shipped() -> &'static [Shipped] {
    static SHIPPED: OnceLock<Vec<Shipped>> = OnceLock::new();
    SHIPPED.get_or_init(|| Shipped::all(&compendium::testkit::seed_folder()).unwrap())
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
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let compendium = Arc::new(compendium);
        if fill {
            let filled = compendium::testkit::fill(&compendium, athanor_of(me), shipped());
            filled.await.unwrap();
        }
        let endpoint = LocusEndpoint {
            dial: Arc::new(Runtime::nowhere()),
            service: SERVICE.to_owned(),
            root: root(),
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
    pub(crate) async fn in_folder(folder: &Path, clock: &Clock) -> (Self, LeaseKeeper) {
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

    /// The same home as another of its people has it.
    pub(crate) async fn beside(&self) -> Self {
        let me = people().seated[1];
        resident(&self.sanctum, me).await;
        let home = self.clone();
        Self { me, ..home }
    }

    pub(crate) fn athanor(&self) -> AthanorId {
        athanor_of(self.me)
    }

    pub(crate) fn store(&self) -> &Store {
        self.sanctum.store()
    }

    /// The call of `O` its person makes, let through.
    pub(crate) async fn admits<O: Operation>(&self, args: serde_json::Value) -> Admitted<O> {
        let (me, args) = (person(self.me), to_raw_value(&args).unwrap());
        let gate = self.sanctum.gate();
        gate.admit(&me, RawCall::new(args.into())).await.unwrap()
    }

    /// Sets a schedule, one there is as its person has just looked at it, and
    /// says which it is and when it is due next.
    pub(crate) async fn sets(
        &self,
        mut args: serde_json::Value,
    ) -> Result<(StandingId, Option<u64>), Refusal> {
        if let Some(id) = args.get("schedule") {
            let id = StandingId::parse(id.as_str().unwrap()).unwrap();
            let there = self.among(move |rows| Ok(schedules::find(rows, id)?)).await;
            args["seen"] = json!(there.unwrap().revision);
            args["seen_paused"] = json!(!self.acts(id).await);
        }
        let call = self.admits::<ScheduleSet>(args).await;
        match self.opus.schedules().set(call).await? {
            ScheduleSetAnswer::Set { schedule, next, .. } => Ok((schedule, next)),
            ScheduleSetAnswer::Asked { card } => panic!("{card} is asked"),
        }
    }

    /// Sets the feed of a name, one there is as its person has just looked at
    /// it.
    async fn feeds(&self, mut args: serde_json::Value) -> Result<StandingId, Refusal> {
        let name = args["name"].as_str().unwrap().to_owned();
        if let Some(seen) = self.feed(&name).await {
            let id = self
                .among({
                    let name = name.clone();
                    move |rows| Ok(feeds::named(rows, &name)?.unwrap().id)
                })
                .await;
            args["seen"] = json!(seen);
            args["seen_paused"] = json!(!self.acts(id).await);
        }
        let call = self.admits::<FeedSet>(args).await;
        match self.opus.feeds().set(call).await? {
            FeedSetAnswer::Set { feed, .. } => Ok(feed),
            FeedSetAnswer::Asked { card } => panic!("{card} is asked"),
        }
    }

    /// Pauses the schedule or the feed `id`, as its person does who has just
    /// looked at it.
    async fn pauses(&self, id: StandingId) {
        match self.looks_at(id).await {
            (None, seen) => {
                let args = json!({ "schedule": id, "seen": seen });
                let call = self.admits::<SchedulePause>(args).await;
                self.opus.schedules().pause(call).await.map(drop)
            }
            (Some(name), seen) => {
                let args = json!({ "name": name, "seen": seen });
                let call = self.admits::<FeedPause>(args).await;
                self.opus.feeds().pause(call).await.map(drop)
            }
        }
        .unwrap();
    }

    /// Has it go on, and says when a schedule next starts something.
    async fn resumes(&self, id: StandingId) -> Option<u64> {
        match self.looks_at(id).await {
            (None, seen) => {
                let args = json!({ "schedule": id, "seen": seen });
                let call = self.admits::<ScheduleResume>(args).await;
                match self.opus.schedules().resume(call).await.unwrap() {
                    ScheduleResumeAnswer::Resumed { next, .. } => next,
                    ScheduleResumeAnswer::Asked { card } => panic!("{card} is asked"),
                }
            }
            (Some(name), seen) => {
                let args = json!({ "name": name, "seen": seen });
                let call = self.admits::<FeedResume>(args).await;
                self.opus.feeds().resume(call).await.unwrap();
                None
            }
        }
    }

    /// The name of a feed, none of a schedule, and at which revision it is.
    async fn looks_at(&self, id: StandingId) -> (Option<String>, u64) {
        let there = self.among(move |rows| {
            let feed = feeds::find(rows, id)?.map(|it| (Some(it.binding.name), it.revision));
            let schedule = schedules::find(rows, id)?.map(|it| (None, it.revision));
            Ok(feed.or(schedule))
        });
        there.await.unwrap()
    }

    /// At which revision the feed `name` is, if there is one.
    async fn feed(&self, name: &str) -> Option<u64> {
        let name = name.to_owned();
        let there = self.among(move |rows| Ok(feeds::named(rows, &name)?)).await;
        there.map(|feed| feed.revision)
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

    /// Claims what is due now, each once.
    async fn claims_once(&self) -> Vec<RunId> {
        let mut begun = Vec::new();
        for waits in self.due().await {
            begun.extend(self.claim(waits).await.map(|begun| begun.id));
        }
        begun
    }

    /// Claims what is due, until nothing is, and gives none of it out.
    pub(crate) async fn claims(&self) -> Vec<RunId> {
        let mut begun = Vec::new();
        loop {
            let due = self.due().await;
            if due.is_empty() {
                return begun;
            }
            for waits in due {
                begun.extend(self.claim(waits).await.map(|begun| begun.id));
            }
        }
    }

    async fn claim(&self, waits: Waits) -> Option<Begun> {
        let opus = self.opus.clone();
        let claimed = self
            .store()
            .write(Lane::Normal, move |tx| claim(&opus, tx, &waits));
        claimed.await.unwrap()
    }

    /// Whether `id` acts for its person.
    async fn acts(&self, id: StandingId) -> bool {
        let sanctum = self.sanctum.clone();
        let acting = self
            .store()
            .read(move |tx| sanctum.standings().acting(tx, id));
        acting.await.unwrap().is_some()
    }

    /// Its person's runs, the last first.
    async fn runs(&self) -> Vec<RunView> {
        let listed = rows::Listed {
            before: None,
            named: None,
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
        self.ends(run, RunEnd::Completed(returned)).await;
    }

    pub(crate) async fn ends(&self, run: RunId, end: RunEnd) {
        let ended = self.among(move |rows| settle(rows, run, &end, Ending::GONE));
        assert!(ended.await);
    }

    /// Ends the schedule `id`, as its person does.
    pub(crate) async fn deletes(&self, id: StandingId) {
        let call = self
            .admits::<ScheduleDelete>(json!({ "schedule": id }))
            .await;
        self.opus.schedules().delete(call).await.unwrap();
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

    /// Has `id` paused, given back or ended, and tells nobody yet.
    async fn turns(&self, id: StandingId, change: StandingChange) {
        let (sanctum, athanor) = (self.sanctum.clone(), self.athanor());
        let turned = self.store().write(Lane::Control, move |tx| {
            let (grant, standings) = (arca::testkit::athanor(tx, athanor), sanctum.standings());
            match change {
                StandingChange::Suspended => standings.suspend(tx, &grant, id),
                StandingChange::Reenabled => standings.reenable(tx, &grant, id, None),
                StandingChange::Revoked => standings.revoke(tx, &grant, id),
            }
        });
        turned.await.unwrap();
    }

    /// Tells Opus of every right that changed.
    async fn hears_all(&self) -> usize {
        let changes = crate::standing::Changes(self.opus.clone());
        self.delivers(changes).await
    }

    /// The same one at a time, with whatever is due looked for before the first
    /// and after each. What that began.
    async fn hears_as_it_claims(&self) -> Vec<RunId> {
        let changes = Arc::new(crate::standing::Changes(self.opus.clone()));
        let mut begun = self.claims().await;
        while self.store().deliver(&changes).await.unwrap() != Delivery::Idle {
            begun.extend(self.claims().await);
        }
        begun
    }

    /// Tells Opus that `standing` changed, or its person's own place, and of
    /// nothing else.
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

    pub(crate) async fn places(&self, kind: StandingKind, starts: serde_json::Value) -> StandingId {
        places(&self.sanctum, self.athanor(), kind, starts).await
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

/// Has a schedule, a webhook or a feed of whoever's `athanor` it is, which
/// starts `starts`, by its rows alone: nobody signed for it, and a schedule
/// and a feed are due at once.
pub(crate) async fn places(
    sanctum: &Arc<Sanctum>,
    athanor: AthanorId,
    kind: StandingKind,
    starts: serde_json::Value,
) -> StandingId {
    places_from(sanctum, athanor, kind, (starts, ScopeSet::new())).await
}

/// The same, a schedule and a feed as a turn sets one that had read what
/// `drew_on` names.
async fn places_from(
    sanctum: &Arc<Sanctum>,
    athanor: AthanorId,
    kind: StandingKind,
    (starts, drew_on): (serde_json::Value, ScopeSet),
) -> StandingId {
    let of = sanctum.clone();
    let placed = sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let rows = tx.athanor(&grant);
        let id = of.standings().mint(tx, &grant, kind)?;
        let (named, starts) = (id.to_string(), starts.to_string());
        let (when, bound) = (every_minute().to_string(), bound().to_string());
        let sources = rows::write_scopes(&drew_on)?;
        let sources = ("source_scopes", Value::Text(&sources));
        let entry = if starts.contains(HTTP) {
            Value::Text(HTTP)
        } else {
            Value::Null
        };
        let named = ("standing_id", Value::Text(&named));
        let now = Some(rows.now().0);
        let by = (id, of.standings().acting(tx, id)?.unwrap());
        match kind {
            StandingKind::Schedule => {
                let row = [
                    named,
                    ("title", Value::Text("Fetch")),
                    ("due", Value::Text(&when)),
                    ("starts", Value::Text(&starts)),
                    ("entry", entry),
                    ("call_key", Value::Null),
                    ("last_at", Value::Null),
                    ("last_run", Value::Null),
                    ("run_count", stored(0)),
                    ("error_count", stored(0)),
                    ("revision", stored(1)),
                    sources,
                ];
                ScopedTx::run(&rows, ADD_SCHEDULE, row)?;
                due_at(&rows, by, Kind::Schedule, now)?;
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
                    ("last_at", Value::Null),
                    ("last_run", Value::Null),
                    sources,
                ];
                ScopedTx::run(&rows, ADD_FEED, row)?;
                due_at(&rows, by, Kind::Feed, now)?;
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

pub(crate) fn fetching() -> serde_json::Value {
    let input = json!({ "url": "https://example.com/" });
    json!({ "reagent": { "entry": HTTP, "function": "api#fetch", "input": input } })
}

pub(crate) fn noting() -> serde_json::Value {
    json!({ "thread": { "thread": ThreadId::mint(1, [1; 10]), "note": "Good morning" } })
}

fn fetches(when: serde_json::Value) -> serde_json::Value {
    json!({ "title": "Fetch", "when": when, "starts": fetching() })
}

pub(crate) fn every_minute() -> serde_json::Value {
    json!({ "cron": { "expression": "* * * * *", "zone": 0 } })
}

/// A feed of a number.
pub(crate) fn counts(name: &str, minutes: u64) -> serde_json::Value {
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

/// A schedule fires each time it is due, though what it started last still
/// goes on: none waits for another, and none is passed over for it.
#[tokio::test]
async fn a_schedule_fires_though_its_last_run_still_goes_on() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    assert_eq!(minutes(&home, 2).await, 2);
    let runs = home.runs().await;
    let of_it = |run: &RunView| run.standing == Some(id) && run.origin == Origin::Schedule;
    assert!(runs.len() == 2 && runs.iter().all(of_it));
    let open = home.among(move |rows| Ok(rows::open(rows, id)?.len()));
    assert_eq!(open.await, 2);
}

/// How many of the next `minutes` each start a run.
async fn minutes(home: &Home, minutes: u64) -> usize {
    let mut started = 0;
    for _ in 0..minutes {
        home.clock.advance_ms(MINUTE);
        started += home.claims().await.len();
    }
    started
}

/// What nobody was there for is one fire. A clock that was only ahead for a
/// while took nothing with it: once it is right, every time that no run was
/// started for has its own, and those that were fired have none again.
#[tokio::test]
async fn a_clock_that_was_ahead_for_a_while_costs_no_time_and_brings_none_again() {
    let home = Home::open().await;
    let (id, next) = home.sets(fetches(every_minute())).await.unwrap();
    let year = 365 * 24 * 60 * MINUTE;
    let before = home.clock.now().0;
    home.clock.advance_ms(year);
    assert_eq!(home.claims().await.len(), 1);
    assert!(home.claims().await.is_empty());
    assert_eq!(minutes(&home, 3).await, 3);

    home.clock.set_back_ms(year + 3 * MINUTE);
    assert_eq!(home.clock.now().0, before);
    home.opus.set_right().await.unwrap();
    // The first of them was fired as the clock went ahead.
    assert_eq!(home.next(id).await, Some(next.unwrap() + MINUTE));
    assert_eq!(minutes(&home, 120).await, 119);

    // A year on it comes to the three it fired then.
    home.clock.advance_ms(year - 121 * MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(minutes(&home, 5).await, 2);
}

/// However long ago a time was fired, and however many since, a clock that
/// is set back to before it does not fire it again.
#[tokio::test]
async fn a_time_that_was_fired_is_never_fired_again() {
    let home = Home::open().await;
    let (_, next) = home.sets(fetches(every_minute())).await.unwrap();
    let month = 30 * 24 * 60 * MINUTE;
    assert_eq!(minutes(&home, 10).await, 10);
    home.clock.advance_ms(month);
    assert_eq!(minutes(&home, 10).await, 10);
    home.clock.set_back_ms(month + 20 * MINUTE);
    assert!(home.clock.now().0 < next.unwrap());
    home.opus.set_right().await.unwrap();
    // The eleventh was missed, and fired a month later.
    assert_eq!(minutes(&home, 11).await, 0);
    assert_eq!(minutes(&home, 5).await, 5);
}

/// A clock that was behind for a while: what was due meanwhile was missed,
/// and is one fire.
#[tokio::test]
async fn what_was_due_while_the_clock_was_behind_is_one_fire() {
    let home = Home::open().await;
    home.sets(fetches(every_minute())).await.unwrap();
    assert_eq!(minutes(&home, 60).await, 60);
    let hour = 60 * MINUTE;
    home.clock.set_back_ms(hour / 2);
    home.opus.set_right().await.unwrap();
    assert_eq!(minutes(&home, 5).await, 0);
    home.clock.advance_ms(hour / 2);
    // It comes past what was fired to the first that was not.
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(minutes(&home, 5).await, 5);
}

/// One whose rule was changed keeps to what it fired under the rule before,
/// and to nothing else of that.
#[tokio::test]
async fn a_schedule_that_was_changed_knows_which_times_it_fired() {
    let home = Home::open().await;
    let hourly = json!({ "cron": { "expression": "0 * * * *", "zone": 0 } });
    let (id, first) = home.sets(fetches(hourly)).await.unwrap();
    home.clock.advance_ms(first.unwrap() - home.clock.now().0);
    assert_eq!(home.claims().await.len(), 1);
    home.clock.advance_ms(60 * MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    let half = json!({ "cron": { "expression": "*/30 * * * *", "zone": 0 } });
    let mut changed = fetches(half);
    changed["schedule"] = json!(id);
    home.clock.set_back_ms(60 * MINUTE + 1);
    let (_, next) = home.sets(changed).await.unwrap();
    assert_eq!(next, Some(first.unwrap() + 30 * MINUTE));
    // The half hour between the two is its own, and the hour is not.
    assert_eq!(minutes(&home, 61).await, 1);
    assert_eq!(minutes(&home, 30).await, 1);
}

/// However many times under another rule stand between now and the first that
/// was not fired, none of them is fired again, and the first that was not is.
#[tokio::test]
async fn a_long_unbroken_order_under_another_rule_is_passed_whole() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    let long = LOOKS as u64 + 10;
    assert_eq!(minutes(&home, long).await, LOOKS + 10);
    home.clock.set_back_ms(long * MINUTE);
    // The same minutes by a clock elsewhere: another rule, of which each is
    // looked at.
    let mut changed = fetches(json!({ "cron": { "expression": "* * * * *", "zone": 60 } }));
    changed["schedule"] = json!(id);
    home.sets(changed).await.unwrap();
    home.clock.advance_ms(long * MINUTE);
    assert!(home.claims().await.is_empty());
    home.clock.set_back_ms(long * MINUTE);
    home.opus.set_right().await.unwrap();
    // Come past all of them at once, what was missed since is one fire.
    home.clock.advance_ms((long + 5) * MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    assert_eq!(minutes(&home, 3).await, 3);
}

/// One that was found due before the clock was set back is not claimed.
#[tokio::test]
async fn what_is_not_due_any_more_is_not_claimed() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    home.clock.advance_ms(MINUTE);
    let [found] = &home.due().await[..] else {
        panic!("it is due");
    };
    home.clock.set_back_ms(MINUTE);
    assert!(home.claim(found.clone()).await.is_none());
    assert_eq!(home.next(id).await, Some(found.due_at));
}

/// Whatever the clock does, no time is fired twice, and once it goes on as
/// it should every time that was not fired has its fire.
#[tokio::test]
async fn whatever_the_clock_does_each_time_is_fired_once_at_most() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    let mut fired = std::collections::BTreeSet::new();
    let look = async || {
        let mut met = Vec::new();
        for waits in home.due().await {
            if home.claim(waits.clone()).await.is_some() {
                met.push(waits.due_at);
            }
        }
        met
    };
    // A minute at a time now and then, and hours or days to and fro.
    let day: i64 = 24 * 60;
    for minutes in [
        1,
        1,
        40 * day,
        1,
        1,
        -39 * day,
        1,
        1,
        1,
        9 * day,
        1,
        -10 * day,
        1,
        1,
        60,
        1,
        -90,
        1,
        1,
        30,
        1,
        8 * day,
        1,
        1,
        -8 * day,
        1,
        1,
        1,
    ] {
        match u64::try_from(minutes) {
            Ok(minutes) => home.clock.advance_ms(minutes * MINUTE),
            Err(_) => home.clock.set_back_ms(minutes.unsigned_abs() * MINUTE),
        }
        home.opus.set_right().await.unwrap();
        for due in look().await {
            assert!(fired.insert(due), "{due} came again");
        }
    }
    // From here on it goes as it should.
    for _ in 0..200 {
        home.clock.advance_ms(MINUTE);
        let now = home.clock.now().0;
        let due = now - now % MINUTE;
        let expected: &[u64] = if fired.insert(due) { &[due] } else { &[] };
        assert_eq!(look().await, expected);
        assert!(home.next(id).await.is_some_and(|next| next > now));
    }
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

/// A single time that is over is still one of its person's schedules, which
/// they see and may delete: it keeps its place among what they may have.
#[tokio::test]
async fn a_single_time_that_is_over_keeps_its_place() {
    let home = Home::open().await;
    let once = json!({ "at": home.clock.now().0 + MINUTE });
    home.sets(fetches(once)).await.unwrap();
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.claims().await.len(), 1);
    for _ in 2..MOST {
        home.places(StandingKind::Schedule, noting()).await;
    }
    home.sets(fetches(every_minute())).await.unwrap();
    let full = home.sets(fetches(every_minute())).await;
    assert_eq!(full.unwrap_err().reason.as_str(), "trigger_limit");
}

/// A standing that does not act fires nothing: whoever finds that out takes
/// it off the list, and it is due again once it is given back, at no time
/// that passed meanwhile.
#[tokio::test]
async fn one_that_does_not_act_is_due_nothing_until_it_is_given_back() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    home.turns(id, StandingChange::Suspended).await;
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.due().await.len(), 1);
    assert!(home.claims().await.is_empty());
    assert_eq!(home.next(id).await, None);
    assert!(home.runs().await.is_empty());

    home.clock.advance_ms(10 * MINUTE);
    home.turns(id, StandingChange::Reenabled).await;
    assert_eq!(home.hears_all().await, 2);
    let next = home.next(id).await.unwrap();
    assert!(next > home.clock.now().0);
    assert!(home.claims().await.is_empty());
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.claims().await.len(), 1);
}

/// Opus hears late that a right was gone, and it was given back by then. What
/// had begun by it before is stopped. What began since goes on, and so does
/// the schedule, which is due when its person's own word has it due.
#[tokio::test]
async fn a_loss_that_is_heard_of_late_stops_nothing_that_began_since() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    home.clock.advance_ms(MINUTE);
    let [before] = home.claims().await[..] else {
        panic!("it is due");
    };
    home.pauses(id).await;
    home.resumes(id).await;
    home.clock.advance_ms(MINUTE);
    let [since] = home.claims().await[..] else {
        panic!("it goes on");
    };
    let next = home.next(id).await;
    assert!(next.is_some());

    assert_eq!(home.hears_all().await, 2);
    assert_eq!(home.state(before).await, RunState::Ended(RunEnd::Stopped));
    assert_eq!(home.state(since).await, RunState::Admitted);
    assert_eq!(home.next(id).await, next);
    // What it has since is stopped as it is paused again.
    home.turns(id, StandingChange::Suspended).await;
    assert_eq!(home.hears_all().await, 1);
    assert_eq!(home.state(since).await, RunState::Ended(RunEnd::Stopped));
    assert_eq!(home.next(id).await, None);
}

/// The same of a person's own place in the home, which each of their
/// standings follows by a record of its own.
#[tokio::test]
async fn a_person_who_is_let_in_again_keeps_what_they_began_since() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    home.clock.advance_ms(MINUTE);
    let [before] = home.claims().await[..] else {
        panic!("it is due");
    };
    let me = home.me;
    sanctum::testing::deny(&home.sanctum, me).await;
    sanctum::testing::readmit(&home.sanctum, me).await;
    home.clock.advance_ms(MINUTE);
    let [since] = home.claims().await[..] else {
        panic!("it goes on");
    };
    let next = home.next(id).await;
    assert!(next.is_some() && home.hears_all().await > 0);
    assert_eq!(home.state(before).await, RunState::Ended(RunEnd::Stopped));
    assert_eq!(home.state(since).await, RunState::Admitted);
    assert_eq!(home.next(id).await, next);
}

/// A single time that comes after its schedule was given back is fired, though
/// it has passed by when Opus hears of that. One that passed before is not.
#[tokio::test]
async fn a_single_time_is_not_lost_as_it_is_heard_of_late() {
    let home = Home::open().await;
    let at = home.clock.now().0 + 10 * MINUTE;
    // Its person resumes one, which has it due, and gives the other back as
    // whoever signs after a restore does.
    let set = fetches(json!({ "at": at }));
    let (resumed, _) = home.sets(set.clone()).await.unwrap();
    let (by_standing, _) = home.sets(set).await.unwrap();
    for id in [resumed, by_standing] {
        home.pauses(id).await;
    }
    assert_eq!(home.resumes(resumed).await, Some(at));
    home.turns(by_standing, StandingChange::Reenabled).await;
    home.clock.advance_ms(11 * MINUTE);
    home.hears_all().await;
    for id in [resumed, by_standing] {
        assert_eq!(home.next(id).await, Some(at));
    }
    assert_eq!(home.claims().await.len(), 2);
    for id in [resumed, by_standing] {
        home.turns(id, StandingChange::Suspended).await;
        home.turns(id, StandingChange::Reenabled).await;
    }
    home.hears_all().await;
    assert!(home.claims().await.is_empty());

    let late = fetches(json!({ "at": home.clock.now().0 + MINUTE }));
    let (late, _) = home.sets(late).await.unwrap();
    home.pauses(late).await;
    home.clock.advance_ms(2 * MINUTE);
    home.turns(late, StandingChange::Reenabled).await;
    home.hears_all().await;
    assert_eq!(home.next(late).await, None);
}

/// A single time that passed while its schedule was paused is not fired, whether
/// its person resumes it, who is told to give it another time first, or its
/// standing is given back by another way, whether or not it was still due
/// from before, and however late and between which looks for what is due Opus
/// hears of each.
#[tokio::test]
async fn a_single_time_that_passed_in_a_pause_is_never_fired() {
    use StandingChange::{Reenabled, Suspended};
    for is_resumed in [true, false] {
        for given_back_before in [true, false] {
            let home = Home::open().await;
            let set = fetches(json!({ "at": home.clock.now().0 + 10 * MINUTE }));
            let (id, _) = home.sets(set).await.unwrap();
            let turns = async |to: StandingChange| {
                if is_resumed && to == Reenabled {
                    home.resumes(id).await;
                } else {
                    home.turns(id, to).await;
                }
            };
            if given_back_before {
                turns(Suspended).await;
                home.clock.advance_ms(MINUTE);
                turns(Reenabled).await;
            }
            home.clock.advance_ms(MINUTE);
            turns(Suspended).await;
            home.clock.advance_ms(20 * MINUTE);
            let case = (is_resumed, given_back_before);
            if is_resumed {
                let (_, seen) = home.looks_at(id).await;
                let args = json!({ "schedule": id, "seen": seen });
                let call = home.admits::<ScheduleResume>(args).await;
                let refused = home.opus.schedules().resume(call).await;
                assert_eq!(refused.unwrap_err().reason.as_str(), "schedule_over");
            } else {
                turns(Reenabled).await;
            }
            assert_eq!(home.acts(id).await, !is_resumed, "{case:?}");
            assert_eq!(home.hears_as_it_claims().await, [], "{case:?}");
            assert_eq!(home.next(id).await, None, "{case:?}");
        }
    }
}

/// One that is still to come when its schedule is given back is fired, once:
/// whoever gives it back, by resuming it or otherwise, and whether or not
/// anybody heard that it was paused.
#[tokio::test]
async fn a_single_time_that_is_still_to_come_after_a_pause_is_fired() {
    for (is_resumed, heard) in [(true, true), (true, false), (false, true), (false, false)] {
        let home = Home::open().await;
        let at = home.clock.now().0 + 10 * MINUTE;
        let (id, _) = home.sets(fetches(json!({ "at": at }))).await.unwrap();
        home.turns(id, StandingChange::Suspended).await;
        if heard {
            home.hears_all().await;
        }
        home.clock.advance_ms(MINUTE);
        if is_resumed {
            assert_eq!(home.resumes(id).await, Some(at));
        } else {
            home.turns(id, StandingChange::Reenabled).await;
        }
        let case = (is_resumed, heard);
        assert!(home.acts(id).await, "{case:?}");
        assert_eq!(home.hears_as_it_claims().await, [], "{case:?}");
        assert_eq!(home.next(id).await, Some(at), "{case:?}");
        home.clock.advance_ms(9 * MINUTE);
        assert_eq!(home.claims().await.len(), 1, "{case:?}");
        assert!(home.claims().await.is_empty(), "{case:?}");
    }
}

/// Its person pauses it before Opus hears that it was given back, with nothing
/// else changed: it is paused, and stays so once that is heard of.
#[tokio::test]
async fn a_pause_before_a_return_is_heard_of_is_a_pause() {
    let home = Home::open().await;
    let set = fetches(json!({ "at": home.clock.now().0 + 10 * MINUTE }));
    let (id, _) = home.sets(set).await.unwrap();
    home.turns(id, StandingChange::Suspended).await;
    home.hears_all().await;
    assert_eq!(home.next(id).await, None);
    home.turns(id, StandingChange::Reenabled).await;
    home.pauses(id).await;
    assert!(!home.acts(id).await);
    home.hears_all().await;
    assert_eq!(home.next(id).await, None);
    home.clock.advance_ms(11 * MINUTE);
    assert!(home.claims().await.is_empty());
}

/// A feed that is resumed goes on, though nobody heard yet that it was paused.
/// Set as it is already, it stays as it is.
#[tokio::test]
async fn a_feed_that_is_resumed_goes_on_after_a_pause_nobody_heard_of() {
    let home = Home::open().await;
    let id = home.feeds(counts("many", 5)).await.unwrap();
    let [run] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.ends(run, RunEnd::Stopped).await;
    home.turns(id, StandingChange::Suspended).await;
    home.clock.advance_ms(MINUTE);
    assert_eq!(home.feeds(counts("many", 5)).await, Ok(id));
    assert!(!home.acts(id).await);
    home.resumes(id).await;
    assert!(home.acts(id).await);
    assert_eq!(home.hears_as_it_claims().await.len(), 1);
    assert!(home.next(id).await > Some(home.clock.now().0));
}

/// What is due with no word of the right it is due by is not claimed. It is
/// armed first, by its standing as that is once all of it was heard of: at the
/// time it had, and not where that was paused in between.
#[tokio::test]
async fn what_is_due_by_no_right_that_is_known_is_armed_before_it_is_claimed() {
    for (is_lost, set_back) in [(false, false), (false, true), (true, false), (true, true)] {
        let home = Home::open().await;
        let at = home.clock.now().0 + 2 * MINUTE;
        let (id, _) = home.sets(fetches(json!({ "at": at }))).await.unwrap();
        let forgets = home.among(move |rows| {
            let id = id.to_string();
            Ok(ScopedTx::run(rows, DROP_ARMED, [("standing_id", Value::Text(&id))]).map(drop)?)
        });
        forgets.await;
        home.clock.advance_ms(3 * MINUTE);
        if is_lost {
            home.turns(id, StandingChange::Suspended).await;
            home.turns(id, StandingChange::Reenabled).await;
        }
        let case = (is_lost, set_back);
        assert!(home.claims_once().await.is_empty(), "{case:?}");
        assert_eq!(home.next(id).await, Some(at), "{case:?}");
        if set_back {
            home.clock.set_back_ms(2 * MINUTE);
        }
        assert_eq!(home.opus.set_right().await, Ok(!is_lost), "{case:?}");
        assert_eq!(home.next(id).await, Some(at), "{case:?}");
        if set_back {
            home.clock.advance_ms(2 * MINUTE);
        }
        assert_eq!(
            home.claims_once().await.len(),
            usize::from(!is_lost),
            "{case:?}"
        );
        home.hears_all().await;
        assert_eq!(home.next(id).await, None, "{case:?}");
        assert_eq!(home.opus.set_right().await, Ok(true), "{case:?}");
        assert!(home.claims().await.is_empty(), "{case:?}");
    }
}

/// A home that is updated goes on with what it had: what repeats, a feed, and
/// a single time, also one that came while it was closed. What was paused stays
/// so, and a time that passed in a pause is not made up for, though nobody had
/// heard of that pause by then.
#[tokio::test]
async fn what_an_older_home_had_due_goes_on_when_it_is_updated() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let now = clock.now().0;
    let repeats = home.places(StandingKind::Schedule, fetching()).await;
    let feed = home.places(StandingKind::Feed, fetching()).await;
    let mut once = Vec::new();
    for at in [5, 60, 60, 5].map(|n| now + n * MINUTE) {
        let id = home.places(StandingKind::Schedule, fetching()).await;
        let sanctum = home.sanctum.clone();
        let athanor = home.athanor();
        let set = home.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            let (named, starts) = (id.to_string(), fetching().to_string());
            let when = json!({ "at": at }).to_string();
            let row = [
                ("title", Value::Text("Once")),
                ("due", Value::Text(&when)),
                ("starts", Value::Text(&starts)),
                ("entry", Value::Text(HTTP)),
                ("source_scopes", Value::Text("[]")),
                ("standing_id", Value::Text(&named)),
            ];
            ScopedTx::run(&rows, SET_SCHEDULE, row)?;
            let by = sanctum.standings().acting(tx, id)?.unwrap();
            Ok::<_, Refusal>(due_at(&rows, (id, by), Kind::Schedule, Some(at))?)
        });
        set.await.unwrap();
        once.push(id);
    }
    let [closed, ahead, paused, returned] = once[..] else {
        unreachable!("there are four")
    };
    home.turns(paused, StandingChange::Suspended).await;
    home.hears_all().await;
    home.turns(returned, StandingChange::Suspended).await;
    clock.advance_ms(10 * MINUTE);
    home.turns(returned, StandingChange::Reenabled).await;
    drop(home);
    lease.release().await.unwrap();
    by_hand(&folder.0, crate::testkit::BEFORE_RIGHTS);

    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    // Something of one's right is still unheard, and that one waits for it.
    assert_eq!(home.opus.set_right().await, Ok(false));
    home.claims_once().await;
    let of = async |home: &Home| -> BTreeSet<StandingId> {
        let runs = home.runs().await.into_iter();
        runs.filter_map(|run| run.standing).collect()
    };
    assert_eq!(of(&home).await, BTreeSet::from([repeats, feed, closed]));
    home.hears_all().await;
    assert_eq!(home.opus.set_right().await, Ok(true));
    assert!(home.claims().await.is_empty());
    assert_eq!(home.next(ahead).await, Some(now + 60 * MINUTE));
    assert!(home.next(repeats).await.is_some() && home.next(feed).await.is_some());
    for over in [closed, paused, returned] {
        assert_eq!(home.next(over).await, None);
    }
    clock.advance_ms(51 * MINUTE);
    home.claims().await;
    assert!(of(&home).await.contains(&ahead));
    drop(home);
    lease.release().await.unwrap();
}

/// Whoever says again what a schedule is so already changes nothing of when it
/// starts, whether or not its return was heard of by then.
#[tokio::test]
async fn what_is_said_again_before_a_return_is_heard_of_loses_no_time() {
    for heard_first in [true, false] {
        let home = Home::open().await;
        let at = home.clock.now().0 + 10 * MINUTE;
        let mut set = fetches(json!({ "at": at }));
        let (id, _) = home.sets(set.clone()).await.unwrap();
        home.turns(id, StandingChange::Suspended).await;
        home.hears_all().await;
        home.turns(id, StandingChange::Reenabled).await;
        home.clock.advance_ms(11 * MINUTE);
        if heard_first {
            home.hears_all().await;
        }
        set["schedule"] = json!(id);
        assert_eq!(home.sets(set).await, Ok((id, Some(at))), "{heard_first}");
        home.hears_all().await;
        assert_eq!(home.claims().await.len(), 1, "{heard_first}");
        assert_eq!(home.next(id).await, None, "{heard_first}");
    }
}

/// A time that has come and that nobody has started yet is not lost as
/// something else of its schedule is changed, before its return was heard of or
/// after: it starts, once, what it is set to by then.
#[tokio::test]
async fn a_time_that_has_come_is_kept_as_its_schedule_is_called_something_else() {
    let other = json!({ "url": "https://other.example/" });
    for is_once in [true, false] {
        for part in ["title", "input"] {
            let home = Home::open().await;
            let at = home.clock.now().0 + 10 * MINUTE;
            let when = match is_once {
                true => json!({ "at": at }),
                false => every_minute(),
            };
            let mut set = fetches(when);
            let (id, _) = home.sets(set.clone()).await.unwrap();
            home.pauses(id).await;
            let due = home.resumes(id).await;
            home.clock.advance_ms(20 * MINUTE);
            set["schedule"] = json!(id);
            match part {
                "title" => set["title"] = json!("Evenings"),
                _ => set["starts"]["reagent"]["input"] = other.clone(),
            }
            let case = (is_once, part);
            assert_eq!(home.sets(set.clone()).await, Ok((id, due)), "{case:?}");
            home.hears_all().await;
            assert_eq!(home.next(id).await, due, "{case:?}");
            let [run] = home.claims().await[..] else {
                panic!("{case:?}: it is due once");
            };
            let given = home.among(move |of| Ok(rows::input(of, run)?)).await;
            let given = given.unwrap();
            assert_eq!(given.contains("other.example"), part == "input", "{case:?}");
            // Another time is what it is due at from then on.
            let now = home.clock.now().0;
            set["when"] = json!({ "at": now + 3 * MINUTE });
            assert_eq!(home.sets(set).await, Ok((id, Some(now + 3 * MINUTE))));
        }
    }
}

/// One that was given back and fired before Opus hears of that is fired once.
#[tokio::test]
async fn a_single_time_that_fired_before_its_return_was_heard_of_is_fired_once() {
    let home = Home::open().await;
    let set = fetches(json!({ "at": home.clock.now().0 + 10 * MINUTE }));
    let (id, _) = home.sets(set).await.unwrap();
    home.pauses(id).await;
    home.resumes(id).await;
    home.clock.advance_ms(11 * MINUTE);
    let [run] = home.claims().await[..] else {
        panic!("it is due");
    };
    assert!(home.hears_all().await > 0);
    assert_eq!(home.next(id).await, None);
    assert!(home.claims().await.is_empty());
    assert_eq!(home.state(run).await, RunState::Admitted);
}

/// What a turn's person is asked before one is paused or goes on is the same
/// question for as long as nothing of it changed, though the home has deleted
/// what it told of that right by then, and another after every turn of it. So a
/// yes to one pause is to no other.
#[tokio::test]
async fn a_question_outlives_the_records_of_the_right_it_is_of() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, mut lease) = Home::in_folder(&folder.0, &clock).await;
    let schedule = home.places(StandingKind::Schedule, fetching()).await;
    let feed = home.places(StandingKind::Feed, fetching()).await;
    // Both questions of each, as they would be asked now.
    let asks = async || {
        let opus = home.opus.clone();
        let athanor = home.athanor();
        let asked = home.store().write(Lane::Control, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            let (rows, own) = (tx.athanor(&grant), tx.read_athanor(&grant));
            let (schedule, feed) = (
                schedules::find(&rows, schedule)?.unwrap(),
                feeds::find(&rows, feed)?.unwrap(),
            );
            let all = [
                schedule.pausing(&opus, tx, &own)?,
                schedule.resuming(&opus, tx, &own)?,
                feed.pausing(&opus, tx)?,
                feed.resuming(&opus, tx)?,
            ];
            Ok::<_, Refusal>(all.map(|about| about.digest))
        });
        asked.await.unwrap()
    };
    let told = async || {
        let told = home.store().write(Lane::Control, move |tx| {
            let told = [schedule, feed].map(|id| tx.last_told::<Changes>(&id.to_string()));
            Ok::<_, Refusal>(told.map(|told| told.unwrap().is_some()))
        });
        told.await.unwrap()
    };
    // The week after which nobody is owed what was told, and whoever keeps the
    // lease has the writer look.
    let mut a_week_goes_by = async || {
        home.hears_all().await;
        home.delivers(crate::standing::Endings(home.opus.clone()))
            .await;
        clock.advance_ms(arca::RECORDS_KEPT.as_millis() as u64 + MINUTE);
        while told().await != [false, false] {
            clock.pass_ms(5_000);
            lease.renew().await.unwrap();
        }
    };
    let mut before: Vec<[Digest; 4]> = Vec::new();
    for _ in 0..2 {
        for id in [schedule, feed] {
            home.turns(id, StandingChange::Suspended).await;
        }
        let paused = asks().await;
        assert_eq!(told().await, [true, true]);
        a_week_goes_by().await;
        assert_eq!(asks().await, paused, "the same pause");
        for id in [schedule, feed] {
            home.turns(id, StandingChange::Reenabled).await;
        }
        let resumed = asks().await;
        a_week_goes_by().await;
        assert_eq!(asks().await, resumed, "the same return");
        for now in [paused, resumed] {
            for was in &before {
                for (now, was) in now.iter().zip(was) {
                    assert_ne!(now, was, "another pause or return");
                }
            }
            before.push(now);
        }
    }
}

/// Lost, given back, lost again and given back before anybody hears: what
/// began in between ends, and what began since the last goes on.
#[tokio::test]
async fn what_began_between_two_losses_ends_and_what_began_since_goes_on() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    let mut runs = Vec::new();
    for _ in 0..2 {
        home.clock.advance_ms(MINUTE);
        runs.extend(home.claims().await);
        home.pauses(id).await;
        home.resumes(id).await;
    }
    home.clock.advance_ms(MINUTE);
    runs.extend(home.claims().await);
    home.hears_all().await;
    let mut stand = Vec::new();
    for run in runs {
        stand.push(home.state(run).await);
    }
    let stopped = RunState::Ended(RunEnd::Stopped);
    assert_eq!(stand, [stopped.clone(), stopped, RunState::Admitted]);
    assert!(home.next(id).await.is_some());
}

/// How many notes wait in the home in `folder`.
fn waiting(folder: &Folder) -> String {
    let rows = read_by_hand(&folder.0, "SELECT count(*) AS n FROM opus_notes");
    rows[0][0].1.clone()
}

/// What was said by a right that was gone since is said by nobody, and is not
/// kept: of a schedule that is paused, and of everything of a person who is
/// let in no more, once they are again.
#[tokio::test]
async fn what_was_said_before_a_right_was_gone_is_not_kept() {
    for of_a_person in [true, false] {
        let (folder, clock) = (Folder::new(), arca::testkit::clock());
        let (home, lease) = Home::in_folder(&folder.0, &clock).await;
        let id = home.places(StandingKind::Schedule, noting()).await;
        let hook = home.places(StandingKind::Webhook, noting()).await;
        home.claims().await;
        assert_eq!(home.sends("d-1").await, Ok(Received::New));
        assert_eq!(waiting(&folder), "2");
        if of_a_person {
            sanctum::testing::suspend_all(&home.sanctum, home.me, "person_denied").await;
            sanctum::testing::deny(&home.sanctum, home.me).await;
            home.hears_all().await;
            assert_eq!(waiting(&folder), "2");
            sanctum::testing::readmit(&home.sanctum, home.me).await;
            home.turns(hook, StandingChange::Reenabled).await;
            home.hears_all().await;
            home.changed(None, StandingChange::Reenabled).await;
            assert_eq!(waiting(&folder), "0");
        } else {
            home.turns(id, StandingChange::Suspended).await;
            home.turns(id, StandingChange::Reenabled).await;
        }
        // One that is said since is kept, whenever that is heard of.
        clock.advance_ms(MINUTE);
        assert_eq!(home.sends("d-2").await, Ok(Received::New));
        home.hears_all().await;
        assert_eq!(waiting(&folder), if of_a_person { "1" } else { "2" });
        drop(home);
        lease.release().await.unwrap();
    }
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

    home.turns(one, StandingChange::Suspended).await;
    home.hears_all().await;
    assert_eq!(home.state(of(one)).await, stopped);
    assert_eq!(home.state(of(other)).await, RunState::Admitted);
    assert_eq!(home.next(one).await, None);
    assert!(home.next(other).await.is_some() && home.is_reached().await);

    home.turns(webhook, StandingChange::Suspended).await;
    home.hears_all().await;
    assert!(!home.is_reached().await);
    home.turns(webhook, StandingChange::Reenabled).await;
    home.hears_all().await;
    assert!(home.is_reached().await);

    // One that was ended for good is kept no more, and comes back for
    // nothing.
    for ended in [one, webhook] {
        home.turns(ended, StandingChange::Revoked).await;
        home.hears_all().await;
        home.delivers(crate::standing::Endings(home.opus.clone()))
            .await;
    }
    assert!(!home.is_reached().await);
    let left = home.admits::<ScheduleList>(json!({})).await;
    let ScheduleListAnswer::Schedules { schedules, .. } =
        home.opus.schedules().list(left).await.unwrap();
    assert_eq!(
        schedules.iter().map(|it| it.schedule).collect::<Vec<_>>(),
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
    let unwritten = || home.among(|rows| Ok(rows::unwritten(rows, 9)?.len()));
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
    });
    let heard = home.hears(removals(), compendium::ENTRY_REMOVED, removed);
    assert_eq!(heard.await, Reaction::Done);
    assert!(home.next(fetching).await.is_some());

    let call = home.admits::<compendium::ops::EntryRemove>(json!({ "entry": HTTP }));
    let entries = home.opus.compendium.entries();
    let removed = entries.remove(call.await).await.unwrap();
    assert!(matches!(removed, compendium::Acted::Done(_)));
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

/// What starts an entry that was switched off is paused as what starts one
/// that was removed is, and is given back by its person alone.
#[tokio::test]
async fn whatever_starts_an_entry_is_paused_as_that_is_switched_off() {
    let home = Home::open().await;
    let (fetching, _) = home.sets(fetches(every_minute())).await.unwrap();
    let mut at_one = fetches(every_minute());
    at_one["starts"]["reagent"]["entry"] = json!("r:local.http:2.0.4");
    let (at_one, _) = home.sets(at_one).await.unwrap();
    let feed = home.feeds(counts("many", 5)).await.unwrap();
    home.webhook().await;
    let note = json!({ "title": "Say it", "when": every_minute(), "starts": noting() });
    let (noting, _) = home.sets(note).await.unwrap();
    let entries = home.opus.compendium.entries();
    let switches_off = async || {
        let args = json!({ "entry": HTTP });
        let call = home.admits::<compendium::ops::EntryDeactivate>(args);
        let off = entries.deactivate(call.await).await.unwrap();
        assert!(matches!(off, compendium::Acted::Done(_)));
    };
    let activates = async || {
        let args = json!({ "entry": "r:local.http:2.0.4" });
        let call = home.admits::<compendium::ops::EntryActivate>(args);
        let on = entries.activate(call.await).await.unwrap();
        assert!(matches!(on, compendium::Acted::Done(_)));
    };
    let hears = || home.delivers(crate::entry::Removals(home.opus.clone()));

    // One that is used again before anybody heard starts what it did.
    switches_off().await;
    activates().await;
    assert_eq!(hears().await, 1);
    assert!(home.next(fetching).await.is_some());
    assert!(home.is_reached().await);

    switches_off().await;
    assert_eq!(hears().await, 1);
    for paused in [fetching, at_one, feed] {
        assert_eq!(home.next(paused).await, None);
    }
    assert!(!home.is_reached().await);
    assert!(home.next(noting).await.is_some());
    home.clock.advance_ms(MINUTE);
    let due = home.due().await;
    assert!(due.iter().all(|waits| waits.standing == noting));
    // Used again, it starts nothing by itself.
    activates().await;
    assert_eq!(hears().await, 0);
    assert_eq!(home.next(fetching).await, None);
    assert!(home.runs().await.is_empty());
}

/// Nothing starts of an entry that was switched off, whichever version what
/// starts it names, though nobody has heard of it yet: not what is due, not
/// what is sent, and not what its person gives back meanwhile.
#[tokio::test]
async fn nothing_that_was_switched_off_starts_before_anybody_heard_of_it() {
    for given_back in [false, true] {
        let home = Home::open().await;
        let pinned = |input: serde_json::Value| {
            let mut args = input;
            args["starts"]["reagent"]["entry"] = json!("r:local.http:2.0.4");
            args
        };
        let (at_one, _) = home.sets(pinned(fetches(every_minute()))).await.unwrap();
        let (at_any, _) = home.sets(fetches(every_minute())).await.unwrap();
        let feed = home.feeds(counts("many", 5)).await.unwrap();
        let webhook = home.webhook().await;
        let args = json!({ "entry": HTTP });
        let call = home.admits::<compendium::ops::EntryDeactivate>(args);
        let entries = home.opus.compendium.entries();
        let off = entries.deactivate(call.await).await.unwrap();
        assert!(matches!(off, compendium::Acted::Done(_)));

        let all = [at_one, at_any, feed, webhook];
        if given_back {
            for id in all {
                home.changed(Some(id), StandingChange::Reenabled).await;
            }
            home.changed(None, StandingChange::Reenabled).await;
            assert!(home.due().await.is_empty());
        } else {
            home.clock.advance_ms(MINUTE);
            assert_eq!(home.due().await.len(), 3);
            let refused = home.sends("d-1").await.unwrap_err();
            assert_eq!(refused.class, Class::Unauthenticated);
            assert!(home.claims().await.is_empty());
        }
        assert!(!home.is_reached().await);
        for id in [at_one, at_any, feed] {
            assert_eq!(home.next(id).await, None, "{given_back}");
        }
        assert!(home.runs().await.is_empty());
        let acts = |id| {
            let opus = home.opus.clone();
            home.store().write(Lane::Control, move |tx| {
                Ok::<_, Refusal>(acting(&opus, tx, id)?.is_some())
            })
        };
        for paused in all {
            assert!(!acts(paused).await.unwrap(), "{given_back}");
        }
    }
}

#[tokio::test]
async fn a_trigger_distinguishes_an_inactive_reagent_from_a_missing_one() {
    let home = Home::open().await;
    let entries = home.opus.compendium.entries();
    let call = home.admits::<compendium::ops::EntryDeactivate>(json!({ "entry": HTTP }));
    assert!(matches!(
        entries.deactivate(call.await).await.unwrap(),
        compendium::Acted::Done(_)
    ));

    for (entry, reason) in [
        (HTTP, "entry_not_active"),
        ("r:local.http:2.0.4", "entry_not_active"),
        ("r:local.http:999.0.0", "entry_not_found"),
        ("r:local.gone", "entry_not_found"),
        ("r:local.gone:1.0.0", "entry_not_found"),
    ] {
        let mut schedule = fetches(every_minute());
        schedule["starts"]["reagent"]["entry"] = json!(entry);
        let webhook = json!({
            "title": "Fetch",
            "sent": { "header": "X-Signature", "delivery": "X-Id" },
            "signed_with": prima::EntryId::mint(1, [1; 10]),
            "starts": schedule["starts"],
        });
        let mut feed = counts("many", 5);
        feed["entry"] = json!(entry);
        let create = home.admits::<WebhookCreate>(webhook).await;
        for (trigger, refusal) in [
            ("schedule", home.sets(schedule).await.unwrap_err()),
            (
                "webhook",
                home.opus.webhooks().create(create).await.unwrap_err(),
            ),
            ("feed", home.feeds(feed).await.unwrap_err()),
        ] {
            assert_eq!(refusal.class, Class::NotFound, "{trigger}: {entry}");
            assert_eq!(refusal.reason.as_str(), reason, "{trigger}: {entry}");
        }
    }
}

/// Everything of `who`'s waits, as while their account cannot be read.
fn paused(folder: &Folder, who: PersonId, waits: bool) {
    let waits = if waits { 2 } else { 0 };
    let sql = format!("UPDATE sanctum_people SET paused = {waits} WHERE person_id = '{who}'");
    by_hand(&folder.0, &sql);
}

/// One person whose account cannot be read holds up nobody: a clock that is
/// set right is so for the next, and what an entry of theirs that is gone
/// started is ended.
#[tokio::test]
async fn a_person_who_waits_for_their_account_holds_up_nobody() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let other = home.beside().await;
    // Theirs is looked at first.
    let waits = other.places(StandingKind::Schedule, noting()).await;
    let hook = other.webhook().await;
    clock.advance_ms(1);
    let mine = home.places(StandingKind::Schedule, noting()).await;
    let day = 24 * 60 * MINUTE;
    clock.advance_ms(day);
    assert_eq!(home.due().await.len(), 2);
    home.claims().await;
    let ahead = home.next(mine).await.unwrap();
    assert_eq!(home.next(waits).await, Some(ahead));
    clock.set_back_ms(day);
    let who = other.me;
    drop((home, other));
    lease.release().await.unwrap();

    paused(&folder, who, true);
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let other = Home {
        me: who,
        ..home.clone()
    };
    assert_eq!(home.opus.set_right().await, Ok(false));
    assert!(home.next(mine).await.unwrap() < ahead);
    assert_eq!(home.next(waits).await, Some(ahead));
    // They have no such entry any more.
    let removed = json!(compendium::EntryRemoved {
        entry: EntryRef::parse(HTTP).unwrap(),
    });
    let consumer = crate::entry::Removals(home.opus.clone());
    let heard = other.hears(consumer, compendium::ENTRY_REMOVED, removed);
    assert_eq!(heard.await, Reaction::Done);
    assert!(!home.is_reached().await);
    let stands = sanctum::testing::standing(&home.sanctum, hook).await;
    assert_eq!(stands.unwrap().state, "suspended");
    // Neither does what becomes of a standing of theirs wait.
    other.turns(waits, StandingChange::Suspended).await;
    home.hears_all().await;
    assert_eq!(home.next(waits).await, None);
    other.turns(waits, StandingChange::Reenabled).await;
    home.hears_all().await;
    assert!(home.next(waits).await.unwrap() < ahead);
    drop((home, other));
    lease.release().await.unwrap();

    // Read again, theirs is claimed as anyone's is.
    paused(&folder, who, false);
    let (home, _lease) = Home::in_folder(&folder.0, &clock).await;
    assert_eq!(home.opus.set_right().await, Ok(true));
    let next = home.next(waits).await.unwrap();
    clock.advance_ms(next - clock.now().0);
    home.claims().await;
    assert_eq!(home.next(waits).await, Some(next + MINUTE));
}

/// Whoever sends to a person whose account cannot be read is told to send
/// again, and not that there is no such webhook: what they sent is taken once
/// the account is read.
#[tokio::test]
async fn a_delivery_to_a_person_who_waits_is_taken_when_it_is_sent_again() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    home.webhook().await;
    let who = home.me;
    drop(home);
    lease.release().await.unwrap();

    paused(&folder, who, true);
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let refused = home.sends("d-1").await.unwrap_err();
    assert_eq!(refused.class, Class::Unavailable);
    assert!(home.is_reached().await);
    drop(home);
    lease.release().await.unwrap();

    paused(&folder, who, false);
    let (home, _lease) = Home::in_folder(&folder.0, &clock).await;
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    assert_eq!(home.sends("d-1").await, Ok(Received::Already));
}

/// A webhook that was given back after what it starts was removed is found by
/// nobody: it is paused again.
#[tokio::test]
async fn what_is_given_back_with_nothing_to_start_stays_paused() {
    let home = Home::open().await;
    let mut starts = fetching();
    starts["reagent"]["entry"] = json!("r:local.http:9.9.9");
    let hook = home.places(StandingKind::Webhook, starts).await;
    home.changed(Some(hook), StandingChange::Suspended).await;
    home.changed(Some(hook), StandingChange::Reenabled).await;
    assert!(!home.is_reached().await);
}

/// However many deliveries a webhook has kept, it is ended in one commit that
/// touches none of them. They go after that, so many at a time, and go on
/// going wherever the home stopped.
#[tokio::test]
async fn a_busy_webhook_is_ended_at_once_and_what_it_kept_goes_in_batches() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let busy = home.webhook().await;
    let (scope, now) = (home.athanor(), clock.now().0);
    drop(home);
    lease.release().await.unwrap();
    by_hand(
        &folder.0,
        &format!(
            "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < 2500)
             INSERT INTO opus_deliveries (athanor_id, standing_id, delivery_id, digest, received_at)
             SELECT '{scope}', '{busy}', 'd-' || n, 'of it', {now} FROM n"
        ),
    );
    let left = || -> u64 {
        let rows = read_by_hand(&folder.0, "SELECT count(*) FROM opus_deliveries");
        rows[0][0].1.parse().unwrap()
    };
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    assert_eq!(home.sends("d-7").await, Ok(Received::Already));
    let (opus, athanor) = (home.opus.clone(), home.athanor());
    let ended = home.store().write(Lane::Control, move |tx| {
        end(&opus, tx, &arca::testkit::athanor(tx, athanor), busy)
    });
    ended.await.unwrap();
    // It is over for whoever sends to it, and its address is another's to
    // have.
    assert!(!home.is_reached().await);
    let why = home.sends("d-8").await.unwrap_err();
    assert_eq!(why.reason.as_str(), "delivery_refused");
    let hears = async |home: &Home| {
        let consumer = Arc::new(crate::standing::Endings(home.opus.clone()));
        home.store().deliver(&consumer).await.unwrap()
    };
    assert!(matches!(hears(&home).await, Delivery::More(_)));
    drop(home);
    lease.release().await.unwrap();
    assert_eq!(left(), 1_500);

    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    assert!(matches!(hears(&home).await, Delivery::More(_)));
    assert!(matches!(hears(&home).await, Delivery::Passed(_)));
    assert_eq!(hears(&home).await, Delivery::Idle);
    drop(home);
    lease.release().await.unwrap();
    assert_eq!(left(), 0);
}

/// However many runs a right that is gone had started, each is stopped, so
/// many in one commit: with its person's rows entered, and with nobody's.
#[tokio::test]
async fn however_much_a_right_that_is_gone_started_is_stopped() {
    for is_let_in in [true, false] {
        let home = Home::unknown().await;
        let hook = home.webhook().await;
        for nth in 0..STOPS + 5 {
            let sent = home.sends(&format!("d-{nth}")).await;
            assert_eq!(sent, Ok(Received::New));
        }
        let open = || home.among(move |rows| Ok(rows::open(rows, hook)?.len()));
        assert_eq!(open().await, STOPS + 5);
        let standing = if is_let_in {
            resident(&home.sanctum, home.me).await;
            Some(hook)
        } else {
            None
        };
        let hears = async || {
            let changed = json!(StandingChanged {
                person: home.me,
                standing,
                change: StandingChange::Suspended,
            });
            let consumer = crate::standing::Changes(home.opus.clone());
            home.hears(consumer, STANDING_CHANGED, changed).await
        };
        assert_eq!(hears().await, Reaction::More);
        assert_eq!(open().await, 5);
        assert_eq!(hears().await, Reaction::Done);
        assert_eq!(open().await, 0);
    }
}

/// A right that is gone stops what it started though the disk is nearly full.
#[tokio::test]
async fn a_home_whose_disk_is_nearly_full_stops_what_a_right_that_is_gone_started() {
    let home = Home::open().await;
    let (id, _) = home.sets(fetches(every_minute())).await.unwrap();
    home.clock.advance_ms(MINUTE);
    let [run] = home.claims().await[..] else {
        panic!("it is due");
    };
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.store());
    assert_eq!(home.store().reserve(), arca::ReserveState::Depleted);
    let (sanctum, athanor) = (home.sanctum.clone(), home.athanor());
    let suspended = home.store().write(Lane::Control, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        sanctum.standings().suspend(tx, &grant, id)
    });
    suspended.await.unwrap();
    assert_eq!(
        home.delivers(crate::standing::Changes(home.opus.clone()))
            .await,
        1
    );
    assert_eq!(home.state(run).await, RunState::Ended(RunEnd::Stopped));
    assert_eq!(home.next(id).await, None);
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
    // It is kept as the run ends, however soon the next begins.
    home.returns(first, json!({ "n": 1 })).await;
    assert_eq!(kept(&home).await, [(1, r#"{"value":{"n":1}}"#.to_owned())]);

    // What is of another shape is not kept, and the run stands as it ended.
    home.clock.advance_ms(5 * MINUTE);
    let [second] = home.claims().await[..] else {
        panic!("it is due again");
    };
    home.returns(second, json!({ "n": "two" })).await;
    assert_eq!(kept(&home).await, [(1, r#"{"value":{"n":1}}"#.to_owned())]);
    let returned = json::read(br#"{"n":"two"}"#).unwrap();
    let ended = RunState::Ended(RunEnd::Completed(returned));
    assert_eq!(home.state(second).await, ended);

    // Set the same again, nothing changes.
    let due = home.next(feed).await;
    assert_eq!(home.feeds(counts("many", 5)).await, Ok(feed));
    assert_eq!((home.next(feed).await, kept(&home).await.len()), (due, 1));

    // Set otherwise, it is the same feed with nothing of the one before: the
    // run it had is stopped, and what one before it returned is kept no more.
    home.clock.advance_ms(5 * MINUTE);
    let [third] = home.claims().await[..] else {
        panic!("it is due again");
    };
    home.returns(third, json!({ "n": 3 })).await;
    assert_eq!(kept(&home).await, [(2, r#"{"value":{"n":3}}"#.to_owned())]);
    assert_eq!(home.feeds(counts("many", 10)).await, Ok(feed));
    assert_eq!(kept(&home).await, []);
    let [fourth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.clock.advance_ms(1);
    assert_eq!(home.feeds(counts("many", 15)).await, Ok(feed));
    assert_eq!(home.state(fourth).await, RunState::Ended(RunEnd::Stopped));

    // A place is given once, though what had it is gone.
    let [fifth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.returns(fifth, json!({ "n": 5 })).await;
    assert_eq!(kept(&home).await[0].0, 3);
    let gone = json!({ "name": "many", "seen": home.feed("many").await });
    let call = home.admits::<FeedDelete>(gone).await;
    home.opus.feeds().delete(call).await.unwrap();
    let again = home.feeds(counts("many", 5)).await.unwrap();
    assert_ne!(again, feed);
    let [sixth] = home.claims().await[..] else {
        panic!("it runs at once");
    };
    home.returns(sixth, json!({ "n": 6 })).await;
    assert_eq!(kept(&home).await, [(4, r#"{"value":{"n":6}}"#.to_owned())]);
}

/// What starts by itself, and what it is given, was written from all that
/// whoever set it had read. So whatever it starts has read that.
#[tokio::test]
async fn what_starts_in_its_time_has_read_what_it_was_set_from() {
    let home = Home::open().await;
    let (sanctum, own) = (&home.opus.sanctum, home.athanor());
    let from = [
        ScopeId::Athanor(own),
        ScopeId::Shared(SharedThreadId::mint(1, [7; 10])),
    ];
    let from = ScopeSet::from_iter(from);
    for kind in [StandingKind::Schedule, StandingKind::Feed] {
        places_from(sanctum, own, kind, (fetching(), from.clone())).await;
    }
    assert_eq!(home.claims().await.len(), 2);
    let runs = home.runs().await;
    assert_eq!(runs.len(), 2);
    for run in runs {
        assert_eq!(run.read_scopes, from, "{:?}", run.origin);
    }
}

/// Whoever consumes the record of a note takes what it said as it fired, once,
/// whatever the schedule is set to say by then.
#[tokio::test]
async fn a_note_is_taken_as_it_was_when_it_fired() {
    let home = Home::open().await;
    let from = ScopeSet::from_iter([ScopeId::Shared(SharedThreadId::mint(1, [7; 10]))]);
    let (sanctum, own) = (&home.opus.sanctum, home.athanor());
    let set = (noting(), from.clone());
    let schedule = places_from(sanctum, own, StandingKind::Schedule, set).await;
    let webhook = home.places(StandingKind::Webhook, noting()).await;
    let now = home.clock.now().0;
    assert!(home.claims().await.is_empty());
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    let otherwise = json!({ "thread": ThreadId::mint(1, [2; 10]), "note": "Good evening" });
    let set = json!({
        "schedule": schedule, "title": "Say it", "when": every_minute(),
        "starts": { "thread": otherwise },
    });
    home.sets(set).await.unwrap();
    let takes = async |source_id: String| {
        let (opus, athanor) = (home.opus.clone(), home.athanor());
        let taken = home.store().write(Lane::Normal, move |tx| {
            let record = OutboxRecord {
                kind: crate::SCHEDULE_FIRED,
                source_id,
                source_revision: Revision(1),
                payload: json!({}),
            };
            let record = delivered(tx, Some(ScopeId::Athanor(athanor)), record);
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            opus.take_note(tx, &rows, &record)
        });
        taken.await.unwrap()
    };
    let said = Note {
        note: "Good morning".to_owned(),
        thread: Some(ThreadId::mint(1, [1; 10])),
    };
    let at_that_time = format!("{schedule}/{now}");
    // With what it was written from, though a person set it otherwise since.
    let of_a_turn = (said.clone(), from);
    assert!(takes(at_that_time.clone()).await == Some(of_a_turn));
    assert!(takes(at_that_time).await.is_none());
    let sent = format!("{webhook}/{}", Digest::of(b"d-1").hex());
    assert!(takes(sent).await == Some((said, ScopeSet::new())));
    // Paused and given back since, it says nothing of before.
    assert_eq!(home.sends("d-2").await, Ok(Received::New));
    home.turns(webhook, StandingChange::Suspended).await;
    home.turns(webhook, StandingChange::Reenabled).await;
    let sent = format!("{webhook}/{}", Digest::of(b"d-2").hex());
    assert!(takes(sent).await.is_none());
}

/// A note is told by a record that names whose it is, and says nothing its
/// person wrote.
#[tokio::test]
async fn a_notes_record_never_says_what_it_says() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let schedule = home.places(StandingKind::Schedule, noting()).await;
    let webhook = home.places(StandingKind::Webhook, noting()).await;
    let (now, of_it) = (clock.now().0, Digest::of(b"d-1").hex());
    assert!(home.claims().await.is_empty());
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    assert_eq!(home.sends("d-1").await, Ok(Received::Already));
    drop(home);
    lease.release().await.unwrap();

    let sql = "SELECT kind, source_id, scope_id, payload FROM outbox
        WHERE kind LIKE 'opus.%' ORDER BY seq";
    let owed: Vec<Vec<String>> = read_by_hand(&folder.0, sql)
        .into_iter()
        .map(|row| row.into_iter().map(|(_, value)| value).collect())
        .collect();
    let scope = athanor_of(people().seated[0]).to_string();
    let expected = [
        [
            "opus.schedule.fired".to_owned(),
            format!("{schedule}/{now}"),
            scope.clone(),
            json!({ "schedule": schedule, "due_at": now, "zone": 0 }).to_string(),
        ],
        [
            "opus.webhook.received".to_owned(),
            format!("{webhook}/{of_it}"),
            scope,
            json!({ "webhook": webhook }).to_string(),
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
    home.places(StandingKind::Schedule, noting()).await;
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    let runs = home.claims().await;
    assert_eq!(runs.len(), 2);
    for run in runs {
        home.returns(run, json!({ "n": 1 })).await;
    }
    drop(home);
    lease.release().await.unwrap();

    let left = || -> Vec<(&str, u64)> {
        let tables = [
            "opus_schedules",
            "opus_schedule_occurrences",
            "opus_fires",
            "opus_due",
            "opus_webhooks",
            "opus_slugs",
            "opus_deliveries",
            "opus_notes",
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
    let purge = || crate::purge::Purge(home.opus.clone());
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

/// Whoever is asked about what one of these began is told what it is called.
#[tokio::test]
async fn a_schedule_a_webhook_and_a_feed_say_what_they_are_called() {
    let home = Home::open().await;
    let kinds = [
        (StandingKind::Schedule, fetching(), Some("Fetch")),
        (StandingKind::Webhook, fetching(), Some("Pushes")),
        (StandingKind::Feed, json!(null), Some("How many")),
        (StandingKind::Channel, json!(null), None),
    ];
    for (kind, starts, expected) in kinds {
        let id = match kind {
            StandingKind::Channel => StandingId::mint(1, [9; 10]),
            kind => home.places(kind, starts).await,
        };
        let named = home.among(move |rows| Ok(called(rows, id)?)).await;
        assert_eq!(named.as_deref(), expected, "{kind:?}");
    }
}

impl Home {
    /// Its person pauses `id`, or gives it back.
    async fn moves(&self, id: StandingId, back: bool) {
        let (sanctum, athanor) = (self.sanctum.clone(), self.athanor());
        let done = self.store().write(Lane::Control, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            let standings = sanctum.standings();
            if back {
                standings.reenable(tx, &grant, id, None)
            } else {
                standings.suspend(tx, &grant, id)
            }
        });
        done.await.unwrap();
    }

    async fn is_acting(&self, id: StandingId) -> bool {
        let opus = self.opus.clone();
        let acts = self.store().write(Lane::Control, move |tx| {
            Ok::<_, Refusal>(acting(&opus, tx, id)?.is_some())
        });
        acts.await.unwrap()
    }
}

/// A schedule and a webhook were paused and given back, and go on, though that they
/// were paused is tried again after that: one is due, the other is found, and what
/// it started runs.
#[tokio::test]
async fn what_was_given_back_goes_on_once_its_pause_is_tried_again() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, _lease) = Home::in_folder(&folder.0, &clock).await;
    let changes = || crate::standing::Changes(home.opus.clone());
    let schedule = home.places(StandingKind::Schedule, noting()).await;
    let hook = home.webhook().await;
    home.delivers(changes()).await;
    let mut given_up = Vec::new();
    for id in [schedule, hook] {
        home.moves(id, false).await;
        given_up.push(arca::testkit::gives_up::<crate::standing::Changes>(home.store()).await);
    }
    for id in [schedule, hook] {
        home.moves(id, true).await;
    }
    assert_eq!(home.delivers(changes()).await, 2);
    assert_eq!(home.sends("d-1").await, Ok(Received::New));
    let run = home.runs().await[0].id;
    let before = home.state(run).await;
    let is = async || {
        (
            (
                home.is_acting(schedule).await,
                home.next(schedule).await.is_some(),
            ),
            (home.is_acting(hook).await, home.is_reached().await),
            home.state(run).await == before,
        )
    };
    let all_well = ((true, true), (true, true), true);
    assert_eq!(is().await, all_well);
    for seq in given_up {
        home.store().retry(seq).await.unwrap();
    }
    assert_eq!(home.delivers(changes()).await, 2);
    assert_eq!(home.store().parked().await, Ok(vec![]));
    assert_eq!(
        is().await,
        all_well,
        "(schedule acts, is due), (webhook acts, is found), its run goes on"
    );
}

/// The same of all that is somebody's who had left and is back.
#[tokio::test]
async fn all_of_somebody_who_is_back_goes_on_once_their_leaving_is_tried_again() {
    let home = Home::open().await;
    let changes = || crate::standing::Changes(home.opus.clone());
    let owes = async |change, rev| {
        let person = home.me;
        home.among(move |rows| {
            let changed = json!(StandingChanged {
                person,
                standing: None,
                change,
            });
            Ok(rows.emit(OutboxRecord {
                kind: STANDING_CHANGED,
                source_id: person.to_string(),
                source_revision: Revision(rev),
                payload: changed,
            })?)
        })
        .await
    };
    home.delivers(changes()).await;
    owes(StandingChange::Suspended, 1001).await;
    let given_up = arca::testkit::gives_up::<crate::standing::Changes>(home.store()).await;
    owes(StandingChange::Reenabled, 1002).await;
    home.delivers(changes()).await;
    let schedule = home.places(StandingKind::Schedule, noting()).await;
    let hook = home.webhook().await;
    home.delivers(changes()).await;
    let is = async || {
        (
            (
                home.is_acting(schedule).await,
                home.next(schedule).await.is_some(),
            ),
            (home.is_acting(hook).await, home.is_reached().await),
        )
    };
    assert_eq!(is().await, ((true, true), (true, true)));
    home.store().retry(given_up).await.unwrap();
    home.delivers(changes()).await;
    assert_eq!(is().await, ((true, true), (true, true)));
}

/// That an athanor was made is tried again once Opus is through with erasing it, and
/// nothing is written down of it or its person by that.
#[tokio::test]
async fn an_erased_athanor_is_on_no_list_once_its_making_is_tried_again() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (home, lease) = Home::in_folder(&folder.0, &clock).await;
    let person = home.me;
    home.among(move |rows| {
        Ok(rows.emit(OutboxRecord {
            kind: sanctum::ATHANOR_MADE,
            source_id: "made".to_owned(),
            source_revision: Revision(1),
            payload: json!(sanctum::AthanorMade { person }),
        })?)
    })
    .await;
    let made = arca::testkit::gives_up::<crate::usage::Counted>(home.store()).await;
    sanctum::testing::purging(&home.sanctum, home.me).await;
    let purge = Arc::new(crate::purge::Purge(home.opus.clone()));
    while home.store().deliver(&purge).await.unwrap() != Delivery::Idle {}
    home.store().retry(made).await.unwrap();
    home.delivers(crate::usage::Counted(home.sanctum.clone()))
        .await;
    drop((home, purge));
    lease.release().await.unwrap();
    let left = read_by_hand(&folder.0, "SELECT * FROM opus_usage_athanors");
    assert_eq!(left, Vec::<Vec<(String, String)>>::new());
}
