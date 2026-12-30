// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the backends service answers, read as strictly as it reads what it
//! is asked: an answer that is not whole, or has a member nobody told of, is
//! none.

use std::fmt;

use prima::b64;
use prima::digest::Digest;
use prima::json::Value;
use prima::locus::attested::Vm;
use prima::locus::pool::Held;
use prima::locus::recipient::Vouched;

use super::message::{
    CONTROL, Fields, Owner, OwnerEpoch, SESSION, STATUS_ANSWER, Unread, Why, digest, document,
    drawn, each, exact_host, home_id, named, positive, program_name, session_name, signed, text,
};
use super::{
    Code, MAX_CHUNK_BYTES, MAX_CONTROL_BYTES, MAX_LINE_BYTES, MAX_PROGRAMS, MAX_REFUSED_HOSTS,
    MAX_SESSION_BYTES, MAX_STATUS_ANSWER_BYTES, MAX_STATUS_OWNERS, OwnerVersion, STDERR_END_BYTES,
};

type Read<T> = Result<T, Unread>;

/// The most bytes an answer is read in, and what passing it is called.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Control,
    Status,
    Session,
}

/// One kind of answer.
pub trait Answer: Sized {
    const KIND: Kind = Kind::Control;
    /// The members it always has, beside its version.
    const NAMES: &'static [&'static str];
    /// Those it may have.
    const OPTIONAL: &'static [&'static str] = &[];

    /// It as `fields` say it, whose names are known to be its own.
    fn of(fields: Fields<'_>) -> Read<Self>;
}

/// The answer of its kind that `body` is.
pub fn read_answer<A: Answer>(body: &[u8]) -> Read<A> {
    let (most, what) = match A::KIND {
        Kind::Control => (MAX_CONTROL_BYTES, "answer"),
        Kind::Status => (MAX_STATUS_ANSWER_BYTES, STATUS_ANSWER),
        Kind::Session => (MAX_SESSION_BYTES, SESSION),
    };
    let value = document(body, most, what)?;
    let names = [&["version"], A::NAMES].concat();
    let fields = Fields::of_body(&value)?.exactly(&names, A::OPTIONAL)?;
    A::of(fields)
}

/// The service is there, and speaks this version of the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Healthy;

impl Answer for Healthy {
    const NAMES: &'static [&'static str] = &[];

    fn of(_: Fields<'_>) -> Read<Self> {
        Ok(Self)
    }
}

/// The identities the service has for processes that keep no home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Uids {
    pub size: u64,
    pub free: u64,
}

/// Who reads the environments the service is given: this start of it, by a
/// key it drew for itself, and which its Locus signed for as that.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadBy {
    pub key: Vouched,
    /// What the Locus is called.
    pub service: String,
}

/// Which start of the service this is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Greeting {
    pub boot: String,
    pub pool: Uids,
    pub recipient: ReadBy,
}

impl Answer for Greeting {
    const NAMES: &'static [&'static str] = &["boot", "pool", "recipient"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let boot = fields.field("boot", signed)?;
        let pool = Fields::of(fields.field("pool", Some)?, "pool")?;
        let pool = pool.exactly(&["size", "free"], &[])?;
        let recipient = Fields::of(fields.field("recipient", Some)?, "recipient")?;
        let recipient = recipient.exactly(&["public_key", "service", "signature"], &[])?;
        Ok(Self {
            boot,
            pool: Uids {
                size: pool.field("size", Value::as_integer)?,
                free: pool.field("free", Value::as_integer)?,
            },
            // Whether either is one is the teller's to say.
            recipient: ReadBy {
                key: Vouched {
                    public_key: recipient.field("public_key", signed)?,
                    signature: recipient.field("signature", signed)?,
                },
                service: recipient.field("service", signed)?,
            },
        })
    }
}

/// The owners that were let go, for a release and for a reconcile alike.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Released(pub Vec<OwnerVersion>);

