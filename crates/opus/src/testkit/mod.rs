// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus for another crate's tests: runs that end as a test says, with no
//! Locus behind them, and a Locus that answers as one says.

pub mod locus;
pub mod programs;

mod host;

use std::collections::{BTreeMap, VecDeque};
use std::net::IpAddr;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, ScopedRead, Store, WriteTx};
use compendium::Compendium;
use compendium::testkit::FakeBuilds;
use prima::json::Value;
use prima::task::{BoxFuture, Computing, Tasks, Token, Work};
use prima::{
    Class, EntryRef, PersonId, Reason, Refusal, RunId, ScopeId, ScopeSet, StandingId, ThreadId,
};
use sanctum::testing::{NoQuota, Outside, athanor_of, numbered};
use sanctum::{Admitted, CallKey, Repeat, Sanctum};

use crate::core::files::FilePath;
use crate::files::tree;
use crate::ops::RunStart;
use crate::ops::schedule::Starts;
use crate::ports::Names;
use crate::runs::{Engine, NotAllowed, Origin, RunEnd, RunState, RunView};
use crate::{EgressPolicy, Loci, LocusClient, LocusEndpoint, Opus, schedules};

use host::lock;
pub use host::{Papers, held_to, starts, starts_in, with_places};
pub use locus::{FakeLocus, Guest};

/// The domains a home is opened with for `Scripted::alone`, above Sanctum's
/// and in order: Opus's own, and the one below it that its tables name.
pub const DOMAINS: [arca::DomainSpec; 2] = [compendium::DOMAIN, crate::DOMAIN];

/// `who` has `bytes` as the file at `path` from here on, written by a run of
/// theirs that had read `drew_on`.
pub async fn writes_from(opus: &Opus, who: PersonId, path: &str, bytes: &[u8], drew_on: ScopeSet) {
    let path = FilePath::parse(path).expect("a file's path");
    let (blobs, size) = (&opus.blobs, bytes.len() as u64);
    let charge = tree::charge(blobs, athanor_of(who), size).await;
    let staged = tree::stage(blobs, charge.expect("there is room"), bytes.to_vec()).await;
    let staged = staged.expect("the bytes are kept");
    let wrote = opus.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(who)));
        tree::write(&rows, &path, tree::Over::All(None), staged, &drew_on)
    });
    assert!(matches!(
        wrote.await,
        Ok(tree::Wrote::Written(_) | tree::Wrote::Had(_))
    ));
}

/// What makes the file of a closed home one that was left before what is due,
/// and what is said, was kept with the right it is by: a record names the
/// thread itself then.
pub const BEFORE_RIGHTS: &str = "
    UPDATE outbox SET payload = json_set(payload, '$.thread', (
        SELECT n.thread_id FROM opus_notes n WHERE n.source_id = outbox.source_id
    )) WHERE source_id IN (SELECT n.source_id FROM opus_notes n);
    DROP TABLE opus_notes;
    DROP TABLE opus_armed;
    ALTER TABLE opus_deliveries ADD COLUMN digest TEXT NOT NULL DEFAULT 'of it';
    ALTER TABLE opus_runs DROP COLUMN began_after;
    ALTER TABLE opus_schedules DROP COLUMN defined;
    ALTER TABLE opus_feeds DROP COLUMN defined;
    ALTER TABLE opus_feeds DROP COLUMN result_run;
    ALTER TABLE opus_sessions DROP COLUMN once;
    ALTER TABLE opus_programs DROP COLUMN account_no;
    ALTER TABLE opus_schedules DROP COLUMN source_scopes;
    ALTER TABLE opus_feeds DROP COLUMN source_scopes;
    ALTER TABLE opus_tool_asks DROP COLUMN looks;
    ALTER TABLE opus_tool_asks DROP COLUMN heard;
    DROP INDEX opus_trees_ended;
    ALTER TABLE opus_live DROP COLUMN ended_at;
    ALTER TABLE opus_runs DROP COLUMN not_allowed;
    DROP TABLE opus_unheard;
    DELETE FROM migrations WHERE domain = 'opus_' AND number >= 14;
";

/// Has `schedule`, which starts a note, say it as at `due_at`, whether or not
/// it is due.
pub fn fires(
    sanctum: &Sanctum,
    tx: &WriteTx<'_>,
    schedule: StandingId,
    due_at: u64,
) -> Result<(), Refusal> {
    fires_from(sanctum, tx, schedule, due_at, &ScopeSet::new())
}

