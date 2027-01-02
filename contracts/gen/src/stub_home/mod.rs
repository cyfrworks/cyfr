// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that answers by the catalog alone (`contracts::stub-home`), for a
//! surface to be built and tested against before the crates behind it are.
//!
//! It judges a call in the Gate's own order: that there is such an
//! operation, that the arguments are its own, that such a caller may ask,
//! that a change is signed for, and that a key is one call's. What passes is
//! answered with the first of the operation's declared answers at its least,
//! as `contracts/generated/conformance/` has it, or with what a test gave.
//!
//! What only a real home knows it does not play at: whoever presents any
//! session cookie is the one person it has, whoever presents any token is that
//! person's chat, and naming a card has signed it.

mod http;
mod refusal;
pub mod session;
mod sha1;
pub mod sync;
pub mod websocket;

use std::collections::BTreeMap;
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde_json::Value;
use serde_json::value::RawValue;

pub use http::{MAX_BODY_BYTES, MAX_UNANSWERED};
pub use refusal::{CLASSES, Rejection, STAGES};

use crate::load;
use crate::model::{Case, Family, Object, Operation, Stream, Type};
use crate::shape::{self, Fault};
use session::{LANES, MAX_SOCKETS, Over, fits};

/// The files of examples, from the workspace's root.
pub const EXAMPLES: &str = "contracts/generated/conformance";

/// Who calls, by the one thing they present.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Caller {
    /// A person who is present: a session.
    Person,
    /// A chat, by the token that is its own.
    Channel,
    Nobody,
    /// An open attempt of a run, and an open step of a turn. Each acts as the
    /// person who started it, and by no surface.
    Run,
    Turn,
}

impl Caller {
    /// Where its calls come from.
    pub const fn plane(self) -> &'static str {
        match self {
            Self::Person | Self::Channel | Self::Nobody => "external",
            Self::Run => "run",
            Self::Turn => "turn",
        }
    }
}

/// How long a home waits for a kernel.
#[derive(Debug, Clone, Copy)]
pub struct Pace {
    /// For its hello.
    pub hello: Duration,
    /// For any word of it, before it is asked whether it is there.
    pub ping: Duration,
}

impl Default for Pace {
    fn default() -> Self {
        Self {
            hello: Duration::from_secs(10),
            ping: Duration::from_secs(5),
        }
    }
}

/// One call, as whoever makes it writes it.
#[derive(Debug, Clone, Copy)]
pub struct Made<'c> {
    pub name: &'c str,
    /// The arguments, as the JSON text they are.
    pub args: &'c str,
    pub idem: Option<&'c str>,
    pub confirmation: Option<&'c str>,
}

/// The declared answer as JSON text, or why there is none.
pub type Outcome = Result<String, Rejection>;

/// What a handler was given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Heard {
    pub name: String,
    pub args: String,
}

/// What a kernel is told of the home it reached.
#[derive(Debug, Clone)]
pub struct Opening {
    pub activation: String,
    pub session_id: String,
    pub session_expires: u64,
    pub app: String,
    /// The digest of its catalog.
    pub catalog: String,
    pub release: String,
}

/// What a home has of one stream.
#[derive(Debug, Clone, Default)]
pub struct Held {
    /// The last item that is not sent again.
    pub gone: u64,
    pub items: Vec<String>,
    /// Whether the right it is read by has ended.
    pub is_revoked: bool,
}

impl Held {
    /// The items after `place`, each with its own.
    fn after(&self, place: u64) -> impl Iterator<Item = (u64, &str)> {
        let items = self.items.iter().zip(self.gone + 1..);
        items
            .map(|(data, seq)| (seq, data.as_str()))
            .filter(move |(seq, _)| *seq > place)
    }
}

struct State {
    opening: Opening,
    over: Option<Over>,
    heard: Vec<Heard>,
    /// What each operation answers, until it is told otherwise.
    answers: BTreeMap<String, Outcome>,
    /// The call each key is of, and what it was answered.
    keys: BTreeMap<String, (String, Outcome)>,
    streams: BTreeMap<String, Arc<Held>>,
    /// How many sockets its one session has.
    sockets: usize,
    pace: Pace,
    /// How often anything here has changed.
    changes: u64,
}

/// Everyone who is connected, so that whoever closes the home can hang up on
/// them: a client that keeps a connection for its next request would
/// otherwise be waited for.
#[derive(Default)]
struct Connections {
    next: u64,
    /// Each with whether it is a socket, which is told that the home closes.
    open: BTreeMap<u64, (TcpStream, bool)>,
    is_closing: bool,
}

