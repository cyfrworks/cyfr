// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the backends service decides of a home, without its keeper and with no process
//! behind it: a program's part is played by a test. It is held to the cases
//! the service itself is held to (`tests.rs` beside this).

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::digest::Digest;
use prima::json;
use prima::locus::attested::{self, DrawnId, Vm};
use prima::locus::recipient::{session_context, session_statement};
use prima::mac::{Unverified, WINDOW_MS};
use prima::teller::SessionOwner;
use prima::{AthanorId, HomeId};
use sanctum::testing::recipient::{Locus, Reads, SESSION};
use tokio::sync::watch;
use tokio::time::Instant;

use super::super::homes::named;
use super::answers::Told;
use super::buffer::{MAX_BUFFER_BYTES, Output, TooLong};
use super::{Does, Heard, Plays, Start};
use crate::locus::backends::answer::{
    Attested, Closed, DiskAnswer, DiskState, Ended, EndedBy, Entry, Greeting, Healthy, HomeAnswer,
    HomeState, HostReason, KeptHome, KeptHomes, Opened, OwnerReport, OwnerState, PacksHeld,
    PacksTaken, ProgramReport, ProgramState, ProgramSummary, ReadBy, Reading, Refused, RefusedHost,
    Released, Renewal, Reported, Statuses, Synced, Uids, Written,
};
use crate::locus::backends::message::{
    Close, Control, Environment, Folder, HomeChange, Mode, Open, Owner, OwnerEpoch, Process,
    Program, Say, Session, Sync, read_health,
};
use crate::locus::backends::{
    BackendsKey, CLOSE_WAIT_MS, CONTROL, Code, ControlHeader, INVOKE, InvokeHeader,
    LITERAL_ENV_NAMES, MAX_REFUSED_HOSTS, MAX_STATUS_ANSWER_BYTES, NO_BOOT, Operation,
    OwnerVersion, REMOVE_DISK_WAIT_MS, Route, TERMINAL_TYPE,
};

/// The most processes of one owner, running or ended.
pub(crate) const MAX_SESSIONS: usize = 16;
/// The most nonces of one version that are remembered at once.
pub(crate) const MAX_NONCES: usize = 8_192;
pub(crate) const CRASH_WINDOW_MS: u64 = 600_000;
/// So many of a key's processes that ended badly within that fail it.
pub(crate) const MAX_CRASHES: usize = 5;
/// How long the next process of a key waits after that many.
pub(crate) const RESTART_BACKOFF_MS: [u64; 5] = [1_000, 2_000, 4_000, 8_000, 16_000];

type Refusal<T> = Result<T, Refused>;

fn refused<T>(code: Code) -> Refusal<T> {
    Err(code.into())
}

/// One start of the service: what it calls itself, and what it reads an
/// environment by, which it drew for itself and its Locus signed for.
pub(super) struct Began {
    pub(super) boot: String,
    reads: Reads,
    read_by: ReadBy,
}

impl Began {
    pub(super) fn new(boot: String) -> Self {
        let reads = Reads::new();
        let mut key = reads.key();
        let statement = session_statement(&key.public_key, Locus::NAME, &boot);
        key.signature = Locus::new(1).signs(&statement.expect("a start has a line"));
        let service = Locus::NAME.to_owned();
        Self {
            boot,
            reads,
            read_by: ReadBy { key, service },
        }
    }

    /// The one a case tells of, which reads by `private`.
    #[cfg(test)]
    pub(super) fn told(boot: String, private: &[u8], read_by: ReadBy) -> Self {
        let reads = Reads::with(private);
        assert_eq!(reads.public_key, read_by.key.public_key);
        Self {
            boot,
            reads,
            read_by,
        }
    }

    /// The environment of `sync`, if it is one of texts, or was sealed for
    /// `of` in `home` and this start.
    fn opens(
        &self,
        home: HomeId,
        of: &OwnerVersion,
        sync: &Sync,
    ) -> Option<BTreeMap<String, Variables>> {
        let plain = match &sync.environment {
            Environment::Texts(texts) => serde_json::to_vec(texts).ok()?,
            Environment::Sealed(sealed) => {
                let owner = SessionOwner {
                    athanor: AthanorId::parse(&of.owner.athanor).ok()?,
                    server: of.owner.server.clone(),
                    generation: of.generation,
                    epoch: of.epoch,
                    boot: self.boot.clone(),
                };
                let context = session_context(home, &self.read_by.service, &owner).ok()?;
                self.reads.open(SESSION, &context, sealed)?
            }
        };
        environment(&plain, &sync.programs)
    }
}

/// What a request was answered: the status and the body, or nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Answered {
    pub(super) status: u16,
    pub(super) body: String,
    /// Refused before its body was read, which the connection ends with.
    pub(super) closes: bool,
}

impl Answered {
    fn done(answer: &impl Told) -> Self {
        Self {
            status: 200,
            body: answer.body(),
            closes: false,
        }
    }

    pub(super) fn refused(refused: &Refused, closes: bool) -> Self {
        Self {
            status: refused.code.status(),
            body: refused.body(),
            closes,
        }
    }
}

/// A header that verifies, and what is still to be read of its request.
pub(super) enum Admitted {
    Health,
    Control(ControlHeader, Digest),
    Invoke(Route, InvokeHeader, Digest),
}

impl Admitted {
    pub(super) fn most(&self) -> usize {
        match self {
            Self::Health => Route::Health.most(),
            Self::Control(..) => Route::Control.most(),
            Self::Invoke(route, ..) => route.most(),
        }
    }
}

/// The home that a request to `path` says in its header it is of.
pub(super) fn home_of(path: &str, header: &str) -> Option<HomeId> {
    let envelope = match Route::ALL.into_iter().find(|it| it.path() == path)? {
        Route::Health => return None,
        Route::Control => &CONTROL,
        Route::Session | Route::Close => &INVOKE,
    };
    named(&envelope.parse(header).ok()?).ok()
}

/// What a control message's header says, if the home's own key signed it.
pub(super) fn control_header(
    key: &BackendsKey,
    header: &str,
    now: u64,
) -> Result<(ControlHeader, Digest), Unverified> {
    let read = CONTROL.parse(header)?;
    let said = ControlHeader {
        home: named(&read)?,
        generation: read.integer(1)?,
        seq: read.integer(2)?,
        opening: read.text(3)?.to_owned(),
        boot: read.text(4)?.to_owned(),
        ts: read.integer(5)?,
    };
    let key = key.control().map_err(|_| Unverified::Malformed)?;
    CONTROL.verify(&key, &read, said.ts, now)?;
    Ok((said, read.body()))
}

/// What a session message's or a close's header says, if the version it
/// names signed it.
pub(super) fn invoke_header(
    key: &BackendsKey,
    header: &str,
    now: u64,
) -> Result<(InvokeHeader, Digest), Unverified> {
    let read = INVOKE.parse(header)?;
    let said = InvokeHeader {
        home: named(&read)?,
        of: OwnerVersion {
            owner: Owner {
                athanor: read.text(1)?.to_owned(),
                server: read.text(2)?.to_owned(),
            },
            generation: read.integer(3)?,
            epoch: read.integer(4)?,
        },
        boot: read.text(5)?.to_owned(),
        ts: read.integer(6)?,
        nonce: read.text(7)?.to_owned(),
    };
    let key = key.owner(&said.of).map_err(|_| Unverified::Malformed)?;
    INVOKE.verify(&key, &read, said.ts, now)?;
    Ok((said, read.body()))
}

type Variables = BTreeMap<String, String>;

/// The variables each of `programs` has by the opened environment `plain`:
/// exactly the programs and exactly their variables.
pub(super) fn environment(
    plain: &[u8],
    programs: &[Program],
) -> Option<BTreeMap<String, Variables>> {
    let whole = json::read_carried(plain, json::MAX_VALUES).ok()?;
    let whole = whole.as_object().filter(|it| it.len() == programs.len())?;
    let variables = |program: &Program| {
        let given = whole.get(&program.name)?.as_object()?;
        let named = program.env_names.iter();
        let value = |name: &String| Some((name.clone(), given.get(name)?.as_text()?.to_owned()));
        let variables: Variables = named.map(value).collect::<Option<_>>()?;
        (given.len() == variables.len()).then_some((program.name.clone(), variables))
    };
    programs.iter().map(variables).collect()
}

/// The values of `environment` that all its owner's processes write is masked
/// of.
pub(super) fn secrets(environment: &BTreeMap<String, Variables>) -> Vec<String> {
    let variables = environment.values().flatten();
    let secret = variables.filter(|(name, _)| !LITERAL_ENV_NAMES.contains(&name.as_str()));
    let mut secrets: Vec<String> = secret.map(|(_, value)| value.clone()).collect();
    secrets.sort_unstable();
    secrets
}

/// One key: a program's own, which runs one process at a time whichever
/// version of its owner asked for it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Gate {
    owner: Owner,
    program: String,
    home_id: Option<String>,
    key: String,
    mode: Mode,
}

