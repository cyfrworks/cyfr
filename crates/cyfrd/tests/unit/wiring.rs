// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home of every part there is, over rows in memory.

#[path = "canvases.rs"]
mod canvases;
#[path = "carried.rs"]
mod carried;
#[path = "rollback.rs"]
mod rollback;
#[path = "whom.rs"]
mod whom;
#[path = "world.rs"]
mod world;

use std::collections::BTreeSet;

use prima::task::BoxFuture;
use prima::{AcceptedIngress, Ingress, Peer, ScopeId};
use sanctum::testing::{FakeCustody, FakeWitness, NoQuota, athanor_of, people};
use tokio::io::DuplexStream;
use tokio::runtime::Handle;

use super::*;
use crate::conformance;
use crate::description::tests::{described, least};

/// Why Aquas do not answer is told at once, and however often it is so, few
/// times after.
#[test]
fn why_an_aqua_could_not_answer_is_told_as_it_comes_to_twice_as_often() {
    let mut said = Unexplained::new();
    let mut told = |why: &str, times: u64| {
        unexplained(&Unexplained::from([(why.to_owned(), times)]), &mut said).join("\n")
    };
    let line = |why: &str, times: &str| {
        format!(
            "an Aqua could not answer, for a reason that its person is not told: {why} ({times} \
             since the home opened)"
        )
    };
    assert_eq!(told("store_timeout", 1), line("store_timeout", "once"));
    assert_eq!(told("store_timeout", 1), "");
    assert_eq!(told("store_timeout", 2), line("store_timeout", "2 times"));
    assert_eq!(told("store_timeout", 3), "");
    assert_eq!(told("runner_exited", 3), line("runner_exited", "3 times"));
    assert_eq!(told("store_timeout", 5), line("store_timeout", "5 times"));
}

/// A witness that answers at once, for a home that is opened without asking one.
pub(crate) fn witness() -> Arc<dyn Witness> {
    Arc::new(FakeWitness::default())
}

/// A home of the least description there is, over rows in memory.
pub(crate) fn opened() -> (Home, Scope) {
    let clock = arca::testkit::clock();
    let opening = arca::testkit::opening_with_domains(&clock, crate::opening::DOMAINS);
    let mut description = described(&least()).ok().unwrap();
    let custody = FakeCustody::default().unkept();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let base = Foundation::new(opening.store, opening.cap);
    let root = Scope::root(Handle::current());
    (home(base, custody, witness(), prepared, &root), root)
}

#[tokio::test]
async fn a_part_nothing_calls_is_kept_by_the_home() {
    let (home, root) = opened();
    // Memory answers no operation, so nobody else would.
    root.close(Instant::now() + Duration::from_secs(10)).await;
    assert_eq!(Arc::strong_count(&home.aqua_memory), 1);
}

#[tokio::test]
async fn what_a_home_began_ends_with_its_scopes_though_nobody_drained_it() {
    let (home, root) = opened();
    home.start(None);
    // Each part is at work before it is told to stop.
    tokio::time::sleep(Duration::from_millis(50)).await;
    let began = Instant::now();
    let dropped = root.close(began + Duration::from_secs(10)).await;
    assert_eq!(dropped, Vec::<String>::new());
    assert!(began.elapsed() < Duration::from_secs(5));
}

/// Whoever is let in is answered for as long as anything they may ask for is
/// there, and what answers them ends before what it asks.
#[tokio::test(start_paused = true)]
async fn a_home_closes_from_its_listeners_inwards() {
    let (home, root) = opened();
    let order = Arc::new(std::sync::Mutex::new(Vec::new()));
    let Scopes {
        roster,
        domains,
        files,
        chat,
        connections,
        listeners,
    } = &home.scopes;
    let inwards = [
        ("listeners", listeners),
        ("connections", connections),
        ("chat", chat),
        ("files", files),
        ("domains", domains),
        ("roster", roster),
    ];
    for (name, scope) in inwards {
        let order = order.clone();
        let lives = move |token: Token| -> BoxFuture<'static, Exit> {
            let order = order.clone();
            Box::pin(async move {
                token.cancelled().await;
                sleep(Duration::from_millis(10)).await;
                order.lock().unwrap().push(name);
                Exit::Done
            })
        };
        scope.run("last", Box::new(lives));
    }
    root.close(Instant::now() + Duration::from_secs(10)).await;
    assert_eq!(*order.lock().unwrap(), inwards.map(|(name, _)| name));
}

