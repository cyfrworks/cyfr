// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Canvases of a whole home, as a person's page reaches them: over HTTP and
//! a socket, through the Gate and into rows, beside an Aqua whose program
//! draws as a test has it do.

use std::collections::VecDeque;
use std::sync::Mutex;

use opus::testkit::locus::backends::FakeBackends;
use opus::testkit::locus::worker::{SERVICE, root as shared_secret};
use opus::testkit::programs::brain::FakeBrain;
use prima::identity::grammar::Address;
use prima::{PersonId, Secret, b64};
use sanctum::DirectoryTransport as _;
use sanctum::testing::{Account, Directory, alice, bob, is_set_up, purging};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::time::timeout;

use super::*;
use crate::opening::tests::Folder;

const HOST: &str = "localhost:4000";
const ORIGIN: &str = "http://localhost:4000";
const WITHIN: Duration = Duration::from_secs(20);
const COMMAND: &str = "cyfr-claude-code";

/// What the program does, turn by turn: the calls it makes one after the
/// other, before it says that it is done.
#[derive(Default)]
struct Script {
    turns: VecDeque<Vec<(&'static str, Value)>>,
    going: VecDeque<(&'static str, Value)>,
    post: Value,
    asked: usize,
    /// The words of every post, and what each call came to.
    told: Vec<String>,
    came: Vec<String>,
}

impl Script {
    fn next(&mut self, told: &Value) -> Option<Vec<Value>> {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        match told["t"].as_str() {
            Some("post") => {
                self.post = told["id"].clone();
                self.told.push(told["content"].to_string());
                self.going = self.turns.pop_front().unwrap_or_default().into();
            }
            Some("answer") => self.came.push(told.to_string()),
            _ => return None,
        }
        let Some((name, arguments)) = self.going.pop_front() else {
            return Some(vec![
                accepted,
                json!({ "t": "said", "message": format!("m{}", self.told.len()), "text": "Done." }),
                json!({ "t": "idle", "answered": [self.post], "stop": "end_turn" }),
            ]);
        };
        self.asked += 1;
        let ask = format!("k{}", self.asked);
        let asks = json!({ "t": "ask", "ask": ask, "name": name, "arguments": arguments });
        Some(vec![accepted, asks])
    }
}

struct World {
    home: Arc<Home>,
    root: Scope,
    script: Arc<Mutex<Script>>,
    _program: (FakeBackends, FakeBrain),
}

/// Serves the logs of `accounts` as an account directory does.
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
            let (account, after) = path.split_once("?after=").unwrap();
            let account = account.rsplit('/').next().unwrap();
            let from = after.parse::<i64>().unwrap() + 1;
            let sanctum::Logged::Page(page) = logs.log(account, from.unsigned_abs()).await.unwrap()
            else {
                panic!("account directory returned no page for {account}");
            };
            let head = format!("HTTP/1.1 200 OK\r\ncontent-length: {}\r\n\r\n", page.len());
            let _ = stream.write_all(&[head.as_bytes(), &page].concat()).await;
        }
    });
    let at = Address::parse(&at).unwrap();
    PinnedDirectory::new(at, &[]).ok().unwrap()
}

impl World {
    async fn new() -> Self {
        let clock = arca::testkit::clock();
        let opening = arca::testkit::opening_with_domains(&clock, crate::opening::DOMAINS);
        Self::of(opening).await
    }

