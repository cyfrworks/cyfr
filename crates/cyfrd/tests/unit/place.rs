// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home asks its host for a place, held to the vectors whoever answers is
//! held to, and what it takes for an answer.

use std::sync::atomic::{AtomicUsize, Ordering};

use prima::testkit::{cases, integer, text as said, unhex, vectors};
use serde_json::Value as Json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::UnixListener;

use super::*;
use crate::homesock;

fn home() -> HomeId {
    HomeId::parse("abcdefghijklmnop").unwrap()
}

const NODE: &str = "0123456789abcdef0123456789abcdef";
const SOME: Room = Room {
    memory_bytes: 1 << 30,
    processors: 2,
};

/// It as the client asks it. None for one that a home of ours never asks: what an
/// athanor keeps does not move, and so no place is left for another.
fn asks(ask: &Json) -> Option<Asks<'_>> {
    let handle = said(&ask["handle"]);
    let memory_bytes = integer(&ask["memory_bytes"]);
    let node = ask.get("node_id").map(said);
    Some(match said(&ask["op"]) {
        "place" if ask.get("leaves").is_some() => return None,
        "place" => Asks::Place {
            handle,
            room: Room {
                memory_bytes,
                processors: integer(&ask["processors"]),
            },
            node,
        },
        _ => Asks::Release {
            handle,
            node: node.unwrap(),
            memory_bytes,
            last: ask["last"].as_bool().unwrap(),
        },
    })
}

#[tokio::test]
async fn every_question_and_every_answer_is_as_the_vectors_have_it() {
    let wire = vectors("place_wire");
    // Whoever answers is held to the rest: whom it answers at the socket, and
    // which questions are none.
    wire.assert_sections(
        &[
            "answers",
            "answers_refused",
            "asks",
            "bounds",
            "frames_refused",
            "version",
        ],
        &["asks_refused", "socket"],
    );
    assert_eq!(said(wire.section("version")), VERSION);
    let bounds = wire.section("bounds");
    assert_eq!(integer(&bounds["text_bytes"]), TEXT_BYTES as u64);
    assert_eq!(integer(&bounds["answer_bytes"]), ANSWER_BYTES as u64);
    let within = ANSWERS_WITHIN.as_millis() as u64;
    assert_eq!(integer(&bounds["within_ms"]), within);

    let mut asked = 0;
    for case in wire.cases("asks") {
        if let Some(asks) = asks(&case["ask"]) {
            let written = asks.written(home()).unwrap();
            assert_eq!(written, unhex(&case["bytes"]), "{}", case["why"]);
            asked += 1;
        }
    }
    assert_eq!((asked, wire.cases("asks").len()), (6, 7));

    for case in wire.cases("answers") {
        let (why, answer) = (&case["why"], &case["answer"]);
        let framed = unhex(&case["bytes"]);
        let text = homesock::text(&mut framed.as_slice(), ANSWER_BYTES).await;
        let of = |handle: &str| assert_eq!(handle, said(&answer["handle"]), "{why}");
        let is = match Answer::read(&text.unwrap()).unwrap_or_else(|| panic!("{why}")) {
            Answer::Placed { handle, at } => {
                of(&handle);
                assert_eq!(at.node, said(&answer["node_id"]));
                assert_eq!(at.address, said(&answer["address"]));
                assert_eq!(at.builds, said(&answer["builds"]));
                assert_eq!(at.backends, said(&answer["backends"]));
                assert_eq!(at.service, said(&answer["service"]));
                let public = Identities::read(said(&answer["identities"]).as_bytes());
                assert_eq!(at.identities, public.unwrap());
                let secret = Secret::new(said(&answer["credential"]).to_owned());
                assert!(at.root.is(&Root::new(key_from_hex(&secret).unwrap())));
                "placed"
            }
            Answer::Released { handle } => {
                of(&handle);
                "released"
            }
            Answer::Full { handle } => {
                of(&handle);
                "full"
            }
            Answer::Unavailable => "unavailable",
            Answer::Refused => "refused",
        };
        assert_eq!(is, said(&answer["is"]));
    }
    for case in wire.cases("answers_refused") {
        let read = Answer::read(said(&case["text"]).as_bytes());
        assert!(read.is_none(), "{}", case["why"]);
    }
    for case in wire.cases("frames_refused") {
        let framed = unhex(&case["bytes"]);
        let text = homesock::text(&mut framed.as_slice(), TEXT_BYTES).await;
        assert!(text.is_err(), "{}", case["why"]);
    }
    assert!(!cases(wire.section("asks_refused")).is_empty());
}

