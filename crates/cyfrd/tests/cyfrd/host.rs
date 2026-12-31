// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever hosts a home, as its witness: a socket that keeps how far the home
//! has come in memory, whichever program's test starts it. What it is asked
//! and is not to be (`contracts/vectors/witness_wire.json`) fails the test.

use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use prima::Mark;
use serde_json::{Value, json};

const VERSION: &str = "cyfr-witness/v1";

/// How it answers.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Says {
    /// What it keeps.
    Keeps,
    /// What it has to whoever asks, and nothing to whoever tells it more.
    Reads,
    /// Nothing, and keeps whoever asks waiting.
    Nothing,
    /// That it is another home's.
    Refuses,
}

struct Kept {
    has: Option<Mark>,
    says: Says,
    /// Everything it was told, whether or not it answered.
    told: Vec<Mark>,
}

/// It is gone when the test is, with its thread and its socket.
pub(crate) struct Host {
    kept: Arc<Mutex<Kept>>,
    listener: Arc<UnixListener>,
    answers: Option<thread::JoinHandle<()>>,
}

impl Host {
    pub(crate) fn new(at: &Path, home: &'static str) -> Self {
        let listener = Arc::new(UnixListener::bind(at).unwrap());
        let kept = Arc::new(Mutex::new(Kept {
            has: None,
            says: Says::Keeps,
            told: Vec::new(),
        }));
        let answers = {
            let (listener, kept) = (listener.clone(), kept.clone());
            thread::spawn(move || answers(&listener, home, &kept))
        };
        Self {
            kept,
            listener,
            answers: Some(answers),
        }
    }

    pub(crate) fn says(&self, says: Says) {
        self.kept.lock().unwrap().says = says;
    }

    pub(crate) fn has(&self) -> Option<Mark> {
        self.kept.lock().unwrap().has
    }

    /// Has it keep this and nothing else, as one that was itself put back.
    pub(crate) fn is_put_back(&self, has: Option<Mark>) {
        self.kept.lock().unwrap().has = has;
    }

    pub(crate) fn told(&self) -> Vec<Mark> {
        self.kept.lock().unwrap().told.clone()
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        rustix::net::shutdown(&*self.listener, rustix::net::Shutdown::Both).unwrap();
        let answered = self.answers.take().unwrap().join();
        if !thread::panicking() {
            answered.unwrap();
        }
    }
}

fn answers(listener: &UnixListener, home: &str, kept: &Mutex<Kept>) {
    let mut waits = Vec::new();
    while let Ok((mut stream, _)) = listener.accept() {
        stream
            .set_read_timeout(Some(Duration::from_secs(20)))
            .unwrap();
        let mut length = [0; 4];
        if stream.read_exact(&mut length).is_err() {
            continue;
        }
        let mut text = vec![0; u32::from_be_bytes(length) as usize];
        if stream.read_exact(&mut text).is_err() {
            continue;
        }
        let asked: Value = serde_json::from_slice(&text).unwrap();
        assert_eq!(
            (&asked["v"], &asked["home"]),
            (&json!(VERSION), &json!(home))
        );
        let is_told = asked["op"] == "report";
        assert!(is_told || asked["op"] == "read", "{asked}");
        let mut kept = kept.lock().unwrap();
        if is_told {
            let mark = Mark {
                generation: serde_json::from_value(asked["generation"].clone()).unwrap(),
                authority_rev: asked["authority_rev"].as_u64().unwrap(),
            };
            kept.told.push(mark);
            if kept.says == Says::Keeps {
                kept.has = Some(kept.has.map_or(mark, |has| has.furthest(mark)));
            }
        }
        let answer = match kept.says {
            Says::Nothing => None,
            Says::Reads if is_told => None,
            Says::Refuses => Some(json!({ "v": VERSION, "is": "refused" })),
            Says::Keeps | Says::Reads => Some(match kept.has {
                None => json!({ "v": VERSION, "is": "nothing" }),
                Some(has) => json!({
                    "v": VERSION, "is": "kept", "generation": has.generation,
                    "authority_rev": has.authority_rev,
                }),
            }),
        };
        let Some(answer) = answer else {
            waits.push(stream);
            continue;
        };
        let text = answer.to_string();
        let length = u32::try_from(text.len()).unwrap().to_be_bytes();
        let _ = stream.write_all(&[&length, text.as_bytes()].concat());
    }
}
