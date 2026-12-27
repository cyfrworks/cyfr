// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every exchange of `contracts/vectors/sync_wire.json`, said to a home as
//! its kernel says it: each frame the home answers with is the one written,
//! and nothing is said between them or after the last.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::testkit::own_vectors;
use prima::{Ingress, StandingId};
use sanctum::testing::FakeCustody;
use serde_json::{Value, json};

use crate::support::{Heard, House, Kernel, ORIGIN, WEATHER, WITHIN};

/// The frame the file's exchanges name, which no home has opened.
const FRAME: &str = "frm_01a09fee-045b-770b-b745-a62792bb8798";

/// Who an exchange's socket is asked for by.
#[derive(Clone, Copy, PartialEq)]
enum Who {
    Session,
    Chat,
    Nobody,
}

/// A home an exchange is said to, and what the file's names are in it.
struct Home {
    house: House,
    cookie: String,
    chat: Option<StandingId>,
    kernel: Kernel,
    /// The file's names, each beside what this home has in its place.
    named: Vec<(String, String)>,
    /// The session a socket before this one was told, if one was opened.
    before: Option<Value>,
    /// Whether the socket is of another session than the one before.
    another: bool,
    /// The stream each number reads.
    reads: BTreeMap<u64, String>,
    /// What the run a frame starts is made to come to.
    comes_to: Option<Value>,
    cards: u64,
}

fn text(value: &Value) -> &str {
    value.as_str().expect("text")
}

/// What a step's text holds.
fn read(step: &Value) -> Value {
    serde_json::from_str(text(step)).expect("a frame")
}

/// Every thing an exchange's home is made to do, of the kind `kind`.
fn happens<'e>(exchange: &'e Value, kind: &str) -> Vec<&'e Value> {
    let steps = exchange["steps"].as_array().unwrap().iter();
    steps.filter_map(|step| step["happens"].get(kind)).collect()
}

/// What a socket of `cookie`'s session is told first, and the socket is gone.
async fn told(house: &House, cookie: &str) -> Value {
    let ask = Kernel::asks().header("origin", ORIGIN);
    let ask = ask.header("cookie", cookie);
    let mut kernel = Kernel::opens(house, Ingress::Loopback, ask).await.unwrap();
    kernel.says(&json!({ "t": "hello", "v": 1 })).await;
    let ready = kernel.hears().await;
    assert_eq!(ready["t"], "ready");
    ready
}

impl Home {
    /// A home that holds what `exchange` says it does, with the socket the
    /// exchange is said over and nothing said over it yet.
    async fn of(exchange: &Value, written: &Value) -> Self {
        let tells = happens(exchange, "tells");
        let runs = tells.iter().fold(Scripted::default(), |script, _| {
            script.then(Ok(RunState::Running))
        });
        let house = House::with(runs, FakeCustody::default(), Vec::new());
        let mut cookie = house.alice().await;
        let who = match happens(exchange, "asks").first().map(|who| text(who)) {
            None => Who::Session,
            Some("chat") => Who::Chat,
            Some("nobody") => Who::Nobody,
            Some(other) => panic!("nobody asks as {other}"),
        };
        let chat = match who {
            Who::Chat => Some(house.chat(&cookie).await),
            Who::Session | Who::Nobody => None,
        };

        let mut cards = 0;
        for held in exchange["held"].as_array().into_iter().flatten() {
            let gone = held["gone"].as_u64().unwrap();
            let items = held["items"].as_array().unwrap();
            match text(&held["stream"]) {
                "thread.events" => {
                    for place in 0..gone {
                        house.thread.say(json!({ "gone": place }));
                    }
                    for item in items {
                        house.thread.say(read(item));
                    }
                    house.thread.forgets(gone);
                }
                "system.cards" => {
                    assert_eq!(gone, 0, "a card that is open is kept");
                    for _ in items {
                        cards += 1;
                        let host = format!("held-{cards}.example");
                        house.asks_leave(&cookie, &host).await;
                    }
                }
                other => panic!("no home here holds {other}"),
            }
        }

        // An exchange whose home opened anew, or whose session is another,
        // has a socket before it, which is told what there was then.
        let opens = happens(exchange, "opens").first().copied();
        let mut before = None;
        let mut another = false;
        let mut named = Vec::new();
        let activation = house.sanctum.store().activation().to_string();
        if let Some(opens) = opens {
            before = Some(told(&house, &cookie).await);
            another = opens["session_id"] != written["session_id"];
            if another {
                cookie = house.alice().await;
            }
        }
        // The opening the file's kernels were at is this home's own unless
        // the exchange says the home opened anew since.
        if opens.is_none_or(|opens| opens["activation"] == written["activation"]) {
            named.push((text(&written["activation"]).to_owned(), activation));
        }
        if !tells.is_empty() {
            let args = json!({ "entry": WEATHER });
            let opened = house.calls(&cookie, "frame.open", &args).await.json();
            let frame = text(&opened["opened"]["frame"]).to_owned();
            named.push((FRAME.to_owned(), frame));
        }
        // A session that ends at its own time is met just before it.
        if happens(exchange, "ends")
            .iter()
            .any(|ends| **ends == "expired")
        {
            let ready = told(&house, &cookie).await;
            let expires = ready["session_expires"].as_u64().unwrap();
            house.clock.advance_ms(expires - house.clock.now().0 - 100);
        }

        let ask = Kernel::asks();
        let ask = match (who, &chat) {
            (Who::Chat, Some((_, token))) => ask.bearer(token),
            (Who::Nobody, _) => ask.header("origin", ORIGIN),
            _ => ask.header("origin", ORIGIN).header("cookie", &cookie),
        };
        let kernel = Kernel::opens(&house, Ingress::Loopback, ask).await;
        Self {
            house,
            cookie,
            chat: chat.map(|(channel, _)| channel),
            kernel: kernel.unwrap_or_else(|why| panic!("{why:?}")),
            named,
            before,
            another,
            reads: BTreeMap::new(),
            comes_to: None,
            cards,
        }
    }

