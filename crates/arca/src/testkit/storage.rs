// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Object storage for a test, as whoever starts a home relays it: it speaks
//! the wire of `contracts/vectors/replica_wire.json` at a socket, keeps what it
//! is given in memory, and holds each write to what has to be so for it. A test
//! may have it fail as a network does.

use std::collections::BTreeMap;
use std::io::{Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;

use prima::digest::Digest;
use prima::json::{self, Value, object};

use crate::replica::Replica;

/// One thing that is asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asked {
    /// `get`, `put`, `delete` or `list`.
    pub op: String,
    /// The key, or what the keys begin with that are listed.
    pub key: String,
}

/// What becomes of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    None,
    /// It is not done, and nobody knows whether it is.
    Lost,
    /// It is done, and nobody knows whether it is.
    Unheard,
    /// It is not done, and is answered as one of which something was there.
    Unmet,
    /// It is not done, nobody knows whether it is, and it is once
    /// `Storage::lands` says so: if what has to be so for it is so then.
    Late,
}

struct Kept {
    bytes: Vec<u8>,
    version: u64,
    /// How long ago it was put there, in seconds.
    age_s: u64,
}

type Faults = Box<dyn Fn(&Asked) -> Fault + Send + Sync>;

#[derive(Default)]
struct State {
    all: BTreeMap<String, Kept>,
    versions: u64,
    asked: Vec<Asked>,
    late: Vec<(Asked, Value, Vec<u8>)>,
}

/// The storage of one home.
#[derive(Clone)]
pub struct Storage {
    socket: PathBuf,
    state: Arc<Mutex<State>>,
    faults: Arc<Mutex<Arc<Faults>>>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Storage {
    /// Object storage with nothing in it, relayed at `socket` until this
    /// process ends.
    pub fn at(socket: &Path) -> Self {
        Self::relays(socket, Arc::default())
    }

    /// A second relay of the same storage, as another node has one. What fails
    /// by this one does not by that.
    pub fn beside(&self, socket: &Path) -> Self {
        Self::relays(socket, self.state.clone())
    }

    fn relays(socket: &Path, state: Arc<Mutex<State>>) -> Self {
        let none: Faults = Box::new(|_| Fault::None);
        let storage = Self {
            socket: socket.to_owned(),
            state,
            faults: Arc::new(Mutex::new(Arc::new(none))),
        };
        let listener = UnixListener::bind(socket).expect("nothing is at the socket yet");
        let own = storage.clone();
        let serves = move || {
            for asks in listener.incoming().flatten() {
                let own = own.clone();
                let answers = move || own.answers(asks);
                let _ = thread::Builder::new().spawn(answers);
            }
        };
        let served = thread::Builder::new().spawn(serves);
        served.expect("a thread can be started");
        storage
    }

    /// How `node` reaches it.
    pub fn replica(&self, node: &str) -> Replica {
        Replica {
            socket: self.socket.clone(),
            node: node.to_owned(),
            standby: None,
            takeover: None,
        }
    }

    /// Has each thing that is asked from now on come to what `faults` says. It
    /// may take its time, and holds up nothing else by that.
    pub fn fails(&self, faults: impl Fn(&Asked) -> Fault + Send + Sync + 'static) {
        *lock(&self.faults) = Arc::new(Box::new(faults));
    }

    pub fn keys(&self) -> Vec<String> {
        lock(&self.state).all.keys().cloned().collect()
    }

    /// All that was asked so far.
    pub fn asked(&self) -> Vec<Asked> {
        lock(&self.state).asked.clone()
    }

    pub fn get(&self, key: &str) -> Option<Vec<u8>> {
        let state = lock(&self.state);
        state.all.get(key).map(|kept| kept.bytes.clone())
    }

    pub fn version(&self, key: &str) -> Option<String> {
        let state = lock(&self.state);
        state.all.get(key).map(|kept| kept.version.to_string())
    }

    /// Puts something there as whoever has the storage's own key can.
    pub fn put(&self, key: &str, bytes: &[u8]) {
        lock(&self.state).put(key, bytes);
    }

    pub fn delete(&self, key: &str) {
        lock(&self.state).all.remove(key);
    }

    /// Has everything be done that is late.
    pub fn lands(&self) {
        let mut state = lock(&self.state);
        for (asked, head, body) in std::mem::take(&mut state.late) {
            state.does(&asked, &head, &body);
        }
    }

    /// Has all that is there be older by so many seconds.
    pub fn age(&self, seconds: u64) {
        for kept in lock(&self.state).all.values_mut() {
            kept.age_s += seconds;
        }
    }

    fn answers(&self, mut asks: UnixStream) {
        let mut lengths = [0; 12];
        if asks.read_exact(&mut lengths).is_err() {
            return;
        }
        let (head, body) = lengths.split_at(4);
        let mut head = vec![0; u32::from_be_bytes(head.try_into().unwrap_or_default()) as usize];
        let mut body = vec![0; u64::from_be_bytes(body.try_into().unwrap_or_default()) as usize];
        if asks.read_exact(&mut head).is_err() || asks.read_exact(&mut body).is_err() {
            return;
        }
        let head = json::read(&head).expect("it is asked in JSON");
        let text = |name: &str| head.get(name).and_then(Value::as_text).map(str::to_owned);
        let asked = Asked {
            op: text("op").expect("something is asked"),
            key: text("key").or_else(|| text("under")).expect("of something"),
        };
        lock(&self.state).asked.push(asked.clone());
        let faults = lock(&self.faults).clone();
        let fault = faults(&asked);
        let answer = match fault {
            Fault::Lost => None,
            Fault::Unmet => Some((object([("is", "unmet".into())]), Vec::new())),
            Fault::Late => {
                lock(&self.state).late.push((asked, head, body));
                None
            }
            Fault::None | Fault::Unheard => Some(lock(&self.state).does(&asked, &head, &body)),
        };
        let unknown = (object([("is", "unknown".into())]), Vec::new());
        let is_heard = matches!(fault, Fault::None | Fault::Unmet);
        let (head, body) = answer.filter(|_| is_heard).unwrap_or(unknown);
        let head = json::write(&head);
        let mut said = (head.len() as u32).to_be_bytes().to_vec();
        said.extend((body.len() as u64).to_be_bytes());
        said.extend(head.as_bytes());
        said.extend(body);
        // Whoever asked may wait no more.
        let _ = asks.write_all(&said);
    }
}

impl State {
    fn put(&mut self, key: &str, bytes: &[u8]) -> u64 {
        self.versions += 1;
        let kept = Kept {
            bytes: bytes.to_owned(),
            version: self.versions,
            age_s: 0,
        };
        self.all.insert(key.to_owned(), kept);
        self.versions
    }

