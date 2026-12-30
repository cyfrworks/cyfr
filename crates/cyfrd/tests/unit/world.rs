// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A whole home over rows in memory, as its people's pages reach it: over
//! HTTP and a socket, through the Gate, beside an Aqua whose program does and
//! says what a test has it.

use std::collections::VecDeque;
use std::sync::Mutex;

use opus::ports::LocusDial;
use opus::testkit::locus::backends::FakeBackends;
use opus::testkit::locus::runtime::Runtime;
use opus::testkit::locus::worker::{SERVICE, root as shared_secret};
use opus::testkit::programs::brain::FakeBrain;
use prima::identity::grammar::Address;
use prima::{PersonId, Secret};
use sanctum::DirectoryTransport as _;
use sanctum::testing::{Account, Directory, alice, bob, is_set_up};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::time::timeout;

use super::*;

const HOST: &str = "localhost:4000";
const ORIGIN: &str = "http://localhost:4000";
pub(super) const WITHIN: Duration = Duration::from_secs(20);
const COMMAND: &str = "cyfr-claude-code";

type Calls = Vec<(&'static str, Value)>;

/// What the program does, turn by turn: the calls it makes one after the
/// other, and what it says once they are made.
#[derive(Default)]
pub(super) struct Script {
    turns: VecDeque<(Calls, String)>,
    going: VecDeque<(&'static str, Value)>,
    says: String,
    post: Value,
    asked: usize,
    /// The words of every post with those before them, and what each call
    /// came to.
    pub(super) told: Vec<String>,
    pub(super) came: Vec<String>,
}

impl Script {
    fn next(&mut self, told: &Value) -> Option<Vec<Value>> {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        match told["t"].as_str() {
            Some("post") => {
                self.post = told["id"].clone();
                let (asked, before) = (&told["content"], &told["context"]);
                self.told.push(format!("{before} {asked}"));
                let done = || (Vec::new(), "Done.".to_owned());
                let (calls, says) = self.turns.pop_front().unwrap_or_else(done);
                (self.going, self.says) = (calls.into(), says);
            }
            Some("answer") => self.came.push(told.to_string()),
            _ => return None,
        }
        let Some((name, arguments)) = self.going.pop_front() else {
            return Some(vec![
                accepted,
                json!({ "t": "said", "message": format!("m{}", self.told.len()), "text": self.says }),
                json!({ "t": "idle", "answered": [self.post], "stop": "end_turn" }),
            ]);
        };
        self.asked += 1;
        let ask = format!("k{}", self.asked);
        let asks = json!({ "t": "ask", "ask": ask, "name": name, "arguments": arguments });
        Some(vec![accepted, asks])
    }
}

pub(super) struct World {
    pub(super) home: Arc<Home>,
    root: Scope,
    pub(super) script: Arc<Mutex<Script>>,
    _program: (FakeBackends, FakeBrain),
}

/// Serves the logs of `accounts` as an account directory does, and no name
/// of any.
async fn directory(accounts: &[&Account]) -> PinnedDirectory {
    let logs = Arc::new(Directory::holding(accounts));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = format!("http://{}", listener.local_addr().unwrap());
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let mut asked = Vec::new();
            while !asked.ends_with(b"\r\n\r\n") {
                asked.push(stream.read_u8().await.unwrap());
            }
            let asked = String::from_utf8(asked).unwrap();
            let path = asked.split(' ').nth(1).unwrap();
            // None of them holds a name at its registry.
            let Some((account, after)) = path.split_once("?after=") else {
                let none = b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n";
                let _ = stream.write_all(none).await;
                continue;
            };
            let account = account.rsplit('/').next().unwrap();
            let from = after.parse::<i64>().unwrap() + 1;
            let sanctum::Logged::Page(page) = logs.log(account, from.unsigned_abs()).await.unwrap()
            else {
                panic!("account directory returned no page");
            };
            let head = format!("HTTP/1.1 200 OK\r\ncontent-length: {}\r\n\r\n", page.len());
            let _ = stream.write_all(&[head.as_bytes(), &page].concat()).await;
        }
    });
    let at = Address::parse(&at).unwrap();
    PinnedDirectory::new(at, &[]).ok().unwrap()
}