    /// `frame` with this home's names in the place of the file's.
    fn here(&self, frame: &str) -> String {
        let named = self.named.iter();
        named.fold(frame.to_owned(), |frame, (written, here)| {
            frame.replace(written, here)
        })
    }

    /// `frame` with the file's names in the place of this home's.
    fn as_written(&self, frame: &Value) -> Value {
        let named = self.named.iter();
        let frame = named.fold(frame.to_string(), |frame, (written, here)| {
            frame.replace(here, written)
        });
        serde_json::from_str(&frame).unwrap()
    }

    async fn kernel_says(&mut self, frame: &str) {
        let said = read(&json!(frame));
        if said["t"] == "sub" {
            let stream = text(&said["stream"]).to_owned();
            self.reads.insert(said["id"].as_u64().unwrap(), stream);
        }
        let frame = self.here(frame);
        self.kernel.says_text(&frame).await;
        // The run a frame asked for comes to what the home was told it does.
        if said["msg"]["t"] == "invoke"
            && let Some(ok) = self.comes_to.take()
        {
            let started = async {
                loop {
                    if let Some(started) = self.house.runs.started().first() {
                        return started.run;
                    }
                    tokio::time::sleep(Duration::from_millis(2)).await;
                }
            };
            let run = tokio::time::timeout(WITHIN, started).await.unwrap();
            let ok = prima::json::read(ok.to_string().as_bytes()).unwrap();
            self.house.ends(run, RunEnd::Completed(ok)).await;
        }
    }

    /// The home says `expected` next, a ready and a card apart: those say
    /// what this home has, in the members and the order the file has.
    async fn home_says(&mut self, expected: &Value, why: &str) {
        let said = self.kernel.hears().await;
        let members =
            |frame: &Value| -> Vec<String> { frame.as_object().unwrap().keys().cloned().collect() };
        if expected["t"] == "ready" {
            assert_eq!(members(&said), members(expected), "{why}: {said}");
            let activation = self.house.sanctum.store().activation().to_string();
            assert_eq!(said["activation"], activation, "{why}");
            if let Some(before) = &self.before {
                let same = said["session_id"] == before["session_id"];
                assert_eq!(same, !self.another, "{why}: {said} after {before}");
            }
            return;
        }
        let reads = expected["id"].as_u64().and_then(|id| self.reads.get(&id));
        if expected["t"] == "ev" && reads.is_some_and(|stream| stream == "system.cards") {
            assert_eq!(members(&said), members(expected), "{why}: {said}");
            let place = |frame: &Value| (frame["t"].clone(), frame["id"].clone());
            assert_eq!(place(&said), place(expected), "{why}: {said}");
            assert_eq!(said["data"]["state"], "open", "{why}: {said}");
            return;
        }
        assert_eq!(self.as_written(&said), *expected, "{why}");
    }