/// A host that answers each question with what `answers` makes of it, or hangs
/// up, and the socket it is at.
struct Host(PathBuf);

impl Host {
    #[expect(
        clippy::disallowed_methods,
        reason = "a test's host is under no home's scope"
    )]
    fn new(answers: impl Fn(&Json) -> Option<Json> + Send + 'static) -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let at = std::env::temp_dir().join(format!("place-{}-{nth}.sock", std::process::id()));
        let listener = UnixListener::bind(&at).unwrap();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let length = stream.read_u32().await.unwrap() as usize;
                let mut text = vec![0; length];
                stream.read_exact(&mut text).await.unwrap();
                let asked: Json = serde_json::from_slice(&text).unwrap();
                if let Some(answer) = answers(&asked) {
                    let framed = framed(answer.to_string().as_bytes());
                    stream.write_all(&framed).await.unwrap();
                }
            }
        });
        Self(at)
    }

    fn places(&self) -> Places {
        Places::new(home(), self.0.clone())
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn answer(nth: usize) -> Json {
    vectors("place_wire").cases("answers")[nth]["answer"].clone()
}

#[tokio::test]
async fn a_place_is_only_what_was_asked_for() {
    let host = Host::new(|asked| {
        let mut placed = answer(0);
        match said(&asked["handle"]) {
            // It is of something else.
            "h_other" => {}
            // It is on another node than the one that has the disk.
            handle => {
                placed["handle"] = handle.into();
                if handle == "h_moved" {
                    placed["node_id"] = "fedcba9876543210fedcba9876543210".into();
                }
            }
        }
        Some(placed)
    });
    let places = host.places();
    let placed = places.place("h_2", SOME, Some(NODE)).await.ok().unwrap();
    assert_eq!(placed.node, NODE);
    assert_eq!(placed.endpoint.backends.as_deref(), Some("10.0.0.2:4101"));
    assert_eq!(placed.endpoint.service, "wrk_locus");
    for (handle, node) in [("h_other", None), ("h_moved", Some(NODE))] {
        let refused = places.place(handle, SOME, node).await.err();
        assert_eq!(refused, Some(NoPlace::Unavailable), "{handle}");
    }
    // Where none was named, whichever it says is the one.
    assert!(places.place("h_moved", SOME, None).await.is_ok());
    assert!(!places.release("h_2", NODE, 1, true).await, "it was placed");
}

#[tokio::test]
async fn what_is_no_place_is_said_to_be_none() {
    for (nth, handle, is) in [
        (2, "h_1", NoPlace::Full),
        (2, "h_2", NoPlace::Unavailable),
        (3, "h_1", NoPlace::Unavailable),
        (4, "h_1", NoPlace::Unavailable),
        (1, "h_1", NoPlace::Unavailable),
    ] {
        let host = Host::new(move |_| Some(answer(nth)));
        let refused = host.places().place(handle, SOME, None).await.err();
        assert_eq!(refused, Some(is), "{nth} {handle}");
    }
    let hangs_up = Host::new(|_| None);
    let refused = hangs_up.places().place("h_1", SOME, None).await.err();
    assert_eq!(refused, Some(NoPlace::Unavailable));
    let nobody = Places::new(home(), PathBuf::from("/nonexistent/place.sock"));
    let refused = nobody.place("h_1", SOME, None).await.err();
    assert_eq!(refused, Some(NoPlace::Unavailable));
    assert!(!nobody.release("h_1", NODE, 1, false).await);

    let host = Host::new(|asked| {
        assert_eq!(
            (said(&asked["op"]), &asked["last"]),
            ("release", &Json::Bool(true))
        );
        Some(answer(1))
    });
    assert!(host.places().release("h_1", NODE, 1, true).await);
    assert!(!host.places().release("h_2", NODE, 1, true).await);
}

/// A host that never answers costs one wait, no longer than it may take.
#[tokio::test(start_paused = true)]
async fn a_host_that_says_nothing_is_waited_for_so_long() {
    let deaf = std::env::temp_dir().join(format!("place-deaf-{}.sock", std::process::id()));
    let _listens = UnixListener::bind(&deaf).unwrap();
    let began = tokio::time::Instant::now();
    let places = Places::new(home(), deaf.clone());
    let refused = places.place("h_1", SOME, None).await.err();
    assert_eq!(refused, Some(NoPlace::Unavailable));
    assert_eq!(began.elapsed(), ANSWERS_WITHIN + WAITS_MORE);
    let _ = std::fs::remove_file(deaf);
}
