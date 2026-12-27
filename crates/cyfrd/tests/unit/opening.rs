// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the domains are to each other, and why a home does not open.

use std::collections::BTreeSet;

use arca::TableScope;
use prima::teller::{Answer, IntakeKey, VERSION};
use prima::testkit::{cases, integer, own_vectors, text};
use sanctum::testing::FakeCustody;
use serde_json::json;

use super::*;

/// All but these, each named until the domain that hears it does.
#[test]
fn every_record_has_a_consumer_and_every_consumer_a_record() {
    let apart = [
        "compendium.build.ended has no consumer",
        "opus.schedule.fired has no consumer",
        "opus.webhook.received has no consumer",
        "sanctum.run waits for aqua.turn.ended, which nobody emits",
        "aqua.memory waits for aqua.message.posted, which nobody emits",
        "aqua.memory waits for aqua.turn.ended, which nobody emits",
        "aqua.memory.publish waits for aqua.message.posted, which nobody emits",
        "aqua.memory.publish waits for aqua.turn.ended, which nobody emits",
    ];
    assert_eq!(arca::unheard(DOMAINS), apart);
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
            row: generation(1),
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
