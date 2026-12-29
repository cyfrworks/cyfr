// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A whole home on the carried Locus as it is: the test build of its runtime
//! role and the checkout's runner, which `scripts/locus-bins.sh build` makes.
//! Nothing of Locus is changed for it: the home dials it as it dials the
//! shipped one, starts a run there, and answers what its runner asks.
//!
//! The run of it is asked for by name, since it needs those binaries:
//!
//! ```sh
//! scripts/locus-bins.sh build
//! cargo test -p cyfrd carried -- --ignored
//! ```
#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::net::{IpAddr, UdpSocket};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicUsize, Ordering};

use compendium::testkit::{fill, seed_folder};
use opus::testkit::locus::worker::SERVICE;
use opus::{RunEnd, RunState};
use prima::{AthanorId, HomeId, RunId, b64};
use sanctum::testing::athanor_kept;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::net::TcpListener;
use tokio::process::{Child, Command};
use tokio::time::timeout;

use super::world::World;
use super::*;
use crate::locus::Dial;
use crate::opening::tests::Folder;

const LONG: Duration = Duration::from_secs(90);

/// The runner's path and the role's, as the checkout's own script names
/// them. It refuses a pair that is missing or not this checkout's.
fn binaries() -> [String; 2] {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let pair = std::process::Command::new(root.join("scripts/locus-bins.sh"))
        .arg("pair")
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&pair.stderr).into_owned();
    let built = pair.status.success();
    assert!(built, "scripts/locus-bins.sh build first: {said}");
    let named = String::from_utf8(pair.stdout).unwrap();
    let named: Vec<_> = named.lines().map(str::to_owned).collect();
    named.try_into().unwrap()
}

/// The runtime role, started as the shipped stack starts it but for its
/// launcher, with a folder of its own that has `home`, and ended with the
/// test.
struct Role {
    process: Child,
    address: String,
    folder: Folder,
    home: HomeId,
}

impl Role {
    async fn start(home: HomeId) -> Self {
        let [runner, role] = binaries();
        let name = format!("cyfrd-carried-{}", std::process::id());
        let folder = Folder(std::env::temp_dir().join(name));
        let at = |name: &str| folder.0.join(name);
        for made in ["homes", "public", "tmp"] {
            std::fs::create_dir_all(at(made)).unwrap();
        }
        // What its home and it know each other by (`shared_secret`).
        let secret = "07".repeat(32);
        let known =
            format!(r#"{{"memory_bytes":null,"processors":null,"secret":"{secret}","v":1}}"#);
        let mut file = std::fs::OpenOptions::new();
        let file = file.write(true).create_new(true).mode(0o400);
        let mut file = file.open(at(&format!("homes/{home}.json"))).unwrap();
        std::io::Write::write_all(&mut file, known.as_bytes()).unwrap();

        let mut process = Command::new(role)
            .args(["role", "runtime", "--runner", &runner, "--locus"])
            .arg(&folder.0)
            // It refuses a setting it does not read, so it is given its own
            // and nothing of this process's.
            .env_clear()
            .env("LOCUS_RUNTIME_SERVICE_ID", SERVICE)
            .env("LOCUS_RUNTIME_BIND", "127.0.0.1")
            .env("LOCUS_RUNTIME_PORT", "0")
            .env("LOCUS_LOG_LEVEL", "warning")
            .env("TMPDIR", at("tmp"))
            // Its standard input is its keeper's: closed, the role and its
            // runners end.
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let mut said = BufReader::new(process.stdout.take().unwrap()).lines();
        let ready = async {
            while let Some(line) = said.next_line().await.unwrap() {
                if let Some(address) = line.strip_prefix("[Locus] runtime ready on ") {
                    return address.to_owned();
                }
                eprintln!("{line}");
            }
            panic!("the runtime role ended before it was ready")
        };
        let address = timeout(Duration::from_secs(30), ready).await;
        tokio::spawn(async move {
            while let Ok(Some(line)) = said.next_line().await {
                eprintln!("{line}");
            }
        });
        Self {
            process,
            address: address.expect("the runtime role is ready within 30 s"),
            folder,
            home,
        }
    }

    fn identities(&self) -> PathBuf {
        self.folder.0.join("public/locus.json")
    }

    /// What the role knows its home by.
    fn home_file(&self) -> PathBuf {
        self.folder.0.join(format!("homes/{}.json", self.home))
    }
}

/// An address of this machine that is not its loopback, where a stand-in
/// for the web listens: no request is ever pinned to a loopback address.
fn own_address() -> IpAddr {
    let socket = UdpSocket::bind("0.0.0.0:0").unwrap();
    // Nothing is sent: this only asks which address a route would leave by.
    socket.connect("192.0.2.1:9").unwrap();
    socket.local_addr().unwrap().ip()
}

const PAGE: &str = "<html><head><title>Stand-in</title></head><body>fair weather</body></html>";

/// A web page at an address of this machine, and how often it was asked for.
async fn stand_in() -> (String, Arc<AtomicUsize>) {
    let listener = TcpListener::bind((own_address(), 0)).await.unwrap();
    let at = listener.local_addr().unwrap();
    let asked = Arc::new(AtomicUsize::new(0));
    let counted = asked.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let mut stream = BufReader::new(stream);
            let mut line = String::new();
            while stream.read_line(&mut line).await.unwrap_or(0) > 2 {
                line.clear();
            }
            counted.fetch_add(1, Ordering::Relaxed);
            let answer = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: {}\r\n\
                 connection: close\r\n\r\n{PAGE}",
                PAGE.len()
            );
            let _ = stream.write_all(answer.as_bytes()).await;
        }
    });
    (at.to_string(), asked)
}