impl Gate {
    fn of(owner: &Owner, process: &Process) -> Self {
        Self {
            owner: owner.clone(),
            program: process.program.clone(),
            home_id: process.home_id.clone(),
            key: process.key.clone(),
            mode: process.mode,
        }
    }
}

/// An owner at the one version that is routed.
struct Routed {
    version: OwnerVersion,
    sync: Sync,
    environment: BTreeMap<String, Variables>,
    lease_end: u64,
    lapsed: bool,
    /// When each key's processes ended badly.
    crashes: BTreeMap<Gate, Vec<u64>>,
    failed: BTreeSet<Gate>,
    /// Of each program, how many did and how the last one ended.
    restarts: BTreeMap<String, (u64, String)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Stage {
    /// Its key's last process ended badly, and it waits.
    Waiting,
    /// Its place and its home are being made.
    Preparing,
    Running,
    Ended,
    /// Nothing of it is held.
    Gone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Cause {
    Closed,
    /// It gave its place to other work.
    Room,
    Other,
}

struct Running {
    session: String,
    start: Start,
    stage: Stage,
    /// Why its open was refused.
    refused: Option<Refused>,
    /// Why the service ended it, once it did.
    cause: Option<Cause>,
    ended: Ended,
    output: Output,
    plays: Box<dyn Plays>,
    told: Vec<Vec<u8>>,
    /// The last of what it wrote that whoever reads it said they have, once
    /// they asked for what comes next.
    read_to: Option<u64>,
    last_used: u64,
    /// Since when its program has waited for its next work.
    rests: Option<u64>,
    /// The hosts it asked for and was not let reach.
    refused_hosts: Vec<RefusedHost>,
    /// It wrote a line past its bound.
    too_long: bool,
    /// No message reaches it any more.
    forgotten: bool,
}

impl Running {
    fn is(&self, of: &OwnerVersion, process: &Process) -> bool {
        self.start.of == *of && self.start.process == *process
    }

    fn gate(&self) -> Gate {
        Gate::of(&self.start.of.owner, &self.start.process)
    }

    fn is_live(&self) -> bool {
        self.stage < Stage::Gone
    }
}

/// A kept home, which is the athanor's that first named it.
struct Home {
    athanor: String,
    /// An open made it. One that was only spoken of is on no disk.
    made: bool,
    /// A change of it is under way.
    changing: bool,
    bytes: Option<u64>,
}

impl Home {
    fn of(athanor: &str) -> Self {
        Self {
            athanor: athanor.to_owned(),
            made: false,
            changing: false,
            bytes: None,
        }
    }
}

/// What the keeper is to say of the next work of one kind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Says {
    Goes,
    Refuses(Refused),
    /// Nothing, until a test lets it go.
    Waits,
}

/// What is counted of what the service asked its keeper.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Asked {
    /// Places held now.
    pub(super) places: usize,
    pub(super) spawns: usize,
    pub(super) releases: usize,
    pub(super) disk_removes: usize,
    pub(super) packs: usize,
}

pub(super) struct State {
    pub(super) began: Arc<Began>,
    /// How often it started. What was asked of an earlier start is never
    /// answered.
    starts: u64,
    mark: Option<(u64, u64)>,
    owners: BTreeMap<Owner, Routed>,
    /// Every process of this start, the oldest first.
    running: Vec<Running>,
    /// The lifetimes that are over.
    over: BTreeSet<(OwnerVersion, Process)>,
    /// The opens that wait behind a key, in the order they came.
    held: Vec<(Gate, u64)>,
    tickets: u64,
    homes: BTreeMap<String, Home>,
    removing: BTreeSet<String>,
    nonces: BTreeMap<OwnerVersion, BTreeMap<String, u64>>,
    /// Each person's packs that were handed over whole.
    packs: HashMap<(String, Digest), Vec<u8>>,
    /// The parts taken so far, of a person's packs under way.
    putting: BTreeMap<String, (Digest, u64, Vec<u8>)>,
    minted: u64,
    pub(super) uids: Uids,
    /// Whether what the service ends goes on until a test says that it is
    /// gone.
    pub(super) lingers: bool,
    pub(super) says: BTreeMap<Operation, VecDeque<Says>>,
    /// What was let go, and how it then went.
    let_go: BTreeMap<Operation, VecDeque<Refusal<()>>>,
    pub(super) loses: Vec<Operation>,
    /// What was heard whole and is not answered yet.
    pub(super) under_way: Vec<Operation>,
    /// What its keeper says of a person's VM as it is asked, in order, before
    /// what `vms` has. None is that it refuses.
    pub(super) attests: VecDeque<Option<Option<Attested>>>,
    /// The VM of each person that runs their programs in one, by athanor.
    pub(super) vms: BTreeMap<String, Vm>,
    /// Whether each person has a VM, whose `vms` has none.
    pub(super) gives_vms: bool,
    /// Whether it tells what was said of a person's VM first for ever after,
    /// and what that was.
    pub(super) repeats: bool,
    said: BTreeMap<String, Attested>,
    /// Whether it leaves out what is said of a VM, and whether it says of each
    /// process then that it has ended.
    pub(super) hides: Option<bool>,
    /// Whose word for one it gives: the Locus the home has, or another's.
    pub(super) signs: u8,
    /// How often it was asked of one for a process that is found again.
    pub(super) found_again: usize,
    /// How often it was asked for a status.
    pub(super) seen_again: usize,
    /// The most bytes it keeps of what a process wrote.
    pub(super) keeps: usize,
    pub(super) asked: Asked,
}

/// Each program's part, by its command.
pub(super) type Parts =
    BTreeMap<String, Arc<dyn Fn() -> Box<dyn Plays> + Send + std::marker::Sync>>;

/// The most one answer has of what a process wrote: a home's share of all that
/// the service answers with at once.
const ANSWERS: usize = 8 * 1024 * 1024;

/// What the service has of one home.
pub(super) struct Service {
    /// What it holds of the home. None where it knows none.
    key: Option<BackendsKey>,
    state: Mutex<State>,
    /// Which are every home's.
    parts: Arc<Mutex<Parts>>,
    changed: watch::Sender<()>,
    /// The lease clock's zero and what it was then, in Unix milliseconds.
    started: (Instant, u64),
    advanced: AtomicU64,
}

/// What one look at an open came to.
enum Step {
    Opened(Opened),
    /// It runs or is refused as this one is.
    Joins(usize),
    /// The key's last process is not gone yet.
    Waits,
    Starts(usize),
}