impl Answer for Released {
    const NAMES: &'static [&'static str] = &["released"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let released = each(fields.list("released")?, |entry| {
            let entry = Fields::of(entry, "released")?;
            version(entry.exactly(&["athanor", "server", "g", "e"], &[])?)
        })?;
        Ok(Self(released))
    }
}

fn version(fields: Fields<'_>) -> Read<OwnerVersion> {
    Ok(OwnerVersion {
        owner: Owner::read(fields)?,
        generation: fields.field("g", positive)?,
        epoch: fields.field("e", positive)?,
    })
}

named! {
    /// Whether an owner's lease still runs.
    OwnerState {
        Running = "running",
        /// It ran out: its processes are ended, and nothing more is asked of
        /// them.
        Draining = "draining",
    }
}

named! {
    /// How a program of an owner stands.
    ProgramState {
        Idle = "idle",
        Running = "running",
        /// It ended by itself too often to be started again at this version.
        Failed = "failed",
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgramSummary {
    pub name: String,
    pub state: ProgramState,
}

/// An owner at the version it was synced at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Synced {
    pub state: OwnerState,
    pub programs: Vec<ProgramSummary>,
}

impl Answer for Synced {
    const NAMES: &'static [&'static str] = &["status", "programs"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let state = fields.field("status", OwnerState::read)?;
        let programs = programs(fields, |entry| {
            let entry = Fields::of(entry, "programs")?.exactly(&["name", "status"], &[])?;
            Ok(ProgramSummary {
                name: entry.field("name", program_name)?,
                state: entry.field("status", ProgramState::read)?,
            })
        })?;
        Ok(Self { state, programs })
    }
}

fn programs<T>(fields: Fields<'_>, read: impl FnMut(&Value) -> Read<T>) -> Read<Vec<T>> {
    let items = fields.list("programs")?;
    if items.len() > MAX_PROGRAMS {
        return Err(Unread::new(Why::TooMany, "programs"));
    }
    each(items, read)
}

/// Whose lease was renewed, and who the service runs nothing of at that
/// version.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Renewal {
    pub renewed: Vec<(OwnerEpoch, OwnerState)>,
    pub unknown: Vec<OwnerEpoch>,
}

impl Answer for Renewal {
    const NAMES: &'static [&'static str] = &["renewed", "unknown"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let renewed = each(fields.list("renewed")?, |entry| {
            let names = ["athanor", "server", "e", "state"];
            let entry = Fields::of(entry, "renewed")?.exactly(&names, &[])?;
            let of = OwnerEpoch {
                owner: Owner::read(entry)?,
                epoch: entry.field("e", positive)?,
            };
            Ok((of, entry.field("state", OwnerState::read)?))
        })?;
        Ok(Self {
            renewed,
            unknown: each(fields.list("unknown")?, OwnerEpoch::of)?,
        })
    }
}

/// What is told of the errors a program's processes wrote.
#[derive(Clone, PartialEq, Eq)]
pub enum Reported {
    /// The end of them, masked, of a program that keeps no home.
    Scratch { stderr_tail: String },
    /// How many bytes there were, of one that keeps one: they may be its
    /// person's own words.
    Kept { stderr_bytes: u64 },
}

/// How much was written, and never what.
impl fmt::Debug for Reported {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Scratch { stderr_tail } => write!(f, "a tail of {} bytes", stderr_tail.len()),
            Self::Kept { stderr_bytes } => write!(f, "{stderr_bytes} bytes"),
        }
    }
}

/// How one program of an owner fares.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgramReport {
    pub name: String,
    pub state: ProgramState,
    /// How many of its processes ended by themselves, and not well.
    pub restarts: u64,
    /// How the last of those ended.
    pub error: Option<String>,
    pub errors: Reported,
    /// What its kept homes hold, where one was measured.
    pub home_bytes: Option<u64>,
    /// Whether one of them holds more than it may.
    pub over_cap: bool,
    /// Its running processes.
    pub sessions: u64,
}

