// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfrd admin`, as `cyfr` and `cyfr-hostd` run it: beside a home that is
//! open, and of one that is closed.

use std::os::unix::fs::MetadataExt as _;

use prima::testkit::{text, vectors};

use super::ends::code;
use super::*;

/// What a command came to: its code, and what it printed for whoever reads
/// it and for people.
struct Came {
    code: i32,
    out: String,
    said: String,
}

fn came(command: &mut Command) -> Came {
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let (mut out, mut errors) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    bounded("it ends", move || {
        let (mut printed, mut said) = (String::new(), String::new());
        out.read_to_string(&mut printed).unwrap();
        errors.read_to_string(&mut said).unwrap();
        let code = child.wait().unwrap().code().expect("no signal ends it");
        Came {
            code,
            out: printed,
            said,
        }
    })
}

/// `cyfrd admin <what>` of the home `description` describes.
fn asks(what: &str, description: &Path) -> Came {
    let mut asks = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
    came(asks.args(["admin", what, "--description"]).arg(description))
}

/// The rest of the one line of `out` that begins with `marker`, as `cyfr`
/// reads it (apps/codex/cmd/update.go, markedLine).
fn marked(out: &str, marker: &str) -> String {
    let found: Vec<_> = out
        .lines()
        .filter_map(|line| line.strip_prefix(marker))
        .collect();
    let [one] = found[..] else {
        panic!("{} lines begin with {marker}: {out}", found.len())
    };
    one.to_owned()
}

fn json_of(out: &str, marker: &str) -> Value {
    serde_json::from_str(&marked(out, marker)).unwrap()
}

/// The declarations in `out`, or none where it is no answer, by the rules
/// that `restore_barrier.json` holds its readers to.
fn declared(out: &str) -> Option<Vec<(String, String)>> {
    let vectors = vectors("restore_barrier");
    let [one, all] = ["declared_prefix", "count_prefix"].map(|it| text(vectors.section(it)));
    let is_id = |id: &str| {
        let part = |b: u8| b.is_ascii_alphanumeric() || b"_-".contains(&b);
        !id.is_empty() && id.bytes().all(part)
    };
    let (mut declared, mut count) = (Vec::new(), None);
    for line in out.lines() {
        if let Some(ids) = line.strip_prefix(one) {
            let (home, restore) = ids.split_once(':')?;
            let twice = declared.iter().any(|(other, _)| other == home);
            if count.is_some() || twice || !is_id(home) || !is_id(restore) {
                return None;
            }
            declared.push((home.to_owned(), restore.to_owned()));
        } else if let Some(said) = line.strip_prefix(all) {
            let number: usize = said.parse().ok()?;
            if count.replace(number).is_some() || number.to_string() != said {
                return None;
            }
        }
    }
    (count == Some(declared.len())).then_some(declared)
}

/// Of an image, with nothing there and nobody's environment.
#[test]
fn a_release_says_which_schema_it_has_with_no_home_at_hand() {
    let of = || {
        let mut asks = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
        came(asks.args(["admin", "schema"]).env_clear().current_dir("/"))
    };
    let first = of();
    assert_eq!((first.code, &*first.said), (0, ""));
    let schema = marked(&first.out, "CYFR_SCHEMA=");
    let is_digit = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    assert!(
        schema.len() == 64 && schema.bytes().all(is_digit),
        "{schema}"
    );
    assert_eq!(
        marked(&first.out, "CYFR_RELEASE="),
        env!("CARGO_PKG_VERSION")
    );
    assert_eq!(first.out.lines().count(), 2);
    assert_eq!(of().out, first.out);
}