impl World {
    pub(super) async fn new() -> Self {
        Self::with(Vec::new()).await
    }

    /// One that `bridges` carry the chats of.
    pub(super) async fn with(bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        let clock = arca::testkit::clock();
        let opening = arca::testkit::opening_with_domains(&clock, crate::opening::DOMAINS);
        Self::of(opening, bridges).await
    }

    pub(super) async fn of(opening: arca::Opening, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        Self::on(Arc::new(Runtime::nowhere()), &[], opening, bridges).await
    }

    /// One whose runs go on the Locus that `dial` reaches, and may reach these
    /// hosts of the operator's own network.
    pub(super) async fn on(
        dial: Arc<dyn LocusDial>,
        private_hosts: &[String],
        opening: arca::Opening,
        bridges: Vec<Box<dyn ChatBridge>>,
    ) -> Self {
        let backends = FakeBackends::serve().await;
        let script = Arc::new(Mutex::new(Script::default()));
        let plays = script.clone();
        let brain = FakeBrain::scripted(&backends, COMMAND, move |told| {
            plays.lock().unwrap().next(told)
        });
        let mut told = least();
        told["private_hosts"] = json!(private_hosts);
        let mut description = described(&told).ok().unwrap();
        let custody = Custody::new(&description.teller);
        let mut prepared = Prepared::of(&mut description).ok().unwrap();
        prepared.directory = directory(&[&alice(), &bob()]).await;
        prepared.bridges = bridges;
        prepared.locus = Some(LocusEndpoint {
            dial,
            service: SERVICE.to_owned(),
            root: shared_secret(),
            builds: None,
            backends: Some(backends.address()),
        });
        let base = Foundation::new(opening.store, opening.cap);
        let root = Scope::root(Handle::current());
        let home = Arc::new(home(base, custody, witness(), prepared, &root));
        home.start(None);
        Self {
            home,
            root,
            script,
            _program: (backends, brain),
        }
    }

