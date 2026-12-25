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
//! What only a real home knows it does not play at. Whoever presents any key
//! or any session cookie is the one person it has, naming a card has signed
//! it, and of an id it reads the length and not the grammar.

mod http;
mod refusal;
pub mod session;
mod sha1;
pub mod sync;
pub mod websocket;

use std::collections::BTreeMap;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde_json::Value;
use serde_json::value::RawValue;

pub use refusal::{CLASSES, Rejection, STAGES};

use crate::load;
use crate::model::{Case, Family, Object, Operation, Stream};
use crate::shape::{self, Fault};
use session::{LANES, Over};

/// The files of examples, from the workspace's root.
pub const EXAMPLES: &str = "contracts/generated/conformance";
/// The files of an agent's tools.
pub const TOOLS: &str = "contracts/generated/mcp";

/// Who calls, by the one thing they present.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Caller {
    /// A person who is present: a session.
    Person,
    /// An API key.
    Key,
    Nobody,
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
    pub session_expires: u64,
    pub app: String,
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
    /// What a frame hears of the run it asks for.
    frame_hears: Option<Vec<String>>,
    /// How often anything here has changed.
    changes: u64,
}

pub struct StubHome {
    families: Vec<Family>,
    /// An agent's tools, as `contracts/generated/mcp/` lists them.
    tools: Vec<Value>,
    state: Mutex<State>,
    changed: Condvar,
}

