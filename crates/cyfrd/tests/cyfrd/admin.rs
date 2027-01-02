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
pub(super) struct Came {
    pub(super) code: i32,
    pub(super) out: String,
    pub(super) said: String,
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
            said: besides_slowness(&said),
        }
    })
}

/// `cyfrd admin <what>` of the home `description` describes.
pub(super) fn asks(what: &str, description: &Path) -> Came {
    let mut asks = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
    came(asks.args(["admin", what, "--description"]).arg(description))
}

/// Where the home that is open here is at.
pub(super) fn state(description: &Path) -> String {
    let told = json_of(&asks("roster", description).out, "CYFR_ROSTER=");
    told["state"].as_str().unwrap().to_owned()
}

/// The link the home that is open here tells, or nothing.
pub(super) fn link_text(description: &Path) -> String {
    let told = asks("link-text", description);
    assert_eq!((told.code, &*told.said), (0, ""));
    assert_eq!(told.out.lines().count(), 1);
    marked(&told.out, "CYFR_LINK_TEXT=")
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

    let dumps = || serde_json::from_str::<Value>(&asks("dump", &description).out).unwrap();
    let mut dump = dumps();
    for (scope, count) in [
        ("listeners.loopback", 1),
        ("chat.gateway", 1),
        ("roster.calls", 1),
    ] {
        assert_eq!(dump["scopes"][scope], count, "{dump}");
    }
    let queues: Vec<_> = dump["queues"].as_object().unwrap().keys().collect();
    assert_eq!(
        queues,
        [
            "audit", "blobs", "control", "lease", "normal", "reads", "ships"
        ]
    );
    // A home that opened may still be at what its own parts asked first, and
    // says how much of that waits until it is done.
    let until = Instant::now() + WITHIN;
    while dump["queues"]["control"]["jobs"] != 0 {
        assert!(Instant::now() < until, "it is never done: {dump}");
        dump = dumps();
    }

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

/// `cyfrd admin <what>` about the record `record`.
fn sees_to(what: &str, record: &str, description: &Path) -> Came {
    let mut asks = Command::new(env!("CARGO_BIN_EXE_cyfrd"));
    asks.args(["admin", what, "--description"]).arg(description);
    came(asks.args(["--record", record]))
}

/// Two records that a consumer gave up on before the home was opened: it says so
/// as it opens. One is tried again and passed, the other is let go of, and the
/// home says of both what was done.
#[test]
fn what_a_consumer_gave_up_on_is_told_of_and_seen_to() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    let card = prima::CardId::mint(1, [1; 10]);
    let planted = format!(
        "INSERT INTO outbox (seq, kind, source_id, source_revision, payload, at) VALUES
             (901, 'sanctum.card.settled', 'one', 1, '{{\"card\":\"{card}\",\"allowed\":false}}', 1),
             (902, 'sanctum.card.settled', 'two', 1, '{{\"card\":\"{card}\",\"allowed\":false}}', 1);
         INSERT INTO opus_cursors VALUES ('opus.card', 902)
             ON CONFLICT (consumer) DO UPDATE SET seq = 902;
         INSERT INTO opus_parked VALUES ('opus.card', 901, 1000), ('opus.card', 902, 2000);
         INSERT INTO outbox_log (consumer, seq, kind, what, reason, at) VALUES
             ('opus.card', 901, 'sanctum.card.settled', 'parked', 'store_corrupt', 1000),
             ('opus.card', 902, 'sanctum.card.settled', 'parked', 'store_timeout', 2000);
         INSERT INTO aqua_parked VALUES ('aqua.gone', 901, 3000);"
    );
    arca::testkit::by_hand(&place.at("home"), &planted);

    let started = Started::open(&place, &description);
    let dumps = |is: &dyn Fn(&Value) -> bool| {
        let until = Instant::now() + WITHIN;
        loop {
            let told = asks("dump", &description).out;
            let dump = serde_json::from_str::<Value>(&told).unwrap();
            if is(&dump) {
                return dump;
            }
            assert!(Instant::now() < until, "it never comes to it: {dump}");
        }
    };
    let dump = dumps(&|dump| dump["given_up"] != json!([]));
    let of = &dump["given_up"][0];
    assert_eq!(
        (&of["consumer"], &of["records"]),
        (&json!("opus.card"), &json!(2))
    );
    assert_eq!(of["since"], "1970-01-01T00:00:01.000Z");
    assert_eq!(of["first"][0]["reason"], "store_corrupt");
    let undone = of["undone"].as_str().unwrap();

    let again = sees_to("retry", "901", &description);
    let said = "record 901 is tried again by:\n  opus.card\n";
    assert_eq!((again.code, &*again.out, &*again.said), (0, said, ""));
    let dump = dumps(&|dump| dump["seen_to"][0]["what"] == "passed");
    assert_eq!(dump["given_up"][0]["records"], 1);
    // It is refused for as long as another consumer has yet to come to it.
    let until = Instant::now() + WITHIN;
    let gone = loop {
        let gone = sees_to("dismiss", "902", &description);
        if gone.said != "cyfrd: somebody is not through with that record yet\n" {
            break gone;
        }
        assert!(Instant::now() < until, "somebody never comes to it");
    };
    let said = format!("record 902 is let go of, and this stays undone:\n  opus.card: {undone}\n");
    assert_eq!((gone.code, &*gone.out, &*gone.said), (0, &*said, ""));
    let dump = dumps(&|dump| dump["given_up"] == json!([]));
    let done = dump["seen_to"].as_array().unwrap().iter();
    let done: Vec<_> = done.map(|it| (&it["record"], &it["what"])).collect();
    let [passed, retried] = [json!("passed"), json!("retried")];
    let (one, two, dismissed) = (json!(901), json!(902), json!("dismissed"));
    let expected = [
        (&two, &dismissed),
        (&one, &passed),
        (&one, &retried),
        (&one, &dismissed),
    ];
    assert_eq!(done, expected);

    // Nothing is done twice, nor by what is no number of a record.
    let none = sees_to("dismiss", "901", &description);
    assert_eq!((none.code, &*none.out), (78, ""));
    assert!(
        none.said.contains("nobody has given up on that record"),
        "{}",
        none.said
    );
    for odd in ["0901", "all", "-1", ""] {
        let odd = sees_to("retry", odd, &description);
        assert_eq!((odd.code, &*odd.out), (78, ""));
        assert!(odd.said.contains("usage"), "{}", odd.said);
    }
    started.tells(Signal::TERM);
    let (code, said) = started.ended();
    assert_eq!(code, 0);
    let lines = said
        .lines()
        .filter(|line| line.contains("opus.card gave up on"));
    let [line] = lines.collect::<Vec<_>>()[..] else {
        panic!("{said}")
    };
    assert!(line.starts_with("cyfrd: opus.card gave up on 2 records at 1970-01-01T00:00:01.000Z"));
    assert!(line.contains(undone), "{line}");
    // What it says to type is what `asks` did.
    let typed = format!("`cyfrd admin dump --description {}`", description.display());
    assert!(line.contains(&typed), "{line}");
    // One that nothing here takes is let go of by itself, and that is said once.
    let gone = "cyfrd: this release lets go of a record that aqua.gone gave up on: nothing takes it \
                any more";
    assert_eq!(
        said.lines().filter(|line| *line == gone).count(),
        1,
        "{said}"
    );
    let nobody = sees_to("retry", "901", &description);
    assert_eq!((nobody.code, &*nobody.out), (75, ""));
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
        authority_rev: 0,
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
    let exit = started.line().unwrap();
    // The restore's authority-reduction record may still be owed to the
    // witness consumer. The exit can ask for a wake to pass that record.
    assert_eq!(exit["t"], "exit");
    assert_eq!(exit["generation"], 10);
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

    // One that says it never had what its tables are there of does not open,
    // and is not told to be whole.
    let forgets = "DELETE FROM migrations WHERE domain = 'emissary_'";
    arca::testkit::by_hand(&place.at("home"), forgets);
    let forgot = asks("check", &description);
    assert_eq!((forgot.code, &*forgot.out), (code("unfit_release"), ""));
    let opens = runs(&["serve", "--description", description.to_str().unwrap()]);
    assert_eq!(opens.0, code("unfit_release"), "{}", opens.1);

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

/// A home as this release makes it and one of a release before Emissary's
/// tables, each with something of it damaged by hand.
#[test]
fn a_home_of_this_release_or_an_earlier_one_is_checked_as_it_was_made() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    let (home, file) = (place.at("home"), place.at("home/home.db"));
    let by_hand = |sql: &str| arca::testkit::by_hand(&home, sql);
    let made = "SELECT sql FROM sqlite_schema WHERE name = 'compendium_sources'";
    let made = arca::testkit::read_by_hand(&home, made)[0][0].1.clone();
    let loose = made.strip_suffix(" STRICT").expect("it is STRICT");
    let loose = format!("DROP TABLE compendium_sources; {loose}");
    let dangles = "INSERT INTO compendium_sources (athanor_id, entry, revision, files_digest, \
                   files_holder, files_bytes) VALUES ('ath', 'r:local.a', 1, 'sha256:00', 'one', 1)";
    let renamed = format!(
        "ALTER TABLE compendium_sources RENAME COLUMN files_digest TO FILES_DIGEST; {dangles}"
    );
    for earlier in [false, true] {
        if earlier {
            by_hand(
                "DROP TABLE emissary_idle_stops; DROP TABLE emissary_bridge_sent; DROP TABLE emissary_bridge_owed; \
                 DROP TABLE emissary_bridge_cursors; \
                 DROP TABLE emissary_bot_cursors; \
                 DELETE FROM migrations WHERE domain = 'emissary_'",
            );
        }
        let whole = asks("check", &description);
        assert_eq!((whole.code, &*whole.said), (0, ""), "{earlier}");
        let before = std::fs::read(&file).unwrap();
        for (breaks, names) in [
            (&*loose, "compendium_sources"),
            (dangles, "compendium_sources"),
            (
                "ALTER TABLE compendium_sources DROP COLUMN forked_from",
                "compendium_sources",
            ),
            ("DROP INDEX blobs_payer", "blobs_payer"),
            // SQLite finds the column in any case, and nobody else does.
            ("ALTER TABLE blobs RENAME COLUMN digest TO DIGEST", "blobs"),
            (&renamed, "compendium_sources"),
        ] {
            by_hand(breaks);
            let broken = asks("check", &description);
            assert_eq!((broken.code, &*broken.out), (78, ""), "{earlier}: {breaks}");
            assert!(broken.said.contains(names), "{}", broken.said);
            std::fs::write(&file, &before).unwrap();
        }
    }
    // The earlier one is brought to this release by its next opening.
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    assert_eq!(asks("check", &description).code, 0);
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
        let said = besides_slowness(&String::from_utf8(done.stderr).unwrap());
        (
            done.status.code(),
            String::from_utf8(done.stdout).unwrap(),
            said,
        )
    };
    let (ended, out, said) = asks("restore-declare");
    assert_eq!((ended, &*said), (Some(0), ""));
    assert_eq!(declared(&out).unwrap()[0].0, HOME);
    // The restore would take away the token that is made before it.
    let (ended, out, said) = asks("setup-link");
    assert_eq!((ended, &*out), (Some(78), ""));
    assert!(
        said.contains("a restore of this home is declared"),
        "{said}"
    );
}

