// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program itself, on folders of a test's own: what a home it wrote has
//! in it, and what it has none of. That the programs that are shipped open
//! such a home is tests/release-boot/boot.sh's to show, which starts them.

use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use arca::testkit::read_by_hand;
use serde_json::{Value, json};

/// The root of the checkout.
const ROOT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");
const DIRECTORY: &str = "https://dir.test";

/// One proof's folder, gone when the test is.
struct Place(PathBuf);

impl Place {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let place = std::env::temp_dir().join(format!("cyfr-fixture-{}-{nth}", std::process::id()));
        std::fs::create_dir(&place).unwrap();
        Self(place)
    }

    fn at(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// Makes the cell of a home that asks `directory` of accounts.
    fn cell(&self, directory: &str) -> Value {
        let listeners = json!({ "loopback": { "bind": "127.0.0.1:4000", "hosts": ["localhost"] } });
        let asked = json!({
            "cell": self.at("cell"),
            "directory": directory,
            "description": { "listeners": listeners, "status_fd": 5 },
            "policy": { "private_hosts": ["api.test"] },
        });
        done("cell", &asked)
    }

    fn accounts(&self, names: &[&str]) -> Value {
        let file = self.at("accounts.json");
        done(
            "accounts",
            &json!({ "file": file, "directory": DIRECTORY, "names": names }),
        )
    }

    /// What `seed` is asked here, with `more`.
    fn seeds(&self, more: &Value) -> Value {
        let mut asked = json!({
            "cell": self.at("cell"),
            "accounts": self.at("accounts.json"),
            "administrator": "alice",
        });
        for (name, value) in more.as_object().unwrap() {
            asked[name] = value.clone();
        }
        asked
    }

    fn rows(&self, sql: &str) -> Vec<Vec<String>> {
        let rows = read_by_hand(&self.at("cell/home"), sql);
        let row = |row: Vec<(String, String)>| row.into_iter().map(|(_, value)| value).collect();
        rows.into_iter().map(row).collect()
    }

    /// How many rows there are of `what`, a table and perhaps which of it.
    fn count(&self, what: &str) -> u64 {
        self.rows(&format!("SELECT count(*) FROM {what}"))[0][0]
            .parse()
            .unwrap()
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// How the program ends that is asked `command` with `said` on its standard
/// input: its exit, and what it wrote to either.
fn runs(command: &[&str], said: &str) -> (i32, String, String) {
    let mut runs = Command::new(env!("CARGO_BIN_EXE_cyfr-fixture"));
    let runs = runs.args(command).stdin(Stdio::piped());
    let mut started = runs
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // One that ends on usage reads nothing.
    let _ = started.stdin.take().unwrap().write_all(said.as_bytes());
    let ended = started.wait_with_output().unwrap();
    let text = |bytes| String::from_utf8(bytes).unwrap();
    (
        ended.status.code().unwrap(),
        text(ended.stdout),
        text(ended.stderr),
    )
}

fn done(command: &str, asked: &Value) -> Value {
    let (code, answer, why) = runs(&[command], &asked.to_string());
    assert_eq!((code, why.as_str()), (0, ""), "{command}");
    assert_eq!(answer.lines().count(), 1);
    serde_json::from_str(&answer).unwrap()
}

/// Why `command` was not done.
fn not_done(command: &str, asked: &Value) -> String {
    let (code, answer, why) = runs(&[command], &asked.to_string());
    assert_eq!((code, answer.as_str()), (1, ""), "{command}: {why}");
    why
}

fn mode(path: &Path) -> u32 {
    std::fs::metadata(path).unwrap().permissions().mode() & 0o7777
}

/// The account directory's stand-in, as a proof starts it.
struct StandIn(Child, String);

impl StandIn {
    fn new(place: &Place) -> Self {
        let ready = place.at("ready");
        let started = Command::new("python3")
            .arg("-I")
            .arg(Path::new(ROOT).join("tests/registry-stand-in/standin.py"))
            .args([
                "--address",
                "127.0.0.1",
                "--port",
                "0",
                "--directory",
                DIRECTORY,
            ])
            .arg("--state")
            .arg(place.at("state.json"))
            .arg("--ready-file")
            .arg(&ready)
            .stderr(Stdio::null())
            .spawn();
        let started = started.unwrap();
        let until = Instant::now() + Duration::from_secs(20);
        let port = loop {
            match std::fs::read_to_string(&ready) {
                Ok(port) => break port,
                Err(_) => assert!(Instant::now() < until, "the stand-in does not serve"),
            }
            std::thread::sleep(Duration::from_millis(10));
        };
        Self(started, format!("http://127.0.0.1:{}", port.trim()))
    }
}

impl Drop for StandIn {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn a_cell_has_a_folder_for_each_of_its_users_and_no_key_of_its_tellers() {
    let place = Place::new();
    let made = place.cell(DIRECTORY);
    let cell = place.at("cell");
    for (path, of) in [
        ("", None),
        ("home", Some(0o700)),
        ("teller", Some(0o700)),
        ("run", Some(0o1770)),
        ("home.json", Some(0o400)),
    ] {
        let path = cell.join(path);
        assert!(
            path.exists() && of.is_none_or(|of| mode(&path) == of),
            "{}",
            path.display()
        );
    }
    let described: Value =
        serde_json::from_slice(&std::fs::read(cell.join("home.json")).unwrap()).unwrap();
    assert_eq!(
        described,
        json!({
            "version": 1,
            "home_id": made["home"],
            "folder": cell.join("home"),
            "teller": cell.join("run/teller.sock"),
            "directory": DIRECTORY,
            "listeners": { "loopback": { "bind": "127.0.0.1:4000", "hosts": ["localhost"] } },
            "status_fd": 5,
        })
    );
    assert_eq!(made["origin"], "http://localhost:4000");
    // It makes its keyring and its floor itself, when it first starts.
    let held = std::fs::read_dir(cell.join("teller")).unwrap();
    let held: Vec<_> = held.map(|it| it.unwrap().file_name()).collect();
    assert_eq!(held, ["policy.json"]);
    assert_eq!(std::fs::read_dir(cell.join("home")).unwrap().count(), 0);

    // It is not made again over what is there.
    let again =
        json!({ "cell": cell, "directory": DIRECTORY, "description": described_listeners() });
    assert!(not_done("cell", &again).contains("exists"));
    let taken = json!({ "cell": place.at("other"), "directory": DIRECTORY, "description": { "home_id": "x" } });
    assert!(not_done("cell", &taken).contains("home_id"));
    assert!(!place.at("other").exists());
}

fn described_listeners() -> Value {
    json!({ "listeners": { "loopback": { "bind": "127.0.0.1:4000", "hosts": ["localhost"] } } })
}

#[test]
fn an_account_is_kept_with_its_keys_and_its_directory_holds_its_log() {
    let place = Place::new();
    let stand_in = StandIn::new(&place);
    let file = place.at("accounts.json");
    let asked = |names: &[&str]| json!({ "file": file, "directory": DIRECTORY, "stand_in": stand_in.1, "names": names });
    let first = done("accounts", &asked(&["alice"]));
    assert_eq!(mode(&file), 0o600);
    // Whoever is there already is who they were, wherever they are written.
    let both = done("accounts", &asked(&["alice", "bob"]));
    assert_eq!(both["alice"], first["alice"]);
    assert_ne!(both["alice"], both["bob"]);

    let held: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let served: Value =
        serde_json::from_slice(&std::fs::read(place.at("state.json")).unwrap()).unwrap();
    for name in ["alice", "bob"] {
        let identifier = both[name].as_str().unwrap();
        let log = &held["accounts"][name]["log"];
        assert_eq!(log.as_array().unwrap().len(), 3);
        assert_eq!(served["logs"][identifier]["entries"], *log);
    }

    for (asked, why) in [
        (
            json!({ "file": file, "directory": "https://other.test", "names": [] }),
            "are at https://dir.test",
        ),
        (
            json!({ "file": file, "directory": DIRECTORY, "names": ["Not A Name"] }),
            "no name of an account",
        ),
        (
            json!({ "file": file, "directory": DIRECTORY, "stand_in": "https://cyfr.run", "names": [] }),
            "no http address",
        ),
        (
            json!({ "file": file, "directory": DIRECTORY, "stand_in": "http://192.0.2.1:80", "names": [] }),
            "not on this machine",
        ),
    ] {
        assert!(not_done("accounts", &asked).contains(why), "{why}");
    }
}

#[test]
fn a_seeded_home_has_its_people_and_nobody_is_signed_in_to_it() {
    let place = Place::new();
    let made = place.cell(DIRECTORY);
    let accounts = place.accounts(&["alice", "bob", "carol", "dave"]);
    let seeded = done(
        "seed",
        &place.seeds(&json!({
            "people": ["bob", "carol"],
            "allowed": ["dave"],
            "shared_threads": [{ "title": "Plans", "by": "alice", "with": ["bob"] }],
            "pairs": [["bob", "carol"]],
        })),
    );
    assert_eq!(
        (&seeded["home"], &seeded["origin"]),
        (&made["home"], &made["origin"])
    );

    // Nobody has a session, and there is no credential and no share of one.
    for none in [
        "sessions",
        "vault_entries",
        "vault_envelopes",
        "shares",
        "channels",
        "frames",
    ] {
        assert_eq!(place.count(&format!("sanctum_{none}")), 0, "{none}");
    }
    // The token that let the first of them in was spent by them.
    assert_eq!(place.count("sanctum_setup WHERE spent_at IS NULL"), 0);
    // It was let go of, and its first opening to serve it is still to come.
    assert_eq!(place.count("leases WHERE generation > 0"), 0);

    let people = place.rows(
        "SELECT account, person_id, athanor_id, administrator \
         FROM sanctum_people JOIN sanctum_athanors USING (person_id)",
    );
    assert_eq!(people.len(), 3);
    for name in ["alice", "bob", "carol"] {
        let someone = &seeded["people"][name];
        assert_eq!(someone["account"], accounts[name]);
        let is = |row: &&Vec<String>| row[0] == accounts[name];
        let row = people.iter().find(is).unwrap();
        assert_eq!(
            (someone["person"].as_str(), someone["athanor"].as_str()),
            (Some(&*row[1]), Some(&*row[2]))
        );
        assert_eq!(row[3], if name == "alice" { "1" } else { "0" });
    }
    // One the door lets in is not there before they come.
    let dave = accounts["dave"].as_str().unwrap();
    assert_eq!(
        place.count(&format!(
            "sanctum_door WHERE kind = 'allow' AND door_id = '{dave}'"
        )),
        1
    );
    assert_eq!(
        place.count(&format!("sanctum_people WHERE account = '{dave}'")),
        0
    );

    let sits = |thread: &Value| {
        let thread = thread.as_str().unwrap();
        place.rows(&format!("SELECT person_id FROM sanctum_seats WHERE shared_thread_id = '{thread}' ORDER BY person_id"))
    };
    let who = |names: [&str; 2]| {
        let mut who = names.map(|name| {
            vec![
                seeded["people"][name]["person"]
                    .as_str()
                    .unwrap()
                    .to_owned(),
            ]
        });
        who.sort();
        who.to_vec()
    };
    assert_eq!(sits(&seeded["shared_threads"][0]), who(["alice", "bob"]));
    assert_eq!(sits(&seeded["pairs"][0]), who(["bob", "carol"]));

    // What each athanor is owed at its making waits for whoever opens the
    // home next.
    assert_eq!(place.count("outbox WHERE kind = 'sanctum.athanor.made'"), 3);

    // No key of anyone's is in its file, and it is not written to twice.
    let bytes = std::fs::read(place.at("cell/home/home.db")).unwrap();
    let held: Value =
        serde_json::from_slice(&std::fs::read(place.at("accounts.json")).unwrap()).unwrap();
    let is_in = |text: &Value| {
        let text = text.as_str().unwrap().as_bytes();
        bytes.windows(text.len()).any(|at| at == text)
    };
    let alice = &held["accounts"]["alice"];
    assert!(is_in(&alice["identifier"]));
    for key in [
        &alice["recovery"]["seed"],
        &alice["passkey"]["private"],
        &alice["device"]["seed"],
    ] {
        assert!(!is_in(key));
    }
    assert!(not_done("seed", &place.seeds(&json!({}))).contains("there is a home here already"));
}

#[test]
fn a_seeded_tincture_is_the_one_its_person_opens() {
    let place = Place::new();
    place.cell(DIRECTORY);
    place.accounts(&["alice", "bob"]);
    let from = Path::new(ROOT).join("tests/browser/tinctures/frame-probe");
    let entry =
        |entry: &str| json!({ "entries": [{ "person": "alice", "entry": entry, "from": from }] });
    let seeded = done("seed", &place.seeds(&entry("t:local.frame-probe")));
    assert_eq!(seeded["entries"], json!(["t:local.frame-probe:1.0.0"]));
    let athanor = seeded["people"]["alice"]["athanor"].as_str().unwrap();
    let active = place.rows("SELECT * FROM compendium_activations");
    assert_eq!(active.len(), 1);
    for said in [athanor, "t:local.frame-probe", "1.0.0"] {
        assert!(
            active[0].iter().any(|it| it == said),
            "{said} in {active:?}"
        );
    }
    assert_eq!(place.count("sanctum_sessions"), 0);
}

#[test]
fn what_it_is_not_to_do_it_says_and_does_not() {
    assert_eq!(runs(&[], "").0, 64);
    assert_eq!(runs(&["sign-in"], "{}").0, 64);
    assert_eq!(runs(&["seed", "x"], "{}").0, 64);
    assert!(
        not_done(
            "cell",
            &json!({ "cell": "/x", "directory": DIRECTORY, "session": 1 })
        )
        .contains("session")
    );

    let place = Place::new();
    place.cell("https://other.test");
    place.accounts(&["alice"]);
    assert!(not_done("seed", &place.seeds(&json!({}))).contains("https://other.test"));
    assert!(!place.at("cell/home/home.db").exists());
    for (more, why) in [
        (json!({ "sessions": ["alice"] }), "sessions"),
        (json!({ "vault": [] }), "vault"),
    ] {
        assert!(not_done("seed", &place.seeds(&more)).contains(why));
    }
}