    /// The next turn makes `calls`, one after the other.
    pub(super) fn draws(&self, calls: impl IntoIterator<Item = (&'static str, Value)>) {
        self.does_and_says(calls, "Done.");
    }

    /// The next turn makes `calls`, and says `text`.
    pub(super) fn does_and_says(
        &self,
        calls: impl IntoIterator<Item = (&'static str, Value)>,
        text: &str,
    ) {
        let turn = (calls.into_iter().collect(), text.to_owned());
        self.script.lock().unwrap().turns.push_back(turn);
    }

    async fn connects(&self) -> DuplexStream {
        let (ours, theirs) = tokio::io::duplex(1024 * 1024);
        let peer = Peer::Process { uid: 0 };
        let theirs = AcceptedIngress::seal(Ingress::Loopback, peer, theirs);
        let emissary = self.home.emissary.clone();
        let answers = async move { emissary.serve(theirs).await };
        let connections = &self.home.scopes.connections;
        connections.effect("loopback", Box::pin(answers));
        ours
    }

    /// Posts `body` to `path` from the home's own page, and answers its
    /// status, the cookie it was given and what it was told.
    async fn posts(&self, path: &str, head: &str, body: &Value) -> (u16, Option<String>, Value) {
        let mut stream = self.connects().await;
        let body = body.to_string();
        let asks = format!(
            "POST {path} HTTP/1.1\r\nhost: {HOST}\r\norigin: {ORIGIN}\r\n\
             content-type: application/json\r\ncontent-length: {}\r\n{head}\
             connection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(asks.as_bytes()).await.unwrap();
        let mut answer = Vec::new();
        let read = stream.read_to_end(&mut answer);
        timeout(WITHIN, read).await.expect("it answers").unwrap();
        let answer = String::from_utf8(answer).unwrap();
        let (head, body) = answer.split_once("\r\n\r\n").unwrap();
        let status = head.split(' ').nth(1).unwrap().parse().unwrap();
        let cookie = head.lines().find_map(|it| it.strip_prefix("set-cookie: "));
        let cookie = cookie.map(|it| it.split(';').next().unwrap().to_owned());
        (status, cookie, serde_json::from_str(body).unwrap())
    }

    /// The page of `account`, which is let in by `code` where somebody began
    /// here before.
    async fn signs_in(&self, account: &Account, code: Option<&str>) -> Page<'_> {
        let sanctum = &self.home.sanctum;
        let (door, mut signed) = match code {
            Some(code) => ("/auth/invite", json!({ "code": code })),
            None => {
                assert!(!is_set_up(sanctum).await.unwrap());
                let token = sanctum.mint_setup_token().await.unwrap();
                ("/auth/setup", json!({ "token": token.expose_secret() }))
            }
        };
        let (_, _, asked) = self.posts(door, "", &json!({})).await;
        let asked = asked["request"].as_str().unwrap();
        signed["signed"] = account.passkey_signs(asked).into();
        let (status, cookie, why) = self.posts(door, "", &signed).await;
        assert_eq!(status, 200, "{why}");
        let cookie = cookie.unwrap();
        let token = Secret::new(cookie.split_once('=').unwrap().1.to_owned());
        let people = sanctum.people();
        let caller = people.session(&token, ORIGIN, Ingress::Loopback).await;
        Page {
            world: self,
            account: account.clone(),
            person: caller.unwrap().person(),
            cookie,
            keys: Mutex::new(0),
        }
    }

    /// Alice, whose home it is, and Bob, whom she let in.
    pub(super) async fn people(&self) -> [Page<'_>; 2] {
        let alice = self.signs_in(&alice(), None).await;
        let invited = alice
            .does("invitation.create", json!({ "label": "Bob" }))
            .await;
        let code = invited["invited"]["code"].as_str().unwrap().to_owned();
        let bob = self.signs_in(&bob(), Some(&code)).await;
        [alice, bob]
    }

    pub(super) async fn closes(self) {
        let deadline = Instant::now() + Duration::from_secs(10);
        assert_eq!(self.root.close(deadline).await, Vec::<String>::new());
    }
}

/// A page of the home's own that somebody is signed in to.
pub(super) struct Page<'w> {
    world: &'w World,
    account: Account,
    pub(super) person: PersonId,
    cookie: String,
    keys: Mutex<u64>,
}

impl Page<'_> {
    async fn calls(&self, name: &str, args: &Value, more: &str) -> (u16, Value) {
        let key = {
            let mut keys = self.keys.lock().unwrap();
            *keys += 1;
            format!("key-{keys}")
        };
        let head = format!(
            "cookie: {}\r\nidempotency-key: {key}\r\n{more}",
            self.cookie
        );
        let path = format!("/api/v2/call/{name}");
        let (status, _, answer) = self.world.posts(&path, &head, args).await;
        (status, answer)
    }

    /// Makes a call that its person has to sign for, signed.
    pub(super) async fn signs(&self, name: &str, args: Value) -> Value {
        let (_, asked) = self.calls(name, &args, "").await;
        let card = asked["card"].as_str().unwrap_or_else(|| panic!("{asked}"));
        let mut page = self.socket().await;
        page.follows(1, "system.cards", json!({})).await;
        let shown = page.until(1, |it| it["data"]["card"] == card).await["data"].clone();
        let signed = self
            .account
            .passkey_signs(shown["signing"].as_str().unwrap());
        let settle = json!({
            "card": card, "revision": shown["revision"], "verdict": "sign", "signed": signed,
        });
        self.does("system.settle", settle).await;
        let confirms = format!("cyfr-confirmation: {card}\r\n");
        let (status, answer) = self.calls(name, &args, &confirms).await;
        assert_eq!(status, 200, "{name}: {answer}");
        answer
    }