/// How long a socket has to say that the home closes.
const GOODBYE: Duration = Duration::from_millis(500);

/// One of the session's sockets, for as long as this is kept.
struct Seat<'h>(&'h StubHome);

impl Drop for Seat<'_> {
    fn drop(&mut self) {
        self.0.state().sockets -= 1;
    }
}

pub struct StubHome {
    families: Vec<Family>,
    state: Mutex<State>,
    changed: Condvar,
    connections: Mutex<Connections>,
    left: Condvar,
}

const NOT_OFFERED: (&str, &str, &str, &str) = (
    "not_found",
    "known",
    "not_offered_here",
    "This CYFR can't do that.",
);

fn refusal((class, stage, reason, message): (&str, &str, &str, &str)) -> Rejection {
    Rejection::new(class, stage, reason, message)
}

fn not_offered() -> Rejection {
    refusal(NOT_OFFERED)
}

fn malformed() -> Rejection {
    Rejection::new(
        "invalid_argument",
        "shaped",
        "arguments_malformed",
        "The call's arguments do not read.",
    )
}

/// `text`, which is JSON already.
fn raw(text: &str) -> Box<RawValue> {
    let text = RawValue::from_string(text.to_owned());
    text.unwrap_or_else(|_| RawValue::NULL.to_owned())
}

/// `value` with each `{"$repeat": [what, times]}` written out. The generator
/// wrote it, so one that says anything else is a mistake of the generator's.
pub fn spelled(value: &Value) -> Value {
    if let Some([what, times]) = value["$repeat"].as_array().map(Vec::as_slice) {
        let times = times.as_u64().and_then(|it| usize::try_from(it).ok());
        let times = times.unwrap_or_else(|| panic!("{value} is not repeated so often"));
        return match (what, what.get(0)) {
            (Value::String(text), _) => text.repeat(times).into(),
            (_, Some(item)) => vec![spelled(item); times].into(),
            _ => panic!("{what} is not repeated"),
        };
    }
    match value {
        Value::Array(items) => items.iter().map(spelled).collect(),
        Value::Object(members) => {
            let member = |(name, value): (&String, &Value)| (name.clone(), spelled(value));
            members.iter().map(member).collect()
        }
        other => other.clone(),
    }
}

/// The example of `kind` at `size` in `sizes`, as JSON text. One that is not
/// what it is an example of is no answer of a home's.
fn example(
    family: &Family,
    name: &str,
    kind: &Type,
    sizes: &Value,
    size: &str,
) -> Result<String, String> {
    let value = spelled(&sizes[size]);
    match shape::judge(family, name, kind, &value) {
        Ok(()) => Ok(value.to_string()),
        Err(why) => Err(format!("{name} at its {size} is not as declared: {why:?}")),
    }
}

/// Holds arguments to their schema, and to the calls their family wrote by
/// hand because no schema says it.
fn read(family: &Family, object: &Object, by_hand: &[Case], args: &str) -> Result<(), Rejection> {
    let value = shape::document(args).ok_or_else(malformed)?;
    let mut refused = by_hand.iter().filter(|case| !case.accepted);
    if refused.any(|case| case.args == value) {
        return Err(malformed());
    }
    shape::read(family, object, &value).map_err(|fault| match fault {
        Fault::Malformed => malformed(),
        Fault::MessageEmpty => Rejection::new(
            "invalid_argument",
            "shaped",
            "message_empty",
            "Write a message or attach a file.",
        ),
        Fault::OutOfBounds(field) => Rejection::new(
            "invalid_argument",
            "shaped",
            "argument_out_of_bounds",
            format!("{field} is outside what it may be."),
        ),
    })
}

/// Whether what is on `planes` is offered where `caller` is.
fn is_offered(planes: &[String], caller: Caller) -> bool {
    planes.iter().any(|plane| plane == caller.plane())
}

/// Whether `caller` is one that `class` admits.
fn admits(class: &str, caller: Caller) -> Result<(), Rejection> {
    match (caller, class) {
        // Whoever started one was admitted then, and it acts as them.
        (Caller::Run | Caller::Turn, _)
        | (_, "anonymous")
        | (Caller::Person, "person" | "any")
        | (Caller::Channel, "channel" | "any") => Ok(()),
        (Caller::Nobody, _) => Err(Rejection::new(
            "unauthenticated",
            "who",
            "not_signed_in",
            "Sign in first.",
        )),
        (Caller::Person | Caller::Channel, _) => Err(Rejection::new(
            "forbidden",
            "who",
            "caller_not_allowed",
            "This cannot be asked for this way.",
        )),
    }
}

