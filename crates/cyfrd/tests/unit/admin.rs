// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home's own socket tells, and how a home's operator is told of it.

use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::PathBuf;

use arca::{Became, SeenTo};
use prima::task::Tasks as _;
use sanctum::testing::{Account, AllowGate, Directory, Parts, alice, bob};
use sanctum::{Sanctum, SignInAnswer};
use tokio::runtime::Handle;

use super::*;
use crate::description::tests::{described, least};
use crate::scope::Policy;

/// A folder of a test's own, gone when this is.
struct Place(PathBuf);

impl Place {
    fn new(name: &str) -> Self {
        let name = format!("cyfrd-admin-{name}-{}", std::process::id());
        let place = std::env::temp_dir().join(name);
        std::fs::create_dir(&place).unwrap();
        Self(place)
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn asked(at: &Path, what: &[u8]) -> String {
    let mut stream = UnixStream::connect(at).await.unwrap();
    stream.write_all(what).await.unwrap();
    let mut told = String::new();
    // One who asks for more than it reads is hung up on.
    let _ = stream.read_to_string(&mut told).await;
    told
}

#[tokio::test]
async fn a_home_tells_its_own_user_where_it_is_at_and_what_goes_on() {
    let place = Place::new("tells");
    let at = place.0.join("admin.sock");
    let opening = arca::testkit::opening(&arca::testkit::clock());
    let root = Scope::root(Handle::current());
    let domains = root.child("domains", Policy::Never);
    for _ in 0..3 {
        domains.effect("call", Box::pin(std::future::pending()));
    }
    let view = Arc::new(View::new(opening.store.clone(), root.clone()));
    let ways = sanctum::Opened {
        app: prima::identity::grammar::Home::parse("https://cyfr.run"),
        ..sanctum::Opened::default()
    };
    let sanctum = AllowGate::default().sanctum(Parts {
        ways,
        ..Parts::default()
    });
    let socket = Socket::bind(&at).ok().unwrap();
    let mode = std::fs::metadata(&at).unwrap();
    assert_eq!(mode.permissions().mode() & 0o777, 0o600);
    assert_eq!(mode.uid(), geteuid().as_raw());
    let tells = view.clone();
    root.effect(
        "admin",
        Box::pin(async { match socket.serve(tells).await {} }),
    );

    let activation = opening.store.activation().to_string();
    let as_said = |state: &str| {
        let state = json!({ "state": state, "activation": activation, "generation": 1 });
        state.to_string()
    };
    let no_link = json!({ "link": null }).to_string();
    assert_eq!(asked(&at, b"roster\n").await, as_said("opening"));
    assert_eq!(asked(&at, b"link-text\n").await, no_link);
    let (notes, notices) = watch::channel(None);
    let (gives_up, given_up) = watch::channel(GivenUp::default());
    view.opens(sanctum.link(), notices, given_up);
    // The link lets whoever has it reach the home: it is told by itself, for
    // as long as there is one, and in nothing else.
    assert_eq!(asked(&at, b"link-text\n").await, no_link);
    let refused = json!({ "refused": "the home has no link that could lead there" });
    assert_eq!(
        asked(&at, b"link-moves tcGFwWp\n").await,
        refused.to_string()
    );
    let port = std::num::NonZeroU16::new(4000).unwrap();
    let channel = sanctum.link();
    let channel = channel.channel_open(port, "tcpGFwW").await.unwrap();
    let link = format!(
        "cyfr://link/1/4000/tcpGFwW/{}",
        sanctum::testing::home_key()
    );
    let link = json!({ "link": link }).to_string();
    assert_eq!(asked(&at, b"link-text\n").await, link);
    for what in [&b"roster\n"[..], b"dump\n"] {
        assert!(!asked(&at, what).await.contains("cyfr://"));
    }
    // Whom a computer could be of is said where nobody is named, and how many
    // were told where the link is about to lead.
    let here = json!({ "here": [] }).to_string();
    assert_eq!(asked(&at, b"expect \n").await, here);
    assert_eq!(asked(&at, b"expect alice\n").await, here);
    let moved = json!({ "told": 0, "later": 0, "by_hand": 0 }).to_string();
    assert_eq!(asked(&at, b"link-moves tcGFwWp\n").await, moved);
    drop(channel);
    assert_eq!(asked(&at, b"link-text\n").await, no_link);
    // One that says nothing keeps the next waiting for so long, and no longer.
    let silent = UnixStream::connect(&at).await.unwrap();
    assert_eq!(asked(&at, b"roster\n").await, as_said("open"));
    drop(silent);
    view.comes_to(State::Closing);
    assert_eq!(asked(&at, b"roster\n").await, as_said("closing"));

    let told: Value = serde_json::from_str(&asked(&at, b"dump\n").await).unwrap();
    let expected = json!({ "domains.call": 3, "admin": 1 });
    assert_eq!(told["scopes"], expected);
    assert_eq!(
        (&told["state"], &told["depleted"]),
        (&json!("closing"), &json!(false))
    );
    assert_eq!(told["at"], "2026-09-13T13:14:09.602Z");
    // What whoever looks after the home is to know of it, for as long as it is
    // so.
    assert_eq!(told["unwitnessed_since"], Value::Null);
    assert_eq!(told.get("replication"), Some(&Value::Null));
    let since = opening.store.now();
    notes.send_replace(Some(Notice::Unwitnessed {
        since,
        refused: false,
    }));
    let told: Value = serde_json::from_str(&asked(&at, b"dump\n").await).unwrap();
    assert_eq!(told["unwitnessed_since"], "2026-09-13T13:14:09.602Z");
    // What was given up on is listed so far, and all of it counted.
    assert_eq!(
        (&told["given_up"], &told["seen_to"]),
        (&json!([]), &json!([]))
    );
    let parked = |seq| Parked {
        consumer: "a.card".to_owned(),
        seq: Seq(seq),
        scope: None,
        kind: "a.settled".to_owned(),
        at: since,
        reason: Some("store_corrupt".to_owned()),
        undone: "It was not told.",
        erases: seq == 2,
    };
    gives_up.send_replace(GivenUp {
        parked: (1..=21).map(parked).collect(),
        seen_to: vec![SeenTo {
            consumer: "a.card".to_owned(),
            seq: Seq(9),
            scope: None,
            kind: "a.settled".to_owned(),
            what: Became::Dismissed,
            at: since,
        }],
    });
    let told: Value = serde_json::from_str(&asked(&at, b"dump\n").await).unwrap();
    let [of] = &told["given_up"].as_array().unwrap()[..] else {
        panic!("{told}")
    };
    assert_eq!(
        (&of["consumer"], &of["records"]),
        (&json!("a.card"), &json!(21))
    );
    assert_eq!(of["since"], "2026-09-13T13:14:09.602Z");
    assert_eq!(of["undone"], "It was not told.");
    assert_eq!(of["first"].as_array().unwrap().len(), LISTED);
    let first = json!({ "record": 1, "kind": "a.settled", "scope": null,
        "at": "2026-09-13T13:14:09.602Z", "reason": "store_corrupt",
        "dismissible": true });
    assert_eq!(of["first"][0], first);
    assert_eq!(of["first"][1]["dismissible"], false);
    let done = json!([{ "record": 9, "consumer": "a.card", "kind": "a.settled", "scope": null,
        "what": "dismissed", "at": "2026-09-13T13:14:09.602Z" }]);
    assert_eq!(told["seen_to"], done);
    // Of a record that nobody gave up on there is nothing to do.
    let none = json!({ "refused": "nobody has given up on that record" }).to_string();
    for what in [&b"retry 1\n"[..], b"dismiss 18446744073709551615\n"] {
        assert_eq!(asked(&at, what).await, none);
    }
    // Nothing else is anything it is asked, and it goes on.
    for unknown in [
        &b"\n"[..],
        b"erase\n",
        b"erase 1\n",
        b"retry\n",
        b"retry all\n",
        b"retry 01\n",
        b"dismiss 1 2\n",
        b"roster of others\n",
        &[0xff; 64],
    ] {
        assert_eq!(asked(&at, unknown).await, "");
    }
    assert_eq!(asked(&at, b"roster\n").await, as_said("closing"));
}

/// The home's devices have a while to say that they have the new link, and whoever
/// asked is answered after it.
#[tokio::test]
async fn whoever_moves_the_link_waits_for_a_device_that_says_nothing() {
    const ORIGIN: &str = "https://home.example";
    let place = Place::new("waits");
    let at = place.0.join("admin.sock");
    let opening = arca::testkit::opening(&arca::testkit::clock());
    let root = Scope::root(Handle::current());
    let view = Arc::new(View::new(opening.store.clone(), root.clone()));
    let sanctum = AllowGate::default().sanctum(Parts {
        directory: Arc::new(Directory::holding(&[&alice()])),
        ways: sanctum::Opened {
            app: prima::identity::grammar::Home::parse("https://cyfr.run"),
            ..sanctum::Opened::default()
        },
        ..Parts::default()
    });
    let people = sanctum.people();
    let token = sanctum.mint_setup_token().await.unwrap();
    let asked_of_her = people.challenge(ORIGIN).await.unwrap();
    let answer = SignInAnswer {
        signed: alice().passkey_signs(&asked_of_her.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::HomeSocket,
    };
    let session = people.setup(answer, &token).await.unwrap().token;
    let caller = people.session(&session, ORIGIN, Ingress::HomeSocket).await;
    let her = caller.unwrap().person();
    let device = alice().at_device(1);
    sanctum::testing::has_device(&sanctum, her, &device, "admitted").await;
    let port = std::num::NonZeroU16::new(4000).unwrap();
    let link = sanctum.link();
    let _channel = link.channel_open(port, "tcold").await.unwrap();
    let (_notes, notices) = watch::channel(None);
    let (_gives_up, given_up) = watch::channel(GivenUp::default());
    view.opens(sanctum.link(), notices, given_up);
    let socket = Socket::bind(&at).ok().unwrap();
    root.effect(
        "admin",
        Box::pin(async move { match socket.serve(view).await {} }),
    );

    let ways = sanctum.ways();
    let mut changed = ways.changed();
    changed.borrow_and_update();
    let nothing_else = async {
        changed.changed().await.unwrap();
        // From here on the time passes as soon as nothing is left to be done.
        tokio::time::pause();
    };
    let (told, ()) = tokio::join!(asked(&at, b"link-moves tcnew\n"), nothing_else);
    let moved = json!({ "told": 0, "later": 0, "by_hand": 1 }).to_string();
    assert_eq!(told, moved);
}

/// A line for each consumer, once: with how many, since when, why, what that
/// leaves undone and how the records are read. One that was tried again and given
/// up on again is news.
#[test]
fn what_a_consumer_gave_up_on_is_said_once() {
    let parked = |consumer: &str, seq, at, reason: Option<&str>| Parked {
        consumer: consumer.to_owned(),
        seq: Seq(seq),
        scope: None,
        kind: "a.kind".to_owned(),
        at: arca::WallTime(at),
        reason: reason.map(str::to_owned),
        undone: "It was not told.",
        erases: false,
    };
    let of = |parked: Vec<Parked>| GivenUp {
        parked,
        seen_to: Vec::new(),
    };
    let why = Some("store_corrupt");
    let (one, two) = (parked("a.card", 1, 0, why), parked("a.card", 2, 9, why));
    let none = GivenUp::default();
    let all = of(vec![one.clone(), two.clone(), parked("b.run", 1, 0, None)]);
    let lists = "`reads it` lists what was given up on, to be tried again or let go of";
    let both = [
        format!(
            "a.card gave up on 2 records at 1970-01-01T00:00:00.000Z, for store_corrupt. It was \
             not told. {lists}"
        ),
        format!(
            "b.run gave up on a record at 1970-01-01T00:00:00.000Z, for a reason nobody wrote \
             down. It was not told. {lists}"
        ),
    ];
    let reads = Some("reads it");
    assert_eq!(all.since(&none, reads), both);
    assert_eq!(all.since(&all, reads), Vec::<String>::new());
    assert_eq!(none.since(&all, reads), Vec::<String>::new());
    let again = of(vec![parked("a.card", 1, 50, why), two]);
    // Where nobody can read them, no command is named.
    let said = "a.card gave up on a record at 1970-01-01T00:00:00.050Z, for store_corrupt. It was \
                not told.";
    assert_eq!(again.since(&all, None), [said]);
    // Nobody is told to let go of what something is being erased by.
    let erasing = Parked {
        erases: true,
        ..one
    };
    let said = of(vec![erasing]).since(&none, reads);
    assert!(said[0].ends_with("lists what was given up on, to be tried again"));
}

/// The command is one that can be typed as it is: in CYFR's folder, of the home
/// that a release's container serves.
#[test]
fn the_command_that_is_told_is_whole() {
    let mut description = described(&least()).ok().unwrap();
    assert_eq!(dumps(&description), None);
    for (path, whole) in [
        (
            "/srv/cyfr/home/home.json",
            "docker compose exec cyfrd cyfrd admin dump --description /srv/cyfr/home/home.json",
        ),
        (
            "/a/home.json",
            "cyfrd admin dump --description /a/home.json",
        ),
    ] {
        description.path = Some(path.to_owned());
        assert_eq!(dumps(&description).as_deref(), Some(whole));
    }
    let image = include_str!("../../../../Dockerfile");
    assert!(image.contains(&format!(r#""--description", "{IN_THE_IMAGE}""#)));
}

/// What `setup-link` has of a home that nobody serves.
#[tokio::test]
async fn a_home_is_given_a_token_before_it_is_set_up_and_after() {
    let (place, clock) = (Place::new("sets-up"), arca::testkit::clock());
    let folder = place.0.join("home");
    let domains = &[sanctum::DOMAIN][..];
    let aside = || arca::testkit::opening_aside(&folder, domains, &clock).unwrap();
    let serves = || {
        let opening = arca::testkit::opening_in(&folder, None, domains, &clock).unwrap();
        let parts = Parts {
            directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
            ..Parts::default()
        };
        let base = Foundation::new(opening.store, opening.cap);
        (base.open(parts.ports()), opening.lease)
    };
    const ORIGIN: &str = "https://home.example";
    let sets_up = async |sanctum: &Sanctum, account: Account, token: &Secret<String>| {
        let asked = sanctum.people().challenge(ORIGIN).await.unwrap();
        let answer = SignInAnswer {
            signed: account.passkey_signs(&asked.request),
            origin: ORIGIN.to_owned(),
            ingress: Ingress::HomeSocket,
        };
        sanctum.people().setup(answer, token).await.map(drop)
    };
    // Of a home that was never opened, and again: the last is the one.
    let (first, last) = (setup_token(aside()).await, setup_token(aside()).await);
    let (sanctum, lease) = serves();
    let closed = sets_up(&sanctum, alice(), &first.unwrap()).await;
    assert_eq!(closed.unwrap_err().reason.as_str(), "setup_closed");
    assert_eq!(sets_up(&sanctum, alice(), &last.unwrap()).await, Ok(()));
    drop(sanctum);
    lease.release().await.unwrap();
    // She is its only administrator, and cannot sign in any more: whoever its
    // operator gives another link to is one too.
    let again = setup_token(aside()).await.unwrap();
    let (sanctum, lease) = serves();
    assert_eq!(sets_up(&sanctum, bob(), &again).await, Ok(()));
    let spent = sets_up(&sanctum, bob(), &again).await.unwrap_err();
    assert_eq!(spent.reason.as_str(), "setup_closed");
    drop(sanctum);
    lease.release().await.unwrap();

    // One that a declared restore would take away is not made.
    let folder = place.0.join("restored");
    let aside = || arca::testkit::opening_aside(&folder, domains, &clock);
    aside().unwrap().lease.release().await.unwrap();
    arca::testkit::declare_restore_in(&folder, domains, &clock).unwrap();
    let Stop::Refused(why) = aside().map(drop).unwrap_err().into() else {
        panic!("the restore would take it away")
    };
    assert!(
        why.starts_with("a restore of this home is declared"),
        "{why}"
    );
}

#[test]
fn a_browser_finds_a_home_by_the_name_of_whoever_is_before_it() {
    let of = |listeners: Value, proxied: bool| {
        let mut whole = least();
        whole["listeners"] = listeners;
        if proxied {
            whole["trusted_proxies"] = json!(["127.0.0.1"]);
        }
        front(&described(&whole).unwrap_or_else(|why| panic!("{why}")))
    };
    let loopback = json!({ "bind": "127.0.0.1:4000", "hosts": ["localhost", "127.0.0.1"] });
    let home = json!({ "fd": 4, "hosts": ["home-01.example"] });
    let proxy = json!({ "bind": "127.0.0.1:4001", "hosts": ["home.example"] });
    let tunnel = json!({
        "socket": "/run/cyfr-link/a.sock", "secret": "0a".repeat(32),
    });
    let found = |text: &str| Some(text.to_owned());
    let local = json!({ "loopback": loopback });
    assert_eq!(of(local, false), found("http://localhost:4000"));
    let plain = json!({ "loopback": { "bind": "127.0.0.1:80", "hosts": ["localhost"] } });
    assert_eq!(of(plain, false), found("http://localhost"));
    let hosted = json!({ "loopback": loopback, "home": home });
    assert_eq!(of(hosted, false), found("https://home-01.example"));
    let proxied = json!({ "loopback": loopback, "proxy": proxy });
    assert_eq!(of(proxied, true), found("https://home.example"));
    assert_eq!(of(json!({ "tunnel": tunnel }), false), None);
}