#[test]
fn a_home_that_is_open_is_told_of_and_nothing_else_is_done_to_it() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    // Of one that was never opened there is nobody, and nothing to answer.
    let nobody = json!({ "release": env!("CARGO_PKG_VERSION"), "slots": [] });
    let holders = asks("holders", &description);
    assert_eq!((holders.code, &*holders.said), (0, ""));
    assert_eq!(json_of(&holders.out, "CYFR_LIVE_SLOTS="), nobody);
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);
    for what in ["roster", "dump"] {
        let none = asks(what, &description);
        assert_eq!((none.code, &*none.out), (75, ""), "{}", none.said);
        assert!(none.said.contains("no home answers here"), "{}", none.said);
    }

    let started = Started::new(&place, &description);
    let ready = started.line().unwrap();
    let socket = std::fs::metadata(place.at("run/admin.sock")).unwrap();
    assert_eq!(socket.mode() & 0o777, 0o600);

    let holders = json_of(&asks("holders", &description).out, "CYFR_LIVE_SLOTS=");
    let [slot] = &holders["slots"].as_array().unwrap()[..] else {
        panic!("{holders}")
    };
    assert_eq!(slot["instance"], HOME);
    assert_eq!(
        (&slot["owner"], &slot["generation"]),
        (&ready["activation"], &json!(1))
    );
    assert_eq!(slot["release"], env!("CARGO_PKG_VERSION"));
    assert!(
        slot["lease_until"].as_str().unwrap().ends_with('Z'),
        "{slot}"
    );

    let roster = json_of(&asks("roster", &description).out, "CYFR_ROSTER=");
    // Whoever has the file is one of those that are open here.
    assert_eq!(roster["owners"], json!([ready["activation"]]));
    assert_eq!(roster["slots"][0]["owner"], ready["activation"]);
    assert_eq!(
        (&roster["state"], &roster["generation"]),
        (&json!("open"), &json!(1))
    );
    assert_eq!(roster["release"], env!("CARGO_PKG_VERSION"));

    let dump: Value = serde_json::from_str(&asks("dump", &description).out).unwrap();
    for (scope, count) in [
        ("listeners.loopback", 1),
        ("chat.gateway", 1),
        ("roster.calls", 1),
    ] {
        assert_eq!(dump["scopes"][scope], count, "{dump}");
    }
    let queues: Vec<_> = dump["queues"].as_object().unwrap().keys().collect();
    assert_eq!(queues, ["audit", "blobs", "control", "normal", "reads"]);
    assert_eq!(dump["queues"]["control"]["jobs"], 0);

    // What takes a home that nobody has open is refused, and to try again.
    for what in ["restore-declare", "check"] {
        let held = asks(what, &description);
        assert_eq!((held.code, &*held.out), (code("held"), ""), "{}", held.said);
    }
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 1 });
    assert_eq!(started.line(), Some(exit));
    assert_eq!(started.ended(), (0, String::new()));
    // Its socket is gone with it, and so is whoever had it.
    assert!(!place.at("run/admin.sock").exists());
    let holders = asks("holders", &description);
    assert_eq!(json_of(&holders.out, "CYFR_LIVE_SLOTS="), nobody);
}

/// One that was killed left its socket, which the next opening replaces.
#[test]
fn a_socket_that_a_killed_home_left_is_the_next_ones() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let mut started = Started::open(&place, &description);
    started.tells(Signal::KILL);
    started.process.wait().unwrap();
    assert!(place.at("run/admin.sock").exists());
    assert_eq!(asks("roster", &description).code, 75);
    // Its lease has not run out, as far as anybody can tell.
    let holders = json_of(&asks("holders", &description).out, "CYFR_LIVE_SLOTS=");
    assert_eq!(holders["slots"][0]["generation"], 1);
    let started = Started::open(&place, &description);
    let roster = json_of(&asks("roster", &description).out, "CYFR_ROSTER=");
    assert_eq!(roster["generation"], 2);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
}

/// Two homes whose tellers are in one folder would have one socket.
#[test]
fn nothing_else_a_home_is_told_of_is_where_its_own_socket_is() {
    let place = Place::new();
    let at = place.at("run/admin.sock");
    for more in [
        json!({ "teller": at }),
        json!({ "listeners": { "home": { "socket": at, "hosts": ["home.example"] } } }),
    ] {
        let description = place.describes(port(), &more);
        let (ended, said) = runs(&["serve", "--description", description.to_str().unwrap()]);
        assert_eq!(ended, code("description_refused"), "{said}");
        assert!(said.contains("is where admin.sock is"), "{said}");
    }
}

#[test]
fn a_restore_is_declared_as_its_readers_read_it_and_the_next_opening_has_it() {
    let carried = vectors("restore_barrier");
    // The reader here is held to what the others are.
    let outputs = carried.section("outputs");
    for case in outputs["accepted"].as_array().unwrap() {
        let read = declared(text(&case["output"])).unwrap();
        assert_eq!(json!(read), case["declared"], "{}", case["why"]);
    }
    for case in outputs["refused"].as_array().unwrap() {
        assert_eq!(declared(text(&case["output"])), None, "{}", case["why"]);
    }

    let place = Place::new();
    let teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    // There is nothing to restore, and nothing is made.
    let none = asks("restore-declare", &description);
    assert_eq!((none.code, &*none.out), (78, ""), "{}", none.said);
    assert_eq!(std::fs::read_dir(place.at("home")).unwrap().count(), 0);

    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    // As if later openings had been served since the snapshot.
    teller.openings.lock().unwrap().push(Opening {
        activation: prima::Activation::mint(1, [1; 10]),
        generation: prima::Generation::new(9).unwrap(),
    });
    // The bar stands while it is declared, and only an opening minds it.
    let mut declares = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
    declares
        .args(["admin", "restore-declare", "--description"])
        .arg(&description)
        .env(text(carried.section("name")), "2026-12-26T02-10-44Z");
    let done = came(&mut declares);
    assert_eq!((done.code, &*done.said), (0, ""));
    let [(home, restore)] = &declared(&done.out).unwrap()[..] else {
        panic!("{}", done.out)
    };
    assert_eq!(home, HOME);
    assert!(restore.starts_with("rst_"), "{restore}");
    let meta = |column: &str| {
        let sql = format!("SELECT {column} AS it FROM server_meta");
        let rows = arca::testkit::read_by_hand(&place.at("home"), &sql);
        rows[0][0].1.clone()
    };
    assert_eq!(meta("restore_marker"), *restore);
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 10 });
    assert_eq!(started.line(), Some(exit));
    assert_eq!(started.ended().0, 0);
    assert_eq!(meta("restore_marker"), "NULL");
    assert_eq!(meta("last_restore_id"), *restore);
}