    /// Has its person's Aqua think with a program of theirs.
    pub(super) async fn thinks(&self) {
        let thinker = json!({
            "program": "thinker", "way": "brain", "command": COMMAND,
            "folder": { "kept": { "megabytes": 64 } },
        });
        self.signs("program.create", thinker).await;
        let aqua = self.does("crew.inspect", json!({ "name": "aqua" })).await;
        let with = json!({
            "name": "aqua", "seen": aqua["crew"]["crew"]["revision"],
            "brain": { "program": { "name": "thinker" } },
        });
        assert!(self.does("crew.set", with).await["set"].is_object());
    }

    pub(super) async fn does(&self, name: &str, args: Value) -> Value {
        let (status, answer) = self.calls(name, &args, "").await;
        assert_eq!(status, 200, "{name}: {answer}");
        answer
    }

    /// Why a call is refused.
    pub(super) async fn refused(&self, name: &str, args: Value) -> String {
        let (status, answer) = self.calls(name, &args, "").await;
        assert_ne!(status, 200, "{name}: {answer}");
        answer["reason"].as_str().unwrap().to_owned()
    }

    pub(super) async fn socket(&self) -> Socket {
        let mut stream = self.world.connects().await;
        let asks = format!(
            "GET /sync HTTP/1.1\r\nhost: {HOST}\r\norigin: {ORIGIN}\r\ncookie: {}\r\n\
             connection: Upgrade\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\n\
             sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
            self.cookie
        );
        stream.write_all(asks.as_bytes()).await.unwrap();
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(stream.read_u8().await.unwrap());
        }
        assert!(head.starts_with(b"HTTP/1.1 101"));
        let mut socket = Socket(stream);
        socket.says(&json!({ "t": "hello", "v": 1 })).await;
        assert_eq!(socket.hears().await["t"], "ready");
        socket
    }
}

/// A page's socket.
pub(super) struct Socket(DuplexStream);

impl Socket {
    pub(super) async fn says(&mut self, frame: &Value) {
        let payload = frame.to_string().into_bytes();
        let mut head = vec![0x81];
        match u16::try_from(payload.len()).unwrap() {
            length @ 0..126 => head.push(0x80 | length as u8),
            length => {
                head.push(0x80 | 126);
                head.extend(length.to_be_bytes());
            }
        }
        // Its mask is of zeros, which leave the payload as it is.
        head.extend([0; 4]);
        self.0.write_all(&[head, payload].concat()).await.unwrap();
    }

    pub(super) async fn hears(&mut self) -> Value {
        let next = async {
            loop {
                let first = self.0.read_u8().await.unwrap();
                let length = match self.0.read_u8().await.unwrap() {
                    126 => usize::from(self.0.read_u16().await.unwrap()),
                    127 => self.0.read_u64().await.unwrap() as usize,
                    length => usize::from(length),
                };
                // What a page reads at once, whatever is told.
                assert!(length <= emissary::MAX_SYNC_FRAME_BYTES, "{length}");
                let mut payload = vec![0; length];
                self.0.read_exact(&mut payload).await.unwrap();
                if first == 0x81 {
                    break serde_json::from_slice(&payload).unwrap();
                }
            }
        };
        timeout(WITHIN, next).await.expect("something comes")
    }

    /// Follows `stream` of `args` as `id`.
    pub(super) async fn follows(&mut self, id: u64, stream: &str, args: Value) {
        let sub = json!({ "t": "sub", "id": id, "stream": stream, "args": args, "credit": 64 });
        self.says(&sub).await;
    }

    /// What the stream `id` says next that `is_it` says is meant.
    pub(super) async fn until(&mut self, id: u64, is_it: impl Fn(&Value) -> bool) -> Value {
        loop {
            let said = self.hears().await;
            if said["id"] == id && is_it(&said) {
                return said;
            }
        }
    }
}