impl ProgramReport {
    fn of(value: &Value) -> Read<Self> {
        let names = ["name", "status", "restarts", "home", "over_cap", "sessions"];
        let optional = ["error", "stderr_tail", "stderr_bytes", "home_bytes"];
        let fields = Fields::of(value, "programs")?.exactly(&names, &optional)?;
        let name = fields.field("name", program_name)?;
        let state = fields.field("status", ProgramState::read)?;
        let restarts = fields.field("restarts", Value::as_integer)?;
        let error = fields.may("error", text)?;
        let is_kept = fields.field("home", |home| match home.as_text()? {
            "scratch" => Some(false),
            "kept" => Some(true),
            _ => None,
        })?;
        let other = if is_kept {
            "stderr_tail"
        } else {
            "stderr_bytes"
        };
        if fields.has(other) {
            return Err(Unread::new(Why::UnknownField, other));
        }
        let errors = if is_kept {
            Reported::Kept {
                stderr_bytes: fields.field("stderr_bytes", Value::as_integer)?,
            }
        } else {
            Reported::Scratch {
                stderr_tail: fields.field("stderr_tail", text)?,
            }
        };
        Ok(Self {
            name,
            state,
            restarts,
            error,
            errors,
            home_bytes: fields.may("home_bytes", Value::as_integer)?,
            over_cap: fields.field("over_cap", Value::as_bool)?,
            sessions: fields.field("sessions", Value::as_integer)?,
        })
    }
}

/// What the Locus says of the VM a session runs in, and its signature of that
/// (`prima::locus::attested`), unpadded base64url. Whose it is, whoever has the
/// home's Loci says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attested {
    pub vm: Vm,
    pub signature: String,
}

impl Attested {
    /// The member `vm`, where something is said of one.
    fn may(fields: Fields<'_>) -> Read<Option<Self>> {
        let Some(vm) = fields.may("vm", Some)? else {
            return Ok(None);
        };
        let names = ["disk_incarnation", "checkpoint_seq", "vm_id", "signature"];
        let said = Fields::of(vm, "vm")?.exactly(&names, &[])?;
        Ok(Some(Self {
            vm: Vm {
                disk: said.field("disk_incarnation", drawn)?,
                checkpoint: said.field("checkpoint_seq", Value::as_integer)?,
                id: said.field("vm_id", drawn)?,
            },
            signature: said.field("signature", signed)?,
        }))
    }
}

/// An owner as the service runs it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OwnerReport {
    pub of: OwnerVersion,
    pub state: OwnerState,
    pub lease_ms_left: u64,
    pub programs: Vec<ProgramReport>,
    /// What is said of the VM its sessions run in. None where they run in none,
    /// or it sleeps.
    pub vm: Option<Attested>,
}

/// Each owner asked for that the service runs. One it does not know is not
/// among them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Statuses(pub Vec<OwnerReport>);

impl Answer for Statuses {
    const KIND: Kind = Kind::Status;
    const NAMES: &'static [&'static str] = &["owners"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let owners = fields.list("owners")?;
        if owners.len() > MAX_STATUS_OWNERS {
            return Err(Unread::new(Why::TooMany, "owners"));
        }
        let owners = each(owners, |entry| {
            let names = [
                "athanor",
                "server",
                "g",
                "e",
                "state",
                "lease_ms_left",
                "programs",
            ];
            let entry = Fields::of(entry, "owners")?.exactly(&names, &["vm"])?;
            Ok(OwnerReport {
                of: version(entry)?,
                state: entry.field("state", OwnerState::read)?,
                lease_ms_left: entry.field("lease_ms_left", Value::as_integer)?,
                programs: programs(entry, ProgramReport::of)?,
                vm: Attested::may(entry)?,
            })
        })?;
        Ok(Self(owners))
    }
}

named! {
    /// How a kept home stands once it was changed.
    HomeState {
        Empty = "empty",
        Absent = "absent",
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HomeAnswer {
    pub home_id: String,
    pub state: HomeState,
}

impl Answer for HomeAnswer {
    const NAMES: &'static [&'static str] = &["home_id", "state"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        Ok(Self {
            home_id: fields.field("home_id", home_id)?,
            state: fields.field("state", HomeState::read)?,
        })
    }
}

/// One kept home, and the athanor whose disk has it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct KeptHome {
    pub athanor: String,
    pub home_id: String,
}