/// The same, of a note that a turn wrote which had read what `drew_on` names.
pub fn fires_from(
    sanctum: &Sanctum,
    tx: &WriteTx<'_>,
    schedule: StandingId,
    due_at: u64,
    drew_on: &ScopeSet,
) -> Result<(), Refusal> {
    let live = sanctum.standings().hold(tx, schedule)?;
    let rows = tx.athanor(live.grant());
    match schedules::find(&rows, schedule)?.map(|it| (it.when, it.starts)) {
        Some((when, Starts::Thread(note))) => {
            let by = (schedule, live.revision());
            schedules::says(&rows, by, (due_at, &when), (&note, drew_on))
        }
        _ => panic!("{schedule} says nothing"),
    }
}

/// Speaks for the programs of `opus`'s people to the service that runs them, as
/// a home that is started does: a process whose session is over is ended by
/// nobody else.
pub fn speaks(opus: &Opus) -> prima::task::Work {
    opus.speaks_for_programs()
}

/// A run a test's Opus was asked to start.
#[derive(Debug, Clone, PartialEq)]
pub struct Started {
    pub run: RunId,
    pub entry: EntryRef,
    pub function: String,
    pub input: Value,
}

#[derive(Default)]
struct Script {
    /// How each goes, and what it reads besides what it is started with.
    next: VecDeque<(Result<RunState, Refusal>, ScopeSet)>,
    started: Vec<Started>,
    /// Each run, and the scope its row would be in.
    runs: BTreeMap<RunId, (ScopeId, RunView)>,
    /// What each was not allowed that has nothing to show for it.
    not_allowed: BTreeMap<RunId, NotAllowed>,
    /// The run each keyed call started.
    by_key: BTreeMap<CallKey, RunId>,
}

/// Runs that go as a test says. Each start takes the next state of the
/// script, and is refused once there is none.
///
/// A call is held to its right as Opus's own is: it starts a run, and finds
/// the one it started, in a transaction it can still enter.
#[derive(Clone, Default)]
pub struct Scripted(Arc<Mutex<Script>>);

const UNSCRIPTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_unavailable"),
    "Nothing can run right now. Try again in a moment.",
);

impl Scripted {
    fn script(&self) -> MutexGuard<'_, Script> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The next run started is at once in `state`, or refused.
    pub fn then(self, state: Result<RunState, Refusal>) -> Self {
        self.then_having_read(state, ScopeSet::new())
    }

    /// The same of one that has read `read` by then.
    pub fn then_having_read(self, state: Result<RunState, Refusal>, read: ScopeSet) -> Self {
        self.script().next.push_back((state, read));
        self
    }

    /// Ends a run that was started, as a run ends by itself.
    pub fn ends(&self, run: RunId, end: RunEnd) {
        if let Some((_, view)) = self.script().runs.get_mut(&run) {
            // The first end stands.
            if !matches!(view.state, RunState::Ended(_)) {
                view.state = RunState::Ended(end);
            }
        }
    }

    /// The last run started had nothing to show, since its person did not allow
    /// what it asked last.
    pub fn was_not_allowed(&self, why: NotAllowed) {
        let mut script = self.script();
        let last = script.started.last().expect("a run was started").run;
        script.not_allowed.insert(last, why);
    }

    pub(crate) fn not_allowed(&self, run: RunId) -> Option<NotAllowed> {
        self.script().not_allowed.get(&run).copied()
    }

    /// Every run started so far, in order.
    pub fn started(&self) -> Vec<Started> {
        self.script().started.clone()
    }

    /// A run, whoever's it is.
    pub fn view(&self, run: RunId) -> Option<RunView> {
        self.script().runs.get(&run).map(|(_, view)| view.clone())
    }

    /// The run, or none of this scope's.
    pub(crate) fn of(&self, scope: ScopeId, run: RunId) -> Option<RunView> {
        let script = self.script();
        let found = script.runs.get(&run).filter(|(of, _)| *of == scope);
        found.map(|(_, view)| view.clone())
    }

    pub(crate) async fn start(
        &self,
        store: &Store,
        op: Admitted<RunStart>,
    ) -> Result<RunId, Refusal> {
        let script = self.clone();
        let started = crate::runs::insists(store, move |tx| {
            let grant = op.enter(tx)?;
            script.starts(tx, tx.athanor(&grant).scope(), &op)
        });
        started.await
    }