/// The card that asks for the signature of the call `digest` is of: the same
/// for the same call, whoever carries it.
fn card_of(digest: &str) -> String {
    let (head, rest) = (&digest[..12], &digest[12..]);
    format!(
        "card_{}-{}-7{}-8{}-{}",
        &head[..8],
        &head[8..],
        &rest[..3],
        &rest[3..6],
        &rest[6..18]
    )
}

impl StubHome {
    /// The home of the catalog and the examples under `root`.
    pub fn read(root: &Path) -> Result<Self, String> {
        Self::of(load::catalog(root)?, load::digest(root)?, |path| {
            let text = std::fs::read_to_string(root.join(path));
            text.map_err(|why| format!("{path}: {why}"))
        })
    }

    /// The home of `families`, whose digest is `catalog` and whose examples are
    /// the texts that `file` has at the paths they are generated to.
    pub fn of(
        families: Vec<Family>,
        catalog: String,
        file: impl Fn(&str) -> Result<String, String>,
    ) -> Result<Self, String> {
        let json = |family: &Family| -> Result<Value, String> {
            let path = format!("{EXAMPLES}/{}.json", family.name);
            serde_json::from_str(&file(&path)?).map_err(|why| format!("{path}: {why}"))
        };
        let (mut answers, mut streams) = (BTreeMap::new(), BTreeMap::new());
        for family in &families {
            let examples = json(family)?;
            for op in &family.operations {
                let mut first = None;
                for (answer, kind) in &op.answers {
                    let declared = Type::OneOf(vec![(answer.clone(), kind.clone())]);
                    let sizes = &examples["operations"][&op.name]["answers"][answer];
                    let name = format!("{} {answer}", op.name);
                    let least = example(family, &name, &declared, sizes, "least")?;
                    example(family, &name, &declared, sizes, "most")?;
                    first.get_or_insert(least);
                }
                answers.insert(op.name.clone(), Ok(first.unwrap_or_default()));
            }
            for stream in &family.streams {
                let sizes = &examples["streams"][&stream.name]["items"];
                let kind = stream.sent();
                let mut items = Vec::new();
                for size in ["least", "most"] {
                    items.push(example(family, &stream.name, &kind, sizes, size)?);
                }
                // One that no frame holds is one nobody could be sent.
                items.retain(|item| fits(item));
                let held = Held {
                    items,
                    ..Held::default()
                };
                streams.insert(stream.name.clone(), Arc::new(held));
            }
        }
        Ok(Self {
            families,
            state: Mutex::new(State {
                opening: Opening {
                    activation: "act_01a09fee-045b-770b-b745-a62792bb8800".to_owned(),
                    session_id: "ses_01a09fee-045b-770b-b745-a62792bb8801".to_owned(),
                    session_expires: 1_790_000_000_000,
                    app: "a1b2c3d4e5f60718".to_owned(),
                    catalog,
                    release: "2.0.0".to_owned(),
                },
                over: None,
                heard: Vec::new(),
                answers,
                keys: BTreeMap::new(),
                streams,
                sockets: 0,
                pace: Pace::default(),
                changes: 0,
            }),
            changed: Condvar::new(),
            connections: Mutex::default(),
            left: Condvar::new(),
        })
    }