/// Every kept home the service has.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptHomes(pub Vec<KeptHome>);

impl Answer for KeptHomes {
    const NAMES: &'static [&'static str] = &["homes"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let homes = each(fields.list("homes")?, |entry| {
            let entry = Fields::of(entry, "homes")?.exactly(&["athanor", "home_id"], &[])?;
            Ok(KeptHome {
                athanor: entry.field("athanor", signed)?,
                home_id: entry.field("home_id", home_id)?,
            })
        })?;
        Ok(Self(homes))
    }
}

named! {
    /// How the removal of a disk stands.
    DiskState {
        /// There is none.
        Removed = "removed",
        /// What ran on it had not ended yet, and the keeper goes on.
        Removing = "removing",
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiskAnswer {
    pub athanor: String,
    pub state: DiskState,
}

impl Answer for DiskAnswer {
    const NAMES: &'static [&'static str] = &["athanor", "state"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        Ok(Self {
            athanor: fields.field("athanor", signed)?,
            state: fields.field("state", DiskState::read)?,
        })
    }
}

/// A process that runs, or did until just now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Opened {
    /// What the service calls it, for as long as this start of it lasts.
    pub session: String,
    /// Whether it ran already.
    pub resumed: bool,
    /// Whether it ended before anything was said of its VM. What it wrote is
    /// there to read.
    pub is_over: bool,
    /// What is said of the VM it runs in, once that runs. None where it runs in
    /// none.
    pub vm: Option<Attested>,
}

impl Answer for Opened {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["status", "session", "resumed"];
    const OPTIONAL: &'static [&'static str] = &["vm"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let is_over = fields.field("status", |status| match status.as_text()? {
            "running" => Some(false),
            "ended" => Some(true),
            _ => None,
        })?;
        let vm = Attested::may(fields)?;
        // Of one that ended first nothing was said.
        if is_over && vm.is_some() {
            return Err(Unread::new(Why::InvalidField, "vm"));
        }
        Ok(Self {
            session: fields.field("session", session_name)?,
            resumed: fields.field("resumed", Value::as_bool)?,
            is_over,
            vm,
        })
    }
}

named! {
    /// What the service ended a process for.
    EndedBy {
        /// Its own bound.
        Cap = "cap",
        /// A bound above its own.
        Machine = "machine",
        /// One of the two, and nothing says which.
        Either = "either",
        /// The relay stopped taking input within its write bound.
        StdinTimeout = "stdin_timeout",
    }
}

/// Whether what was written to a process reached one that runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Written {
    Running,
    Ended(Option<EndedBy>),
}

/// What memory ended a process for, where the answer says that it ended.
fn ended_by(fields: Fields<'_>, is_running: bool) -> Read<Option<EndedBy>> {
    fields.may("ended_by", |cause| {
        EndedBy::read(cause).filter(|_| !is_running)
    })
}

impl Answer for Written {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["status"];
    const OPTIONAL: &'static [&'static str] = &["ended_by"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let is_running = fields.field("status", |status| match status.as_text()? {
            "running" => Some(true),
            "ended" => Some(false),
            _ => None,
        })?;
        let ended_by = ended_by(fields, is_running)?;
        Ok(if is_running {
            Self::Running
        } else {
            Self::Ended(ended_by)
        })
    }
}

/// How a process ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ended {
    /// The status it ended itself with, where it did.
    pub exit_code: Option<u8>,
    pub ended_by: Option<EndedBy>,
    /// What it wrote of its errors, of one that is spoken to in lines. None
    /// where it wrote none.
    pub errors: Option<Reported>,
}