    fn does(&mut self, Asked { op, key }: &Asked, head: &Value, body: &[u8]) -> (Value, Vec<u8>) {
        let is = |is: &str| (object([("is", is.into())]), Vec::new());
        let done = |version: u64| {
            let version = Value::Text(version.to_string());
            object([("is", "done".into()), ("version", version)])
        };
        let there = self.all.get(key).map(|kept| kept.version);
        match &**op {
            "get" => self.all.get(key).map_or_else(
                || is("missing"),
                |kept| (done(kept.version), kept.bytes.clone()),
            ),
            "put" => {
                let sent = head.get("sha256").and_then(Value::as_text);
                assert_eq!(sent, Some(&*Digest::of(body).hex()), "{key}");
                let met = match head.get("if") {
                    None => true,
                    Some(Value::Text(absent)) => {
                        assert_eq!(absent, "absent");
                        there.is_none()
                    }
                    Some(when) => {
                        let version = when.get("is").and_then(Value::as_text);
                        there.is_some_and(|there| version == Some(&*there.to_string()))
                    }
                };
                if met {
                    (done(self.put(key, body)), Vec::new())
                } else {
                    is("unmet")
                }
            }
            "delete" => {
                self.all.remove(key);
                is("done")
            }
            "list" => {
                let after = head.get("after").and_then(Value::as_text).unwrap_or("");
                let listed = self
                    .all
                    .iter()
                    .filter(|(it, _)| it.starts_with(&**key) && &***it > after);
                // Few to a page, so that there is more than one.
                let mut page: Vec<_> = listed.take(8).collect();
                let more = page.len() == 8;
                page.truncate(7);
                let page = page.into_iter().map(|(key, kept)| {
                    object([
                        ("key", Value::Text(key.clone())),
                        ("age_s", kept.age_s.into()),
                    ])
                });
                let page = object([
                    ("keys", Value::List(page.collect())),
                    ("more", Value::Bool(more)),
                ]);
                (
                    object([("is", "done".into())]),
                    json::write(&page).into_bytes(),
                )
            }
            other => panic!("nothing is asked as {other}"),
        }
    }
}
