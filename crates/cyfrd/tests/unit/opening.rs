// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the domains are to each other, and why a home does not open.

use std::collections::BTreeSet;

use arca::TableScope;
use prima::teller::{Answer, IntakeKey, VERSION};
use prima::testkit::{cases, integer, own_vectors, text};
use prima::{Activation, Generation};
use sanctum::testing::FakeCustody;
use serde_json::json;

use super::*;

/// Every record a home emits, and each consumer that is to hear of it.
const HEARD: &[(&str, &[&str])] = &[
    ("sanctum.athanor.made", &["compendium.fill", "opus.usage"]),
    (
        "sanctum.athanor.purging",
        &[
            "aqua.memory.purge",
            "compendium.purge",
            "opus.purge",
            "sanctum.purge",
        ],
    ),
    (
        "sanctum.shared_thread.purging",
        &[
            "aqua.memory.purge",
            "compendium.purge",
            "opus.purge",
            "sanctum.purge",
        ],
    ),
    (
        "sanctum.standing.changed",
        &["opus.standing", "opus.trigger"],
    ),
    ("sanctum.seat.changed", &["opus.offer"]),
    ("sanctum.card.settled", &["opus.card", "sanctum.frame_call"]),
    ("compendium.entry.activated", &["sanctum.entry"]),
    ("compendium.entry.removed", &["opus.entry", "sanctum.entry"]),
    (
        "opus.run.ended",
        &[
            "aqua.memory",
            "aqua.memory.publish",
            "opus.feed",
            "sanctum.run",
        ],
    ),
    ("opus.session.ended", &["sanctum.run"]),
];

/// The records that Aqua alone is to hear of, which it does not yet: it posts
/// no note of its own, and waits for no build.
const DEFERRED_TO_HEAR: [&str; 3] = [
    "compendium.build.ended",
    "opus.schedule.fired",
    "opus.webhook.received",
];

/// The records that Aqua is to emit, each with a consumer here that waits for
/// it.
const DEFERRED_TO_EMIT: [(&str, &str); 5] = [
    ("aqua.turn.ended", "sanctum.run"),
    ("aqua.message.posted", "aqua.memory"),
    ("aqua.turn.ended", "aqua.memory"),
    ("aqua.message.posted", "aqua.memory.publish"),
    ("aqua.turn.ended", "aqua.memory.publish"),
];

/// The consumers that Aqua is to have, and has not yet.
const DEFERRED_CONSUMERS: [&str; 7] = [
    "aqua.fill",
    "aqua.wake",
    "aqua.work",
    "aqua.card",
    "aqua.standing",
    "aqua.seat",
    "aqua.purge",
];

/// The whole of who tells whom what, both ways. A record or a consumer that
/// is new is said here too, and one of Aqua's leaves its list as it comes.
#[test]
fn every_record_is_heard_by_whoever_is_to_hear_it_and_by_nobody_else() {
    let mut heard = BTreeSet::new();
    for consumer in DOMAINS.iter().flat_map(|domain| domain.consumers) {
        assert!(
            !DEFERRED_CONSUMERS.contains(&consumer.name),
            "{}",
            consumer.name
        );
        let kinds = consumer.subscribes.iter();
        heard.extend(kinds.map(|kind| (kind.name(), consumer.name)));
    }
    let expected = HEARD.iter().flat_map(|(kind, consumers)| {
        let consumers = consumers.iter();
        consumers.map(move |consumer| (*kind, *consumer))
    });
    let expected: BTreeSet<_> = expected.chain(DEFERRED_TO_EMIT).collect();
    assert_eq!(heard, expected);

    let emitted = DOMAINS.iter().flat_map(|domain| domain.emits);
    let emitted: Vec<_> = emitted.map(|kind| kind.name()).collect();
    let known = HEARD.iter().map(|(kind, _)| *kind).chain(DEFERRED_TO_HEAR);
    let known: BTreeSet<_> = known.collect();
    assert_eq!(emitted.len(), known.len(), "one is emitted by two");
    assert_eq!(BTreeSet::from_iter(emitted), known);

    // And nothing else is amiss with them, as Arca has it.
    let mut amiss: Vec<_> = DEFERRED_TO_HEAR
        .map(|kind| format!("{kind} has no consumer"))
        .into();
    amiss.extend(
        DEFERRED_TO_EMIT.map(|(kind, by)| format!("{by} waits for {kind}, which nobody emits")),
    );
    assert_eq!(arca::unheard(DOMAINS), amiss);
}