/// One that is stuck costs the domains none of the time they have to settle,
/// and is said to be.
#[tokio::test(start_paused = true)]
async fn a_connection_that_does_not_end_is_cut_off_when_the_home_has_drained() {
    let (home, root) = opened();
    let connections = &home.scopes.connections;
    connections.effect("loopback", Box::pin(std::future::pending()));
    let began = Instant::now();
    let drained = home.drains(began + Duration::from_secs(10)).await;
    assert_eq!(drained, ["connections.loopback"]);
    assert_eq!(began.elapsed(), Duration::from_secs(10));
    // Told to be quick, it is.
    connections.effect("loopback", Box::pin(std::future::pending()));
    let began = Instant::now();
    assert!(
        home.drains(began).await.is_empty(),
        "nothing is begun there"
    );
    assert_eq!(began.elapsed(), Duration::ZERO);
    assert!(root.close(began + Duration::from_secs(10)).await.is_empty());
}

#[tokio::test(start_paused = true)]
async fn a_home_that_is_told_twice_to_stop_lets_go_of_who_is_connected() {
    let (home, _root) = opened();
    let connections = &home.scopes.connections;
    connections.effect("loopback", Box::pin(std::future::pending()));
    let began = Instant::now();
    assert_eq!(home.drains(began).await, ["connections.loopback"]);
    assert_eq!(began.elapsed(), LEFT_WITHIN);
}

/// Waits until the home rests, for longer than any part of it takes to look
/// round once it has begun.
async fn until_it_rests(home: &Home) {
    let until = Instant::now() + Duration::from_secs(60);
    while !home.rests().await {
        assert!(Instant::now() < until, "it does not rest");
        sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test(start_paused = true)]
async fn a_home_rests_while_nothing_but_its_own_upkeep_goes_on() {
    let (home, root) = opened();
    home.settle().await.unwrap();
    home.start(None);
    until_it_rests(&home).await;
    assert_eq!(home.next_wake().await, None);
    // Its upkeep goes on, and is no work.
    assert!(root.names().len() > 10);
    for _ in 0..200 {
        sleep(Duration::from_millis(500)).await;
        assert!(home.rests().await);
    }

    // Whoever is connected, whatever answers them, a call that nobody waits
    // for, and a turn.
    let held = home.connects();
    assert!(!home.rests().await);
    drop(held);
    until_it_rests(&home).await;
    // By Emissary's count alone, whoever answers it.
    let (held, theirs) = somebody();
    let answers = home.emissary.serve(theirs);
    tokio::pin!(answers);
    tokio::select! {
        biased;
        () = &mut answers => panic!("it is hung up on"),
        () = std::future::ready(()) => {}
    }
    assert!(!home.rests().await);
    drop(held);
    answers.await;
    assert!(home.rests().await);
    let second = Duration::from_secs(1);
    home.scopes
        .connections
        .effect("loopback", Box::pin(sleep(second)));
    assert!(!home.rests().await);
    sleep(2 * second).await;
    assert!(home.rests().await);
    home.scopes.domains.effect("call", Box::pin(sleep(second)));
    assert!(!home.rests().await);
    sleep(2 * second).await;
    assert!(home.rests().await);
    let turn = move |_: Token| -> BoxFuture<'static, Exit> {
        Box::pin(async move {
            sleep(second).await;
            Exit::Done
        })
    };
    home.sanctum.tasks().run("aqua.turn", Box::new(turn));
    assert!(!home.rests().await);
    sleep(2 * second).await;
    assert!(home.rests().await);
    root.close(Instant::now() + 10 * second).await;
}

