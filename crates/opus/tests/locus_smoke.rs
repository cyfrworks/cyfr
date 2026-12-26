// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Both shipped reagents, run on the carried Locus as it is: the test build
//! of its runtime role and the checkout's runner, which
//! `scripts/locus-bins.sh build` makes. Nothing of Locus is changed for it:
//! the home starts each run over the worker wire, and the runner's calls
//! come back over the host wire.
//!
//! The run of it is asked for by name, since it needs those binaries:
//!
//! ```sh
//! scripts/locus-bins.sh build
//! cargo test -p opus --test locus_smoke -- --ignored
//! ```

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "opus/support.rs"]
mod support;

use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::path::Path;
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use opus::testkit::Hosts;
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::mac::{Field, derive};
use prima::teller::{Answer, Job, Placement};
use prima::{CardId, RunId, Secret};
use sanctum::testing::{FakeCustody, LineAnswer};
use serde_json::json;
use support::{Home, SERVICE, listed, public};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::process::{Child, Command};

/// The worker key the home derives for its service, as the role is given
/// it.
fn worker_key_hex() -> String {
    let root = Secret::new([7; 32]);
    let label = "cyfr-locus/v1/runtime";
    let key = derive(&root, label, &[Field::Text(SERVICE)]).ok().unwrap();
    prima::digest::encode_hex(key.expose_secret())
}

/// The runner's path and the role's, as the checkout's own script names
/// them. It refuses a pair that is missing or not this checkout's.
fn binaries() -> (String, String) {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let pair = std::process::Command::new(root.join("scripts/locus-bins.sh"))
        .arg("pair")
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&pair.stderr).into_owned();
    assert!(
        pair.status.success(),
        "scripts/locus-bins.sh build first: {said}"
    );
    let named = String::from_utf8(pair.stdout).unwrap();
    let mut lines = named.lines().map(str::to_owned);
    (lines.next().unwrap(), lines.next().unwrap())
}

/// The runtime role, started as the shipped stack starts it but for its
/// launcher, and ended with the test.
struct Role {
    process: Child,
    url: String,
}

impl Role {
    async fn start(host_api: &str) -> Self {
        let (runner, role) = binaries();
        let homes = std::env::temp_dir().join(format!("cyfr-locus-smoke-{}", std::process::id()));
        std::fs::create_dir_all(&homes).unwrap();
        let mut process = Command::new(role)
            .args(["role", "runtime", "--runner", &runner])
            // It refuses a setting it does not read, so it is given its own
            // and nothing of this process's.
            .env_clear()
            .env("LOCUS_RUNTIME_SERVICE_ID", SERVICE)
            .env("LOCUS_RUNTIME_KEY", worker_key_hex())
            .env("LOCUS_RUNTIME_HOST_API_URL", host_api)
            .env("LOCUS_RUNTIME_BIND", "127.0.0.1")
            .env("LOCUS_RUNTIME_PORT", "0")
            .env("LOCUS_LOG_LEVEL", "warning")
            .env("LOCUS_LOG_FORMAT", "json")
            .env("TMPDIR", &homes)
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
                    return format!("http://{address}");
                }
                eprintln!("{line}");
            }
            panic!("the runtime role ended before it was ready")
        };
        let url = tokio::time::timeout(Duration::from_secs(30), ready).await;
        tokio::spawn(async move {
            while let Ok(Some(line)) = said.next_line().await {
                eprintln!("{line}");
            }
        });
        Self {
            process,
            url: url.expect("the runtime role is ready within 30 s"),
        }
    }
}

/// Serves the host API on a loopback port, each connection by `opus`.
async fn host_api() -> (String, tokio::sync::oneshot::Sender<Arc<Opus>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let (serve, serving) = tokio::sync::oneshot::channel::<Arc<Opus>>();
    tokio::spawn(async move {
        let opus = serving.await.unwrap();
        while let Ok((stream, _)) = listener.accept().await {
            let opus = opus.clone();
            tokio::spawn(async move { opus.serve_host(stream).await });
        }
    });
    (url, serve)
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
async fn stand_in() -> (SocketAddr, Arc<std::sync::atomic::AtomicU64>) {
    let listener = TcpListener::bind((own_address(), 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let asked = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let counted = asked.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let mut stream = BufReader::new(stream);
            if support::message(&mut stream).await.is_none() {
                continue;
            }
            counted.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let answer = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: {}\r\n\
                 connection: close\r\n\r\n{PAGE}",
                PAGE.len()
            );
            let _ = stream.get_mut().write_all(answer.as_bytes()).await;
        }
    });
    (address, asked)
}