    async fn closes(&mut self, code: u64, why: &str) {
        loop {
            match self.kernel.next().await {
                Heard::Said(ping) if ping["t"] == "ping" => {}
                closed => {
                    let code = u16::try_from(code).unwrap();
                    assert_eq!(closed, Heard::Closed(Some(code)), "{why}");
                    return;
                }
            }
        }
    }

    async fn does(&mut self, happens: &Value) {
        let (kind, what) = happens.as_object().unwrap().iter().next().unwrap();
        match kind.as_str() {
            // Who asks, and of which opening, is how the home began.
            "asks" | "opens" => {}
            "says" => match text(&what["stream"]) {
                "thread.events" => drop(self.house.thread.say(read(&what["data"]))),
                "system.cards" => {
                    self.cards += 1;
                    let host = format!("said-{}.example", self.cards);
                    self.house.asks_leave(&self.cookie, &host).await;
                }
                other => panic!("no home here says anything in {other}"),
            },
            "forgets" => self.house.thread.forgets(what["gone"].as_u64().unwrap()),
            "revokes" => self.house.thread.revokes(),
            "ends" => self.ends(text(what)).await,
            "tells" => {
                // A run a test scripts says nothing while it goes: what it
                // comes to is all its frame hears of it.
                let results = what.as_array().unwrap().iter().map(read);
                let mut results = results.filter(|msg| msg["t"] == "result");
                self.comes_to = results.next().map(|msg| msg["ok"].clone());
            }
            other => panic!("no home here {other}"),
        }
    }

    async fn ends(&mut self, how: &str) {
        match (how, self.chat) {
            ("ended", Some(channel)) => {
                let args = json!({ "channel": channel });
                let revoked = self.house.calls(&self.cookie, "channel.revoke", &args);
                assert_eq!(revoked.await.status, 200);
            }
            ("ended", None) => {
                let token = self.cookie.split_once('=').unwrap().1.to_owned();
                let people = self.house.sanctum.people();
                let token = prima::Secret::new(token);
                people.sign_out(&token, ORIGIN).await.unwrap();
            }
            ("expired", None) => self.house.clock.advance_ms(1_000),
            ("closing", _) => self.house.emissary.drain(Instant::now() + WITHIN).await,
            (other, _) => panic!("no home here ends as {other}"),
        }
    }
}

/// Whether `step` is the home's to answer: a frame of its own, or its close.
fn answers(step: Option<&Value>) -> bool {
    step.is_some_and(|step| step.get("home").is_some() || step.get("closes").is_some())
}

#[tokio::test]
async fn every_exchange_goes_with_a_home_as_it_is_written() {
    let exchanges = own_vectors("sync_wire").raw_cases("exchanges");
    let exchanges = exchanges.iter().map(|exchange| {
        let members = exchange.iter();
        let members = members.map(|(name, raw)| (name.clone(), read(&json!(raw.get()))));
        Value::Object(members.collect())
    });
    let exchanges: Vec<Value> = exchanges.collect();
    // What the file's first kernel is told names its opening and session.
    let written = read(&exchanges[0]["steps"][1]["home"]);
    assert_eq!(written["t"], "ready");

    for exchange in &exchanges {
        let why = text(&exchange["why"]);
        let mut home = Home::of(exchange, &written).await;
        let steps = exchange["steps"].as_array().unwrap();
        // A run that says something while it goes is none a test scripts.
        let heard = |step: &&Value| {
            step.get("home")
                .is_none_or(|frame| read(frame)["msg"]["t"] != "event")
        };
        let steps: Vec<&Value> = steps.iter().filter(heard).collect();
        let mut closed = false;
        for (at, step) in steps.iter().enumerate() {
            if let Some(frame) = step.get("kernel") {
                home.kernel_says(text(frame)).await;
            } else if let Some(frame) = step.get("home") {
                home.home_says(&read(frame), why).await;
            } else if let Some(code) = step.get("closes") {
                home.closes(code.as_u64().unwrap(), why).await;
                closed = true;
            } else {
                home.does(&step["happens"]).await;
            }
            // Between two steps nothing else is said.
            let next = steps.get(at + 1).copied();
            if !closed && step.get("home").is_none() && !answers(next) {
                home.kernel.hears_nothing().await;
            }
        }
        // And nothing after the last.
        home.kernel.says_no_more().await;
    }
}