/// A folder of a test's own, gone when this is.
struct Folder(PathBuf);

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A home whose disk is full by the time it was put back: the restore ends,
/// and it opens for whoever takes authority away or frees some room.
#[tokio::test]
async fn a_restore_is_done_on_a_full_disk_and_the_home_opens() {
    use arca::testkit::{clock, declare_restore_in, opening_in, read_by_hand};
    let name = format!("cyfrd-full-{}", std::process::id());
    let (folder, clock) = (Folder(std::env::temp_dir().join(name)), clock());
    let first = opening_in(&folder.0, None, DOMAINS, &clock).unwrap();
    first.lease.release().await.unwrap();
    let declared = declare_restore_in(&folder.0, DOMAINS, &clock).unwrap();
    clock.leave_free(0);
    let opening = opening_in(&folder.0, None, DOMAINS, &clock).unwrap();
    assert_eq!(opening.standing, FileStanding::RestoreDeclared(declared));
    let store = opening.store.clone();
    assert_eq!(store.reserve(), arca::ReserveState::Depleted);

    let hello = Answer::Hello {
        v: VERSION.to_owned(),
        floor: None,
        intake: IntakeKey {
            kid: "k1".to_owned(),
            public_key: "p".repeat(87),
        },
    };
    let teller = FakeCustody::default().answers(Ok(hello));
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        custody: teller.custody(),
        patience: Patience::begins(),
    };
    let told = crate::description::tests::least();
    let mut description = crate::description::tests::described(&told).ok().unwrap();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let root = Scope::root(tokio::runtime::Handle::current());
    let home = home(opened, description, prepared, root.clone()).await;
    let home = home.unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(store.reserve(), arca::ReserveState::Depleted);
    // It takes on nothing more, and writes what takes away.
    let normal = store.write(arca::Lane::Normal, |_| Ok::<_, arca::StoreError>(()));
    assert_eq!(normal.await, Err(arca::StoreError::Depleted));
    let control = store.write(arca::Lane::Control, |_| Ok::<_, arca::StoreError>(()));
    assert_eq!(control.await, Ok(()));
    root.close(Instant::now() + Duration::from_secs(10)).await;
    drop(home);
    opening.lease.release().await.unwrap();
    let is = |sql: &str| read_by_hand(&folder.0, sql)[0][0].1.clone();
    assert_eq!(is("SELECT restore_marker FROM server_meta"), "NULL");
    let last = is("SELECT last_restore_id FROM server_meta");
    assert_eq!(last, declared.to_string());
    assert_eq!(
        is("SELECT count(*) FROM opus_live WHERE ended IS NULL"),
        "0"
    );
}

/// Nothing outside reaches a home before all of it is at work, and what is at
/// work of one that nobody can reach ends with it.
#[tokio::test]
async fn a_home_is_at_work_before_it_is_listened_for() {
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let mut told = crate::description::tests::least();
    let at = taken.local_addr().unwrap().to_string();
    told["listeners"]["loopback"]["bind"] = at.into();
    let mut description = crate::description::tests::described(&told).ok().unwrap();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let opening = arca::testkit::opening_with_domains(&arca::testkit::clock(), DOMAINS);
    let hello = Answer::Hello {
        v: VERSION.to_owned(),
        floor: None,
        intake: IntakeKey {
            kid: "k1".to_owned(),
            public_key: "p".repeat(87),
        },
    };
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        custody: FakeCustody::default().answers(Ok(hello)).custody(),
        patience: Patience::begins(),
    };
    let root = Scope::root(tokio::runtime::Handle::current());
    let stopped = home(opened, description, prepared, root.clone()).await;
    assert!(matches!(stopped, Err(Stop::Unavailable(_))));
    let names = root.names();
    let has = |of: &str| names.iter().any(|name| name.starts_with(of));
    assert!(
        has("files.blobs") && has("chat.gateway") && has("domains."),
        "{names:?}"
    );
    assert!(!has("listeners."), "{names:?}");
    root.close(Instant::now() + Duration::from_secs(10)).await;
    assert_eq!(root.names(), Vec::<String>::new());
}