    /// It is started having read all that `op` had, as Opus's own is, and once
    /// `tx` is kept.
    fn starts(
        &self,
        tx: &WriteTx<'_>,
        scope: ScopeId,
        op: &Admitted<RunStart>,
    ) -> Result<RunId, Refusal> {
        let drew_on = op.read_scopes(tx)?;
        let mut script = self.script();
        let (state, mut read_scopes) = script.next.front().cloned().ok_or(UNSCRIPTED)?;
        let state = match state {
            Ok(state) => state,
            Err(why) => {
                script.next.pop_front();
                return Err(why);
            }
        };
        read_scopes.absorb(&drew_on);
        read_scopes.insert(scope);
        let args = op.args();
        let run = RunId::mint(1, numbered(script.started.len() as u64));
        let started = Started {
            run,
            entry: args.entry.clone(),
            function: args.function.clone(),
            input: args.input.value().clone(),
        };
        let view = RunView {
            id: run,
            entry: args.entry.clone(),
            function: args.function.clone(),
            changes: None,
            answered: None,
            state,
            origin: Origin::Interactive,
            standing: op.standing(),
            thread: None,
            parent: None,
            read_scopes,
            started_at: arca::testkit::EPOCH.0,
            ended_at: None,
            uncertain_posts: Vec::new(),
        };
        let (scripted, key) = (self.clone(), op.key().cloned());
        tx.after_commit(move || {
            let mut script = scripted.script();
            script.next.pop_front();
            script.started.push(started);
            script.runs.insert(run, (scope, view));
            script.by_key.extend(key.map(|key| (key, run)));
        });
        Ok(run)
    }

    /// The last run of this scope that `person` asked for under `key`, their
    /// own text for it.
    pub(crate) fn last_given(&self, scope: ScopeId, person: PersonId, key: &str) -> Option<RunId> {
        let script = self.script();
        let asked = script.by_key.iter();
        let asked = asked.filter(|(of, _)| of.person() == person && of.given() == key);
        let run = asked.map(|(_, run)| *run).max();
        run.filter(|run| script.runs.get(run).is_some_and(|(of, _)| *of == scope))
    }

    pub(crate) async fn started_by(
        &self,
        store: &Store,
        op: Repeat<RunStart>,
    ) -> Result<RunId, Refusal> {
        let script = self.clone();
        let found = store.read(move |tx| {
            let scope = op.read(tx)?.scope();
            let run = script.script().by_key.get(op.key()).copied();
            let run = run.filter(|run| script.of(scope, *run).is_some());
            run.ok_or(Repeat::<RunStart>::unanswerable())
        });
        found.await
    }

    /// The same for the tests of a crate that is to know nothing of entries:
    /// no athanor holds any.
    pub fn alone(&self, sanctum: Arc<Sanctum>) -> Opus {
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        self.opus(sanctum, Arc::new(compendium))
    }

    /// An Opus whose runs go so.
    pub fn opus(&self, sanctum: Arc<Sanctum>, compendium: Arc<Compendium>) -> Opus {
        let locus = Arc::new(LocusClient::new(sanctum.store().home(), None));
        let built = Opus::new(
            sanctum,
            compendium,
            locus,
            EgressPolicy::default(),
            Arc::new(Outside::default()),
            Arc::new(NoQuota),
            Arc::new(NobodyWaits),
        );
        Opus {
            engine: Engine::Scripted(self.clone()),
            ..built
        }
    }
}

/// A home where nothing waits for a run but those who hear of its end, and no
/// thread is called anything.
pub struct NobodyWaits;

impl crate::ports::RunReaders for NobodyWaits {
    fn waits(&self, _rows: &arca::AthanorRead<'_, '_>, _run: RunId) -> Result<bool, Refusal> {
        Ok(false)
    }

    fn called(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _thread: ThreadId,
    ) -> Result<Option<crate::ports::Called>, Refusal> {
        Ok(None)
    }
}

/// A home where whoever waits in `0` does so until `1`.
pub struct WaitsUntil(pub ThreadId, pub u64);

impl crate::ports::RunReaders for WaitsUntil {
    fn waits(&self, _rows: &arca::AthanorRead<'_, '_>, _run: RunId) -> Result<bool, Refusal> {
        Ok(false)
    }