/// What cannot be told is not taken for rest, and wakes the home at once.
#[tokio::test]
async fn a_home_whose_rows_say_nothing_does_not_rest() {
    let opening = arca::testkit::opening(&arca::testkit::clock());
    let mut description = described(&least()).ok().unwrap();
    let custody = FakeCustody::default().unkept();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let root = Scope::root(Handle::current());
    let base = Foundation::new(opening.store.clone(), opening.cap);
    let home = home(base, custody, witness(), prepared, &root);
    assert!(home.is_quiet() && !home.rests().await);
    assert_eq!(home.next_wake().await, Some(opening.store.now()));
}

/// Leaves `text` with nobody to hold it, as a crash or a change of mind does.
async fn abandons(store: &Store, text: &str) {
    let owner = athanor_of(people().seated[0]);
    let (blobs, bytes) = (store.blobs(Arc::new(NoQuota)), text.as_bytes().to_vec());
    let charge = blobs.charge(owner, bytes.len() as u64).await.unwrap();
    let staged = blobs.stage(ScopeId::Athanor(owner), &charge, bytes).await;
    drop(staged.unwrap());
}

#[tokio::test(start_paused = true)]
async fn bytes_that_nobody_holds_go_when_the_home_starts_and_now_and_then_after() {
    let (home, root) = opened();
    let store = home.sanctum.store().clone();
    abandons(&store, "before anyone is there").await;
    // They stay for as long as nobody collects them.
    assert_eq!(store.collect().await, Ok(1));
    abandons(&store, "left by the last opening").await;
    home.start(None);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(store.collect().await, Ok(0));

    abandons(&store, "let go of since").await;
    tokio::time::sleep(COLLECT_EVERY / 2).await;
    assert!(root.names().contains(&"files.blobs".to_owned()));
    tokio::time::sleep(COLLECT_EVERY).await;
    assert_eq!(store.collect().await, Ok(0));
    let deadline = Instant::now() + Duration::from_secs(10);
    assert_eq!(root.close(deadline).await, Vec::<String>::new());
    assert_eq!(root.names(), Vec::<String>::new());
}

#[tokio::test]
async fn a_home_answers_every_name_of_the_catalog() {
    let (home, _root) = opened();
    // The examples every surface is held to are the catalog, name for
    // name.
    let (operations, streams) = conformance::names();
    assert_eq!((operations.len(), streams.len()), (150, 13));
    let catalog = home.sanctum.gate().catalog();
    let known = catalog.operations().map(|decl| decl.name.to_string());
    assert_eq!(BTreeSet::from_iter(known), operations);
    let known = catalog.streams().map(|decl| decl.name.to_string());
    assert_eq!(BTreeSet::from_iter(known), streams);
    let (_, receiving) = mailbox();
    let Home {
        sanctum,
        compendium,
        opus,
        canvas,
        aqua,
        aqua_memory,
        ..
    } = &home;
    let roster = Roster::new(
        receiving,
        sanctum,
        compendium,
        opus,
        canvas,
        aqua,
        aqua_memory,
    );
    let (answered, opened) = roster.names();
    assert_eq!(BTreeSet::from_iter(answered), operations);
    assert_eq!(BTreeSet::from_iter(opened), streams);
}

/// What may bring a secret that nobody sealed is what a person types into a
/// program, and nothing else of the whole catalog (SECURITY.md §1.3).
#[tokio::test]
async fn what_may_bring_a_secret_as_it_is_is_what_is_typed_into_a_program() {
    let (home, _root) = opened();
    let catalog = home.sanctum.gate().catalog();
    let unsealed = catalog.operations().filter(|decl| decl.unsealed);
    let unsealed: Vec<_> = unsealed.map(|decl| decl.name.as_str()).collect();
    assert_eq!(unsealed, ["program.input"]);
}