/// Each statement and each consumer of every domain is judged against the
/// file as it opens. What Sanctum hears of work that ended goes by the names
/// that whoever does the work gives its records.
#[test]
fn a_home_opens_with_every_domain_and_hears_of_ends_by_their_owners_names() {
    drop(arca::testkit::opening_with_domains(
        &arca::testkit::clock(),
        DOMAINS,
    ));
    let mut consumers = DOMAINS.iter().flat_map(|domain| domain.consumers);
    let hears = consumers.find(|it| it.name == "sanctum.run").unwrap();
    let ends = [opus::RUN_ENDS, opus::SESSION_ENDS, sanctum::TURN_ENDED];
    assert_eq!(hears.subscribes, ends);
}

#[test]
fn how_far_a_bot_was_read_and_a_chat_was_told_is_the_homes_own_to_keep() {
    let tables = DOMAINS.iter().flat_map(|domain| domain.tables);
    let held: Vec<_> = tables
        .filter(|table| table.name.starts_with("emissary_"))
        .map(|table| (table.name, table.scope))
        .collect();
    let expected = ["emissary_bot_cursors", "emissary_bridge_cursors"];
    assert_eq!(held, expected.map(|name| (name, TableScope::Home)));
}

#[test]
fn a_domain_comes_after_those_it_refers_to() {
    let mut before = BTreeSet::new();
    for domain in DOMAINS {
        for needed in domain.after {
            assert!(
                before.contains(needed),
                "{} is before {needed}",
                domain.prefix
            );
        }
        assert!(
            before.insert(domain.prefix),
            "{} is there twice",
            domain.prefix
        );
    }
}

/// The teller answers who asks it for its floor, the file takes a while to
/// open, and then the teller says nothing: that while is not given back.
#[tokio::test(start_paused = true)]
async fn an_opening_waits_so_long_for_its_teller_whatever_it_does_in_between() {
    let (home, first) = (HomeId::mint([1; 10]), Generation::FIRST);
    let hello = Answer::Hello {
        v: VERSION.to_owned(),
        floor: None,
        intake: IntakeKey {
            kid: "k1".to_owned(),
            public_key: "p".repeat(87),
        },
    };
    let opening = Opening {
        activation: Activation::mint(1, [1; 10]),
        generation: first,
    };
    // Within its time, and past all of it.
    for (opens_for, waited) in [(6, TELLER_WITHIN), (12, Duration::from_secs(12))] {
        let teller = FakeCustody::default().answers(Ok(hello.clone()));
        let (teller, _let_go) = teller.stalls(None);
        let (custody, began) = (teller.custody(), Instant::now());
        let patience = Patience::begins();
        assert!(patience.greets(&custody, home, None).await.is_ok());
        sleep(Duration::from_secs(opens_for)).await;
        let stop = patience.greets(&custody, home, Some(opening)).await;
        assert_eq!(stop.map(drop), Err(Stop::Unavailable(SILENT.to_owned())));
        assert_eq!(began.elapsed(), waited);
        assert_eq!(teller.asked().len(), 2);
    }
}