/// Waits until `run` is where `there` says, and answers its state.
async fn until(home: &Home, run: RunId, there: impl Fn(&RunState) -> bool) -> RunState {
    let reached = async {
        loop {
            let state = home.run(run).await.unwrap().state;
            if there(&state) {
                return state;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    let state = tokio::time::timeout(Duration::from_secs(90), reached).await;
    state.expect("the run gets there within 90 s")
}

/// What a completed run returned.
async fn output(home: &Home, run: RunId, card: CardId) -> Value {
    let on_its_way = |state: &RunState| matches!(state, RunState::Admitted | RunState::Running);
    let parked = until(home, run, |state| !on_its_way(state)).await;
    assert_eq!(parked, RunState::Parked(card), "it waits at its card");
    home.settle(card, true).await;
    match until(home, run, |state| matches!(state, RunState::Ended(_))).await {
        RunState::Ended(RunEnd::Completed(output)) => output,
        other => panic!(
            "the run ended as {other:?}; it said {:?}",
            home.events(run).await
        ),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs Locus's test binaries: scripts/locus-bins.sh build"]
async fn both_shipped_reagents_run_on_the_carried_locus() {
    let (page, page_asked) = stand_in().await;
    let (host_url, serve) = host_api().await;
    let mut role = Role::start(&host_url).await;

    let listing = br#"{"object":"list","data":[{"id":"gpt-5.2","object":"model","created":1,"owned_by":"openai"}]}"#;
    let head = Answer::Head {
        status: 200,
        headers: vec![("content-type".to_owned(), "application/json".to_owned())],
    };
    let custody = FakeCustody::default().answers_with(Ok(head), vec![listing.to_vec()]);
    let (web_card, key_card) = (CardId::mint(1, [1; 10]), CardId::mint(1, [2; 10]));
    let lines = vec![
        LineAnswer::Ask(web_card),
        LineAnswer::Allow,
        LineAnswer::Ask(key_card),
        LineAnswer::Allow,
    ];
    let hosts = Hosts::default()
        .at("standin.test", page.ip())
        .at("api.openai.com", public());
    // The operator lists the stand-in, as it would a host of its own network.
    let home = Home::open(
        &role.url,
        &host_url,
        lines,
        hosts,
        listed(&["standin.test"]),
        custody,
    )
    .await;
    serve.send(home.opus.clone()).ok().unwrap();

    // The web reagent: an unattached request behind its address card.
    let url = format!("http://standin.test:{}/weather", page.port());
    let run = home
        .start("r:local.http", "api#fetch", json!({ "url": url }))
        .await;
    let fetched = output(&home, run, web_card).await;
    let response = fetched.get("ok").expect("the fetch answered");
    assert_eq!(
        response.get("status"),
        Some(&support::value("200")),
        "{fetched:?}"
    );
    let body = response.get("body").and_then(Value::as_text).unwrap();
    assert_eq!(prima::b64::decode(body).unwrap(), PAGE.as_bytes());
    assert_eq!(page_asked.load(std::sync::atomic::Ordering::Relaxed), 1);
    assert!(home.custody.asked().is_empty());

    // The model reagent: its request names its connection, and the key is
    // attached by the teller at the address the home pinned.
    let function = "model:chat/chat@1.0.0#models";
    let run = home.start("r:local.openai", function, json!({})).await;
    let models = output(&home, run, key_card).await;
    assert!(json::write(&models).contains("gpt-5.2"), "{models:?}");
    let asked: [(Job, Vec<u8>); 1] = home.custody.asked().try_into().ok().unwrap();
    let [
        (
            Job::Send {
                head,
                address,
                placement,
                binding,
                ..
            },
            _,
        ),
    ] = asked
    else {
        panic!("one request is sent")
    };
    assert_eq!(head.url, "https://api.openai.com/v1/models");
    assert_eq!(address, SocketAddr::new(public(), 443));
    let Placement::Header { name, template } = placement else {
        panic!("placed in a header")
    };
    assert_eq!(
        (name.as_str(), template.halves()),
        ("Authorization", ("Bearer ", ""))
    );
    assert_eq!(binding.destination.hosts.len(), 1);
    // The stand-in was asked nothing more: the model's request went to the
    // teller alone.
    assert_eq!(page_asked.load(std::sync::atomic::Ordering::Relaxed), 1);

    drop(role.process.stdin.take());
    let _ = tokio::time::timeout(Duration::from_secs(10), role.process.wait()).await;
}