/// The token of the link that `came` is all of the answer of, at `front`.
pub(super) fn setup_token(came: &Came, front: &str) -> String {
    assert_eq!((came.code, &*came.said), (0, ""));
    let link = came.out.strip_suffix('\n').unwrap();
    let token = link.strip_prefix(front).unwrap_or_else(|| panic!("{link}"));
    let token = token.strip_prefix("/setup#").unwrap();
    let is_digit = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    assert!(token.len() == 64 && token.bytes().all(is_digit), "{token}");
    token.to_owned()
}

#[test]
fn a_home_that_nobody_serves_is_asked_for_the_link_that_sets_it_up() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let at = port();
    let mut told = json!({ "status_fd": 5 });
    let description = place.describes(at, &told);
    // Before it was ever opened, and anew each time.
    let first = setup_token(&asks("setup-link", &description), "https://home.example");
    let other = setup_token(&asks("setup-link", &description), "https://home.example");
    assert_ne!(first, other);
    let started = Started::open(&place, &description);
    let held = asks("setup-link", &description);
    assert_eq!((held.code, &*held.out), (75, ""));
    assert!(held.said.contains("another process holds this home"));
    started.tells(Signal::TERM);
    // Closed, it has one again at once, and nobody else was let in. Whoever
    // had it aside before served nobody: this was its first opening.
    let exit = json!({ "t": "exit", "generation": 1 });
    assert_eq!(started.line(), Some(exit));
    assert_eq!(started.ended(), (code("drained"), String::new()));
    setup_token(&asks("setup-link", &description), "https://home.example");

    // On a machine of its own, with nobody before it.
    let (local, tunnel) = (port(), place.at("run/cyfrd.sock"));
    let listens = |at| json!({ "bind": format!("127.0.0.1:{at}"), "hosts": ["localhost"] });
    told["listeners"] = json!({ "loopback": listens(local) });
    let front = format!("http://localhost:{local}");
    setup_token(&asks("setup-link", &place.describes(local, &told)), &front);
    // Whoever comes by the link has the home's private address already.
    told["listeners"] = json!({ "tunnel": tunnelled(&tunnel) });
    let none = asks("setup-link", &place.describes(port(), &told));
    assert_eq!((none.code, &*none.out), (78, ""));
    assert!(none.said.contains("no browser finds this home"));
}