/// What an answer that says how a process ended says of its errors.
fn errors(fields: Fields<'_>, is_running: bool) -> Read<Option<Reported>> {
    let tail = |tail: &Value| {
        let tail = text(tail).filter(|it| it.len() <= STDERR_END_BYTES);
        tail.filter(|it| !it.is_empty() && !is_running)
    };
    let tail = fields.may("stderr_tail", tail)?;
    let bytes = |bytes: &Value| positive(bytes).filter(|_| !is_running && tail.is_none());
    let bytes = fields.may("stderr_bytes", bytes)?;
    let kept = bytes.map(|stderr_bytes| Reported::Kept { stderr_bytes });
    Ok(kept.or(tail.map(|stderr_tail| Reported::Scratch { stderr_tail })))
}

named! {
    /// Why a process did not reach a host it asked for by name.
    HostReason {
        /// It is none of those its program names.
        NotNamed = "not_named",
        /// It is one of them, and has no IPv4 address.
        NoIpv4 = "no_ipv4",
    }
}

/// A host a process asked for by name and did not reach.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RefusedHost {
    pub host: String,
    pub reason: HostReason,
}

/// One line or chunk, by its number among all of its process's.
#[derive(Clone, PartialEq, Eq)]
pub struct Entry<T> {
    pub seq: u64,
    pub of: T,
}

/// Its number, and never what it says.
impl<T> fmt::Debug for Entry<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the entry {}", self.seq)
    }
}

/// What a process wrote past where its reader was: lines, or a terminal's
/// chunks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reading<T> {
    pub entries: Vec<Entry<T>>,
    /// How many between where its reader was and the first of these are
    /// gone.
    pub dropped: u64,
    /// The hosts its process asked for by name so far and did not reach.
    pub refused_hosts: Vec<RefusedHost>,
    /// How its process ended, where it did.
    pub ended: Option<Ended>,
}

impl<T> Reading<T> {
    /// Where its reader is now, who was at `after`. Naming it next, the
    /// service lets go of all that came before.
    pub fn past(&self, after: u64) -> u64 {
        let last = self.entries.last().map(|entry| entry.seq);
        last.unwrap_or(after)
    }

    fn read(
        fields: Fields<'_>,
        name: &'static str,
        of: &'static str,
        read: impl Fn(&Value) -> Option<T>,
    ) -> Read<Self> {
        let mut last = 0;
        let entries = each(fields.list(name)?, |entry| {
            let entry = Fields::of(entry, name)?.exactly(&["seq", of], &[])?;
            // They come in the order they were written in.
            let seq = entry.field("seq", |seq| positive(seq).filter(|seq| *seq > last))?;
            last = seq;
            Ok(Entry {
                seq,
                of: entry.field(of, &read)?,
            })
        })?;
        let dropped = fields.field("dropped", Value::as_integer)?;
        let refused_hosts = refused_hosts(fields)?;
        let is_running = fields.field("running", Value::as_bool)?;
        let exit_code = fields.may("exit_code", |code| {
            let code = u8::try_from(code.as_integer()?).ok();
            code.filter(|_| !is_running)
        })?;
        let ended_by = ended_by(fields, is_running)?;
        let errors = errors(fields, is_running)?;
        Ok(Self {
            entries,
            dropped,
            refused_hosts,
            ended: (!is_running).then_some(Ended {
                exit_code,
                ended_by,
                errors,
            }),
        })
    }
}

/// The hosts an answer says a process did not reach, none where it says none.
fn refused_hosts(fields: Fields<'_>) -> Read<Vec<RefusedHost>> {
    const NAME: &str = "refused_hosts";
    if !fields.has(NAME) {
        return Ok(Vec::new());
    }
    let items = fields.list(NAME)?;
    if items.len() > MAX_REFUSED_HOSTS {
        return Err(Unread::new(Why::TooMany, NAME));
    }
    let unread = Unread::new(Why::InvalidField, NAME);
    let mut hosts: Vec<RefusedHost> = Vec::with_capacity(items.len());
    for item in items {
        let item = Fields::of(item, NAME)?.exactly(&["host", "reason"], &[]);
        let item = item.map_err(|_| unread)?;
        let host = item.field("host", exact_host).map_err(|_| unread)?;
        let reason = item.field("reason", HostReason::read);
        let reason = reason.map_err(|_| unread)?;
        if hosts.iter().any(|it| it.host == host) {
            return Err(unread);
        }
        hosts.push(RefusedHost { host, reason });
    }
    if hosts.is_empty() {
        return Err(unread);
    }
    Ok(hosts)
}

