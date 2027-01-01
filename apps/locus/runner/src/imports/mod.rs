// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent sees: the one world `cyfr:host/reagent@1.0.0`
//! (`wit/host.wit`), its fifteen async imports bound by one `bindgen!`,
//! the store's data a run's imports answer from, and each import. Beside
//! them a reagent gets WASI 0.2 with no standard input or output,
//! arguments, preopened directory, socket or name lookup. Its environment
//! holds one variable, `CYFR_DEFAULTS`, where its call came with any, and nothing
//! otherwise.
//!
//! **Async.** Every import is the Component Model's own async: a reagent
//! awaits several at once, and Wasmtime polls each import's future in the
//! store's event loop (`crate::engine`). An import touches the store only
//! inside its accessor's `with`, never across an await. Its first poll,
//! the code before its first await, runs at the call: there it reads its
//! arguments against their rooms and takes its permits and its argument's
//! room (`crate::budget`), or is refused at once. A guest that drops an
//! unfinished call drops its future at once; what it posted stays in the
//! relay's entry until that retires, holding its permit and room.
//!
//! **Answers.** An import answers its guest in the world's shape: `error`
//! is CYFR's alone, refused before anything was done, failed when done or
//! begun, or uncertain when CYFR's answer was lost. One that cannot answer
//! (CYFR's answer to one of its calls nested past `prima::json::MAX_DEPTH`)
//! ends the run with an `Ended`, which the attempt closes with its
//! sentence.
//!
//! **A guarded call** (an HTTP request's pin or attached fetch, a storage
//! act, a token or a secret's get) takes the run's next ask number in its
//! first poll, before any await, as an `ask` does, and carries it on every
//! post of that call (`guarded`). CYFR binds the number to the call and
//! answers `asked` while its line waits for the person: the import waits
//! on that question (`question_wait`) and posts the call again under the
//! same number, signed afresh, until CYFR answers it otherwise. A "no"
//! reaches the guest as the refusal `line_denied`.
//!
//! **What is wiped.** The runner's own copies of what a run handles are
//! cleared as they are dropped (`crate::wire::Json`, which a host call's args
//! are, the call document and the arguments built from it, `crate::engine`).
//! What a call names is plain text and freed as it is: a tool and its action,
//! a child, its function, need and connection, a request's host and
//! connection, and where the call is refused a file's path and the digest it
//! was to have, a field and a provider. So is the JSON parser's scratch
//! (`crate::wire`), and what was built already of a call's arguments where a
//! later one does not fit its type (`crate::boundary`). And two copies are
//! Wasmtime's own, which no wiping of the runner's reaches:
//! - what an import answers, a disclosed field or an access token among it,
//!   crosses to the guest as the plain values the generated binding takes,
//!   which Wasmtime lowers into the guest's memory and then frees, beside the
//!   guest's own copy;
//! - the call's arguments, which Wasmtime copies at the call
//!   (`Func::start_call_concurrent`) and frees once it has lowered them, a
//!   string among them. Secrets travel through the vault, never in a
//!   call's arguments.

pub mod ask;
pub mod clock;
pub mod events;
pub mod http;
pub mod invoke;
pub mod secrets;
pub mod storage;

use std::sync::Arc;

use prima::locus::authority::Limits;
use prima::locus::host_api::Callback;
use serde_json::Value;
use wasmtime::component::ResourceTable;
use wasmtime::{ResourceLimiter, StoreLimits, StoreLimitsBuilder};
use wasmtime_wasi::{WasiCtx, WasiCtxBuilder, WasiCtxView, WasiView};

use crate::attempt::{Host, written};
use crate::budget::{self, Budget, Permit, Room};
use crate::host::{Outcome, Reading};
use crate::relay::Connection;
use crate::wire::Json;

/// The world's bindings: every import async, able to end the run.
pub mod bindings {
    wasmtime::component::bindgen!({
        path: "../../../wit/host.wit",
        world: "cyfr:host/reagent",
        imports: { default: trappable },
    });
}

pub use bindings::cyfr::host::types::{Error, Refusal};

impl bindings::cyfr::host::types::Host for Guest {}

/// The most tables, elements a table, and instances a run's store holds
/// beside its memories. Every shipped reagent instantiates three core
/// modules with two funcref tables, the larger of 159 elements; one with
/// two libraries composed into it makes ten core instances and five
/// tables. These leave room for other toolchains while every table a run
/// can make holds at most 200,000 elements in all.
pub const MAX_TABLES: usize = 10;
pub const MAX_TABLE_ELEMENTS: usize = 20_000;
pub const MAX_INSTANCES: usize = 10;