pub(super) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl State {
    fn new(began: Arc<Began>, starts: u64) -> Self {
        Self {
            began,
            starts,
            mark: None,
            owners: BTreeMap::new(),
            running: Vec::new(),
            over: BTreeSet::new(),
            held: Vec::new(),
            tickets: 0,
            homes: BTreeMap::new(),
            removing: BTreeSet::new(),
            nonces: BTreeMap::new(),
            packs: HashMap::new(),
            putting: BTreeMap::new(),
            minted: 0,
            uids: Uids { size: 64, free: 64 },
            lingers: false,
            says: BTreeMap::new(),
            let_go: BTreeMap::new(),
            loses: Vec::new(),
            under_way: Vec::new(),
            attests: VecDeque::new(),
            vms: BTreeMap::new(),
            gives_vms: false,
            repeats: false,
            said: BTreeMap::new(),
            hides: None,
            signs: 1,
            found_again: 0,
            seen_again: 0,
            keeps: MAX_BUFFER_BYTES,
            asked: Asked::default(),
        }
    }

    /// Ends what time ended: each owner whose lease ran out, and each process
    /// nobody spoke to.
    fn settle(&mut self, now: u64) {
        let lapsed: Vec<OwnerVersion> = self
            .owners
            .values_mut()
            .filter(|it| !it.lapsed && it.lease_end <= now)
            .map(|it| {
                it.lapsed = true;
                it.version.clone()
            })
            .collect();
        for version in lapsed {
            self.end_all(now, Cause::Other, |it| it.start.of == version);
        }
        let idle: Vec<usize> = (0..self.running.len())
            .filter(|at| self.idle_end(*at).is_some_and(|end| end <= now))
            .collect();
        for at in idle {
            self.end(at, now, Cause::Other);
        }
    }

    /// When the process at `at` is ended for want of anyone speaking to it.
    fn idle_end(&self, at: usize) -> Option<u64> {
        let running = &self.running[at];
        let owner = self.owners.get(&running.start.of.owner)?;
        let is_its = running.stage == Stage::Running && running.cause.is_none();
        (is_its && owner.version == running.start.of)
            .then_some(running.last_used + owner.sync.idle_ms)
    }

    /// When time next ends something.
    fn due(&self) -> Option<u64> {
        let leases = self.owners.values().filter(|it| !it.lapsed);
        let idles = (0..self.running.len()).filter_map(|at| self.idle_end(at));
        leases.map(|it| it.lease_end).chain(idles).min()
    }

    fn end_all(&mut self, now: u64, cause: Cause, which: impl Fn(&Running) -> bool) {
        for at in 0..self.running.len() {
            if self.running[at].is_live() && which(&self.running[at]) {
                self.end(at, now, cause);
            }
        }
    }

    /// The service ends a process, whose own end is then nobody's crash. One
    /// that is not started yet is refused by whoever starts it.
    fn end(&mut self, at: usize, now: u64, cause: Cause) {
        let running = &mut self.running[at];
        if running.cause.is_some() || running.stage >= Stage::Ended {
            return;
        }
        running.cause = Some(cause);
        if running.stage == Stage::Running {
            self.asked.releases += 1;
            if !self.lingers {
                self.exited(at, now, Exit::default());
                self.gone(at);
            }
        }
    }

    /// A process came to its end.
    fn exited(&mut self, at: usize, now: u64, exit: Exit) {
        let running = &mut self.running[at];
        if running.stage != Stage::Running {
            return;
        }
        running.stage = Stage::Ended;
        let too_long = running.output.end() == Err(TooLong) || running.too_long;
        self.over
            .insert((running.start.of.clone(), running.start.process.clone()));
        if running.cause.is_some() {
            return;
        }
        running.ended = Ended {
            exit_code: exit.code,
            ended_by: exit.memory,
            errors: running
                .output
                .errors(running.start.process.home_id.is_some()),
        };
        let said = |it: Option<String>| it.unwrap_or_else(|| "null".to_owned());
        let code = exit.code.map(|it| it.to_string());
        let why = if too_long {
            "line too long".to_owned()
        } else if exit.code.is_some_and(|code| code != 0) || exit.signal.is_some() {
            format!("exited code={} signal={}", said(code), said(exit.signal))
        } else {
            return;
        };
        if running.rests.is_some() {
            return;
        }
        let why = running.output.masked(&why);
        let gate = running.gate();
        let of = running.start.of.clone();
        let Some(owner) = self.owners.get_mut(&of.owner) else {
            return;
        };
        if owner.version != of {
            return;
        }
        let restarts = owner.restarts.entry(gate.program.clone()).or_default();
        *restarts = (restarts.0 + 1, why);
        let crashes = owner.crashes.entry(gate.clone()).or_default();
        crashes.retain(|at| at + CRASH_WINDOW_MS > now);
        crashes.push(now);
        if crashes.len() >= MAX_CRASHES {
            owner.failed.insert(gate);
        }
    }

    /// Nothing of a process is held any more.
    fn gone(&mut self, at: usize) {
        if self.running[at].stage == Stage::Gone {
            return;
        }
        self.running[at].stage = Stage::Gone;
        self.asked.places -= 1;
        let of = &self.running[at].start.of;
        let is_routed = self
            .owners
            .get(&of.owner)
            .is_some_and(|it| it.version == *of);
        self.running[at].forgotten |= !is_routed;
    }

    /// Does what a process's part says it does.
    fn does(&mut self, at: usize, now: u64, does: Vec<Does>) {
        for one in does {
            if self.running[at].stage != Stage::Running {
                return;
            }
            let exit = match one {
                Does::Writes(bytes) => {
                    if self.running[at].output.stdout(&bytes).is_ok() {
                        continue;
                    }
                    self.running[at].too_long = true;
                    if self.lingers {
                        return;
                    }
                    Exit::by("SIGKILL")
                }
                Does::Complains(bytes) => {
                    self.running[at].output.complains(&bytes);
                    continue;
                }
                Does::IsRefused(host) => {
                    // Each once and so many of them, as the keeper says them.
                    let hosts = &mut self.running[at].refused_hosts;
                    let is_new = hosts.iter().all(|it| it.host != host);
                    if is_new && hosts.len() < MAX_REFUSED_HOSTS {
                        hosts.push(RefusedHost {
                            host: host.to_owned(),
                            reason: HostReason::NotNamed,
                        });
                    }
                    continue;
                }
                Does::Exits(code) => Exit {
                    code: Some(code),
                    ..Exit::default()
                },
                Does::Dies => Exit::by("SIGKILL"),
                Does::Starves(memory) => Exit {
                    memory: Some(memory),
                    ..Exit::by("SIGKILL")
                },
            };
            self.exited(at, now, exit);
            self.gone(at);
        }
    }

    fn hears(&mut self, at: usize, now: u64, hear: impl FnOnce(&mut Running) -> Vec<Does>) {
        let does = hear(&mut self.running[at]);
        self.does(at, now, does);
    }

    /// Whether a message of `of` reaches an owner that runs at exactly it.
    fn standing(&self, of: &OwnerVersion) -> Refusal<&Routed> {
        let routed = self.owners.get(&of.owner);
        let routed = routed.ok_or(Refused::from(Code::UnknownOwner))?;
        let at = |of: &OwnerVersion| (of.generation, of.epoch);
        match at(of).cmp(&at(&routed.version)) {
            std::cmp::Ordering::Less => refused(Code::StaleEpoch),
            std::cmp::Ordering::Greater => refused(Code::EpochAhead),
            std::cmp::Ordering::Equal if routed.lapsed => refused(Code::Lapsed),
            std::cmp::Ordering::Equal => Ok(routed),
        }
    }

    fn retire(&mut self, owner: &Owner, now: u64) -> Option<OwnerVersion> {
        let version = self.owners.remove(owner)?.version;
        for at in 0..self.running.len() {
            if self.running[at].start.of != version {
                continue;
            }
            if self.running[at].is_live() {
                self.end(at, now, Cause::Other);
            } else {
                self.running[at].forgotten = true;
            }
        }
        Some(version)
    }

    fn sync(&mut self, generation: u64, sync: Sync, opened: Opening, now: u64) -> Refusal<Synced> {
        let owner = sync.of.owner.clone();
        let version = OwnerVersion {
            owner: owner.clone(),
            generation,
            epoch: sync.of.epoch,
        };
        let lease_end = now + sync.lease_ms;
        if let Some(routed) = self.owners.get_mut(&owner) {
            let at = |of: &OwnerVersion| (of.generation, of.epoch);
            match at(&version).cmp(&at(&routed.version)) {
                std::cmp::Ordering::Less => return refused(Code::StaleEpoch),
                std::cmp::Ordering::Equal => {
                    if !is_same(&routed.sync.programs, &sync.programs) {
                        return refused(Code::Conflict);
                    }
                    if routed.lapsed {
                        return refused(Code::Lapsed);
                    }
                    routed.lease_end = lease_end;
                    routed.sync.idle_ms = sync.idle_ms;
                    routed.sync.athanor_memory_bytes = sync.athanor_memory_bytes;
                    return Ok(self.synced(&owner));
                }
                std::cmp::Ordering::Greater => {}
            }
        }
        let environment = opened(&version, &sync).ok_or(Refused::from(Code::BadRequest))?;
        self.retire(&owner, now);
        self.owners.insert(
            owner.clone(),
            Routed {
                version,
                sync,
                environment,
                lease_end,
                lapsed: false,
                crashes: BTreeMap::new(),
                failed: BTreeSet::new(),
                restarts: BTreeMap::new(),
            },
        );
        Ok(self.synced(&owner))
    }

    fn synced(&self, owner: &Owner) -> Synced {
        let programs = self.owners.get(owner).map(|routed| {
            let programs = routed.sync.programs.iter();
            let one = |it: &Program| ProgramSummary {
                name: it.name.clone(),
                state: self.program_state(routed, &it.name),
            };
            programs.map(one).collect()
        });
        Synced {
            state: OwnerState::Running,
            programs: programs.unwrap_or_default(),
        }
    }

    fn running_of(&self, routed: &Routed, program: &str) -> impl Iterator<Item = &Running> {
        self.running.iter().filter(move |it| {
            it.start.of == routed.version && it.start.process.program == program && !it.forgotten
        })
    }

    fn program_state(&self, routed: &Routed, program: &str) -> ProgramState {
        let mut running = self.running_of(routed, program);
        if routed.failed.iter().any(|gate| gate.program == program) {
            ProgramState::Failed
        } else if running.any(|it| it.stage == Stage::Running) {
            ProgramState::Running
        } else {
            ProgramState::Idle
        }
    }

    fn report(&self, owner: &Owner, now: u64) -> Option<OwnerReport> {
        let routed = self.owners.get(owner)?;
        let program = |program: &Program| {
            let name = &program.name;
            let running: Vec<&Running> = self.running_of(routed, name).collect();
            // It has what the latest wrote though that is forgotten.
            let mut ever = self
                .running
                .iter()
                .filter(|it| it.start.of == routed.version && it.start.process.program == *name);
            let last = ever.next_back().map(|it| &it.output);
            let restarts = routed.restarts.get(name);
            let homes: BTreeSet<&String> = running
                .iter()
                .filter_map(|it| it.start.process.home_id.as_ref())
                .collect();
            let measured: Vec<u64> = homes
                .into_iter()
                .filter_map(|id| self.homes.get(id)?.bytes)
                .collect();
            let (errors, most) = match program.folder {
                Folder::Scratch => {
                    let stderr_tail = last.map(Output::stderr_tail).unwrap_or_default();
                    (Reported::Scratch { stderr_tail }, None)
                }
                Folder::Kept { max_bytes, .. } => {
                    let stderr_bytes = last.map(|it| it.stderr_bytes).unwrap_or_default();
                    (Reported::Kept { stderr_bytes }, max_bytes)
                }
            };
            let is_over = |bytes: &u64| most.is_some_and(|most| *bytes >= most);
            ProgramReport {
                name: name.clone(),
                state: self.program_state(routed, name),
                restarts: restarts.map_or(0, |(count, _)| *count),
                error: restarts.map(|(_, why)| why.clone()),
                errors,
                home_bytes: (!measured.is_empty()).then(|| measured.iter().sum()),
                over_cap: measured.iter().any(is_over),
                sessions: running
                    .iter()
                    .filter(|it| it.stage == Stage::Running)
                    .count() as u64,
            }
        };
        Some(OwnerReport {
            of: routed.version.clone(),
            state: if routed.lapsed {
                OwnerState::Draining
            } else {
                OwnerState::Running
            },
            lease_ms_left: routed.lease_end.saturating_sub(now) * u64::from(!routed.lapsed),
            programs: routed.sync.programs.iter().map(program).collect(),
            vm: None,
        })
    }

    /// What the keeper says of the VM that `of`, of `home`, runs in, for `nonce`.
    fn attested(
        &mut self,
        home: HomeId,
        of: &OwnerVersion,
        nonce: &DrawnId,
    ) -> Refusal<Option<Attested>> {
        if let Some(said) = self.attests.pop_front() {
            return said.ok_or(Code::Unavailable.into());
        }
        let athanor = &of.owner.athanor;
        if self.gives_vms && !self.vms.contains_key(athanor) {
            let [disk, id] = [1, 2].map(|what| {
                let own = Digest::of(format!("{what} {athanor}").as_bytes());
                DrawnId::read(&own.hex()[..32]).expect("it is hexadecimal")
            });
            let vm = Vm {
                disk,
                checkpoint: 0,
                id,
            };
            self.vms.insert(athanor.clone(), vm);
        }
        let Some(vm) = self.vms.get(athanor).filter(|_| self.hides.is_none()) else {
            return Ok(None);
        };
        if let Some(said) = self.said.get(athanor).filter(|_| self.repeats) {
            return Ok(Some(said.clone()));
        }
        let said = attested::Of {
            home,
            athanor,
            service: &self.began.read_by.service,
            boot: &self.began.boot,
            generation: of.generation,
            nonce,
        };
        let statement = attested::statement(vm, said).expect("its facts have lines");
        let said = Attested {
            vm: vm.clone(),
            signature: Locus::new(self.signs).signs(&statement),
        };
        self.said
            .entry(athanor.clone())
            .or_insert_with(|| said.clone());
        Ok(Some(said))
    }

    /// Whether `bytes` measured of a home are as many as a program's may be.
    fn is_over_cap(&self, program: &Program, home_id: &str) -> bool {
        let Folder::Kept {
            max_bytes: Some(most),
            ..
        } = program.folder
        else {
            return false;
        };
        let bytes = self.homes.get(home_id).and_then(|home| home.bytes);
        bytes.is_some_and(|bytes| bytes >= most)
    }

    /// Whether an open of `athanor`, in the home it names where it names one,
    /// is being prepared.
    fn is_preparing(&self, athanor: &str, home_id: Option<&str>) -> bool {
        self.running.iter().any(|it| {
            it.stage == Stage::Preparing
                && it.start.of.owner.athanor == athanor
                && home_id.is_none_or(|id| it.start.process.home_id.as_deref() == Some(id))
        })
    }

    /// One look at an open, whose place among those that wait is `ticket`'s.
    fn step(
        &mut self,
        of: &OwnerVersion,
        open: &Open,
        ticket: &mut Option<u64>,
        now: u64,
        part: impl FnOnce(&str) -> Box<dyn Plays>,
    ) -> Refusal<Step> {
        let routed = self.standing(of)?;
        let process = &open.process;
        let programs = &routed.sync.programs;
        let program = programs.iter().find(|it| it.name == process.program);
        let program = program.ok_or(Refused::from(Code::UnknownProgram))?.clone();
        let is_kept = matches!(program.folder, Folder::Kept { .. });
        if is_kept != process.home_id.is_some() || open.packs.is_some() && !program.packs {
            return refused(Code::BadRequest);
        }
        if self.removing.contains(&of.owner.athanor) {
            return refused(Code::Unavailable);
        }
        let gate = Gate::of(&of.owner, process);
        if routed.failed.contains(&gate) {
            return refused(Code::ProgramFailed);
        }
        let is_over = self.over.contains(&(of.clone(), process.clone()));
        if !process.lifetime.is_of(&self.began.boot) || is_over {
            return refused(Code::LifetimeOver);
        }
        if let Some(at) = self.position(of, process) {
            let running = &mut self.running[at];
            if running.stage != Stage::Running {
                return Ok(Step::Joins(at));
            }
            running.last_used = now;
            return Ok(Step::Opened(Opened {
                session: running.session.clone(),
                resumed: true,
                is_over: false,
                vm: None,
            }));
        }
        let waits = |state: &mut Self, ticket: &mut Option<u64>| {
            if ticket.is_none() {
                state.tickets += 1;
                *ticket = Some(state.tickets);
                state.held.push((gate.clone(), state.tickets));
            }
            Ok(Step::Waits)
        };
        let is_held = self
            .running
            .iter()
            .any(|it| it.is_live() && it.gate() == gate);
        let first = self.held.iter().find(|(held, _)| *held == gate);
        let is_behind = first.is_some_and(|(_, first)| Some(*first) != *ticket);
        if is_held || is_behind {
            return waits(self, ticket);
        }
        if let Some(home_id) = &process.home_id {
            if self.is_over_cap(&program, home_id) {
                return refused(Code::HomeOverCap);
            }
            match self.homes.get(home_id) {
                Some(home) if home.athanor != of.owner.athanor => {
                    return refused(Code::BadRequest);
                }
                Some(home) if home.changing => return refused(Code::Unavailable),
                _ => {}
            }
        }
        let its = |it: &&mut Running| it.start.of == *of && !it.forgotten;
        if self.running.iter_mut().filter(its).count() >= MAX_SESSIONS {
            let mut gone = self.running.iter_mut().filter(its);
            if let Some(oldest) = gone.find(|it| it.stage == Stage::Gone) {
                oldest.forgotten = true;
            } else {
                let resting = (0..self.running.len()).filter(|at| {
                    let it = &self.running[*at];
                    it.start.of == *of && it.stage == Stage::Running && it.cause.is_none()
                });
                let resting = resting.filter_map(|at| Some((self.running[at].rests?, at)));
                let Some((_, longest)) = resting.min() else {
                    return refused(Code::Capacity);
                };
                self.end(longest, now, Cause::Room);
                return waits(self, ticket);
            }
        }
        if let Some(ticket) = ticket.take() {
            self.held.retain(|(_, held)| *held != ticket);
        }
        let backoff = self.backoff(of, &gate);
        let start = self.start_of(of, open, &program);
        self.minted += 1;
        let output = Output::new(process.mode, self.secrets_of(&of.owner), self.keeps);
        self.running.push(Running {
            session: format!("ss_{:032x}", self.minted),
            stage: if backoff > now {
                Stage::Waiting
            } else {
                Stage::Preparing
            },
            refused: None,
            cause: None,
            ended: Ended {
                exit_code: None,
                ended_by: None,
                errors: None,
            },
            output,
            plays: part(&program.command),
            told: Vec::new(),
            read_to: None,
            last_used: now,
            rests: None,
            refused_hosts: Vec::new(),
            too_long: false,
            forgotten: false,
            start,
        });
        if let Some(home_id) = &process.home_id {
            let home = self.homes.entry(home_id.clone());
            home.or_insert_with(|| Home::of(&of.owner.athanor)).made = true;
        }
        self.asked.places += 1;
        Ok(Step::Starts(self.running.len() - 1))
    }

    /// The process of a lifetime that is not over.
    fn position(&self, of: &OwnerVersion, process: &Process) -> Option<usize> {
        let live = |it: &Running| it.is_live() && it.is(of, process);
        self.running.iter().position(live)
    }

    /// When the next process of a key may start, after its last crash.
    fn backoff(&self, of: &OwnerVersion, gate: &Gate) -> u64 {
        let owner = self.owners.get(&of.owner);
        let crashes = owner.and_then(|it| it.crashes.get(gate));
        let Some((last, count)) = crashes.and_then(|it| Some((it.last()?, it.len()))) else {
            return 0;
        };
        let wait = RESTART_BACKOFF_MS[count.min(RESTART_BACKOFF_MS.len()) - 1];
        last + wait
    }

    fn secrets_of(&self, owner: &Owner) -> Vec<String> {
        let owner = self.owners.get(owner);
        owner.map(|it| secrets(&it.environment)).unwrap_or_default()
    }

    fn start_of(&self, of: &OwnerVersion, open: &Open, program: &Program) -> Start {
        let owner = self.owners.get(&of.owner);
        let variables = owner.and_then(|it| it.environment.get(&program.name));
        let variables = variables.filter(|_| !open.apart);
        let mut environment = variables.cloned().unwrap_or_default();
        if open.process.mode == Mode::Terminal {
            let term = environment.entry("TERM".to_owned());
            term.or_insert_with(|| TERMINAL_TYPE.to_owned());
        }
        Start {
            of: of.clone(),
            process: open.process.clone(),
            command: program.command.clone(),
            argv: open.argv.clone(),
            environment,
            size: open.size,
            packs: open.packs,
            apart: open.apart,
        }
    }

    /// The process a message names among its owner's, spoken to as it is.
    fn reach(&mut self, of: &OwnerVersion, session: &str, mode: Mode, now: u64) -> Refusal<usize> {
        self.standing(of)?;
        let is_it = |it: &Running| {
            it.session == session
                && it.start.of == *of
                && !it.forgotten
                && it.refused.is_none()
                && it.stage >= Stage::Running
        };
        let at = self.running.iter().position(is_it);
        let at = at.ok_or(Refused::from(Code::UnknownSession))?;
        if self.running[at].start.process.mode != mode {
            return refused(Code::BadRequest);
        }
        self.running[at].last_used = now;
        Ok(at)
    }

    fn written(&self, at: usize) -> Written {
        let running = &self.running[at];
        if running.stage == Stage::Running {
            Written::Running
        } else {
            Written::Ended(running.ended.ended_by)
        }
    }

    fn packs(&self, of: &OwnerVersion, process: &Process, puts: bool) -> Refusal<Option<Digest>> {
        let routed = self.standing(of)?;
        let program = routed
            .sync
            .programs
            .iter()
            .find(|it| it.name == process.program);
        if !program.ok_or(Refused::from(Code::UnknownProgram))?.packs {
            return refused(Code::BadRequest);
        }
        let live = self.position(of, process);
        let is_over = self.over.contains(&(of.clone(), process.clone()));
        if !process.lifetime.is_of(&self.began.boot) || is_over || puts && live.is_some() {
            return refused(Code::LifetimeOver);
        }
        Ok(live.and_then(|at| self.running[at].start.packs))
    }

    /// Spends a nonce for as long as its header could verify, if its version
    /// has not spent it.
    fn spend(&mut self, header: &InvokeHeader, now: u64) -> Refusal<()> {
        let spent = self.nonces.entry(header.of.clone()).or_default();
        spent.retain(|_, until| *until >= now);
        if spent.contains_key(&header.nonce) {
            return refused(Code::Replay);
        }
        if spent.len() >= MAX_NONCES {
            return refused(Code::NonceCacheFull);
        }
        spent.insert(header.nonce.clone(), header.ts + WINDOW_MS);
        Ok(())
    }

    fn unspend(&mut self, header: &InvokeHeader) {
        if let Some(spent) = self.nonces.get_mut(&header.of) {
            spent.remove(&header.nonce);
        }
    }

    /// Each kept home that is on a disk.
    pub(super) fn kept(&self) -> Vec<KeptHome> {
        let made = self.homes.iter().filter(|(_, home)| home.made);
        let kept = made.map(|(home_id, home)| KeptHome {
            athanor: home.athanor.clone(),
            home_id: home_id.clone(),
        });
        kept.collect()
    }

    #[cfg(test)]
    pub(super) fn homes_are(&mut self, homes: impl Iterator<Item = KeptHome>) {
        for home in homes {
            let mut one = Home::of(&home.athanor);
            one.made = true;
            self.homes.insert(home.home_id, one);
        }
    }
}