    async fn of(opening: arca::Opening) -> Self {
        let backends = FakeBackends::serve().await;
        let script = Arc::new(Mutex::new(Script::default()));
        let plays = script.clone();
        let brain = FakeBrain::scripted(&backends, COMMAND, move |told| {
            plays.lock().unwrap().next(told)
        });
        let mut description = described(&least()).ok().unwrap();
        let custody = Custody::new(&description.teller);
        let mut prepared = Prepared::of(&mut description).ok().unwrap();
        prepared.directory = directory(&[&alice(), &bob()]).await;
        prepared.locus = Some(LocusEndpoint {
            worker: "http://127.0.0.1:1".to_owned(),
            service: SERVICE.to_owned(),
            host_api: "http://127.0.0.1:1".to_owned(),
            root: shared_secret(),
            builds: None,
            backends: Some(backends.endpoint()),
        });
        let base = Foundation::new(opening.store, opening.cap);
        let root = Scope::root(Handle::current());
        let home = Arc::new(home(base, custody, prepared, &root));
        home.start();
        Self {
            home,
            root,
            script,
            _program: (backends, brain),
        }
    }

    /// The next turn makes `calls`, one after the other.
    fn draws(&self, calls: impl IntoIterator<Item = (&'static str, Value)>) {
        let calls = calls.into_iter().collect();
        self.script.lock().unwrap().turns.push_back(calls);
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
    async fn people(&self) -> [Page<'_>; 2] {
        let alice = self.signs_in(&alice(), None).await;
        let invited = alice
            .does("invitation.create", json!({ "label": "Bob" }))
            .await;
        let code = invited["invited"]["code"].as_str().unwrap().to_owned();
        let bob = self.signs_in(&bob(), Some(&code)).await;
        [alice, bob]
    }

    async fn closes(self) {
        let deadline = Instant::now() + Duration::from_secs(10);
        assert_eq!(self.root.close(deadline).await, Vec::<String>::new());
    }
}

/// A page of the home's own that somebody is signed in to.
struct Page<'w> {
    world: &'w World,
    account: Account,
    person: PersonId,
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
    async fn signs(&self, name: &str, args: Value) -> Value {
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
    async fn thinks(&self) {
        let thinker = json!({
            "program": "thinker", "way": "brain", "command": COMMAND,
            "folder": { "kept": { "megabytes": 64 } },
        });
        self.signs("program.create", thinker).await;
        let with = json!({ "name": "aqua", "brain": { "program": { "name": "thinker" } } });
        assert!(self.does("crew.set", with).await["set"].is_object());
    }

    async fn does(&self, name: &str, args: Value) -> Value {
        let (status, answer) = self.calls(name, &args, "").await;
        assert_eq!(status, 200, "{name}: {answer}");
        answer
    }

    /// Why a call is refused.
    async fn refused(&self, name: &str, args: Value) -> String {
        let (status, answer) = self.calls(name, &args, "").await;
        assert_ne!(status, 200, "{name}: {answer}");
        answer["reason"].as_str().unwrap().to_owned()
    }

    async fn draws(&self, thread: &Value, base: u64, ops: Value) {
        let args = json!({ "thread": thread, "base": base, "ops": ops });
        let drawn = self.does("canvas.apply", args).await;
        assert_eq!(drawn["applied"]["revision"], base + 1, "{drawn}");
    }

    async fn reads(&self, thread: &Value) -> Value {
        let read = self.does("canvas.read", json!({ "thread": thread })).await;
        read["canvas"].clone()
    }

    /// Presses the button `node` as it stands.
    async fn presses(&self, thread: &Value, node: &str) -> Value {
        let read = self.reads(thread).await;
        let nodes = read["nodes"].as_array().unwrap();
        let seen = &nodes.iter().find(|it| it["node"] == node).unwrap()["face"];
        let args =
            json!({ "thread": thread, "node": node, "seen": seen, "did": { "pressed": {} } });
        self.does("canvas.act", args).await["acted"].clone()
    }

    async fn socket(&self) -> Socket {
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
struct Socket(DuplexStream);

impl Socket {
    async fn says(&mut self, frame: &Value) {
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

    async fn hears(&mut self) -> Value {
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
    async fn follows(&mut self, id: u64, stream: &str, args: Value) {
        let sub = json!({ "t": "sub", "id": id, "stream": stream, "args": args, "credit": 64 });
        self.says(&sub).await;
    }

    /// What the stream `id` says next that `is_it` says is meant.
    async fn until(&mut self, id: u64, is_it: impl Fn(&Value) -> bool) -> Value {
        loop {
            let said = self.hears().await;
            if said["id"] == id && is_it(&said) {
                return said;
            }
        }
    }
}

fn button(node: &str) -> Value {
    json!({ "add": { "node": node, "is": { "button": { "label": "Go" } } } })
}

fn note(node: &str, text: &str) -> Value {
    json!({ "add": { "node": node, "is": { "note": { "text": text } } } })
}

fn is_ended(said: &Value) -> bool {
    said["data"]["turn"]["state"] == "answered"
}

#[tokio::test]
async fn an_aqua_draws_and_is_told_what_its_person_presses_there() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let thread = &made["created"]["thread"];
    let mut page = alice.socket().await;
    page.follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;
    page.follows(2, "thread.events", json!({ "thread": thread }))
        .await;

    // Its program names no thread: the turn's own is the one it draws on.
    let ops = json!([button("go"), note("n", "Ready")]);
    world.draws([
        ("canvas-read", json!({})),
        ("canvas-apply", json!({ "base": 0, "ops": ops })),
    ]);
    world.draws([]);
    let says = json!({ "thread": thread, "body": "Draw me a button" });
    alice.does("message.send", says).await;
    let drawn = page.until(1, |_| true).await["data"]["batch"].clone();
    assert_eq!(
        (&drawn["revision"], &drawn["nodes"][0]["node"]),
        (&json!(1), &json!("go"))
    );
    let by = json!({ "person": alice.person, "through": "aqua" });
    assert_eq!((&drawn["by"], &drawn["nodes"][0]["by"]), (&by, &by));
    page.until(2, is_ended).await;

    assert_eq!(
        alice.presses(thread, "go").await,
        json!({ "revision": 2, "told": true })
    );
    page.until(2, is_ended).await;
    let told = world.script.lock().unwrap().told.clone();
    assert_eq!(told.len(), 2, "{told:?}");
    let said = format!("Your person, {}, pressed the button", alice.person);
    assert!(
        told[1].contains(&said) && told[1].contains("You drew it"),
        "{told:?}"
    );

    // To everybody else there is no such thread.
    let ops = json!([note("b", "x")]);
    for (name, args) in [
        ("canvas.read", json!({ "thread": thread })),
        (
            "canvas.apply",
            json!({ "thread": thread, "base": 2, "ops": ops }),
        ),
    ] {
        assert_eq!(bob.refused(name, args).await, "not_found", "{name}");
    }
    drop((alice, bob, page));
    world.closes().await;
}

#[tokio::test]
async fn an_aqua_draws_where_others_read_once_its_person_said_yes() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    let made = alice
        .does("shared_thread.create", json!({ "title": "Plans" }))
        .await;
    let thread = &made["created"]["thread"];
    let sits = json!({ "thread": thread, "person": bob.person });
    alice.does("shared_thread.add", sits.clone()).await;
    let mut page = alice.socket().await;
    page.follows(1, "system.cards", json!({})).await;
    let mut follows = bob.socket().await;
    follows
        .follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;

    let ops = json!([button("go"), note("n", "The plan is this")]);
    world.draws([(
        "canvas-apply",
        json!({ "beside": true, "base": 0, "ops": ops }),
    )]);
    let says = json!({ "thread": thread, "aside": true, "body": "Show Bob the plan" });
    alice.does("message.send", says).await;
    let card = page.until(1, |it| it["data"]["card"].is_string()).await["data"].clone();
    // She is shown all of it, and nobody else anything.
    assert!(card.to_string().contains("The plan is this"), "{card}");
    assert_eq!(bob.reads(thread).await["revision"], 0);
    let settle =
        json!({ "card": card["card"], "revision": card["revision"], "verdict": "allow_once" });
    alice.does("system.settle", settle).await;
    let drawn = follows.until(1, |_| true).await["data"]["batch"].clone();
    let by = json!({ "person": alice.person, "through": "aqua" });
    assert_eq!((&drawn["revision"], &drawn["by"]), (&json!(1), &by));

    // What is pressed there stands, and nobody's Aqua is told of it.
    assert_eq!(
        bob.presses(thread, "go").await,
        json!({ "revision": 2, "told": false })
    );
    let acts = json!({ "thread": thread, "of": { "acts": "go" } });
    let acts = alice.does("canvas.read", acts).await["acts"].clone();
    assert_eq!(acts["acts"][0]["person"], json!(bob.person));
    follows.until(1, |it| it["seq"] == 2).await;

    // A seat that is given up takes the canvas with it, at once.
    bob.does("shared_thread.remove", sits).await;
    assert_eq!(follows.until(1, |_| true).await["t"], "end");
    let read = json!({ "thread": thread });
    assert_eq!(bob.refused("canvas.read", read).await, "not_found");
    assert_eq!(world.script.lock().unwrap().told.len(), 1);
    drop((alice, bob, page, follows));
    world.closes().await;
}

#[tokio::test]
async fn a_file_is_brought_in_and_its_pieces_come_by_http_alone() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    let paired = alice
        .does("shared_thread.pair", json!({ "person": bob.person }))
        .await;
    let thread = &paired["paired"]["thread"];
    let mut picture = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    picture.extend([0, 0, 0, 8, 0, 0, 0, 8, 8, 6, 0, 0, 0, 1, 2, 3, 4]);
    let content = json!({ "base64": b64::encode(&picture) });
    let write = json!({ "path": "data/p.png", "content": content });
    let written = alice.does("file.write", write).await;
    let seen = &written["written"]["revision"];
    let bring = json!({ "bring": { "asset": "p", "file": "data/p.png", "seen": seen } });
    let image =
        json!({ "add": { "node": "i", "is": { "image": { "asset": "p", "says": "It" } } } });
    alice.draws(thread, 0, json!([bring, image])).await;

    let blob = bob.reads(thread).await["assets"][0]["blob"].clone();
    let asset = json!({ "thread": thread, "blob": blob });
    let piece = bob.does("canvas.asset", asset.clone()).await["piece"].clone();
    assert_eq!(
        b64::decode(piece["base64"].as_str().unwrap()).unwrap(),
        picture
    );
    let made = bob.does("thread.create", json!({ "title": "Mine" })).await;
    let elsewhere = json!({ "thread": made["created"]["thread"], "blob": blob });
    assert_eq!(bob.refused("canvas.asset", elsewhere).await, "not_found");
    let mut page = bob.socket().await;
    page.says(&json!({ "t": "call", "id": 1, "op": "canvas.asset", "args": asset, "idem": "k1" }))
        .await;
    let ret = page.until(1, |_| true).await;
    assert_eq!(ret["refusal"]["reason"], "not_offered_here", "{ret}");

    // Whoever is there is seen for as long as their page is open.
    page.follows(2, "canvas.presence", json!({ "thread": thread }))
        .await;
    let you = page.until(2, |_| true).await["data"]["you"].clone();
    let mut hers = alice.socket().await;
    hers.follows(1, "canvas.presence", json!({ "thread": thread }))
        .await;
    let here = hers.until(1, |_| true).await["data"]["here"].clone();
    assert_eq!(
        here,
        json!([{ "person": bob.person, "screen": you, "now": {} }])
    );
    let tell = json!({ "thread": thread, "screen": you, "now": { "picked": ["i", "none"] } });
    assert_eq!(
        alice.refused("canvas.tell", tell.clone()).await,
        "not_found"
    );
    bob.does("canvas.tell", tell).await;
    let moved = hers.until(1, |_| true).await["data"]["here"][0]["now"].clone();
    assert_eq!(moved, json!({ "picked": ["i"] }));
    drop(page);
    assert_eq!(hers.until(1, |_| true).await["data"]["left"], json!([you]));
    drop((alice, bob, hers));
    world.closes().await;
}

/// A revision that touches as much as an item tells comes in one frame that a
/// page takes, and one that touches more has the page read again.
#[tokio::test]
async fn the_longest_change_there_is_comes_in_one_frame() {
    let world = World::new().await;
    let [alice, _] = world.people().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let thread = &made["created"]["thread"];
    let mut page = alice.socket().await;
    page.follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;
    // Each letter is two in JSON. The first two calls draw, and the third
    // moves all that is there at once.
    let text = "\"".repeat(4_096);
    let node = |nth: usize| format!("{nth:-<64}");
    let draws = |range: std::ops::Range<usize>| -> Value {
        range.map(|nth| note(&node(nth), &text)).collect()
    };
    let moves = |count: usize| -> Value {
        let rect = json!({ "x": 1, "y": 1, "w": 100, "h": 100 });
        let set = |nth| json!({ "set": { "node": node(nth), "rect": rect } });
        (0..count).map(set).collect()
    };
    let mut told = async |revision: u64| {
        let said = page.until(1, |it| it["seq"] == revision).await;
        (said["data"].clone(), said.to_string().len())
    };
    alice.draws(thread, 0, draws(0..14)).await;
    alice.draws(thread, 1, draws(14..28)).await;
    alice.draws(thread, 2, moves(28)).await;
    let (change, long) = told(3).await;
    assert_eq!(change["batch"]["nodes"].as_array().unwrap().len(), 28);
    assert!(long > 230 * 1024, "{long}");
    alice.draws(thread, 3, draws(28..32)).await;
    alice.draws(thread, 4, moves(32)).await;
    assert_eq!(told(5).await.0, json!({ "reread": true }));
    drop((alice, page));
    world.closes().await;
}

/// What an erased person had goes from every part of the home, and what they
/// put on a canvas of others stays there.
#[tokio::test]
async fn an_athanor_that_is_erased_takes_its_canvases() {
    let name = format!("cyfrd-erased-{}", std::process::id());
    let folder = Folder(std::env::temp_dir().join(name));
    let clock = arca::testkit::clock();
    let domains = crate::opening::DOMAINS;
    let opening = arca::testkit::opening_in(&folder.0, None, domains, &clock).unwrap();
    let world = World::of(opening).await;
    let [alice, bob] = world.people().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let own = &made["created"]["thread"];
    let paired = alice
        .does("shared_thread.pair", json!({ "person": bob.person }))
        .await;
    let shared = &paired["paired"]["thread"];
    for thread in [own, shared] {
        alice.draws(thread, 0, json!([note("n", "x")])).await;
    }
    alice.draws(own, 1, json!([button("go")])).await;
    alice.presses(own, "go").await;
    // Whoever reads the file finds as much of the thread as anybody does.
    let of = own.as_str().unwrap().to_owned();
    let held = async || {
        let count =
            |table: &str| format!("(SELECT count(*) FROM canvas_{table} WHERE thread_id = '{of}')");
        let tables = ["scenes", "nodes", "log", "history", "acts", "answers"].map(count);
        let sql = format!("SELECT {} AS n", tables.join(" + "));
        let rows = arca::testkit::read_by_hand(&folder.0, &sql);
        rows[0][0].1.parse::<usize>().unwrap()
    };
    assert!(held().await > 6);
    purging(&world.home.sanctum, alice.person).await;
    let goes = async {
        while held().await > 0 {
            sleep(Duration::from_millis(5)).await;
        }
    };
    timeout(WITHIN, goes).await.expect("it is erased");
    let read = bob.reads(shared).await;
    assert_eq!(read["nodes"][0]["by"]["person"], json!(alice.person));
    drop((alice, bob));
    world.closes().await;
}