    pub fn families(&self) -> &[Family] {
        &self.families
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Changes something, and has every socket look at it.
    fn change<T>(&self, change: impl FnOnce(&mut State) -> T) -> T {
        let mut state = self.state();
        let changed = change(&mut state);
        state.changes += 1;
        self.changed.notify_all();
        changed
    }

    fn changes(&self) -> u64 {
        self.state().changes
    }

    /// Whether anything changes after `seen` did, for as long as `within`.
    fn changes_after(&self, seen: u64, within: Duration) -> bool {
        let unseen = |state: &mut State| state.changes == seen;
        let state = self.state();
        let waited = self.changed.wait_timeout_while(state, within, unseen);
        let state = waited.unwrap_or_else(PoisonError::into_inner).0;
        state.changes != seen
    }

    /// What it tells the kernels that say hello from here on.
    pub fn opens_as(&self, opening: Opening) {
        self.change(|state| state.opening = opening);
    }

    /// What `name` answers from here on.
    pub fn answers(&self, name: &str, outcome: Outcome) {
        self.change(|state| state.answers.insert(name.to_owned(), outcome));
    }

    /// What it has of `stream` from here on.
    pub fn holds(&self, stream: &str, held: Held) {
        self.change(|state| {
            state.streams.insert(stream.to_owned(), Arc::new(held));
        });
    }

    /// One more item of `stream`.
    pub fn says(&self, stream: &str, data: String) {
        self.change(|state| {
            let held = state.streams.entry(stream.to_owned()).or_default();
            Arc::make_mut(held).items.push(data);
        });
    }

    /// The items of `stream` up to and with the one at `gone` are not sent
    /// again.
    pub fn forgets(&self, stream: &str, gone: u64) {
        self.change(|state| {
            let held = Arc::make_mut(state.streams.entry(stream.to_owned()).or_default());
            let more = gone.saturating_sub(held.gone);
            let more = usize::try_from(more).unwrap_or(usize::MAX);
            held.items.drain(..more.min(held.items.len()));
            held.gone = held.gone.max(gone);
        });
    }

    /// How long it waits for the kernels that connect from here on.
    pub fn waits(&self, pace: Pace) {
        self.change(|state| state.pace = pace);
    }

    /// The right that `stream` is read by ends.
    pub fn revokes(&self, stream: &str) {
        self.change(|state| {
            let held = state.streams.entry(stream.to_owned()).or_default();
            Arc::make_mut(held).is_revoked = true;
        });
    }

    /// Ends every socket there is.
    pub fn ends(&self, over: Over) {
        self.change(|state| state.over = Some(over));
    }

    /// What its handlers were given since this was last asked.
    pub fn heard(&self) -> Vec<Heard> {
        std::mem::take(&mut self.state().heard)
    }

    fn pace(&self) -> Pace {
        self.state().pace
    }

    /// A place for one more socket of its session, or none when it has all it
    /// may have.
    fn seat(&self) -> Option<Seat<'_>> {
        let mut state = self.state();
        (state.sockets < MAX_SOCKETS).then(|| {
            state.sockets += 1;
            Seat(self)
        })
    }

    fn opening(&self) -> Opening {
        self.state().opening.clone()
    }

    fn over(&self) -> Option<Over> {
        self.state().over
    }

    fn held(&self, stream: &str) -> Arc<Held> {
        self.state()
            .streams
            .get(stream)
            .cloned()
            .unwrap_or_default()
    }

    /// Whether a socket's call of `name` is judged at all: one that HTTP's door
    /// alone takes is not.
    fn takes_by_a_socket(&self, name: &str) -> bool {
        self.operation(name)
            .is_none_or(|(_, op)| !op.is_http_alone())
    }

    fn operation(&self, name: &str) -> Option<(&Family, &Operation)> {
        let mut families = self.families.iter();
        families.find_map(|family| {
            let op = family.operations.iter().find(|op| op.name == name)?;
            Some((family, op))
        })
    }

    fn stream(&self, name: &str) -> Option<(&Family, &Stream)> {
        let mut families = self.families.iter();
        families.find_map(|family| {
            let stream = family.streams.iter().find(|stream| stream.name == name)?;
            Some((family, stream))
        })
    }

    /// Makes one call, by whichever surface.
    pub fn call(&self, caller: Caller, made: &Made<'_>) -> Outcome {
        let found = self.operation(made.name);
        let found = found.filter(|(_, op)| is_offered(&op.planes, caller));
        let (family, op) = found.ok_or_else(not_offered)?;
        read(family, &op.args, &op.cases, made.args)?;
        admits(&op.caller, caller)?;
        let digest = sha1::hex(format!("{}\n{}", op.name, made.args).as_bytes());
        // A turn is not asked to sign, which it cannot: its person is asked
        // about its call on a card of that call's own, each time.
        if op.fresh.is_some() && caller != Caller::Turn {
            // The card its person signed for this very call lets it on,
            // whoever makes it: a chat, which cannot sign, is told of the
            // card like anyone.
            let card = card_of(&digest);
            if made.confirmation != Some(card.as_str()) {
                return Err(Rejection::confirm(card));
            }
        }
        // One that may be asked again as it is needs no key, and has none.
        let key = made.idem.filter(|_| op.replay != "safe");
        self.change(|state| {
            if let Some((of, answered)) = key.and_then(|key| state.keys.get(key)) {
                return match () {
                    () if *of != digest => Err(Rejection::new(
                        "conflict",
                        "once",
                        "idempotency_key_reused",
                        "The request's ID was already used for another one.",
                    )),
                    () if answered.is_err() || op.is_keyed() => answered.clone(),
                    () => Err(Rejection::new(
                        "conflict",
                        "once",
                        "already_answered",
                        "This was done already.",
                    )),
                };
            }
            state.heard.push(Heard {
                name: op.name.clone(),
                args: made.args.to_owned(),
            });
            let outcome = state.answers[&op.name].clone();
            if let Some(key) = key {
                let answered = (digest, outcome.clone());
                state.keys.insert(key.to_owned(), answered);
            }
            outcome
        })
    }