/// The variable a guest reads its defaults by, one JSON object: what its
/// manifest leaves its person to change, as they had it when the run was
/// admitted.
pub const DEFAULTS: &str = "CYFR_DEFAULTS";

/// The defaults a call document has, as the JSON text it gives them in.
pub fn defaults(call: &[u8]) -> Option<String> {
    let members = crate::wire::members(call)?;
    let (_, at) = members.into_iter().find(|(name, _)| name == "defaults")?;
    Some(std::str::from_utf8(call.get(at)?).ok()?.to_owned())
}

/// The most handles a run's store holds (its component-handle cap), and
/// the most entries of its concurrent table (calls, streams and futures
/// pending): counts, not bytes. At Wasmtime's defaults one run held
/// 100,000 pending calls before a clean trap.
pub const MAX_HANDLES: usize = 1024;
pub const MAX_PENDING: usize = 1024;

/// A run's end that its imports decided: the attempt closes failed with
/// this sentence.
#[derive(Debug)]
pub struct Ended(pub String);

impl std::fmt::Display for Ended {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Ended {}

/// A run's end at its attempt's stop, met by a call the stop kept from
/// being posted (`crate::host::Outcome::Stopped`): the attempt closes as
/// stopped.
#[derive(Debug)]
pub struct Stopped;

impl std::fmt::Display for Stopped {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(crate::words::CANCELLED)
    }
}

impl std::error::Error for Stopped {}

/// What a run's imports answer from: the attempt's host, what it was
/// handed when it attached, and what the run's imports share while it
/// runs.
pub struct Run {
    pub host: Arc<Host>,
    /// The reagent's reference, which its events and sentences name.
    pub entry_ref: String,
    /// The limits of the node the run stands on.
    pub limits: Limits,
    /// The defaults its call came with, as JSON, where it has any.
    pub defaults: Option<String>,
    /// How many libraries its assignment says are composed into the
    /// reagent: the run holds one memory more than it.
    pub libraries: usize,
    /// The runner the run is on, which its children run on too.
    pub runner: crate::attempt::Runner,
    /// The run's permits and rooms.
    pub budget: Arc<Budget>,
    /// The number of the run's last ask or guarded call.
    pub asks: std::sync::atomic::AtomicU64,
    /// Whether a sleep of the run is pending.
    pub sleeping: std::sync::atomic::AtomicBool,
    /// The redirects the run received that its guest has not followed.
    pub hops: std::sync::Mutex<std::collections::VecDeque<http::Hop>>,
    /// The run's events, one batch in flight.
    pub events: events::Queue,
    /// The run's one opening: an answer that arrives at its import is
    /// opened and read under it, one at a time (`crate::budget`).
    pub opening: Arc<tokio::sync::Mutex<()>>,
}

impl Run {
    /// The run's next ask number, taken in an import's first poll.
    pub fn ask_no(&self) -> u64 {
        self.asks.fetch_add(1, std::sync::atomic::Ordering::AcqRel) + 1
    }

    /// A post's permit (a fetch's too when `fetch`) and its argument's
    /// room of `argument` bytes, taken now: what an import takes in its
    /// first poll, or the refusal its guest is answered.
    pub fn ticket(&self, fetch: bool, argument: u64) -> Result<Ticket, Error> {
        let permit = self.budget.permit(fetch).map_err(refused_by)?;
        let room = self.budget.room(argument).map_err(refused_by)?;
        Ok(Ticket {
            permit,
            room,
            opening: self.opening.clone(),
        })
    }
}

/// One post's permit and room, shared by the import that took them and
/// the relay entry its post sits in, and the run's opening its answer
/// waits for.
#[derive(Clone)]
pub struct Ticket {
    pub permit: Arc<Permit>,
    pub room: Arc<Room>,
    pub opening: Arc<tokio::sync::Mutex<()>>,
}

/// An answer's turn at its run's opening, held until its typed value is
/// handed to Wasmtime: the import keeps it to its return.
pub type Opening = Option<tokio::sync::OwnedMutexGuard<()>>;

impl Ticket {
    /// Wait in the run's line for the answer's `bytes`: refused when they
    /// will not come.
    pub async fn admit(&self, bytes: u64) -> Result<(), Error> {
        self.room.admit(bytes).await.map_err(refused_by)
    }
}