/// A card shows its person each argument that the catalog gives a label, and
/// each part of one. What is named as a secret is no card may show, and every
/// call that carries it is refused before anybody is asked.
#[tokio::test]
async fn every_argument_with_a_label_is_one_that_a_card_shows() {
    use prima::confirm::Preview;
    use prima::json::Value;
    let object = |members: &[(&str, Value)]| {
        let owned = members
            .iter()
            .map(|(name, it)| ((*name).to_owned(), it.clone()));
        Value::Object(owned.collect())
    };
    let (home, _root) = opened();
    for decl in home.sanctum.gate().catalog().operations() {
        // What an argument holds is one detail, by all the names on its path.
        let named = decl.labels.iter().map(|(name, _)| name.replace('.', "_"));
        let named: Vec<_> = named.collect();
        let says = named.iter().map(|name| (name.as_str(), "x".into()));
        let details: Vec<_> = says.collect();
        let preview = object(&[
            ("home", "https://alice.example".into()),
            ("athanor", "alice".into()),
            ("operation", decl.name.as_str().into()),
            ("details", object(&details)),
        ]);
        assert_eq!(Preview::read(&preview).err(), None, "{}", decl.name);
    }
}

/// One for each chat platform there is, which sends a chat's tokens where the
/// platform is, or where the description says it is.
#[test]
fn a_home_has_a_bridge_to_every_chat_platform_and_each_where_it_is_told_to_be() {
    let hosts = |more: &[(&str, &str)]| {
        let mut whole = least();
        for (member, value) in more {
            whole[*member] = (*value).into();
        }
        let mut description = described(&whole).ok().unwrap();
        let prepared = Prepared::of(&mut description).ok().unwrap();
        let bridges = prepared.bridges.iter();
        let bridges = bridges.map(|it| {
            let needs = it.needs().into_iter().flat_map(|need| need.to.hosts);
            let hosts: Vec<_> = needs.map(|host| host.to_string()).collect();
            (it.platform(), hosts.join(" "))
        });
        bridges.collect::<Vec<_>>()
    };
    let expected = |telegram: &str, discord: &str, whatsapp: &str| {
        let hosts = [telegram, "slack.com slack.com", discord, whatsapp];
        let platforms = prima::chat::Platform::ALL.into_iter();
        platforms.zip(hosts.map(str::to_owned)).collect::<Vec<_>>()
    };
    assert_eq!(
        hosts(&[]),
        expected(
            "api.telegram.org",
            "discord.com gateway.discord.gg *.discord.gg",
            "graph.facebook.com"
        )
    );
    assert_eq!(
        hosts(&[
            ("telegram_api", "https://bots.example/"),
            ("discord_api", "https://discord.example/"),
            ("discord_gateway", "https://gateway.example/"),
            ("whatsapp_api", "https://graph.example/"),
        ]),
        expected(
            "bots.example",
            "discord.example gateway.example *.discord.gg",
            "graph.example"
        )
    );
}

/// Each member that says whom a home trusts beside the public authorities
/// reaches what goes by it, and one that says how closely accounts are held
/// to their directory reaches Sanctum.
#[tokio::test]
async fn whom_a_home_trusts_and_how_long_reaches_what_goes_by_it() {
    // It reads as PEM, and what is in it is no certificate.
    let nobody = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n";
    for member in ["directory_roots", "chat_socket_roots"] {
        let mut whole = least();
        whole[member] = serde_json::json!([nobody]);
        let mut description = described(&whole).ok().unwrap();
        let refused = Prepared::of(&mut description).map(drop);
        let expected = format!("the description: {member} does not read");
        assert_eq!(refused.err(), Some(Stop::Refused(expected)));
    }
    let mut whole = least();
    whole["account_poll_ms"] = 20_000.into();
    whole["account_freshness_ms"] = 60_000.into();
    let mut description = described(&whole).ok().unwrap();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    assert_eq!(prepared.freshness, Freshness::of(20_000, 60_000).unwrap());
}