const NOT_OFFERED: (&str, &str, &str, &str) = (
    "not_found",
    "known",
    "not_offered_here",
    "There is no such operation here.",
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

/// `value` with each `{"$repeat": [what, times]}` written out.
pub fn spelled(value: &Value) -> Value {
    if let Some([what, times]) = value["$repeat"].as_array().map(Vec::as_slice) {
        let times = usize::try_from(times.as_u64().unwrap_or(0)).unwrap_or(0);
        return match what {
            Value::String(text) => text.repeat(times).into(),
            Value::Array(items) => vec![items.first().map_or(Value::Null, spelled); times].into(),
            other => other.clone(),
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

fn json(root: &Path, folder: &str, family: &str) -> Result<Value, String> {
    let path = format!("{folder}/{family}.json");
    let text = std::fs::read_to_string(root.join(&path)).map_err(|why| format!("{path}: {why}"))?;
    serde_json::from_str(&text).map_err(|why| format!("{path}: {why}"))
}

/// Holds arguments to their schema, and to the calls their family wrote by
/// hand because no schema says it.
fn read(family: &Family, object: &Object, by_hand: &[Case], args: &str) -> Result<(), Rejection> {
    let value: Value = serde_json::from_str(args).map_err(|_| malformed())?;
    let mut refused = by_hand.iter().filter(|case| !case.accepted);
    if refused.any(|case| case.args == value) {
        return Err(malformed());
    }
    shape::read(family, object, &value).map_err(|fault| match fault {
        Fault::Malformed => malformed(),
        Fault::OutOfBounds(field) => Rejection::new(
            "invalid_argument",
            "shaped",
            "argument_out_of_bounds",
            format!("{field} is outside what it may be."),
        ),
    })
}

fn is_external(planes: &[String]) -> bool {
    planes.iter().any(|plane| plane == "external")
}

/// Whether `caller` is one that `class` admits.
fn admits(class: &str, caller: Caller) -> Result<(), Rejection> {
    match (caller, class) {
        (_, "anonymous") | (Caller::Person, "person" | "any") | (Caller::Key, "key" | "any") => {
            Ok(())
        }
        (Caller::Nobody, _) => Err(Rejection::new(
            "unauthenticated",
            "who",
            "not_signed_in",
            "Sign in first.",
        )),
        (Caller::Person | Caller::Key, _) => Err(Rejection::new(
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
    /// The home of the catalog, the examples and the tools under `root`.
    pub fn read(root: &Path) -> Result<Self, String> {
        let families = load::catalog(root)?;
        let (mut answers, mut streams) = (BTreeMap::new(), BTreeMap::new());
        let mut tools = Vec::new();
        for family in &families {
            let examples = json(root, EXAMPLES, &family.name)?;
            for op in &family.operations {
                let answer = op.answers.first().map(|(answer, _)| {
                    let sizes = &examples["operations"][&op.name]["answers"][answer];
                    spelled(&sizes["least"]).to_string()
                });
                answers.insert(op.name.clone(), Ok(answer.unwrap_or_default()));
            }
            for stream in &family.streams {
                let items = &examples["streams"][&stream.name]["items"];
                let item = |size: &str| spelled(&items[size]).to_string();
                let held = Held {
                    items: vec![item("least"), item("most")],
                    ..Held::default()
                };
                streams.insert(stream.name.clone(), Arc::new(held));
            }
            if family.operations.iter().any(|op| op.mcp) {
                let listed = json(root, TOOLS, &family.name)?;
                tools.extend(listed["tools"].as_array().into_iter().flatten().cloned());
            }
        }
        Ok(Self {
            families,
            tools,
            state: Mutex::new(State {
                opening: Opening {
                    activation: "act_01a09fee-045b-770b-b745-a62792bb8800".to_owned(),
                    session_expires: 1_790_000_000_000,
                    app: "a1b2c3d4e5f60718".to_owned(),
                },
                over: None,
                heard: Vec::new(),
                answers,
                keys: BTreeMap::new(),
                streams,
                frame_hears: None,
                changes: 0,
            }),
            changed: Condvar::new(),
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

    /// The right that `stream` is read by ends.
    pub fn revokes(&self, stream: &str) {
        self.change(|state| {
            let held = state.streams.entry(stream.to_owned()).or_default();
            Arc::make_mut(held).is_revoked = true;
        });
    }

    /// What a frame hears of each run it asks for from here on.
    pub fn tells_frames(&self, hears: Vec<String>) {
        self.change(|state| state.frame_hears = Some(hears));
    }

    /// Ends every socket there is.
    pub fn ends(&self, over: Over) {
        self.change(|state| state.over = Some(over));
    }

    /// What its handlers were given since this was last asked.
    pub fn heard(&self) -> Vec<Heard> {
        std::mem::take(&mut self.state().heard)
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

    fn frame_hears(&self) -> Option<Vec<String>> {
        self.state().frame_hears.clone()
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
        let found = found.filter(|(_, op)| is_external(&op.planes));
        let (family, op) = found.ok_or_else(not_offered)?;
        read(family, &op.args, &op.cases, made.args)?;
        admits(&op.caller, caller)?;
        let digest = sha1::hex(format!("{}\n{}", op.name, made.args).as_bytes());
        if op.fresh.is_some() {
            if caller != Caller::Person {
                return Err(Rejection::new(
                    "forbidden",
                    "fresh",
                    "confirmation_needs_session",
                    "Sign in to this home to confirm this.",
                ));
            }
            // The card its person signed for this very call lets it on.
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
                        "This call's key was used for another.",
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
        let found = found.filter(|(_, stream)| is_external(&stream.planes));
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

    /// Serves whoever connects to `listener` until the home closes.
    pub fn serve(&self, listener: &TcpListener) {
        std::thread::scope(|scope| {
            for stream in listener.incoming() {
                if self.over() == Some(Over::Closing) {
                    return;
                }
                if let Ok(stream) = stream {
                    scope.spawn(move || http::serve(self, stream));
                }
            }
        });
    }

    /// Runs `work` with the address of this home, and closes the home once
    /// it is done.
    pub fn while_served<T>(&self, work: impl FnOnce(SocketAddr) -> T) -> std::io::Result<T> {
        /// Closes the home however the work ends.
        struct Closes<'h>(&'h StubHome, SocketAddr);
        impl Drop for Closes<'_> {
            fn drop(&mut self) {
                self.0.ends(Over::Closing);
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