/// Every way a home ends by itself, by the name `host_control.json` gives it.
/// One that ends cleanly is in `tests/cyfrd/ends.rs` with the others.
fn stop(end: &str) -> Option<Stop> {
    let generation = |number| prima::Generation::new(number).unwrap();
    let migration = || ("sanctum".to_owned(), "0009_later".to_owned());
    let refusal = |class| Refusal::new(class, prima::Reason::new("why"), "No.");
    let because = String::new;
    Some(match end {
        "lease_lost" | "stalled" | "panicked" => Stop::Faulted(because()),
        "corrupt" => OpenError::Failed(arca::StoreError::Corrupt {
            statement: "leases",
        })
        .into(),
        "held" => OpenError::Held.into(),
        "teller_absent" => teller(refusal(Class::Unavailable)),
        "teller_silent" => teller(refusal(Class::Timeout)),
        "listener_taken" => Stop::Unavailable(because()),
        "claim_lost" => Stop::ClaimLost(because()),
        "usage" | "description_refused" => Stop::Refused(because()),
        "restore_barred" => unbarred(Some(OsStr::new("1"))).unwrap_err(),
        "restore_uncommitted" => RestoreError::Full { needs_bytes: 1 }.into(),
        "teller_refused" => teller(refusal(Class::NotOwner)),
        "another_home" => OpenError::AnotherHome.into(),
        "exposed" => OpenError::Exposed.into(),
        "denied" => OpenError::Denied.into(),
        "rolled_back" => OpenError::RolledBack {
            row: None,
            floor: generation(2),
        }
        .into(),
        "unknown_migration" => {
            let (domain, name) = migration();
            OpenError::UnknownMigration { domain, name }.into()
        }
        "changed_migration" => {
            let (domain, name) = migration();
            OpenError::ChangedMigration { domain, name }.into()
        }
        "full" => OpenError::Full { needs_bytes: 1 }.into(),
        "unfit_release" => OpenError::Refused {
            statement: "one",
            why: because(),
        }
        .into(),
        _ => return None,
    })
}

#[test]
fn whoever_starts_it_is_told_whether_to_again() {
    let vectors = own_vectors("host_control");
    let mut clean = Vec::new();
    let mut codes = BTreeSet::new();
    for end in vectors.cases("ends") {
        let (why, code) = (text(&end["why"]), integer(&end["code"]));
        codes.insert(code);
        match stop(why) {
            Some(stop) => assert_eq!(u64::from(stop.code()), code, "{why}"),
            None => clean.push((why, code)),
        }
    }
    let ends = ["drained", "supervisor_gone", "stopped_before_open"];
    assert_eq!(clean, ends.map(|end| (end, 0)));
    // Each code there is has an end, and says what is done after it.
    let exits = vectors.cases("exits").iter();
    let exits: Vec<_> = exits
        .map(|exit| (integer(&exit["code"]), text(&exit["then"])))
        .collect();
    let told = [
        (0, "wait"),
        (70, "back_off"),
        (75, "retry"),
        (76, "report"),
        (78, "report"),
    ];
    assert_eq!(exits, told);
    assert_eq!(codes, exits.iter().map(|(code, _)| *code).collect());
    // Whatever else ends one is a fault to who started it.
    let unlisted = vectors.section("exits_unlisted");
    assert_eq!(*unlisted, json!({ "code": told[1].1, "signal": told[1].1 }));
}

#[test]
fn a_bar_that_says_anything_keeps_the_home_shut() {
    let vectors = own_vectors("host_control");
    let bar = vectors.section("restore_bar");
    // It is the one `cyfr restore` sets, and the exit the one it is told of.
    let carried = prima::testkit::vectors("restore_barrier");
    assert_eq!(text(carried.section("name")), RESTORE_BAR);
    assert_eq!(bar["name"], json!(RESTORE_BAR));
    assert_eq!(bar["code"], *carried.section("barred_exit"));
    for case in cases(&bar["cases"]) {
        let value = case["value"].as_str().map(OsStr::new);
        let barred = unbarred(value).err();
        assert_eq!(barred.is_some(), case["barred"] == true, "{}", case["why"]);
        if let Some(stop) = barred {
            assert_eq!(json!(stop.code()), bar["code"]);
            assert!(stop.to_string().contains("`cyfr restore` again"), "{stop}");
        }
    }
    // What is no text says something all the same.
    use std::os::unix::ffi::OsStrExt as _;
    assert!(unbarred(Some(OsStr::from_bytes(b"\xff"))).is_err());
}