/// The refusal a guest is answered for a permit or room it was refused.
pub fn refused_by(why: budget::Refused) -> Error {
    match why {
        budget::Refused::Posts => refused(
            crate::words::POSTS_KIND,
            crate::words::posts_in_flight(budget::POSTS),
        ),
        budget::Refused::Fetches => refused(
            crate::words::POSTS_KIND,
            crate::words::fetches_in_flight(budget::FETCHES),
        ),
        budget::Refused::Argument => refused(
            crate::words::ROOM_KIND,
            crate::words::ARGUMENT_NO_ROOM.to_owned(),
        ),
        budget::Refused::Answer => refused(
            crate::words::ROOM_KIND,
            crate::words::ANSWER_NO_ROOM.to_owned(),
        ),
    }
}

/// CYFR's refusal of `kind`, before anything was done.
pub fn refused(kind: &str, message: impl Into<String>) -> Error {
    Error::Refused(Refusal {
        kind: kind.to_owned(),
        message: message.into(),
        remediation: None,
    })
}

/// CYFR's failure of `kind`, after the call was done or begun.
pub fn failed(kind: &str, message: impl Into<String>) -> Error {
    Error::Failed(Refusal {
        kind: kind.to_owned(),
        message: message.into(),
        remediation: None,
    })
}

/// A call whose answer was lost: `op` names what was asked.
pub fn uncertain(op: Callback) -> Error {
    Error::Uncertain(op.name().to_owned())
}

/// A run's store data.
pub struct Guest {
    wasi: WasiCtx,
    table: ResourceTable,
    limits: Bounds,
    pub(crate) run: Arc<Run>,
}

impl Guest {
    /// The store data of a run under `run`: one memory more than its
    /// libraries, all of them together at most the node's
    /// `max_memory_bytes`, and the bounds above.
    pub fn new(run: Arc<Run>) -> Guest {
        let limits = StoreLimitsBuilder::new()
            .memories(1 + run.libraries)
            .tables(MAX_TABLES)
            .table_elements(MAX_TABLE_ELEMENTS)
            .instances(MAX_INSTANCES)
            .build();
        let total = usize::try_from(run.limits.max_memory_bytes).unwrap_or(usize::MAX);
        // No standard input or output, arguments or preopened directory is
        // given, and of an environment its defaults alone; sockets and name
        // lookup are off.
        let mut wasi = WasiCtxBuilder::new();
        wasi.allow_tcp(false)
            .allow_udp(false)
            .allow_ip_name_lookup(false);
        if let Some(defaults) = &run.defaults {
            wasi.env(DEFAULTS, defaults);
        }
        let wasi = wasi.build();
        Guest {
            wasi,
            table: ResourceTable::new(),
            limits: Bounds {
                limits,
                total,
                used: 0,
                growing: 0,
                memory_refused: false,
            },
            run,
        }
    }

    /// The store's limiter.
    pub fn limiter(&mut self) -> &mut dyn ResourceLimiter {
        &mut self.limits
    }

    /// Whether the store refused the run's memories a growth past the
    /// node's `max_memory_bytes`.
    pub fn memory_refused(&self) -> bool {
        self.limits.memory_refused
    }

    /// The run the store's imports answer from.
    pub fn run(&self) -> &Arc<Run> {
        &self.run
    }
}

/// A run's store limits. Wasmtime's `StoreLimits` decides every count and
/// every table's growth, unchanged; its memory size is left unbounded, and
/// every memory's growth is decided here against one total, the node's
/// `max_memory_bytes`, across all the run's memories: a growth is allowed
/// while the sum of their sizes after it stays within the total. A
/// memory's initial size is a growth from 0, so it counts too. A growth
/// past the total is noted; one refused only by the memory's own declared
/// maximum is not, since that limit is the reagent's, not the node's. An
/// instantiation the store refuses also passes here, and fails its run
/// before any call reads the note.
struct Bounds {
    limits: StoreLimits,
    /// The node's `max_memory_bytes`, the bound of all the memories.
    total: usize,
    /// The bytes every memory holds, and the growth last allowed.
    used: usize,
    /// The bytes of the growth last allowed, until Wasmtime calls this
    /// limiter again: given back to `used` if that growth fails.
    growing: usize,
    memory_refused: bool,
}

