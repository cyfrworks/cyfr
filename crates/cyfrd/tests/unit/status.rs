// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home says over the pipe of whoever supervises it.

use std::collections::BTreeSet;
use std::io::{BufRead as _, BufReader};
use std::os::fd::AsRawFd as _;
use std::time::Duration;

use prima::testkit::{integer, own_vectors, text};
use serde::{Deserialize as _, Deserializer};
use serde_json::Value;
use tokio::time::timeout;

use super::*;

/// A time that is there. One that is left out is not asked for, and `null` is
/// no way to leave it out.
pub(super) fn there<'d, D: Deserializer<'d>>(from: D) -> Result<Option<WallTime>, D::Error> {
    WallTime::deserialize(from).map(Some)
}

#[tokio::test]
async fn a_supervisor_is_told_in_lines_and_missed_once_it_is_gone() {
    let vectors = own_vectors("host_control");
    let (read, write) = std::io::pipe().unwrap();
    let number = write.as_raw_fd().unsigned_abs();
    let status = Status::open(Some(number)).ok().unwrap();
    // At once, with nothing awaited in between.
    let mut kinds = BTreeSet::new();
    for case in vectors.cases("lines") {
        kinds.insert(text(&case["t"]));
        let next_wake = case["next_wake"].as_u64().map(WallTime);
        match text(&case["t"]) {
            "ready" => {
                let activation = Activation::parse(text(&case["activation"])).unwrap();
                status.say(&Line::Ready { activation });
            }
            "busy" => status.say(&Line::Busy {}),
            "idle" => status.say(&Line::Idle { next_wake }),
            "exit" => {
                let generation = Generation::new(integer(&case["generation"]));
                let generation = generation.unwrap();
                status.say(&Line::Exit {
                    next_wake,
                    generation,
                });
            }
            other => panic!("nothing says {other}"),
        }
    }
    assert_eq!(kinds, BTreeSet::from(["ready", "busy", "idle", "exit"]));
    let most = integer(&vectors.section("bounds")["line_bytes"]);
    let mut lines = BufReader::new(&read).lines();
    for case in vectors.cases("lines") {
        let line = lines.next().unwrap().unwrap();
        assert_eq!(line, text(&case["line"]), "{}", case["why"]);
        assert!((line.len() as u64) < most);
    }

    let soon = Duration::from_millis(50);
    assert!(timeout(soon, status.reader_gone()).await.is_err());
    drop(lines);
    drop(read);
    let gone = timeout(Duration::from_secs(10), status.reader_gone());
    assert!(gone.await.is_ok());
    // What is said then is said to nobody, and stops nothing.
    status.say(&Line::Busy {});
}

#[test]
fn a_line_is_read_as_what_it_says_and_nothing_else_is_one() {
    let vectors = own_vectors("host_control");
    for case in vectors.cases("lines") {
        let line = text(&case["line"]);
        let read: Line = serde_json::from_str(line).unwrap();
        // It says what stands beside it, member for member.
        let mut says = case.as_object().unwrap().clone();
        says.retain(|name, _| !["why", "line"].contains(&name.as_str()));
        assert_eq!(serde_json::to_value(read).unwrap(), Value::Object(says));
        assert_eq!(serde_json::to_string(&read).unwrap(), line);
    }
    for case in vectors.cases("lines_refused") {
        let read = serde_json::from_str::<Line>(text(&case["line"]));
        assert!(read.is_err(), "{}: {read:?}", case["why"]);
    }
}

#[tokio::test]
async fn a_home_nobody_supervises_misses_nobody() {
    let status = Status::open(None).ok().unwrap();
    let activation = Activation::mint(1, [1; 10]);
    status.say(&Line::Ready { activation });
    let soon = Duration::from_millis(20);
    assert!(timeout(soon, status.reader_gone()).await.is_err());
    let file = File::open("/proc/self/exe").unwrap();
    let refused = Status::open(Some(file.as_raw_fd().unsigned_abs()));
    assert!(matches!(refused, Err(Stop::Refused(_))));
    // Nor is one that the home would itself be the reader of.
    let (read, _write) = std::io::pipe().unwrap();
    let refused = Status::open(Some(read.as_raw_fd().unsigned_abs()));
    let Err(Stop::Refused(why)) = refused else {
        panic!("it is read by whoever writes to it")
    };
    assert!(
        why.ends_with("is not the end of a pipe that is written to"),
        "{why}"
    );
}