/// Its teller knows that it was served. What is made in its place so that it
/// has a setup link was not, and says nothing else.
#[test]
fn a_home_whose_file_is_gone_is_not_served_for_having_a_setup_link() {
    let place = Place::new();
    let _teller = teller(&place.at("run/teller.sock"));
    let description = place.describes(port(), &json!({ "status_fd": 5 }));
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    assert_eq!(started.ended().0, 0);
    std::fs::remove_file(place.at("home/home.db")).unwrap();
    let serves = || {
        let (ended, said) = Started::new(&place, &description).ended();
        assert_eq!(ended, code("rolled_back"), "{said}");
        assert!(
            said.contains("is of opening 0, and 1 was already served"),
            "{said}"
        );
    };
    serves();
    for _ in 0..2 {
        setup_token(&asks("setup-link", &description), "https://home.example");
        serves();
    }
    // Its operator says that it was put back, or made anew.
    assert_eq!(asks("restore-declare", &description).code, 0);
    let started = Started::open(&place, &description);
    started.tells(Signal::TERM);
    let exit = json!({ "t": "exit", "generation": 2 });
    assert_eq!(started.line(), Some(exit));
}

/// Whoever reads what a command prints reads it by its lines, and what is on
/// one is not another's to say.
#[test]
fn a_link_that_is_not_one_line_is_not_printed_and_not_repeated() {
    let place = Place::new();
    let tunnel = tunnelled(&place.at("run/cyfrd.sock"));
    let description = place.describes(port(), &json!({ "listeners": { "tunnel": tunnel } }));
    let home = UnixListener::bind(place.at("run/admin.sock")).unwrap();
    for link in [
        "cyfr://link/1/a\nCYFR_ROSTER={}",
        "cyfr://link/1/a\r",
        "\u{1b}cyfr://",
    ] {
        let tells = home.try_clone().unwrap();
        let told = json!({ "link": link }).to_string();
        let answers = thread::spawn(move || {
            let (mut stream, _) = tells.accept().unwrap();
            let mut asked = String::new();
            BufReader::new(&stream).read_line(&mut asked).unwrap();
            stream.write_all(told.as_bytes()).unwrap();
            asked
        });
        let came = asks("link-text", &description);
        assert_eq!(answers.join().unwrap(), "link-text\n");
        assert_eq!((came.code, &*came.out), (70, ""));
        assert!(
            !came.said.contains("cyfr:") && !came.said.contains("ROSTER"),
            "{}",
            came.said
        );
    }
}

#[test]
fn a_link_is_asked_for_of_a_home_that_lets_a_link_service_in() {
    let place = Place::new();
    let without = place.describes(port(), &json!({}));
    let none = asks("link-text", &without);
    assert_eq!((none.code, &*none.out), (78, ""));
    assert!(none.said.contains("listeners.tunnel is missing"));
    let tunnel = tunnelled(&place.at("run/cyfrd.sock"));
    let with = place.describes(port(), &json!({ "listeners": { "tunnel": tunnel } }));
    // Nobody serves it: whoever waits for the link asks again.
    let closed = asks("link-text", &with);
    assert_eq!((closed.code, &*closed.out), (75, ""));
    assert!(!closed.said.contains(LINK_SECRET));
}