/// What a sync's environment opens to, for the version it names.
type Opening<'o> = &'o dyn Fn(&OwnerVersion, &Sync) -> Option<BTreeMap<String, Variables>>;

/// Whether two syncs define the same programs, whatever order the variables
/// of one are in.
fn is_same(one: &[Program], other: &[Program]) -> bool {
    let sorted = |program: &Program| {
        let mut program = program.clone();
        program.env_names.sort_unstable();
        program
    };
    one.iter().map(sorted).eq(other.iter().map(sorted))
}

/// How a process ended by itself.
#[derive(Debug, Clone, Default)]
pub(super) struct Exit {
    pub(super) code: Option<u8>,
    pub(super) signal: Option<String>,
    pub(super) memory: Option<EndedBy>,
}

impl Exit {
    fn by(signal: &str) -> Self {
        Self {
            signal: Some(signal.to_owned()),
            ..Self::default()
        }
    }
}

impl Service {
    /// What a service has of a home that started at `at`, in Unix
    /// milliseconds, as `boot`: nothing yet.
    pub(super) fn new(
        key: Option<BackendsKey>,
        began: Arc<Began>,
        at: u64,
        parts: Arc<Mutex<Parts>>,
    ) -> Self {
        Self {
            key,
            state: Mutex::new(State::new(began, 1)),
            parts,
            changed: watch::Sender::new(()),
            started: (Instant::now(), at),
            advanced: AtomicU64::new(0),
        }
    }

