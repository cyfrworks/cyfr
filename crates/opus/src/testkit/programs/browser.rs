// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The driver of a person's browser. It starts at once and does whatever it
//! is asked, unless a test says what it answers instead.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::b64;
use serde_json::{Value, json};

use super::super::locus::backends::{Does, FakeBackends, Heard, Plays};
use crate::locus::browser::frame::{Decoder, encode};
use crate::locus::browser::message::{FromDriver, Hello, ToDriver};
use crate::locus::browser::{MAX_TO_DRIVER, VERSION};

/// What a test has a driver do with a message: its own messages, or none
/// where it does as it always does.
type Script = Arc<dyn Fn(&Value) -> Option<Vec<Value>> + Send + Sync>;

/// Every process of one driver. Clones are the same ones.
#[derive(Clone)]
pub struct FakeBrowser {
    script: Script,
    told: Arc<Mutex<Vec<Value>>>,
}

/// One process of it.
struct Process {
    browser: FakeBrowser,
    decoder: Decoder,
    /// How many parts each page that was put is still waited for.
    puts: BTreeMap<u64, u64>,
}

impl FakeBrowser {
    /// Has every process of `backends` whose program is `command` be one,
    /// which does as it always does.
    pub fn plays(backends: &FakeBackends, command: &str) -> Self {
        Self::scripted(backends, command, |_| None)
    }

    /// One that answers what it is told as `script` says. It is told that it
    /// was started by `{"t": "started"}`.
    pub fn scripted(
        backends: &FakeBackends,
        command: &str,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        let browser = Self {
            script: Arc::new(script),
            told: Arc::default(),
        };
        let one = browser.clone();
        backends.plays(command, move || Process {
            browser: one.clone(),
            decoder: Decoder::new(MAX_TO_DRIVER),
            puts: BTreeMap::new(),
        });
        browser
    }

    /// The answer of the request `id`: `{"ok": …}` or `{"error": …}`.
    pub fn answers(id: &Value, answer: &Value) -> Value {
        let part = b64::encode(answer.to_string().as_bytes());
        json!({ "t": "res", "id": id, "seq": 0, "of": 1, "part": part })
    }

    fn messages(&self) -> MutexGuard<'_, Vec<Value>> {
        self.told.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Everything its processes were told by this name, in order.
    pub fn heard(&self, name: &str) -> Vec<Value> {
        let mut told = self.messages().clone();
        told.retain(|message| message["t"] == name);
        told
    }

    /// The first message of one that runs, or that says why it does not.
    pub fn hello(error: Option<&str>) -> Value {
        let hello = FromDriver::Hello(Hello {
            version: VERSION,
            chunk: 49_152,
            keep_ms: 120_000,
            error: error.map(str::to_owned),
        });
        serde_json::from_str(&hello.body()).unwrap_or_default()
    }

    /// The browser says `messages` by itself, in the process `session`.
    pub fn says(backends: &FakeBackends, session: &str, messages: &[Value]) {
        backends.has(session, messages.iter().map(framed).collect());
    }
}

fn framed(message: &Value) -> Does {
    Does::Writes(encode(&message.to_string()))
}

impl Process {
    fn hears(&mut self, told: &Value) -> Vec<Does> {
        self.browser.messages().push(told.clone());
        let said = (self.browser.script)(told);
        let said = said.unwrap_or_else(|| self.always(told));
        let mut does: Vec<_> = said.iter().map(framed).collect();
        if said.iter().any(|message| message["t"] == "bye") {
            does.push(Does::Exits(0));
        }
        does
    }

    /// What a driver answers that does whatever it is asked.
    fn always(&mut self, told: &Value) -> Vec<Value> {
        let (id, number) = (&told["id"], told["id"].as_u64().unwrap_or_default());
        let done = json!({ "ok": {} });
        match told["t"].as_str().unwrap_or_default() {
            "started" => vec![FakeBrowser::hello(None)],
            "req" => match told["of"].as_u64() {
                Some(parts) if parts > 0 => {
                    self.puts.insert(number, parts);
                    Vec::new()
                }
                _ => vec![FakeBrowser::answers(id, &done)],
            },
            "part" => {
                let left = self.puts.entry(number).or_default();
                *left = left.saturating_sub(1);
                if *left > 0 {
                    return Vec::new();
                }
                self.puts.remove(&number);
                vec![FakeBrowser::answers(id, &done)]
            }
            "end" => vec![json!({ "t": "bye" })],
            _ => Vec::new(),
        }
    }
}

impl Plays for Process {
    fn hears(&mut self, heard: Heard<'_>) -> Vec<Does> {
        let bodies = match heard {
            Heard::Started(_) => return self.hears(&json!({ "t": "started" })),
            Heard::Bytes(bytes) => self.decoder.feed(bytes),
            Heard::Line(_) | Heard::Resized(_) => return Vec::new(),
        };
        // What is no message of the home's is passed over, as a driver does.
        let told = bodies
            .iter()
            .filter(|body| ToDriver::read(body).is_some())
            .filter_map(|body| serde_json::from_slice::<Value>(body).ok());
        let told: Vec<_> = told.collect();
        told.iter().flat_map(|told| self.hears(told)).collect()
    }
}
