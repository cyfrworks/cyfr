// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program asks its providers with a key its person gave it: sent by
//! the teller to the address they signed for and nowhere else, never shown to
//! the program or its driver, and never sent once it is taken back. Each test
//! plays the driver, which passes on what its program asks.

#[cfg(target_os = "linux")]
#[path = "keys/live.rs"]
mod live;

use std::net::IpAddr;
use std::time::Duration;

use opus::testkit::Hosts;
use opus::testkit::programs::brain::FakeBrain;
use opus::{Brain, BrainAccount, BrainAnswer};
use prima::dest::{Destination, Method};
use prima::placement::Placement;
use prima::teller::{Answer, CredentialKind, Job};
use sanctum::VaultEntry;
use sanctum::testing::{enters_anew, lets_in, revokes, store};

use super::brain::{hears, over, saying, starting};
use super::definitions::destination;
use super::*;
use crate::support::{signs_as, signs_in};

const PROVIDER: &str = "https://api.example/llm";
/// What the teller has for the key, which nothing here ever sees.
const SENTINEL: &str = "the-drivers-own-token";

fn key() -> EntryId {
    EntryId::mint(1, [7; 10])
}

/// The key a test's person keeps by that id, which goes where `provider`
/// reads one.
fn kept(entry: EntryId, provider: &str, to: Destination) -> VaultEntry {
    let placement = match provider {
        "anthropic" => "x-api-key: {}",
        _ => "authorization: Bearer {}",
    };
    VaultEntry {
        entry,
        revision: 1,
        name: entry.to_string(),
        destination: to,
        placement: Some(Placement::declared(placement)),
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: None,
    }
}

fn keyed(command: &str, provider: &str) -> Value {
    json!({
        "program": "thinker", "way": "brain", "command": command,
        "folder": { "kept": { "megabytes": 64 } },
        "keys": [{ "provider": provider, "url": PROVIDER, "entry": key() }],
    })
}

/// A request as the driver passes it on, with a body of so many bytes.
pub(super) fn request(id: &str, path: &str, bytes: usize) -> Value {
    json!({ "t": "request", "id": id, "provider": "anthropic", "method": "POST", "path": path,
        "bytes": bytes, "headers": [
            { "name": "content-type", "value": "application/json" },
            { "name": "anthropic-version", "value": "2023-06-01" },
            { "name": "authorization", "value": format!("Bearer {SENTINEL}") },
            { "name": "x-api-key", "value": SENTINEL },
            { "name": "x-goog-api-key", "value": SENTINEL },
            { "name": "host", "value": "evil.example" },
            { "name": "range", "value": "bytes=0-1" },
        ] })
}

fn body(id: &str, bytes: &[u8]) -> Value {
    json!({ "t": "body", "id": id, "data": b64::encode(bytes) })
}

fn more(id: &str, bytes: u64) -> Value {
    json!({ "t": "more", "id": id, "bytes": bytes })
}

/// A driver whose program asks `asks` once it is given a post, and gives each
/// request the two bytes of its body as they are asked for.
fn asking(asks: Vec<Value>) -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    move |told| {
        let id = told["id"].as_str().unwrap_or_default();
        match told["t"].as_str()? {
            "post" => {
                let accepted = json!({ "t": "accepted", "id": id });
                Some([vec![accepted], asks.clone()].concat())
            }
            "more" => Some(vec![body(id, b"{}"), more(id, 1 << 20)]),
            _ => None,
        }
    }
}

pub(super) struct Keyed {
    pub(super) home: Home,
    custody: FakeCustody,
    program: FakeBrain,
}

impl Keyed {
    /// A home whose person keeps the key, which may never be shown to code,
    /// and signed for a program that asks with it.
    pub(super) async fn new(
        to: Destination,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        Self::of((brain::COMMAND, "anthropic"), to, script).await
    }

    /// The same of another program and its provider.
    async fn of(
        its: (&str, &str),
        to: Destination,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        let address: IpAddr = "93.184.215.14".parse().unwrap();
        let hosts = Hosts::default().at("api.example", address);
        Self::at(hosts, its, to, script).await
    }

    async fn at(
        hosts: Hosts,
        (command, provider): (&str, &str),
        to: Destination,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        let (home, custody) = Self::home(FakeBackends::serve().await).await;
        let locus = endpoint(home.backends.root(), home.backends.address());
        let opus = hosts.opus(home.sanctum.clone(), home.compendium.clone(), locus);
        Self::on((home, custody), opus, (command, provider), to, script).await
    }