    pub(super) fn now(&self) -> u64 {
        let (started, at) = self.started;
        let since = started.elapsed().as_millis() as u64;
        at + since + self.advanced.load(Ordering::Relaxed)
    }

    /// The state as it stands now.
    pub(super) fn state(&self) -> MutexGuard<'_, State> {
        let mut state = lock(&self.state);
        state.settle(self.now());
        state
    }

    /// Tells whoever waits that something changed.
    pub(super) fn changes(&self) {
        self.changed.send_replace(());
    }

    pub(super) fn advance(&self, by: Duration) {
        self.advanced
            .fetch_add(by.as_millis() as u64, Ordering::Relaxed);
        self.changes();
    }

    /// Starts again, as another start of the service that holds nothing.
    pub(super) fn restart(&self, began: Arc<Began>) {
        let mut state = lock(&self.state);
        let starts = state.starts + 1;
        let uids = state.uids;
        *state = State::new(began, starts);
        state.uids = uids;
        drop(state);
        self.changes();
    }

    pub(super) fn parts(&self) -> MutexGuard<'_, Parts> {
        lock(&self.parts)
    }

    fn part(&self, command: &str) -> Box<dyn Plays> {
        let part = self.parts().get(command).cloned();
        part.map_or_else(|| Box::new(|_: Heard<'_>| Vec::new()) as _, |part| part())
    }

    /// Waits until `look` finds what it looks for in the state, or its lease
    /// clock is past `until`. None once the service started again.
    pub(super) async fn until<T>(
        &self,
        until: Option<u64>,
        mut look: impl FnMut(&mut State, u64) -> Option<T>,
    ) -> Option<Result<T, ()>> {
        let mut changed = self.changed.subscribe();
        let starts = lock(&self.state).starts;
        loop {
            changed.mark_unchanged();
            let now = self.now();
            let due = {
                let mut state = lock(&self.state);
                if state.starts != starts {
                    return None;
                }
                state.settle(now);
                if let Some(found) = look(&mut state, now) {
                    return Some(Ok(found));
                }
                state.due()
            };
            if until.is_some_and(|until| until <= now) {
                return Some(Err(()));
            }
            let next = due.into_iter().chain(until).min();
            let sleep = async {
                match next {
                    Some(next) => tokio::time::sleep(Duration::from_millis(next - now)).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                _ = changed.changed() => {}
                () = sleep => {}
            }
        }
    }

    /// What the keeper says of the next work of `operation`, by `until`.
    async fn keeper(&self, operation: Operation, until: Option<u64>) -> Option<Refusal<()>> {
        let says = {
            let mut state = lock(&self.state);
            state.says.get_mut(&operation).and_then(VecDeque::pop_front)
        };
        match says {
            None | Some(Says::Goes) => Some(Ok(())),
            Some(Says::Refuses(refused)) => Some(Err(refused)),
            Some(Says::Waits) => {
                let went = self.until(until, |state, _| {
                    state.let_go.get_mut(&operation)?.pop_front()
                });
                Some(went.await?.unwrap_or(refused(Code::Unavailable)))
            }
        }
    }

    pub(super) fn lets_go(&self, operation: Operation, how: Refusal<()>) {
        let mut state = lock(&self.state);
        state.let_go.entry(operation).or_default().push_back(how);
        drop(state);
        self.changes();
    }

    /// What is decided of a request before its body is read: where it goes,
    /// and whether its header is one the service hears now.
    pub(super) fn admits(
        &self,
        now: u64,
        method: &str,
        path: &str,
        auth: &[&str],
    ) -> Result<Admitted, Code> {
        let route = Route::ALL.into_iter().find(|it| it.path() == path);
        let route = route.filter(|_| method == "POST").ok_or(Code::BadRequest)?;
        if auth.len() > 1 {
            return Err(Code::Unauthorized);
        }
        if route == Route::Health {
            return Ok(Admitted::Health);
        }
        let header = auth.first().ok_or(Code::Unauthorized)?;
        let key = self.key.as_ref().ok_or(Code::Unauthorized)?;
        let mut state = self.state();
        if route == Route::Control {
            let read = control_header(key, header, now);
            let (header, body) = read.map_err(|_| Code::Unauthorized)?;
            if header.boot != state.began.boot && header.boot != NO_BOOT {
                return Err(Code::StaleBoot);
            }
            if state.mark >= Some((header.generation, header.seq)) {
                return Err(Code::StaleControl);
            }
            return Ok(Admitted::Control(header, body));
        }
        let read = invoke_header(key, header, now);
        let (header, body) = read.map_err(|_| Code::Unauthorized)?;
        if header.boot != state.began.boot {
            return Err(Code::StaleBoot);
        }
        if route == Route::Session {
            state.standing(&header.of).map_err(|it| it.code)?;
        }
        state.spend(&header, now).map_err(|it| it.code)?;
        Ok(Admitted::Invoke(route, header, body))
    }

    /// Gives back what a request spent whose body never came to be read.
    pub(super) fn withdraw(&self, admitted: &Admitted) {
        if let Admitted::Invoke(_, header, _) = admitted {
            lock(&self.state).unspend(header);
        }
    }

    /// What a request is answered once its body is read. Nothing where the
    /// service started again meanwhile, or where its answer is to be lost.
    pub(super) async fn answers(&self, admitted: Admitted, body: &[u8]) -> Option<Answered> {
        let (operation, answered) = match admitted {
            Admitted::Health => {
                let read = read_health(body).map_err(|it| it.code().into());
                let answered = read.map(|()| Answered::done(&Healthy));
                (Operation::Health, answered)
            }
            Admitted::Control(header, hash) => {
                if Digest::of(body) != hash {
                    return Some(Answered::refused(&Code::Unauthorized.into(), false));
                }
                let control = match Control::read(body) {
                    Ok(control) => control,
                    Err(unread) => return Some(Answered::refused(&unread.code().into(), false)),
                };
                let operation = control.operation();
                self.hears(operation);
                (operation, self.control(header, control).await?)
            }
            Admitted::Invoke(route, header, hash) => {
                if Digest::of(body) != hash {
                    lock(&self.state).unspend(&header);
                    return Some(Answered::refused(&Code::Unauthorized.into(), false));
                }
                self.invoke(route, &header, body).await?
            }
        };
        let mut state = lock(&self.state);
        if let Some(at) = state.under_way.iter().position(|it| *it == operation) {
            state.under_way.remove(at);
        }
        self.changes();
        if let Some(at) = state.loses.iter().position(|it| *it == operation) {
            state.loses.remove(at);
            return None;
        }
        Some(answered.unwrap_or_else(|refused| Answered::refused(&refused, false)))
    }

    fn hears(&self, operation: Operation) {
        lock(&self.state).under_way.push(operation);
        self.changes();
    }

    async fn control(&self, header: ControlHeader, control: Control) -> Option<Refusal<Answered>> {
        let is_hello = matches!(control, Control::Hello { .. });
        if is_hello != (header.boot == NO_BOOT) {
            return Some(refused(Code::StaleBoot));
        }
        {
            let mut state = self.state();
            let mark = Some((header.generation, header.seq));
            if state.mark >= mark {
                return Some(refused(Code::StaleControl));
            }
            state.mark = mark;
        }
        let operation = control.operation();
        // What the service decides by itself it decides at once: nothing is
        // awaited of the keeper but what a test has it say.
        let by_itself = !matches!(
            operation,
            Operation::Hello | Operation::Home | Operation::Homes | Operation::RemoveDisk
        );
        if by_itself && let Err(refused) = self.keeper(operation, None).await? {
            return Some(Err(refused));
        }
        Some(match control {
            Control::Hello {
                generation,
                opening,
            } => {
                if generation != header.generation || opening != header.opening {
                    return Some(refused(Code::BadRequest));
                }
                let said = self.keeper(operation, None).await?;
                said.map(|()| {
                    let state = self.state();
                    let scratch = state.scratch() as u64;
                    let pool = Uids {
                        size: state.uids.size,
                        free: state.uids.free.saturating_sub(scratch),
                    };
                    Answered::done(&Greeting {
                        boot: state.began.boot.clone(),
                        pool,
                        recipient: state.began.read_by.clone(),
                    })
                })
            }
            Control::Sync(sync) => {
                let mut state = self.state();
                let began = state.began.clone();
                let opened = |of: &OwnerVersion, sync: &Sync| began.opens(header.home, of, sync);
                let synced = state.sync(header.generation, sync, &opened, self.now());
                synced.map(|synced| Answered::done(&synced))
            }
            Control::Renew { lease_ms, owners } => {
                Ok(self.renew(header.generation, lease_ms, owners))
            }
            Control::Release { owners } => {
                let (mut state, now) = (self.state(), self.now());
                let mut released = Vec::new();
                for OwnerEpoch { owner, epoch } in owners {
                    let routed = state.owners.get(&owner).map(|it| &it.version);
                    let at = |it: &OwnerVersion| (it.generation, it.epoch);
                    if routed.is_some_and(|it| at(it) <= (header.generation, epoch)) {
                        released.extend(state.retire(&owner, now));
                    }
                }
                Ok(Answered::done(&Released(released)))
            }
            Control::Reconcile { keep } => {
                let (mut state, now) = (self.state(), self.now());
                let is_kept = |it: &OwnerVersion| {
                    let kept = keep
                        .iter()
                        .any(|kept| kept.owner == it.owner && kept.epoch == it.epoch);
                    kept && it.generation == header.generation
                };
                let routed = state.owners.values().map(|it| &it.version);
                let gone: Vec<Owner> = routed
                    .filter(|it| !is_kept(it))
                    .map(|it| it.owner.clone())
                    .collect();
                let released = gone.iter().filter_map(|owner| state.retire(owner, now));
                let released = released.collect();
                Ok(Answered::done(&Released(released)))
            }
            Control::Status { owners, nonce } => {
                let (mut state, now) = (self.state(), self.now());
                state.seen_again += 1;
                let mut reports = Vec::new();
                for owner in &owners {
                    let Some(mut report) = state.report(owner, now) else {
                        continue;
                    };
                    if report.programs.iter().any(|it| it.sessions > 0) {
                        let said = state.attested(header.home, &report.of, &nonce);
                        report.vm = said.unwrap_or(None);
                    }
                    reports.push(report);
                }
                let answered = Answered::done(&Statuses(reports));
                if answered.body.len() > MAX_STATUS_ANSWER_BYTES {
                    return Some(refused(Code::StatusTooLarge));
                }
                Ok(answered)
            }
            Control::Home {
                change,
                athanor,
                home_id,
                ..
            } => self.home(change, &athanor, &home_id).await?,
            Control::Homes => {
                let said = self.keeper(operation, None).await?;
                said.map(|()| Answered::done(&KeptHomes(self.state().kept())))
            }
            Control::RemoveDisk { athanor } => self.remove_disk(&athanor).await?,
        })
    }

    fn renew(&self, generation: u64, lease_ms: u64, owners: Vec<OwnerEpoch>) -> Answered {
        let (mut state, now) = (self.state(), self.now());
        let (mut renewed, mut unknown) = (Vec::new(), Vec::new());
        for of in owners {
            let routed = state.owners.get_mut(&of.owner);
            let is_it = |it: &&mut Routed| {
                (it.version.generation, it.version.epoch) == (generation, of.epoch) && !it.lapsed
            };
            match routed.filter(is_it) {
                Some(routed) => {
                    routed.lease_end = now + lease_ms;
                    renewed.push((of, OwnerState::Running));
                }
                None => unknown.push(of),
            }
        }
        Answered::done(&Renewal { renewed, unknown })
    }

    async fn home(
        &self,
        change: HomeChange,
        athanor: &str,
        home_id: &str,
    ) -> Option<Refusal<Answered>> {
        let inside = |it: &Running| {
            it.start.of.owner.athanor == athanor
                && it.start.process.home_id.as_deref() == Some(home_id)
        };
        {
            let (mut state, now) = (self.state(), self.now());
            let home = state.homes.get(home_id);
            let is_busy = home.is_some_and(|it| it.athanor != athanor || it.changing);
            let is_removed = state.removing.contains(athanor);
            if is_busy || is_removed || state.is_preparing(athanor, Some(home_id)) {
                return Some(refused(Code::Conflict));
            }
            let home = state.homes.entry(home_id.to_owned());
            home.or_insert_with(|| Home::of(athanor)).changing = true;
            state.end_all(now, Cause::Other, inside);
        }
        self.changes();
        let ended = self.until(None, |state, _| {
            let mut live = state.running.iter().filter(|it| it.is_live());
            (!live.any(inside)).then_some(())
        });
        let _ended = ended.await?;
        let said = self.keeper(Operation::Home, None).await?;
        let mut state = self.state();
        if let Some(home) = state.homes.get_mut(home_id) {
            home.changing = false;
        }
        if let Err(refused) = said {
            return Some(Err(refused));
        }
        let state = match change {
            HomeChange::Reset => {
                if let Some(home) = state.homes.get_mut(home_id) {
                    home.bytes = None;
                }
                HomeState::Empty
            }
            HomeChange::Retire => {
                state.homes.remove(home_id);
                HomeState::Absent
            }
        };
        let home_id = home_id.to_owned();
        Some(Ok(Answered::done(&HomeAnswer { home_id, state })))
    }

    async fn remove_disk(&self, athanor: &str) -> Option<Refusal<Answered>> {
        let until = self.now() + REMOVE_DISK_WAIT_MS;
        let its = |it: &Running| it.start.of.owner.athanor == athanor;
        {
            let (mut state, now) = (self.state(), self.now());
            let mut homes = state.homes.values().filter(|it| it.athanor == athanor);
            let is_changing = homes.any(|it| it.changing);
            if is_changing || state.removing.contains(athanor) || state.is_preparing(athanor, None)
            {
                return Some(refused(Code::Conflict));
            }
            state.removing.insert(athanor.to_owned());
            let owners: Vec<Owner> = state
                .owners
                .keys()
                .filter(|it| it.athanor == athanor)
                .cloned()
                .collect();
            for owner in owners {
                state.retire(&owner, now);
            }
            state.end_all(now, Cause::Other, its);
        }
        self.changes();
        let ended = self.until(Some(until), |state, _| {
            let mut live = state.running.iter().filter(|it| it.is_live());
            (!live.any(its)).then(|| state.asked.disk_removes += 1)
        });
        let said = match ended.await? {
            Ok(()) => self.keeper(Operation::RemoveDisk, Some(until)).await?,
            Err(()) => refused(Code::Unavailable),
        };
        let mut state = self.state();
        state.removing.remove(athanor);
        Some(said.map(|()| {
            state.homes.retain(|_, home| home.athanor != athanor);
            state.packs.retain(|(of, _), _| of != athanor);
            Answered::done(&DiskAnswer {
                athanor: athanor.to_owned(),
                state: DiskState::Removed,
            })
        }))
    }

    async fn invoke(
        &self,
        route: Route,
        header: &InvokeHeader,
        body: &[u8],
    ) -> Option<(Operation, Refusal<Answered>)> {
        let is_its = |of: &OwnerEpoch| of.owner == header.of.owner && of.epoch == header.of.epoch;
        if route == Route::Close {
            let close = match Close::read(body) {
                Ok(close) if is_its(&close.of) => close,
                Ok(_) => return Some((Operation::Close, refused(Code::BadRequest))),
                Err(unread) => return Some((Operation::Close, refused(unread.code()))),
            };
            self.hears(Operation::Close);
            let closed = self.close(&header.of, close.process).await?;
            return Some((Operation::Close, closed));
        }
        let session = match Session::read(body) {
            Ok(session) => session,
            // Which operation it was meant for nobody knows.
            Err(unread) => return Some((Operation::Health, refused(unread.code()))),
        };
        let operation = session.say.operation();
        if !is_its(&session.of) {
            return Some((operation, refused(Code::BadRequest)));
        }
        self.hears(operation);
        let said = self.say(header.home, &header.of, session.say).await?;
        Some((operation, said))
    }

    async fn say(&self, home: HomeId, of: &OwnerVersion, say: Say) -> Option<Refusal<Answered>> {
        let operation = say.operation();
        if operation != Operation::Open
            && !matches!(say, Say::PacksHold { .. } | Say::PacksPut { .. })
            && let Err(refused) = self.keeper(operation, None).await?
        {
            return Some(Err(refused));
        }
        Some(match say {
            Say::Open(open) => {
                let opened = self.open(of, &open).await?;
                opened.and_then(|mut opened| {
                    let mut state = self.state();
                    state.found_again += usize::from(opened.resumed);
                    opened.vm = state.attested(home, of, &open.nonce)?;
                    let running = state.running.iter();
                    let mut its = running.filter(|it| it.session == opened.session);
                    let has_ended = its.any(|it| it.stage > Stage::Running);
                    let is_said_to = state.hides == Some(true);
                    opened.is_over = opened.vm.is_none() && (has_ended || is_said_to);
                    Ok(Answered::done(&opened))
                })
            }
            Say::Send {
                session,
                lines,
                rests,
            } => self.write(of, &session, Mode::Run, |running, now| {
                if running.cause == Some(Cause::Room) {
                    return refused(Code::UnknownSession);
                }
                running.rests = rests.then(|| running.rests.unwrap_or(now));
                let mut does = Vec::new();
                for line in &lines {
                    running.told.push(line.clone().into_bytes());
                    does.extend(running.plays.hears(Heard::Line(line)));
                }
                Ok(does)
            }),
            Say::Input { session, bytes } => {
                self.write(of, &session, Mode::Terminal, |running, _| {
                    running.told.push(bytes.clone());
                    Ok(running.plays.hears(Heard::Bytes(&bytes)))
                })
            }
            Say::Resize { session, size } => {
                self.write(of, &session, Mode::Terminal, |running, _| {
                    running.start.size = Some(size);
                    Ok(running.plays.hears(Heard::Resized(size)))
                })
            }
            Say::Recv {
                session,
                after,
                max_wait_ms,
            } => {
                let read = self.read(of, &session, Mode::Run, after, max_wait_ms);
                let line = |line: &[u8]| String::from_utf8_lossy(line).into_owned();
                read.await?
                    .map(|reading| Answered::done(&mapped(&reading, line)))
            }
            Say::Output {
                session,
                after,
                max_wait_ms,
            } => {
                let read = self.read(of, &session, Mode::Terminal, after, max_wait_ms);
                read.await?.map(|reading| Answered::done(&reading))
            }
            Say::PacksHold { process, digest } => self.packs_hold(of, &process, digest).await?,
            Say::PacksPut {
                process,
                digest,
                seq,
                last,
                part,
            } => {
                let put = self.packs_put(of, &process, digest, seq, last, part);
                put.await?
            }
        })
    }

    async fn open(&self, of: &OwnerVersion, open: &Open) -> Option<Refusal<Opened>> {
        let until = self.now() + CLOSE_WAIT_MS;
        let mut ticket = None;
        let looked = self.until(Some(until), |state, now| {
            let part = |command: &str| self.part(command);
            match state.step(of, open, &mut ticket, now, part) {
                Ok(Step::Waits) => None,
                stepped => Some(stepped),
            }
        });
        let looked = looked.await;
        if let Some(ticket) = ticket {
            self.state().held.retain(|(_, held)| *held != ticket);
            self.changes();
        }
        let (at, resumed) = match looked? {
            Ok(Err(refused)) => return Some(Err(refused)),
            Ok(Ok(Step::Opened(opened))) => return Some(Ok(opened)),
            Ok(Ok(Step::Joins(at))) => (at, true),
            Ok(Ok(Step::Starts(at))) => {
                self.changes();
                let started = self.start(at).await?;
                let mut state = self.state();
                if let Err(refused) = started {
                    let running = &mut state.running[at];
                    running.refused = Some(refused);
                    running.forgotten = true;
                    state.gone(at);
                }
                drop(state);
                self.changes();
                (at, false)
            }
            Ok(Ok(Step::Waits)) | Err(()) => return Some(refused(Code::Unavailable)),
        };
        let opened = self.until(None, |state, _| {
            let running = &state.running[at];
            if let Some(refused) = &running.refused {
                return Some(Err(refused.clone()));
            }
            (running.stage >= Stage::Running).then(|| {
                Ok(Opened {
                    session: running.session.clone(),
                    resumed,
                    is_over: false,
                    vm: None,
                })
            })
        });
        Some(opened.await?.unwrap_or(refused(Code::Unavailable)))
    }

    /// Starts the process at `at`, unless the service ends it first or the
    /// keeper refuses it.
    async fn start(&self, at: usize) -> Option<Refusal<()>> {
        let ends = |state: &State| {
            let cause = state.running[at].cause?;
            Some(refused::<()>(if cause == Cause::Closed {
                Code::LifetimeOver
            } else {
                Code::Unavailable
            }))
        };
        let backoff = {
            let state = self.state();
            let running = &state.running[at];
            state.backoff(&running.start.of, &running.gate())
        };
        let waited = self.until(Some(backoff), |state, _| ends(state)).await?;
        if let Ok(ended) = waited {
            return Some(ended);
        }
        self.state().running[at].stage = Stage::Preparing;
        self.changes();
        let said = self.keeper(Operation::Open, None).await?;
        let (mut state, now) = (self.state(), self.now());
        if let Some(ended) = ends(&state) {
            return Some(ended);
        }
        if let Err(refused) = said {
            return Some(Err(refused));
        }
        if state.running[at].start.process.home_id.is_none()
            && state.scratch() as u64 > state.uids.free
        {
            return Some(refused(Code::Capacity));
        }
        state.asked.spawns += 1;
        let running = &mut state.running[at];
        running.stage = Stage::Running;
        running.last_used = now;
        state.hears(at, now, |running| {
            let start = running.start.clone();
            running.plays.hears(Heard::Started(&start))
        });
        Some(Ok(()))
    }

    /// Hands something to a process, and answers whether it runs after it.
    fn write(
        &self,
        of: &OwnerVersion,
        session: &str,
        mode: Mode,
        hands: impl FnOnce(&mut Running, u64) -> Refusal<Vec<Does>>,
    ) -> Refusal<Answered> {
        let (mut state, now) = (self.state(), self.now());
        let at = state.reach(of, session, mode, now)?;
        if state.running[at].stage == Stage::Running {
            let does = hands(&mut state.running[at], now)?;
            state.does(at, now, does);
        }
        Ok(Answered::done(&state.written(at)))
    }

    async fn read(
        &self,
        of: &OwnerVersion,
        session: &str,
        mode: Mode,
        after: u64,
        max_wait_ms: u64,
    ) -> Option<Refusal<Reading<Vec<u8>>>> {
        let now = self.now();
        let reached = {
            let mut state = self.state();
            let reached = state.reach(of, session, mode, now);
            reached.inspect(|at| {
                let read_to = &mut state.running[*at].read_to;
                *read_to = (*read_to).max(Some(after));
            })
        };
        let at = match reached {
            Ok(at) => at,
            Err(refused) => return Some(Err(refused)),
        };
        self.changes();
        let ready = self.until(Some(now + max_wait_ms), |state, _| {
            let running = &state.running[at];
            let is_ready = running.output.is_past(after) || running.stage >= Stage::Ended;
            is_ready.then_some(())
        });
        let is_ready = ready.await?.is_ok();
        let mut state = self.state();
        let running = &mut state.running[at];
        let (entries, _, dropped) = running.output.take(after, ANSWERS);
        let mut reading = Reading {
            entries: if is_ready { entries } else { Vec::new() },
            dropped,
            refused_hosts: running.refused_hosts.clone(),
            ended: None,
        };
        // Its end is told with the last of what it wrote, and not before: who is
        // told of it reads no more.
        let is_over = running.stage >= Stage::Ended;
        if is_over && !running.output.is_past(reading.past(after)) {
            reading.ended = Some(running.ended.clone());
        }
        Some(Ok(reading))
    }

    async fn packs_hold(
        &self,
        of: &OwnerVersion,
        process: &Process,
        digest: Digest,
    ) -> Option<Refusal<Answered>> {
        let live = match self.state().packs(of, process, false) {
            Ok(live) => live,
            Err(refused) => return Some(Err(refused)),
        };
        if let Some(live) = live {
            return Some(Ok(Answered::done(&PacksHeld::Held(live))));
        }
        if let Err(refused) = self.keeper(Operation::PacksHold, None).await? {
            return Some(Err(refused));
        }
        let mut state = self.state();
        state.asked.packs += 1;
        let held = state
            .packs
            .contains_key(&(of.owner.athanor.clone(), digest));
        let held = if held {
            PacksHeld::Held(digest)
        } else {
            PacksHeld::Missing
        };
        Some(Ok(Answered::done(&held)))
    }

    async fn packs_put(
        &self,
        of: &OwnerVersion,
        process: &Process,
        digest: Digest,
        seq: u64,
        last: bool,
        part: Vec<u8>,
    ) -> Option<Refusal<Answered>> {
        if let Err(refused) = self.state().packs(of, process, true) {
            return Some(Err(refused));
        }
        if let Err(refused) = self.keeper(Operation::PacksPut, None).await? {
            return Some(Err(refused));
        }
        let mut state = self.state();
        state.asked.packs += 1;
        let athanor = of.owner.athanor.clone();
        let under_way = state.putting.remove(&athanor);
        let (next, mut taken) = match under_way {
            Some(it) if seq == 0 => {
                state.putting.insert(athanor, it);
                return Some(refused(Code::PacksBusy));
            }
            Some((put, next, taken)) if put == digest => (next, taken),
            _ => (0, Vec::new()),
        };
        if seq != next {
            return Some(refused(Code::PacksRefused));
        }
        taken.extend(part);
        Some(Ok(Answered::done(&if last {
            state.packs.insert((athanor, digest), taken);
            PacksTaken::Held(digest)
        } else {
            state.putting.insert(athanor, (digest, next + 1, taken));
            PacksTaken::Taken
        })))
    }

    async fn close(&self, of: &OwnerVersion, process: Process) -> Option<Refusal<Answered>> {
        let until = self.now() + CLOSE_WAIT_MS;
        let at = {
            let (mut state, now) = (self.state(), self.now());
            // No other start of the service holds anything of it.
            if !process.lifetime.is_of(&state.began.boot) {
                return Some(Ok(Answered::done(&Closed)));
            }
            let at = state.position(of, &process);
            state.over.insert((of.clone(), process));
            if let Some(at) = at {
                state.end(at, now, Cause::Closed);
            }
            at
        };
        self.changes();
        let gone = self.until(Some(until), |state, _| {
            let is_live = at.is_some_and(|at| state.running[at].is_live());
            (!is_live).then_some(())
        });
        if gone.await?.is_err() {
            return Some(refused(Code::Unavailable));
        }
        let said = self.keeper(Operation::Close, None).await?;
        Some(said.map(|()| Answered::done(&Closed)))
    }

    /// A test has the process `session` do something by itself.
    pub(super) fn has(&self, session: &str, does: Vec<Does>) {
        let (mut state, now) = (self.state(), self.now());
        if let Some(at) = state.running.iter().position(|it| it.session == session) {
            state.does(at, now, does);
        }
        drop(state);
        self.changes();
    }
}

impl State {
    /// The processes that hold an identity of the service's own.
    fn scratch(&self) -> usize {
        let holds = |it: &&Running| {
            it.is_live() && it.stage > Stage::Waiting && it.start.process.home_id.is_none()
        };
        self.running.iter().filter(holds).count()
    }

    /// Each process that runs, by its session's name.
    pub(super) fn starts(&self) -> Vec<(String, Start)> {
        let running = self.running.iter().filter(|it| it.stage == Stage::Running);
        running
            .map(|it| (it.session.clone(), it.start.clone()))
            .collect()
    }

    /// Whether the program of the process `session` waits for its next work.
    pub(super) fn waits(&self, session: &str) -> bool {
        let running = self.running.iter().find(|it| it.session == session);
        running.is_some_and(|it| it.rests.is_some())
    }

    /// Whether whoever reads the process `session` has all it wrote, and asked
    /// for what comes after that.
    pub(super) fn is_heard_out(&self, session: &str) -> bool {
        let mut running = self.running.iter().filter(|it| it.session == session);
        running.any(|it| it.read_to.is_some_and(|to| !it.output.is_past(to)))
    }

    /// All that was handed to the process `session`, in order.
    pub(super) fn told(&self, session: &str) -> Vec<Vec<u8>> {
        let running = self.running.iter().find(|it| it.session == session);
        running.map(|it| it.told.clone()).unwrap_or_default()
    }

    /// The packs `digest` names, if they were handed over whole for
    /// `athanor`.
    pub(super) fn packs_of(&self, athanor: &str, digest: Digest) -> Option<Vec<u8>> {
        self.packs.get(&(athanor.to_owned(), digest)).cloned()
    }

    /// A kept home was measured.
    pub(super) fn measures(&mut self, home_id: &str, bytes: u64) {
        if let Some(home) = self.homes.get_mut(home_id) {
            home.bytes = Some(bytes);
        }
    }
}

/// A reading of what the bytes of another say.
fn mapped(reading: &Reading<Vec<u8>>, read: impl Fn(&[u8]) -> String) -> Reading<String> {
    let entries = reading.entries.iter().map(|entry| Entry {
        seq: entry.seq,
        of: read(&entry.of),
    });
    Reading {
        entries: entries.collect(),
        dropped: reading.dropped,
        refused_hosts: reading.refused_hosts.clone(),
        ended: reading.ended.clone(),
    }
}

/// How a test's harness ends a process that lingers, step by step.
#[cfg(test)]
impl Service {
    pub(super) fn exits(&self, session: &str, exit: Exit) {
        let (mut state, now) = (self.state(), self.now());
        if let Some(at) = state.running.iter().position(|it| it.session == session) {
            state.exited(at, now, exit);
        }
        drop(state);
        self.changes();
    }

    pub(super) fn is_gone(&self, session: &str) {
        let mut state = self.state();
        if let Some(at) = state.running.iter().position(|it| it.session == session) {
            state.gone(at);
        }
        drop(state);
        self.changes();
    }

    /// The service lost the process it had, and ends it.
    pub(super) fn loses(&self, session: &str) {
        let (mut state, now) = (self.state(), self.now());
        if let Some(at) = state.running.iter().position(|it| it.session == session) {
            state.end(at, now, Cause::Other);
        }
        drop(state);
        self.changes();
    }

    pub(super) fn holds_nonces(&self, of: &OwnerVersion, count: usize, until: u64) {
        let spent = (0..count).map(|at| (format!("n_held_{at}"), until));
        let mut state = lock(&self.state);
        state.nonces.insert(of.clone(), spent.collect());
    }
}