    fn waits_until(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<u64>, Refusal> {
        Ok((thread == self.0).then_some(self.1))
    }

    fn called(
        &self,
        _rows: &arca::AthanorRead<'_, '_>,
        _thread: ThreadId,
    ) -> Result<Option<crate::ports::Called>, Refusal> {
        Ok(None)
    }
}

/// `opus`, whose runs `readers` wait for.
pub fn read_by(opus: &Opus, readers: impl crate::ports::RunReaders + 'static) -> Arc<Opus> {
    Arc::new(Opus {
        readers: Arc::new(readers),
        ..opus.clone()
    })
}

/// Starts what it is given on the test's own runtime, where nobody ends it.
pub struct Spawns;

#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
impl Tasks for Spawns {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        tokio::spawn(work);
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, work: Work) {
        tokio::spawn(work(Token::default()));
    }
}

/// The hosts a test's runs may name, each with the addresses it is at, in
/// the order it answers them. Any other name has none. Clones are the same
/// hosts, and remember what was looked up.
#[derive(Clone, Default)]
pub struct Hosts {
    at: BTreeMap<String, Vec<IpAddr>>,
    looked_up: Arc<Mutex<Vec<String>>>,
    /// The hosts whose lookup waits to be let go, each with what lets it.
    held: Arc<Mutex<BTreeMap<String, Arc<tokio::sync::Semaphore>>>>,
    outside: Outside,
    egress: EgressPolicy,
}

impl Hosts {
    /// What is at those addresses for a request that carries no credential.
    pub fn outside(&self) -> &Outside {
        &self.outside
    }

    pub fn at(mut self, host: &str, address: IpAddr) -> Self {
        self.at.entry(host.to_owned()).or_default().push(address);
        self
    }

    /// `egress` is what the operator says of them.
    pub fn under(self, egress: EgressPolicy) -> Self {
        Self { egress, ..self }
    }

    /// A lookup of `host` waits until `release` lets it go, as a resolver
    /// that is slow to answer makes it wait.
    pub fn holding(self, host: &str) -> Self {
        self.holds(host);
        self
    }

    /// The same from now on.
    pub fn holds(&self, host: &str) {
        let held = Arc::new(tokio::sync::Semaphore::new(0));
        lock(&self.held).insert(host.to_owned(), held);
    }

    /// Lets one lookup of `host` that waits, or the next one, go on.
    pub fn release(&self, host: &str) {
        if let Some(held) = lock(&self.held).get(host) {
            held.add_permits(1);
        }
    }

    /// Every name looked up so far, in order.
    pub fn looked_up(&self) -> Vec<String> {
        let looked_up = self.looked_up.lock();
        looked_up.unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// An Opus on the Locus at `endpoint`, or on none, which finds hosts here
    /// and nowhere else.
    pub fn opus(
        self,
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        endpoint: impl Into<Option<LocusEndpoint>>,
    ) -> Opus {
        let endpoint = endpoint.into();
        let is_on_one = endpoint.is_some();
        let locus = Arc::new(LocusClient::new(sanctum.store().home(), endpoint));
        let opus = self.opus_at(sanctum, compendium, locus);
        if is_on_one {
            locus::runtime::keeps(&opus);
        }
        opus
    }

    /// The same on these Loci, with no stream to any.
    pub fn opus_at(
        self,
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        loci: impl Into<Loci>,
    ) -> Opus {
        let built = Opus::new(
            sanctum,
            compendium,
            loci,
            self.egress.clone(),
            Arc::new(self.outside.clone()),
            Arc::new(NoQuota),
            Arc::new(NobodyWaits),
        );
        Opus {
            names: Arc::new(self),
            ..built
        }
    }
}

impl Names for Hosts {
    fn lookup<'a>(&'a self, host: &'a str) -> prima::task::BoxFuture<'a, Vec<IpAddr>> {
        let looked_up = self.looked_up.lock();
        looked_up
            .unwrap_or_else(PoisonError::into_inner)
            .push(host.to_owned());
        let found = self.at.get(host).cloned().unwrap_or_default();
        let held = lock(&self.held).get(host).cloned();
        Box::pin(async move {
            if let Some(held) = held {
                // Never closed: it is let go, or waits.
                if let Ok(let_go) = held.acquire().await {
                    let_go.forget();
                }
            }
            found
        })
    }
}