#[test]
fn a_home_is_checked_and_stays_as_it_is() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let seed = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed");
    let seed = std::fs::canonicalize(seed).unwrap();
    let description = place.describes(port(), &json!({ "status_fd": 5, "seed": seed }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    let file = place.at("home/home.db");
    let before = std::fs::read(&file).unwrap();
    let whole = asks("check", &description);
    assert_eq!((whole.code, &*whole.said), (0, ""));
    assert_eq!(whole.out, "the home is whole\n");
    assert_eq!(std::fs::read(&file).unwrap(), before);
    let mut names: Vec<_> = std::fs::read_dir(place.at("home"))
        .unwrap()
        .map(|it| it.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(names, ["blobs", "home.db", "lock", "reserve"]);

    let mut broken = before.clone();
    broken[4096..8192].fill(0xff);
    std::fs::write(&file, broken).unwrap();
    let broken = asks("check", &description);
    assert_eq!(
        (broken.code, &*broken.out),
        (code("corrupt"), ""),
        "{}",
        broken.said
    );
}

/// As `cyfr-hostd` asks: told by a pipe that holds the description and
/// nothing else, whose other descriptors nobody handed over, and with nothing
/// in the environment.
#[test]
fn a_hosting_daemon_is_answered_of_a_home_it_describes_by_a_pipe() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    let whole = std::fs::read_to_string(&description).unwrap();
    let mut told: Value = serde_json::from_str(&whole).unwrap();
    told["listeners"] = json!({ "home": { "fd": 4, "hosts": ["home-01.example"] } });
    let asks = |what: &str| {
        let (read, mut write) = std::io::pipe().unwrap();
        write.write_all(told.to_string().as_bytes()).unwrap();
        drop(write);
        let mut asks = Command::new("/bin/sh");
        asks.args([
            "-c",
            "exec \"$0\" admin \"$1\" --description fd:3 3<&0 0</dev/null",
        ])
        .args([env!("CARGO_BIN_EXE_cyfrd"), what])
        .env_clear();
        let mut child = asks
            .stdin(Stdio::from(read))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        // What this process has of the pipe goes with it.
        drop(asks);
        let done = bounded("it ends", move || {
            let _ = child.wait();
            child.wait_with_output().unwrap()
        });
        let said = String::from_utf8(done.stderr).unwrap();
        (
            done.status.code(),
            String::from_utf8(done.stdout).unwrap(),
            said,
        )
    };
    let (ended, out, said) = asks("restore-declare");
    assert_eq!((ended, &*said), (Some(0), ""));
    assert_eq!(declared(&out).unwrap()[0].0, HOME);
    // It is told apart from one that could be: by its code, and what it says.
    let (ended, out, said) = asks("setup-link");
    assert_eq!((ended, &*out), (Some(78), ""));
    assert!(said.contains("https://home-01.example"), "{said}");
}

#[test]
fn a_link_is_asked_for_of_a_home_that_lets_a_link_service_in() {
    let place = Place::new();
    let tunnel = |more: Value| {
        let mut tunnel = json!({
            "socket": place.at("run/cyfrd.sock"), "hosts": ["h-a.localhost"],
        });
        if let Some(secret) = more.as_str() {
            tunnel["secret"] = secret.into();
        }
        place.describes(port(), &json!({ "listeners": { "tunnel": tunnel } }))
    };
    let without = asks("link-text", &tunnel(Value::Null));
    assert_eq!((without.code, &*without.out), (78, ""));
    assert!(without.said.contains("listeners.tunnel.secret is missing"));
    let secret = "0a".repeat(32);
    let with = asks("link-text", &tunnel(json!(secret)));
    assert_eq!((with.code, &*with.out), (78, ""));
    assert!(!with.said.contains("missing") && !with.said.contains(&secret));
}