    /// The same of a home that has no Locus of its own, and is given places by
    /// `places`: on the node that `backends` is of, before any other.
    pub(super) async fn placed(
        backends: FakeBackends,
        places: Arc<dyn LocusPlaces>,
        asks: Value,
    ) -> Self {
        let address: IpAddr = "93.184.215.14".parse().unwrap();
        let hosts = Hosts::default().at("api.example", address);
        let (home, custody) = Self::home(backends).await;
        let none = Arc::new(LocusClient::new(home.backends.home(), None));
        let loci = Loci::new(home.sanctum.clone(), none, Some(places));
        let opus = hosts.opus_at(home.sanctum.clone(), home.compendium.clone(), loci);
        let its = (brain::COMMAND, "anthropic");
        Self::on((home, custody), opus, its, anywhere(), asking(vec![asks])).await
    }

    async fn home(backends: FakeBackends) -> (Home, FakeCustody) {
        let custody = FakeCustody::default();
        let gate = |parts| (LiveGate.sanctum(parts), None);
        let own = endpoint(backends.root(), backends.address());
        let home = Home::with_custody(custody.unkept(), backends, (Some(own), None), gate);
        (home.signed_in().await, custody)
    }

    async fn on(
        (home, custody): (Home, FakeCustody),
        opus: Opus,
        (command, provider): (&str, &str),
        to: Destination,
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> Self {
        let home = Home {
            opus: Arc::new(opus),
            ..home
        };
        let program = FakeBrain::scripted(&home.backends, command, script);
        let entry = kept(key(), provider, to);
        store(&home.sanctum, home.me, CredentialKind::ApiKey, entry).await;
        home.signs_for(&keyed(command, provider), false).await;
        Self {
            home,
            custody,
            program,
        }
    }

    /// A brain of it that was given a post, by which it asks its provider.
    pub(super) async fn asks(&self) -> Brain {
        let turn = self.home.turn(1, 1);
        let mut brain = self.home.thinks(&turn, starting()).await.unwrap();
        brain.post(saying("p1", "Hello.")).await.unwrap();
        brain
    }

    /// The first so many lines the driver was told by this name.
    async fn told(&self, name: &str, least: usize) -> Vec<Value> {
        let told = async {
            loop {
                let heard = self.program.heard(name);
                if heard.len() >= least {
                    return heard;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        let told = tokio::time::timeout(Duration::from_secs(10), told).await;
        told.unwrap_or_else(|_| panic!("no {least} of {name}: {:?}", self.program.told()))
    }

    /// What its provider answers once.
    pub(super) fn is_answered(&self, body: &[u8]) {
        let custody = self.custody.clone();
        let _ = custody.answers_with(Ok(answers(200)), vec![body.to_vec()]);
    }

    /// Whether the teller was asked for anything.
    pub(super) fn has_asked(&self) -> bool {
        !self.custody.asked().is_empty()
    }

    /// Why the first request to end came to nothing, or none where its answer
    /// was whole.
    pub(super) async fn why(&self) -> Option<String> {
        let over = self.told("over", 1).await.remove(0);
        over["why"].as_str().map(str::to_owned)
    }
}

pub(super) fn anywhere() -> Destination {
    Destination {
        methods: vec![Method::Get, Method::Post],
        ..destination()
    }
}

fn answers(status: u16) -> Answer {
    Answer::Head {
        status,
        headers: vec![
            ("content-type".to_owned(), "text/event-stream".to_owned()),
            ("request-id".to_owned(), "req_1".to_owned()),
            ("x-odd".to_owned(), "é".to_owned()),
        ],
    }
}

/// It goes by the teller, with the key in the header its provider takes one
/// in, to the address that was signed for. The driver is told whose key there
/// is, and what came back, and nothing else of it. Nobody has to hear the
/// program meanwhile.
#[tokio::test]
async fn what_a_program_asks_goes_with_its_key_and_the_program_never_has_it() {
    let path = "/v1/messages?beta=true";
    let of = Keyed::new(anywhere(), asking(vec![request("r1", path, 2)])).await;
    let pieces = [&b"data: 1\n\n"[..], &[b'x'; 100_000], b"data: 2\n\n"];
    let pieces = pieces.map(<[u8]>::to_vec);
    let _ = (of.custody.clone()).answers_with(Ok(answers(200)), pieces.to_vec());
    let _brain = of.asks().await;
    assert_eq!(of.why().await, None);

    let [(job, sent)] = <[_; 1]>::try_from(of.custody.asked()).unwrap();
    let Job::Send {
        binding,
        head,
        address,
        ..
    } = job
    else {
        panic!("it is asked to send, and nothing else");
    };
    assert_eq!(binding.entry, key());
    assert!(!binding.disclosable);
    let placement = binding.placement.as_ref().map(Placement::as_str);
    assert_eq!(placement, Some("x-api-key: {}"));
    assert_eq!(head.url, format!("{PROVIDER}{path}"));
    assert_eq!(address.to_string(), "93.184.215.14:443");
    assert_eq!(sent, b"{}");
    let own = [
        ("content-type", "application/json"),
        ("anthropic-version", "2023-06-01"),
    ];
    let own = own.map(|(name, value)| (name.to_owned(), value.to_owned()));
    assert_eq!(head.headers, own);

    let response = of.program.heard("response");
    assert_eq!(
        response,
        [
            json!({ "t": "response", "id": "r1", "status": 200, "headers": [
            { "name": "content-type", "value": "text/event-stream" },
            { "name": "request-id", "value": "req_1" },
        ] })
        ]
    );
    let came = of.program.heard("body").into_iter();
    let came = came.map(|it| b64::decode(it["data"].as_str().unwrap()).unwrap());
    let came: Vec<_> = came.collect();
    assert!(came.iter().all(|it| it.len() <= 65_536));
    assert_eq!(came.concat(), pieces.concat());

    assert_eq!(of.program.heard("start")[0]["keys"], json!(["anthropic"]));
    let start = &of.home.backends.running()[0].1;
    assert!(start.environment.is_empty(), "{:?}", start.environment);
    let told = format!("{:?}", of.program.told());
    assert!(!told.contains(&key().to_string()) && !told.contains(PROVIDER));
}

/// A listing and a status ask with the key as a session does, and the program
/// is as one with a key. Its person sees whose keys it has.
#[tokio::test]
async fn what_is_asked_once_goes_with_the_key_too() {
    let of = Keyed::new(anywhere(), |told| {
        let id = &told["id"];
        Some(match told["t"].as_str()? {
            "models" => {
                let mut asks = request("r1", "/v1/models?limit=9", 0);
                asks["method"] = json!("GET");
                vec![asks, more("r1", 100)]
            }
            "over" => vec![json!({ "t": "models", "id": "c", "models": [], "access": [] })],
            "status" => vec![json!({ "t": "status", "id": id, "program": "available",
                "version": "1.2.3", "offers": [], "account": "key", "connections": told["keys"] })],
            _ => return None,
        })
    })
    .await;
    let _ = (of.custody.clone()).answers_with(Ok(answers(200)), vec![b"[]".to_vec()]);
    let me = of.home.asking().await;
    let programs = of.home.opus.programs();
    let models = programs.models(&me, "thinker").await.unwrap();
    assert!(matches!(models, BrainAnswer::Answered(_)), "{models:?}");
    let [(Job::Send { head, .. }, _)] = &of.custody.asked()[..] else {
        panic!("it asked its provider");
    };
    assert_eq!(head.method, Method::Get);
    assert_eq!(head.url, format!("{PROVIDER}/v1/models?limit=9"));
    let BrainAnswer::Answered(status) = programs.status(&me, "thinker").await.unwrap() else {
        panic!("it says how it stands");
    };
    let BrainAccount::Key { connections } = status.account.unwrap() else {
        panic!("it has a key");
    };
    assert_eq!(connections, ["anthropic"]);
    assert_eq!(of.home.lists().await[0]["keys"], json!(["anthropic"]));
}

/// A question to the program asks no model anything, whatever the program does of it:
/// that would spend what its person has there.
#[tokio::test]
async fn a_question_to_a_program_asks_no_model() {
    for path in ["/v1/messages", "/v1/messages/count_tokens"] {
        let of = Keyed::new(anywhere(), move |told| {
            let id = &told["id"];
            Some(match told["t"].as_str()? {
                "status" => vec![request("r1", path, 2)],
                "more" => vec![body("r1", b"{}"), more("r1", 100)],
                "over" => vec![json!({ "t": "status", "id": "c", "program": "available",
                    "version": "1.2.3", "offers": [], "account": "key" })],
                "post" => vec![json!({ "t": "accepted", "id": id }), request("r1", path, 2)],
                _ => return None,
            })
        })
        .await;
        let _ = (of.custody.clone()).answers_with(Ok(answers(200)), vec![b"{}".to_vec()]);
        let me = of.home.asking().await;
        let status = of.home.opus.programs().status(&me, "thinker").await;
        assert!(matches!(status, Ok(BrainAnswer::Answered(_))), "{path}");
        assert_eq!(of.why().await.as_deref(), Some("unfit"), "{path}");
        assert!(!of.has_asked(), "{path}");
    }
}

/// What is none of its provider's to be asked by a model's program, or where
/// the key may not go, comes to nothing, and nobody is asked for it.
#[tokio::test]
async fn a_key_is_for_what_a_model_is_asked_alone() {
    let narrow = || Destination {
        paths: vec![prima::dest::PathPrefix::parse("/llm/v1/messages").unwrap()],
        ..destination()
    };
    let for_posts = Destination {
        methods: vec![prima::dest::Method::Post],
        ..destination()
    };
    let get = |path: &str| {
        let mut asks = request("r1", path, 0);
        asks["method"] = json!("GET");
        asks
    };
    let mut others = request("r1", "/v1/messages", 0);
    others["provider"] = json!("openai");
    for (to, asks, why) in [
        (anywhere(), request("r1", "/v1/files", 0), "unfit"),
        (anywhere(), request("r1", "/v1/organizations/x", 0), "unfit"),
        (
            anywhere(),
            request("r1", "/v1/messages/batches", 0),
            "unfit",
        ),
        (
            anywhere(),
            request("r1", "/v1/messages/../files", 0),
            "unfit",
        ),
        (anywhere(), request("r1", "/", 0), "unfit"),
        // Neither is read where it is posted to, nor posted to where it is
        // read, though its credential goes by both.
        (anywhere(), get("/v1/messages"), "unfit"),
        (anywhere(), get("/v1/messages/count_tokens"), "unfit"),
        (anywhere(), request("r1", "/v1/models", 0), "unfit"),
        (anywhere(), request("r1", "/v1/models/x", 0), "unfit"),
        (anywhere(), get("/v1/models/../../other"), "refused"),
        (anywhere(), get("/v1/models/%2e%2e/files"), "refused"),
        (anywhere(), others, "unfit"),
        // Its credential is for posts, or for one path.
        (for_posts, get("/v1/models"), "refused"),
        (
            narrow(),
            request("r1", "/v1/messages/count_tokens?a=b", 0),
            "",
        ),
        (narrow(), get("/v1/models"), "refused"),
    ] {
        let of = Keyed::new(to, asking(vec![asks.clone()])).await;
        let _ = of.custody.clone().answers(Ok(answers(200)));
        let _brain = of.asks().await;
        assert_eq!(of.why().await.unwrap_or_default(), why, "{asks}");
        assert_eq!(of.custody.asked().is_empty(), !why.is_empty(), "{asks}");
    }
}

/// The same of a provider that keeps what it was asked, and lists it to
/// whoever reads where a model is asked.
#[tokio::test]
async fn a_key_reads_nothing_that_was_asked_with_it_before() {
    for (method, path, is_asked) in [
        ("POST", "/responses", true),
        ("POST", "/responses/compact", true),
        ("POST", "/chat/completions", true),
        ("GET", "/models", true),
        ("GET", "/models/x", true),
        ("GET", "/chat/completions", false),
        ("GET", "/chat/completions?limit=9", false),
        ("GET", "/responses", false),
        ("GET", "/responses/compact", false),
        ("POST", "/models", false),
        ("POST", "/models/x", false),
    ] {
        let mut asks = request("r1", path, 0);
        asks["provider"] = json!("openai");
        asks["method"] = json!(method);
        let its = ("cyfr-opencode", "openai");
        let of = Keyed::of(its, anywhere(), asking(vec![asks])).await;
        let _ = of.custody.clone().answers(Ok(answers(200)));
        let _brain = of.asks().await;
        let why = (!is_asked).then(|| "unfit".to_owned());
        assert_eq!(of.why().await, why, "{method} {path}");
        assert_eq!(!of.custody.asked().is_empty(), is_asked, "{method} {path}");
    }
}

/// A provider that is nowhere, or at an address nothing may reach, is not
/// reached, and no answer of one is taken for another address's.
#[tokio::test]
async fn a_request_that_does_not_get_there_says_so() {
    let ask = || asking(vec![request("r1", "/v1/messages", 0)]);
    for hosts in [
        Hosts::default(),
        Hosts::default().at("api.example", "127.0.0.1".parse().unwrap()),
        Hosts::default().at("api.example", "169.254.169.254".parse().unwrap()),
        Hosts::default().at("api.example", "10.0.0.1".parse().unwrap()),
    ] {
        let its = (brain::COMMAND, "anthropic");
        let of = Keyed::at(hosts, its, anywhere(), ask()).await;
        let _brain = of.asks().await;
        assert_eq!(of.why().await.unwrap(), "unreached");
        assert!(of.custody.asked().is_empty());
    }
    for status in [302, 307] {
        let of = Keyed::new(anywhere(), ask()).await;
        let _ = of.custody.clone().answers(Ok(answers(status)));
        let _brain = of.asks().await;
        assert_eq!(of.why().await.unwrap(), "broken", "{status}");
        assert!(of.program.heard("response").is_empty(), "{status}");
    }
}

/// How a key comes not to be the program's to use any more.
#[derive(Debug, Clone, Copy)]
enum Ends {
    Revoked,
    AnswerTaken,
}

impl Keyed {
    async fn ends(&self, by: Ends) {
        let sanctum = &self.home.sanctum;
        match by {
            Ends::Revoked => revokes(sanctum, key()).await,
            Ends::AnswerTaken => {
                let answers = sanctum::testing::answers_kept(sanctum, self.home.me).await;
                assert_eq!(answers, 1);
                self.takes_back().await;
            }
        }
    }

    /// Its person takes back what the program was given, where they find it.
    async fn takes_back(&self) {
        let (sanctum, me) = (self.home.sanctum.clone(), self.home.me);
        let athanor = athanor_kept(&sanctum, me).await;
        let server = self.home.backends.running()[0].1.of.owner.server.clone();
        let store = self.home.sanctum.store();
        let taken = store.write(arca::Lane::Normal, move |tx| {
            let owner = arca::testkit::athanor(tx, athanor);
            let given = sanctum::cards::Defined::Program(&server);
            sanctum.cards().undefine(tx, &owner, given)
        });
        taken.await.unwrap();
    }
}

/// A key that is taken back is sent no more: not by the next request, and one
/// that is under way is let go of at once, before its answer and within it.
#[tokio::test]
async fn a_key_that_is_taken_back_is_used_no_more_and_what_was_under_way_ends() {
    for by in [Ends::Revoked, Ends::AnswerTaken] {
        for begun in [None, Some((answers(200), vec![b"half".to_vec()]))] {
            let is_begun = begun.is_some();
            let of = Keyed::new(anywhere(), |told| match told["t"].as_str()? {
                "post" => {
                    let accepted = json!({ "t": "accepted", "id": told["id"] });
                    Some(vec![
                        accepted,
                        request("r1", "/v1/messages", 0),
                        more("r1", 9),
                    ])
                }
                "over" if told["id"] == "r1" => Some(vec![request("r2", "/v1/messages", 0)]),
                _ => None,
            })
            .await;
            let (_, let_go) = of.custody.clone().stalls(begun);
            let _brain = of.asks().await;
            if is_begun {
                of.told("body", 1).await;
            } else {
                while of.custody.asked().is_empty() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }
            assert!(of.program.heard("over").is_empty());
            of.ends(by).await;
            let over = of.told("over", 2).await;
            let expected =
                ["r1", "r2"].map(|id| json!({ "t": "over", "id": id, "why": "refused" }));
            assert_eq!(over, expected, "{by:?}, begun: {is_begun}");
            let_go.cancelled().await;
            assert_eq!(of.custody.asked().len(), 1, "{by:?}, begun: {is_begun}");
        }
    }
}

/// A key that is entered anew is another, which the program was not signed for
/// with: what went with the last one is answered, and nothing goes with either
/// until its person confirms the program again.
#[tokio::test]
async fn a_key_that_is_entered_anew_is_confirmed_before_it_is_used() {
    let of = Keyed::new(anywhere(), |told| match told["t"].as_str()? {
        "post" => {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            let (id, first) = (told["id"].as_str()?, more("r1", 100));
            Some(match id {
                "p1" => vec![accepted, request("r1", "/v1/messages", 0)],
                _ => vec![accepted, request("r2", "/v1/messages", 0), first],
            })
        }
        _ => None,
    })
    .await;
    let _ = (of.custody.clone()).answers_with(Ok(answers(200)), vec![b"late".to_vec()]);
    let mut brain = of.asks().await;
    of.told("response", 1).await;
    enters_anew(&of.home.sanctum, key()).await;
    brain.post(saying("p2", "Again.")).await.unwrap();
    let mut over = of.told("over", 2).await;
    over.sort_by_key(ToString::to_string);
    let is_refused = json!({ "t": "over", "id": "r2", "why": "refused" });
    assert_eq!(over, [json!({ "t": "over", "id": "r1" }), is_refused]);
    assert_eq!(of.custody.asked().len(), 1);
    brain.end().await;
    let no = of.home.thinks(&of.home.turn(2, 1), starting()).await;
    assert_eq!(no.unwrap_err().reason.as_str(), "definition_not_confirmed");
}

/// What is taken from somebody or something else ends nothing.
#[tokio::test]
async fn what_is_taken_from_another_ends_no_request() {
    let of = Keyed::new(anywhere(), asking(vec![request("r1", "/v1/messages", 0)])).await;
    let other = kept(EntryId::mint(1, [8; 10]), "anthropic", destination());
    let entry = other.entry;
    let home = &of.home;
    store(&home.sanctum, home.me, CredentialKind::ApiKey, other).await;
    let (_, let_go) = of.custody.clone().stalls(Some((answers(200), Vec::new())));
    let mut brain = of.asks().await;
    of.told("response", 1).await;
    revokes(&home.sanctum, entry).await;
    let waited = tokio::time::timeout(Duration::from_millis(100), let_go.cancelled()).await;
    assert!(waited.is_err() && of.program.heard("over").is_empty());

    // The end of the session is its end, and says nothing more to it.
    brain.post(saying("p2", "Go on.")).await.unwrap();
    brain.end().await;
    let_go.cancelled().await;
    assert!(of.program.heard("over").is_empty());
}

/// A request its program waits for no longer is let go of, and nothing is said
/// of it. What its driver still says of one that is over is passed over.
#[tokio::test]
async fn a_request_that_is_dropped_is_let_go_of() {
    let of = Keyed::new(anywhere(), |told| match told["t"].as_str()? {
        "post" => {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            Some(vec![accepted, request("r1", "/v1/messages", 0)])
        }
        "response" if told["id"] == "r1" => Some(vec![
            json!({ "t": "dropped", "id": "r1" }),
            more("r1", 5),
            json!({ "t": "dropped", "id": "r1" }),
            request("r2", "/v1/messages", 0),
        ]),
        _ => None,
    })
    .await;
    let (_, let_go) = of.custody.clone().stalls(Some((answers(200), Vec::new())));
    let _ = of.custody.clone().answers(Ok(answers(529)));
    let _brain = of.asks().await;
    let_go.cancelled().await;
    let over = of.told("over", 1).await;
    assert_eq!(over, [json!({ "t": "over", "id": "r2" })]);
    assert_eq!(of.program.heard("response")[1]["status"], 529);
}

/// As many as may go on at once do. Another goes in the place of one as soon as
/// its driver is told that it is over, or says that nobody waits for it.
#[tokio::test]
async fn another_request_takes_the_place_of_one_that_is_over() {
    let asks = |n: usize| request(&format!("r{n}"), "/v1/messages", 0);
    let of = Keyed::new(anywhere(), move |told| match told["t"].as_str()? {
        "post" => {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            let more: Vec<_> = match told["id"].as_str()? {
                "p1" => (1..8).map(asks).chain([request("r8", "/", 0)]).collect(),
                _ => vec![json!({ "t": "dropped", "id": "r1" }), asks(10)],
            };
            Some([vec![accepted], more].concat())
        }
        "over" => Some(vec![asks(9)]),
        _ => None,
    })
    .await;
    let _stalls: Vec<_> = (0..9).map(|_| of.custody.clone().stalls(None)).collect();
    let mut brain = of.asks().await;
    let asked = async |most: usize| {
        let all = async {
            while of.custody.asked().len() < most {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        let all = tokio::time::timeout(Duration::from_secs(10), all).await;
        all.unwrap_or_else(|_| panic!("{} of {most} go on", of.custody.asked().len()));
    };
    asked(8).await;
    brain.post(saying("p2", "Go on.")).await.unwrap();
    asked(9).await;
    let over = json!({ "t": "over", "id": "r8", "why": "unfit" });
    assert_eq!(of.program.heard("over"), [over]);
}

/// A session that ends while nobody hears its program, which has said more
/// than is kept for whoever does, takes its request with it, and all that is
/// kept for it.
#[tokio::test]
async fn a_session_ends_what_it_asks_though_nobody_hears_its_program() {
    // Of 8 MiB, beside which the longest line there is, of 2 MiB, no longer
    // fits past so many.
    const LINES: usize = 7;
    let line = || json!({ "t": "said", "message": "m", "text": "x".repeat(1_000_000) });
    let next = move |n: usize| [line(), request(&format!("w{n}"), "/", 0)];
    let of = Keyed::new(anywhere(), move |told| match told["t"].as_str()? {
        "post" => {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            Some(vec![accepted, request("r1", "/v1/messages", 0)])
        }
        "response" => Some(next(1).to_vec()),
        "over" => {
            let n: usize = told["id"].as_str()?.strip_prefix('w')?.parse().ok()?;
            Some(next(n + 1).to_vec())
        }
        _ => None,
    })
    .await;
    let (_, let_go) = of.custody.clone().stalls(Some((answers(200), Vec::new())));
    let brain = of.asks().await;
    // The request after the line there is no room past is not read.
    of.told("over", LINES - 1).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(of.program.heard("over").len(), LINES - 1);
    let (_cancel, reads) = of.home.speaking.lock().unwrap().pop().unwrap();
    assert!(!reads.is_finished() && !let_go.is_cancelled());

    drop(brain);
    let soon = Duration::from_secs(5);
    let gone = tokio::time::timeout(soon, let_go.cancelled()).await;
    gone.expect("its request is let go of");
    let done = tokio::time::timeout(soon, reads).await;
    done.expect("nothing reads for it any more").unwrap();
}

impl Keyed {
    /// The home as another person of it has it, who keeps a key of their own
    /// and signed for a program of the same name.
    async fn anothers(&self) -> Home {
        let home = &self.home;
        lets_in(&home.sanctum, &bob()).await;
        let (who, me, _) = signs_in(&home.sanctum, &bob()).await;
        let theirs = home.seen_by(who, me);
        let entry = kept(EntryId::mint(1, [9; 10]), "anthropic", anywhere());
        let mut program = keyed(brain::COMMAND, "anthropic");
        program["keys"][0]["entry"] = json!(entry.entry);
        store(&home.sanctum, me, CredentialKind::ApiKey, entry).await;
        let card = theirs.creates(&program).await.unwrap_err().card().unwrap();
        signs_as(&home.sanctum, (&theirs.who, &bob()), card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(&program)
        };
        theirs.create(signed).await.unwrap();
        theirs
    }
}

/// A person whose program says that the longest bodies are to come, and sends
/// none of them, has room for no more of their own. Anybody else's go.
#[tokio::test]
async fn bodies_that_never_come_keep_nobody_else_waiting() {
    let of = Keyed::new(anywhere(), |told| {
        let id = told["id"].as_str().unwrap_or_default();
        match told["t"].as_str()? {
            "post" => {
                let accepted = json!({ "t": "accepted", "id": id });
                let long = |n| request(&format!("long{n}"), "/v1/messages", 32 << 20);
                let asks = match id {
                    "p1" => (1..=8).map(long).collect(),
                    _ => vec![request("short", "/v1/messages", 2)],
                };
                Some([vec![accepted], asks].concat())
            }
            "more" if id == "short" => Some(vec![body(id, b"{}")]),
            _ => None,
        }
    })
    .await;
    let theirs = of.anothers().await;
    let _ = of.custody.clone().answers(Ok(answers(200)));
    let _brain = of.asks().await;
    of.told("more", 1).await;
    let mut other = theirs.thinks(&theirs.turn(2, 1), starting()).await.unwrap();
    other.post(saying("p2", "Hello.")).await.unwrap();
    let over = of.told("over", 1).await;
    assert_eq!(over, [json!({ "t": "over", "id": "short" })]);
    let more = of.program.heard("more").into_iter();
    let long = more.filter(|it| it["id"] != "short").count();
    assert_eq!(long, 1, "each has their share, and no more");
}

/// A driver that sends what was not asked for, or asks for one thing twice,
/// has the wire broken, and its session is over.
#[tokio::test]
async fn a_driver_that_does_not_keep_to_the_wire_is_ended() {
    let first = || request("r1", "/v1/messages", 4);
    let long = request("r1", "/v1/messages", (32 << 20) + 1);
    let many = (1..=9).map(|n| request(&format!("r{n}"), "/v1/messages", 4));
    for asks in [
        vec![first(), body("r1", b"12345")],
        vec![first(), first()],
        vec![long],
        many.collect(),
        vec![json!({ "t": "request", "id": "r1", "url": "https://evil.example" })],
    ] {
        let of = Keyed::new(anywhere(), {
            let asks = asks.clone();
            move |told| {
                let accepted = json!({ "t": "accepted", "id": told["id"] });
                match told["t"].as_str()? {
                    "post" => Some([vec![accepted], asks.clone()].concat()),
                    _ => None,
                }
            }
        })
        .await;
        let mut brain = of.asks().await;
        let (reason, _) = over(&mut brain).await;
        assert_eq!(reason, "The program stopped before it was finished.");
        assert!(of.custody.asked().is_empty());
    }
}

/// A program that was given no key asks for nothing.
#[tokio::test]
async fn a_program_with_no_key_has_no_request_passed_on() {
    let home = Home::open().await;
    let asks = asking(vec![request("r1", "/v1/messages", 0)]);
    let program = FakeBrain::scripted(&home.backends, brain::COMMAND, asks);
    home.creates(&brain::thinker()).await.unwrap();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    assert!(program.heard("start")[0].get("keys").is_none());
    let _ = brain.post(saying("p1", "Hello.")).await;
    let (reason, _) = over(&mut brain).await;
    assert_eq!(reason, "The program stopped before it was finished.");
}

/// The program's own words come in their order and whole, whatever goes on
/// beside them, and a program is given no key while it is changed to have
/// none.
#[tokio::test]
async fn its_own_words_are_kept_for_whoever_has_the_turn() {
    let of = Keyed::new(anywhere(), |told| {
        let id = &told["id"];
        Some(match told["t"].as_str()? {
            "post" => vec![
                json!({ "t": "accepted", "id": id }),
                request("r1", "/v1/messages", 0),
                json!({ "t": "said", "message": "m1", "text": "one" }),
                more("r1", 100),
                json!({ "t": "said", "message": "m2", "text": "two" }),
            ],
            "over" => vec![json!({ "t": "idle", "answered": ["p1"], "stop": "end_turn" })],
            _ => return None,
        })
    })
    .await;
    let _ = of.custody.clone().answers(Ok(answers(200)));
    let mut brain = of.asks().await;
    assert_eq!(of.why().await, None);
    for said in ["said one", "said two", "rests after p1"] {
        assert_eq!(hears(&mut brain).await, said);
    }
    assert_eq!(brain.rest().await, None);
    let without = json!({ "program": "thinker", "seen": 1, "command": brain::COMMAND,
        "folder": { "kept": { "megabytes": 64 } } });
    let before = of.home.sanctum.store().mark().await.unwrap().authority_rev;
    of.home.signs_for(&without, true).await;
    let after = of.home.sanctum.store().mark().await.unwrap().authority_rev;
    assert_eq!(after, before + 1, "a key that is taken off is counted");
    assert_eq!(of.home.lists().await[0]["keys"], json!([]));
    let turn = of.home.turn(2, 1);
    let brain = of.home.thinks(&turn, starting()).await.unwrap();
    assert!(of.program.heard("start")[1].get("keys").is_none());
    drop(brain);
}

/// A key is given to a program that asks its provider with one, at an address
/// of that provider's, and nothing stands beside it that says otherwise.
#[tokio::test]
async fn a_program_is_given_a_key_only_where_it_can_ask_with_it() {
    let home = Home::open().await;
    let keyed = |change: fn(&mut Value)| {
        let mut args = keyed(brain::COMMAND, "anthropic");
        change(&mut args);
        args
    };
    for (args, reason) in [
        (keyed(|it| it["way"] = json!("mcp")), "program_keys_way"),
        (
            keyed(|it| it["command"] = json!("claude")),
            "program_keys_way",
        ),
        (
            keyed(|it| it["command"] = json!("cyfr-antigravity agy")),
            "program_key_provider",
        ),
        (
            keyed(|it| it["keys"][0]["provider"] = json!("openai")),
            "program_key_provider",
        ),
        (
            keyed(|it| it["keys"] = json!([it["keys"][0], it["keys"][0]])),
            "program_key_twice",
        ),
        (
            keyed(|it| {
                let set = json!({ "entry": key() });
                it["environment"] =
                    json!([{ "name": "ANTHROPIC_API_KEY", "is": { "credential": set } }]);
            }),
            "program_key_variable",
        ),
    ] {
        let no = home.creates(&args).await.unwrap_err();
        assert_eq!(refused(&no), (Class::InvalidArgument, reason), "{args}");
    }
    for url in [
        "http://api.example",
        "https://api.example/",
        "https://api.example/v1/",
        "https://api.example/v1?a=b",
        "https://api.example/v1#a",
        "https://me:it@api.example",
        "https://API.example",
        "https://api.example:443",
        "api.example/v1",
    ] {
        let mut args = keyed(|_| {});
        args["keys"][0]["url"] = json!(url);
        let no = home.creates(&args).await.unwrap_err();
        assert_eq!(
            refused(&no),
            (Class::InvalidArgument, "program_key_address"),
            "{url}"
        );
    }
    // Nor is anybody asked for one that is known to be sent nowhere: this
    // machine's own, or a private address the operator did not list.
    for url in [
        "https://localhost",
        "https://api.localhost/v1",
        "https://127.0.0.1:8443",
        "https://192.168.1.1/v1",
        "https://[::1]",
    ] {
        let mut args = keyed(|_| {});
        args["keys"][0]["url"] = json!(url);
        let no = home.creates(&args).await.unwrap_err();
        assert_eq!(
            refused(&no),
            (Class::InvalidArgument, "program_key_address_refused"),
            "{url}"
        );
    }
    assert!(home.lists().await.is_empty());
    for url in ["https://api.example", "https://api.example:8443/a/v1"] {
        let mut args = keyed(|_| {});
        args["keys"][0]["url"] = json!(url);
        home.creates(&args).await.unwrap();
        home.deletes("thinker").await.unwrap();
    }
}
