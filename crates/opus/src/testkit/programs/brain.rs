// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The driver of a program that is a person's brain. It answers whatever it
//! is told as a real one does whose program does as it is asked, unless a
//! test says what it answers instead.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::time::{sleep, timeout};

use super::super::locus::backends::{Does, FakeBackends, Heard, Plays, Start};
use crate::locus::brain::command::post_uuid;
use crate::locus::brain::event::{Event, Hello};
use crate::locus::brain::reason::reason;
use crate::locus::brain::value::Id;
use crate::locus::brain::{MAX_DETAIL_BYTES, VERSION};

/// What a test has a driver do with something it is told: its lines, or none
/// where it does as it always does. A line of the program's own needs no
/// `gen` and no `work`.
type Script = Arc<dyn Fn(&Value) -> Option<Vec<Value>> + Send + Sync>;

/// Every process of one driver. Clones are the same ones.
#[derive(Clone)]
pub struct FakeBrain {
    script: Script,
    told: Arc<Mutex<Vec<Value>>>,
    starts: Arc<Mutex<Vec<Start>>>,
}

/// One process of it.
struct Process {
    brain: FakeBrain,
    generation: Value,
    work: Value,
}

/// The lines that are the program's own, of the work it was given last.
const NATIVE: [&str; 10] = [
    "text", "said", "own", "ask", "question", "unasked", "usage", "idle", "error", "written",
];

impl FakeBrain {
    /// Has every process of `backends` whose program is `command` be one,
    /// which does as it always does.
    pub fn plays(backends: &FakeBackends, command: &str) -> Self {
        Self::scripted(backends, command, |_| None)
    }

    /// One that answers what it is told as `script` says.
    pub fn scripted(
        backends: &FakeBackends,
        command: &str,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        let brain = Self {
            script: Arc::new(script),
            told: Arc::default(),
            starts: Arc::default(),
        };
        let one = brain.clone();
        backends.plays(command, move || Process {
            brain: one.clone(),
            generation: Value::Null,
            work: Value::Null,
        });
        brain
    }

    /// Has every process of `backends` whose program is `command` say `lines` as
    /// it begins, whatever it is told, after what a driver says first.
    pub fn forges(backends: &FakeBackends, command: &str, lines: Vec<Value>) {
        let mut said = hello();
        said.extend(lines.iter().map(|line| Does::line(&line.to_string())));
        backends.plays(command, move || {
            let said = said.clone();
            move |heard: Heard<'_>| match heard {
                Heard::Started(_) => said.clone(),
                _ => Vec::new(),
            }
        });
    }

    fn lines(&self) -> MutexGuard<'_, Vec<Value>> {
        self.told.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Everything its processes were told, in order.
    pub fn told(&self) -> Vec<Value> {
        self.lines().clone()
    }

    /// How each of its processes was started, in order.
    pub fn starts(&self) -> Vec<Start> {
        self.starts.lock().unwrap().clone()
    }

    /// What of it was a message of this name.
    pub fn heard(&self, name: &str) -> Vec<Value> {
        let mut told = self.told();
        told.retain(|line| line["t"] == name);
        told
    }

    /// Waits until it was told a message of this name.
    pub async fn until_heard(&self, name: &str) {
        let heard = async {
            while self.heard(name).is_empty() {
                sleep(Duration::from_millis(5)).await;
            }
        };
        let heard = timeout(Duration::from_secs(20), heard).await;
        heard.unwrap_or_else(|_| panic!("it was told no {name}"));
    }

    /// The refusal of what it was told as `id`: the driver's own `kind` of
    /// failure, and the program's `words` for it.
    pub fn refuses(id: &Value, kind: &str, words: &str) -> Value {
        json!({ "t": "refused", "id": id, "reason": reason(kind, words, MAX_DETAIL_BYTES) })
    }

    /// What the answer to the post `post` used of the model `model`: what it
    /// read, wrote, read of a cache and wrote there.
    pub fn uses(post: &str, model: &str, [read, wrote, cached, kept]: [u64; 4]) -> Value {
        let result = Id::new(post).as_ref().map(post_uuid);
        json!({ "t": "usage", "result": result, "accounting": "complete", "models": [{
            "model": model, "input_tokens": read, "output_tokens": wrote,
            "cache_read_tokens": cached, "cache_write_tokens": kept,
        }] })
    }

    /// The program says `lines` by itself, in the process `session` at the
    /// work `work`.
    pub fn says(backends: &FakeBackends, session: &str, work: &str, lines: Vec<Value>) {
        let of = |line| completed(line, &json!(1), &json!(work));
        backends.has(session, lines.into_iter().map(of).collect());
    }
}