impl Answer for Reading<String> {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["lines", "dropped", "running"];
    const OPTIONAL: &'static [&'static str] = &[
        "refused_hosts",
        "exit_code",
        "ended_by",
        "stderr_tail",
        "stderr_bytes",
    ];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let line = |line: &Value| text(line).filter(|line| line.len() <= MAX_LINE_BYTES);
        Self::read(fields, "lines", "text", line)
    }
}

impl Answer for Reading<Vec<u8>> {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["chunks", "dropped", "running"];
    const OPTIONAL: &'static [&'static str] = &["refused_hosts", "exit_code", "ended_by"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        let chunk = |chunk: &Value| {
            let chunk = b64::decode_carried(chunk.as_text()?)?;
            (1..=MAX_CHUNK_BYTES)
                .contains(&chunk.len())
                .then_some(chunk)
        };
        Self::read(fields, "chunks", "bytes", chunk)
    }
}

/// The packs that are held, where the answer says that they are.
fn held(fields: Fields<'_>, other: &'static str) -> Read<Option<Digest>> {
    let is_held = fields.field("state", |state| match state.as_text()? {
        "held" => Some(true),
        state => (state == other).then_some(false),
    })?;
    match (is_held, fields.has("digest")) {
        (true, true) => fields.field("digest", digest).map(Some),
        (true, false) => Err(Unread::new(Why::MissingField, "digest")),
        (false, true) => Err(Unread::new(Why::UnknownField, "digest")),
        (false, false) => Ok(None),
    }
}

/// Whether the service has a person's packs for a process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PacksHeld {
    /// It holds these, which its open names. They are the ones asked for,
    /// but of a process that runs: that keeps those it was started with.
    Held(Digest),
    Missing,
}

impl Answer for PacksHeld {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["state"];
    const OPTIONAL: &'static [&'static str] = &["digest"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        Ok(held(fields, "missing")?.map_or(Self::Missing, Self::Held))
    }
}

/// What became of a part of a person's packs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PacksTaken {
    /// The next is awaited.
    Taken,
    /// It was the last, and they are held.
    Held(Digest),
}

impl Answer for PacksTaken {
    const KIND: Kind = Kind::Session;
    const NAMES: &'static [&'static str] = &["state"];
    const OPTIONAL: &'static [&'static str] = &["digest"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        Ok(held(fields, "taken")?.map_or(Self::Taken, Self::Held))
    }
}

/// Nothing of the lifetime is held any more, and nothing of it will be.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Closed;

impl Answer for Closed {
    const NAMES: &'static [&'static str] = &["status"];

    fn of(fields: Fields<'_>) -> Read<Self> {
        fields.field("status", |status| {
            (status.as_text() == Some("closed")).then_some(Self)
        })
    }
}

/// The service's refusal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refused {
    pub code: Code,
    /// What held the memory a process found no room in. Only a refusal for
    /// room tells, and not one for want of an identity.
    pub held: Option<Held>,
}

impl From<Code> for Refused {
    fn from(code: Code) -> Self {
        Self { code, held: None }
    }
}

impl Refused {
    pub fn read(body: &[u8]) -> Read<Self> {
        let value = document(body, MAX_CONTROL_BYTES, CONTROL)?;
        let fields = Fields::of_body(&value)?.exactly(&["version", "error"], &["held"])?;
        let code = fields.field("error", |error| {
            let name = error.as_text()?;
            Code::ALL.iter().copied().find(|it| it.name() == name)
        })?;
        if fields.has("held") && code != Code::Capacity {
            return Err(Unread::new(Why::UnknownField, "held"));
        }
        Ok(Self {
            code,
            held: fields.may("held", Held::read)?,
        })
    }
}
