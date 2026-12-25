// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home started as the hosting daemon starts one: told of itself over a
//! pipe, handed the socket its requests come by, heard over another pipe, and
//! with nothing in its environment.

use std::io::PipeReader;
use std::os::fd::OwnedFd;

use prima::testkit::{own_vectors, text};

use super::ends::code;
use super::*;

/// The description `host_control.json` has a hosting daemon write, of a home
/// in `place`.
fn told(place: &Place) -> Value {
    let vectors = own_vectors("host_control");
    let mut hosted = vectors.cases("descriptions").iter().filter(|case| {
        let home = &case["description"]["listeners"]["home"];
        case["hosted"] == true && home["fd"].is_u64()
    });
    let mut told = hosted.next().unwrap()["description"].clone();
    told["folder"] = place.at("home").to_str().into();
    told["teller"] = place.at("run/teller.sock").to_str().into();
    // It shows no screen, and ships nothing.
    for unread in ["prism", "seed"] {
        told.as_object_mut().unwrap().remove(unread);
    }
    told
}

/// Starts a home that is told `told` and handed `listener`.
fn starts(place: &Place, told: &Value, listener: OwnedFd) -> Started {
    let vectors = own_vectors("host_control");
    let descriptors = vectors.section("descriptors");
    let [description, given, status] =
        ["description", "listener", "status"].map(|name| descriptors[name].as_u64().unwrap());
    // What a shell is handed as its own three it hands on as the home's.
    let script = format!(
        "status=$1; shift; exec \"$0\" \"$@\" \
         {description}<&1 {given}<&0 0</dev/null 1>/dev/null {status}>\"$status\""
    );
    let (read, mut write): (PipeReader, _) = std::io::pipe().unwrap();
    write.write_all(told.to_string().as_bytes()).unwrap();
    // It is whole, and nobody writes to it any more.
    drop(write);
    Started::with(place, |pipe| {
        let mut starts = Command::new("/bin/sh");
        starts
            .args(["-c", &script, env!("CARGO_BIN_EXE_cyfrd")])
            .arg(pipe)
            .args(vectors.texts("command"))
            .env_clear()
            .stdin(Stdio::from(listener))
            .stdout(Stdio::from(read));
        starts
    })
}

#[test]
fn a_hosted_home_answers_whoever_came_before_it_was_open() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let listener = UnixListener::bind(place.at("run/http.sock")).unwrap();
    let told = told(&place);
    let host = text(&told["listeners"]["home"]["hosts"][0]).to_owned();
    for generation in [1, 2] {
        let early = UnixStream::connect(place.at("run/http.sock")).unwrap();
        early.set_read_timeout(Some(WITHIN)).unwrap();
        let request = format!("GET /nothing HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n");
        (&early).write_all(request.as_bytes()).unwrap();
        // The daemon keeps its own, for the home's next opening.
        let handed = listener.try_clone().unwrap();
        let started = starts(&place, &told, handed.into()).ready();
        let mut answer = String::new();
        (&early).read_to_string(&mut answer).unwrap();
        assert!(answer.starts_with("HTTP/1.1 404 "), "{answer}");
        // What the machine shows of it is where it reads, and not what.
        let shown = std::fs::read(format!("/proc/{}/cmdline", started.process.id())).unwrap();
        let shown = String::from_utf8(shown).unwrap();
        let shown: Vec<_> = shown.trim_end_matches('\0').split('\0').skip(1).collect();
        assert_eq!(shown, own_vectors("host_control").texts("command"));

        started.tells(Signal::TERM);
        let exit = json!({ "t": "exit", "generation": generation });
        assert_eq!((started.line(), started.line()), (Some(exit), None));
        let (ended, said) = started.ended();
        assert_eq!((ended, said.as_str()), (code("drained"), ""));
    }
}

#[test]
fn a_home_that_is_handed_no_listener_where_it_is_told_of_one_does_not_open() {
    let place = Place::new();
    // Nobody is asked anything.
    let null = std::fs::File::open("/dev/null").unwrap();
    let started = starts(&place, &told(&place), null.into());
    assert_eq!(started.line(), None);
    let (ended, said) = started.ended();
    assert_eq!(ended, code("description_refused"), "{said}");
    assert!(said.contains("descriptor 4"), "{said}");
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
}