/// What a driver says first.
fn hello() -> Vec<Does> {
    let hello = Id::new("fake").zip(Id::new("boot")).map(|(driver, boot)| {
        Event::Hello(Hello {
            version: VERSION,
            driver,
            boot,
        })
    });
    hello.iter().map(|it| Does::line(&it.line())).collect()
}

fn completed(mut line: Value, generation: &Value, work: &Value) -> Does {
    let name = line["t"].as_str().unwrap_or_default().to_owned();
    if NATIVE.contains(&name.as_str()) {
        line["gen"] = generation.clone();
        if !work.is_null() {
            line["work"] = work.clone();
        }
    }
    Does::line(&line.to_string())
}

/// What a driver answers whose program does as it is asked: a post is said
/// back.
fn always(told: &Value) -> Vec<Value> {
    let id = &told["id"];
    let accepted = json!({ "t": "accepted", "id": id });
    match told["t"].as_str().unwrap_or_default() {
        "start" => {
            let session = &told["session"];
            let fresh = session.is_null();
            let name = if fresh { &json!("session-1") } else { session };
            vec![json!({ "t": "started", "session": name, "fresh": fresh, "held": [] })]
        }
        "post" => {
            let text = &told["content"][0]["text"];
            vec![
                accepted,
                json!({ "t": "said", "message": format!("m-{}", id.as_str().unwrap_or_default()),
                    "text": text.as_str().unwrap_or("I see it.") }),
                json!({ "t": "idle", "answered": [id], "stop": "end_turn" }),
            ]
        }
        "models" => vec![json!({ "t": "models", "id": id,
            "models": [{ "id": "large", "name": "Large", "efforts": ["low", "high"] }],
            "access": [{ "id": "default", "name": "Default" }] })],
        "status" => vec![json!({ "t": "status", "id": id, "program": "available",
            "version": "1.2.3", "account": "signed_in", "plan": "plus", "offers": ["update"] })],
        "update" => vec![json!({ "t": "updated", "id": id, "change": "changed",
            "before": "1.2.3", "after": "1.3.0" })],
        "forget" => vec![json!({ "t": "forgot", "id": id, "session": told["session"] })],
        // Of a request of its program's. Nothing answers these.
        "more" | "response" | "body" | "over" => Vec::new(),
        _ => vec![accepted],
    }
}

impl Plays for Process {
    fn hears(&mut self, heard: Heard<'_>) -> Vec<Does> {
        let line = match heard {
            Heard::Started(start) => {
                self.brain.starts.lock().unwrap().push(start.clone());
                return hello();
            }
            Heard::Line(line) => line,
            Heard::Bytes(_) | Heard::Resized(_) => return Vec::new(),
        };
        let Ok(told) = serde_json::from_str::<Value>(line) else {
            return Vec::new();
        };
        match told["t"].as_str() {
            Some("start") => self.generation = told["gen"].clone(),
            Some("work") => self.work = told["work"].clone(),
            _ => {}
        }
        self.brain.lines().push(told.clone());
        let lines = (self.brain.script)(&told).unwrap_or_else(|| always(&told));
        let of = |line| completed(line, &self.generation, &self.work);
        lines.into_iter().map(of).collect()
    }
}