#[tokio::test]
async fn what_a_description_names_and_is_not_there_opens_nothing() {
    for (member, value) in [
        ("prism", "/nowhere/prism"),
        ("seed", "/nowhere/seed"),
        ("telegram_api", "http://api.telegram.org/"),
        ("discord_api", "https://discord.com"),
        ("discord_gateway", "wss://gateway.discord.gg/"),
        ("whatsapp_api", "https://graph.facebook.com/v27.0/"),
        ("blobs", r#"{"path": "/nowhere/blobs"}"#),
        (
            "blobs",
            r#"{"s3": {"bucket": "homes", "region": "us-east-1", "access_key_id": "an-id",
                "secret_access_key": "a-key"}}"#,
        ),
    ] {
        let mut whole = least();
        whole[member] = serde_json::from_str(value).unwrap_or_else(|_| value.into());
        let mut description = described(&whole).ok().unwrap();
        let refused = Prepared::of(&mut description).map(drop);
        let Err(Stop::Refused(why)) = refused else {
            panic!("{member} is there")
        };
        assert!(
            why.starts_with(&format!("the description: {member}: ")),
            "{why}"
        );
    }
    // Its own place for them may be said outright.
    let mut whole = least();
    whole["blobs"] = serde_json::json!({ "path": "/nowhere/home/blobs" });
    let mut description = described(&whole).ok().unwrap();
    assert!(Prepared::of(&mut description).is_ok());
    let seed = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed");
    let seed = std::fs::canonicalize(seed).unwrap();
    let mut whole = least();
    whole["seed"] = seed.to_str().into();
    let mut description = described(&whole).ok().unwrap();
    assert_eq!(
        Prepared::of(&mut description)
            .ok()
            .unwrap()
            .seed
            .unwrap()
            .0
            .len(),
        compendium::SHIPPED.len()
    );
}

/// In how many athanors `home` follows its release, of its entries and of what
/// it tells of Aqua: what `Home::follow` says of those it is short in.
pub(crate) async fn follows(home: &Home) -> [Followed; 2] {
    let owed = home.compendium.seed().owes().await.unwrap();
    let entries = home.compendium.seed().brings(&owed).await.unwrap();
    [entries, home.aqua.brings(&owed).await.unwrap()]
}

/// Both ends of a connection from this machine, which nobody answers yet.
fn somebody() -> (DuplexStream, AcceptedIngress<DuplexStream>) {
    let (ours, theirs) = tokio::io::duplex(1024);
    let peer = Peer::Process { uid: 0 };
    let theirs = AcceptedIngress::seal(Ingress::Loopback, peer, theirs);
    (ours, theirs)
}

impl Home {
    /// One more connection of somebody who says nothing, for as long as this
    /// is kept.
    pub(crate) fn connects(&self) -> DuplexStream {
        let (ours, theirs) = somebody();
        let emissary = self.emissary.clone();
        let answers = async move { emissary.serve(theirs).await };
        let connections = &self.scopes.connections;
        connections.effect("loopback", Box::pin(answers));
        ours
    }

    /// Begins `work` as a call does.
    pub(crate) fn begins(&self, work: BoxFuture<'static, ()>) {
        self.scopes.domains.effect("call", work);
    }
}

/// Whoever started the home reads that a part of its release waits, however
/// many have it, and what for. Of one that everybody has, nothing is said.
#[test]
fn a_release_that_waits_for_room_is_told_of() {
    let followed = |brought, full, unstored| Followed {
        brought,
        full,
        unstored,
    };
    // A disk that was full before anybody was owed it.
    let told = is_short(("entries", followed(0, 0, 3))).unwrap();
    assert_eq!(
        told,
        "this release's entries are in 0 of 3 athanors; 0 have no room left, and the disk has \
         none for 3: the next start tries again"
    );
    let told = is_short(("Aqua", followed(4, 1, 0))).unwrap();
    assert!(
        told.starts_with("this release's Aqua are in 4 of 5 athanors; 1 have"),
        "{told}"
    );
    assert_eq!(is_short(("Aqua", followed(4, 0, 0))), None);
    assert_eq!(is_short(("Aqua", Followed::default())), None);
}