/// How `run`, which is of `athanor`, stands once `is_there` says that it is
/// where it is to be.
async fn until(
    home: &Home,
    (athanor, run): (AthanorId, RunId),
    is_there: impl Fn(&RunState) -> bool,
) -> RunState {
    let reached = async {
        loop {
            let opus = home.opus.clone();
            let read = home.sanctum.store().read(move |tx| {
                let grant = arca::testkit::athanor(tx, athanor);
                opus.runs().get(&tx.athanor(&grant), run)
            });
            let state = read.await.unwrap().unwrap().state;
            if is_there(&state) {
                return state;
            }
            sleep(Duration::from_millis(20)).await;
        }
    };
    timeout(LONG, reached).await.expect("the run gets there")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs Locus's test binaries: scripts/locus-bins.sh build"]
async fn a_run_of_a_shipped_reagent_goes_on_the_carried_locus() {
    let clock = arca::testkit::clock();
    let opening = arca::testkit::opening_with_domains(&clock, crate::opening::DOMAINS);
    let (page, asked) = stand_in().await;
    let mut role = Role::start(opening.store.home()).await;
    let dial = Arc::new(Dial::new(role.address.clone(), role.identities()));
    let host = page.split(':').next().unwrap().to_owned();
    let world = World::on(dial, &[host], opening, Vec::new()).await;
    let [alice, _] = world.people().await;
    let shipped = Shipped::all(&seed_folder()).unwrap();
    let athanor = athanor_kept(&world.home.sanctum, alice.person).await;
    fill(&world.home.compendium, athanor, &shipped)
        .await
        .unwrap();

    let start = json!({
        "entry": "r:local.http", "function": "api#fetch",
        "input": { "url": format!("http://{page}/weather") },
    });
    let starts = async || -> RunId {
        let started = alice.does("run.start", start.clone()).await;
        started["started"]["run"].as_str().unwrap().parse().unwrap()
    };
    let run = starts().await;
    // It waits at the card of the address it asks for, which its person
    // answers.
    let waits = |state: &RunState| !matches!(state, RunState::Admitted | RunState::Running);
    let RunState::Parked(card) = until(&world.home, (athanor, run), waits).await else {
        panic!("it waits at a card")
    };
    assert_eq!(asked.load(Ordering::Relaxed), 0);
    let mut socket = alice.socket().await;
    socket.follows(1, "system.cards", json!({})).await;
    let card = json!(card);
    let shown = socket.until(1, |it| it["data"]["card"] == card).await["data"].clone();
    let allows = json!({
        "card": card, "revision": shown["revision"], "verdict": "allow_once",
    });
    alice.does("system.settle", allows).await;
    let is_over = |state: &RunState| matches!(state, RunState::Ended(_));
    let RunState::Ended(end) = until(&world.home, (athanor, run), is_over).await else {
        unreachable!("it is over")
    };
    let RunEnd::Completed(output) = end else {
        panic!("the run ended as {end:?}")
    };
    let output: Value = serde_json::from_str(&prima::json::write(&output)).unwrap();
    assert_eq!(output["ok"]["status"], 200, "{output}");
    let body = b64::decode(output["ok"]["body"].as_str().unwrap()).unwrap();
    assert_eq!(body, PAGE.as_bytes());
    assert_eq!(asked.load(Ordering::Relaxed), 1);

    // Whoever runs the machine takes the home from its Locus: what it runs
    // there is over, and nothing more is started.
    let running = starts().await;
    until(&world.home, (athanor, running), waits).await;
    std::fs::remove_file(role.home_file()).unwrap();
    let ends = async |run: RunId| match until(&world.home, (athanor, run), is_over).await {
        RunState::Ended(RunEnd::Failed(why)) => why.reason.as_str().to_owned(),
        other => panic!("the run is {other:?}"),
    };
    assert_eq!(ends(running).await, "runner_exited");
    assert_eq!(ends(starts().await).await, "locus_unavailable");

    world.closes().await;
    drop(role.process.stdin.take());
    let _ = timeout(Duration::from_secs(10), role.process.wait()).await;
}