impl ResourceLimiter for Bounds {
    fn memory_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        // The growth before this one is over: a failure is reported to
        // `memory_grow_failed` before Wasmtime grows another memory.
        self.growing = 0;
        let growth = desired.saturating_sub(current);
        let within = self.used.saturating_add(growth) <= self.total;
        let declared = maximum.is_none_or(|maximum| desired <= maximum);
        if !within {
            self.memory_refused = true;
        }
        if within && declared {
            self.used += growth;
            self.growing = growth;
        }
        Ok(within && declared)
    }

    // Wasmtime reports a failure without asking first only for a memory
    // whose pages are smaller than 64 KiB, which the engine does not
    // admit (custom page sizes are off): every failure here follows the
    // growth it allowed last.
    fn memory_grow_failed(&mut self, _error: wasmtime::Error) -> wasmtime::Result<()> {
        self.used -= std::mem::take(&mut self.growing);
        Ok(())
    }

    fn table_growing(
        &mut self,
        current: usize,
        desired: usize,
        maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        self.limits.table_growing(current, desired, maximum)
    }

    fn table_grow_failed(&mut self, error: wasmtime::Error) -> wasmtime::Result<()> {
        self.limits.table_grow_failed(error)
    }

    fn instances(&self) -> usize {
        self.limits.instances()
    }

    fn tables(&self) -> usize {
        self.limits.tables()
    }

    fn memories(&self) -> usize {
        self.limits.memories()
    }
}

impl WasiView for Guest {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

/// An outcome the run cannot go on from: CYFR's answer nested too deep,
/// or a call its attempt's stop kept from being posted.
pub fn ended(op: Callback, outcome: &Outcome) -> wasmtime::Result<()> {
    match outcome {
        Outcome::TooDeep => Err(wasmtime::Error::new(Ended(crate::words::answer_too_deep(
            op,
        )))),
        Outcome::Stopped => Err(wasmtime::Error::new(Stopped)),
        _ => Ok(()),
    }
}

/// The guarded call `op` with `call`, which carries its number `ask_no`,
/// under `ticket`: posted, and while CYFR answers it `asked`, its question
/// waited on until the person answers it and the call posted again under
/// the same number, the same body signed afresh. What ends it is the
/// guest's to be answered from: CYFR's answer to the call, or what ended a
/// wait (`ask::waited`), nothing of the call done.
pub async fn guarded(
    host: &Host,
    op: Callback,
    call: Json,
    ask_no: u64,
    ticket: &Ticket,
) -> wasmtime::Result<(Outcome, Opening)> {
    let (_, outcome, opening) = guarded_over(host, op, call, ask_no, ticket, None).await?;
    Ok((outcome, opening))
}

/// `guarded` for a call that asks for a connection's address: over https or
/// http (`secured`), whose places it waits for each time before it is posted
/// (`Relay::connection`). They are held with CYFR's answer, and let go of
/// while the person is waited for.
pub async fn guarded_over(
    host: &Host,
    op: Callback,
    call: Json,
    ask_no: u64,
    ticket: &Ticket,
    secured: Option<bool>,
) -> wasmtime::Result<(Option<Connection>, Outcome, Opening)> {
    let body = written(op, call);
    loop {
        let places = match secured {
            Some(secured) => Some(host.relay().connection(secured, host.unconnected()).await),
            None => None,
        };
        let (outcome, opening) = host.post_written(op, &body, ticket).await;
        ended(op, &outcome)?;
        if !matches!(
            outcome,
            Outcome::Answered(Reading::Line {
                refusal: "asked",
                ..
            })
        ) {
            return Ok((places, outcome, opening));
        }
        drop((places, opening));
        if let Some(unanswered) = ask::waited(host, ask_no, ticket).await? {
            return Ok((None, unanswered, None));
        }
    }
}

/// The JSON object `members` as host call args, which may carry what a guest
/// handed over: cleared when it is dropped.
pub fn args(members: impl IntoIterator<Item = (&'static str, Value)>) -> Json {
    Json::from_value(object(members))
}

/// The JSON object `members`, for a value that holds it.
pub fn object(members: impl IntoIterator<Item = (&'static str, Value)>) -> Value {
    members.into_iter().collect()
}

/// The run an import answers from, read from its store in its first poll.
pub fn run_of<T: Send + 'static>(
    accessor: &wasmtime::component::Accessor<T, wasmtime::component::HasSelf<Guest>>,
) -> Arc<Run> {
    accessor.with(|mut access| access.get().run.clone())
}