    /// Opens one stream, and says which lane its items go in.
    pub fn open(&self, caller: Caller, name: &str, args: &str) -> Result<&'static str, Rejection> {
        let found = self.stream(name);
        let found = found.filter(|(_, stream)| is_offered(&stream.planes, caller));
        let (family, stream) = found.ok_or_else(not_offered)?;
        read(family, &stream.subject, &stream.cases, args)?;
        admits(&stream.caller, caller)?;
        if self.held(name).is_revoked {
            return Err(Rejection::new(
                "unauthenticated",
                "whose",
                "right_ended",
                "You can no longer do this here.",
            ));
        }
        let mut lanes = LANES.into_iter();
        lanes
            .find(|lane| *lane == stream.lane)
            .ok_or_else(malformed)
    }

    fn connections(&self) -> MutexGuard<'_, Connections> {
        let connections = self.connections.lock();
        connections.unwrap_or_else(PoisonError::into_inner)
    }

    /// Notes that `stream` is connected, or hangs up when the home closes.
    fn enters(&self, stream: &TcpStream) -> Option<u64> {
        let mut connections = self.connections();
        let kept = stream.try_clone().ok().filter(|_| !connections.is_closing);
        let Some(kept) = kept else {
            let _ = stream.shutdown(Shutdown::Both);
            return None;
        };
        connections.next += 1;
        let id = connections.next;
        connections.open.insert(id, (kept, false));
        Some(id)
    }

    fn becomes_socket(&self, id: u64) {
        if let Some((_, is_socket)) = self.connections().open.get_mut(&id) {
            *is_socket = true;
        }
    }

    fn leaves(&self, id: u64) {
        self.connections().open.remove(&id);
        self.left.notify_all();
    }

    /// Hangs up on everyone, and lets nobody else connect. A socket says first
    /// that the home closes, if it can do so at once.
    fn hangs_up(&self) {
        let hang_up = |connections: &Connections, all: bool| {
            for (stream, is_socket) in connections.open.values() {
                if all || !is_socket {
                    let _ = stream.shutdown(Shutdown::Both);
                }
            }
        };
        let mut connections = self.connections();
        connections.is_closing = true;
        hang_up(&connections, false);
        let any = |connections: &mut Connections| !connections.open.is_empty();
        let waited = self
            .left
            .wait_timeout_while(connections, GOODBYE, any)
            .unwrap_or_else(PoisonError::into_inner);
        hang_up(&waited.0, true);
    }

    /// Serves whoever connects to `listener` until the home closes.
    pub fn serve(&self, listener: &TcpListener) {
        std::thread::scope(|scope| {
            for stream in listener.incoming() {
                if self.over() == Some(Over::Closing) {
                    return;
                }
                let Ok(stream) = stream else {
                    continue;
                };
                if let Some(id) = self.enters(&stream) {
                    scope.spawn(move || {
                        http::serve(self, &stream, id);
                        self.leaves(id);
                    });
                }
            }
        });
    }

    /// Runs `work` with the address of this home, and closes the home once
    /// it is done, whoever is still connected.
    pub fn while_served<T>(&self, work: impl FnOnce(SocketAddr) -> T) -> std::io::Result<T> {
        /// Closes the home however the work ends.
        struct Closes<'h>(&'h StubHome, SocketAddr);
        impl Drop for Closes<'_> {
            fn drop(&mut self) {
                self.0.ends(Over::Closing);
                self.0.hangs_up();
                // One more connection, for the listener to look up.
                let _ = TcpStream::connect(self.1);
            }
        }
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))?;
        let address = listener.local_addr()?;
        Ok(std::thread::scope(|scope| {
            scope.spawn(|| self.serve(&listener));
            let _closes = Closes(self, address);
            work(address)
        }))
    }
}
