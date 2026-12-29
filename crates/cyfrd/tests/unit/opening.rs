// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the domains are to each other, and why a home does not open.

use std::collections::BTreeSet;

use arca::TableScope;
use arca::testkit::{clock, opening_in};
use prima::teller::{Answer, IntakeKey, VERSION};
use prima::testkit::{cases, integer, own_vectors, text};
use prima::{Activation, Generation};
use sanctum::testing::FakeCustody;
use serde_json::json;

use super::*;

/// Every record a home emits, and each consumer that is to hear of it.
const HEARD: &[(&str, &[&str])] = &[
    (
        "sanctum.athanor.made",
        &["aqua.fill", "compendium.fill", "opus.usage"],
    ),
    ("sanctum.athanor.follow", &["aqua.fill", "compendium.fill"]),
    (
        "sanctum.athanor.purging",
        &[
            "aqua.memory.purge",
            "aqua.purge",
            "canvas.purge",
            "compendium.purge",
            "opus.purge",
            "sanctum.purge",
        ],
    ),
    (
        "sanctum.shared_thread.purging",
        &[
            "aqua.memory.purge",
            "aqua.purge",
            "canvas.purge",
            "opus.purge",
            "sanctum.purge",
        ],
    ),
    (
        "sanctum.standing.changed",
        &["aqua.standing", "opus.standing", "opus.trigger"],
    ),
    ("sanctum.seat.changed", &["aqua.seat", "opus.offer"]),
    ("sanctum.card.settled", &["aqua.card", "opus.card"]),
    ("compendium.entry.activated", &["sanctum.entry"]),
    (
        "compendium.entry.deactivated",
        &["opus.entry", "sanctum.entry"],
    ),
    ("compendium.entry.removed", &["opus.entry", "sanctum.entry"]),
    ("compendium.build.ended", &["aqua.work"]),
    (
        "opus.run.ended",
        &[
            "aqua.memory",
            "aqua.memory.publish",
            "aqua.work",
            "opus.feed",
            "sanctum.run",
        ],
    ),
    ("opus.session.ended", &["sanctum.run"]),
    ("opus.schedule.fired", &["aqua.wake"]),
    ("canvas.acted", &["aqua.wake"]),
    ("opus.webhook.received", &["aqua.wake"]),
    (
        "aqua.message.posted",
        &["aqua.memory", "aqua.memory.publish"],
    ),
    (
        "aqua.turn.ended",
        &["aqua.memory", "aqua.memory.publish", "sanctum.run"],
    ),
];

/// The whole of who tells whom what, both ways. A record or a consumer that
/// is new is said here too.
#[test]
fn every_record_is_heard_by_whoever_is_to_hear_it_and_by_nobody_else() {
    let mut heard = BTreeSet::new();
    for consumer in DOMAINS.iter().flat_map(|domain| domain.consumers) {
        let kinds = consumer.subscribes.iter();
        heard.extend(kinds.map(|kind| (kind.name(), consumer.name)));
    }
    let expected = HEARD.iter().flat_map(|(kind, consumers)| {
        let consumers = consumers.iter();
        consumers.map(move |consumer| (*kind, *consumer))
    });
    assert_eq!(heard, expected.collect());

    let emitted = DOMAINS.iter().flat_map(|domain| domain.emits);
    let emitted: Vec<_> = emitted.map(|kind| kind.name()).collect();
    let known: BTreeSet<_> = HEARD.iter().map(|(kind, _)| *kind).collect();
    assert_eq!(emitted.len(), known.len(), "one is emitted by two");
    assert_eq!(BTreeSet::from_iter(emitted), known);

    // And nothing is amiss with them, as Arca has it.
    assert_eq!(arca::unheard(DOMAINS), Vec::<String>::new());
}

/// A folder of a test's own, gone when this is.
pub(crate) struct Folder(pub(crate) PathBuf);

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A home whose disk is full by the time it was put back: the restore ends,
/// and it opens for whoever takes authority away or frees some room.
#[tokio::test]
async fn a_restore_is_done_on_a_full_disk_and_the_home_opens() {
    use arca::testkit::{declare_restore_in, read_by_hand};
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
        "release_unfollowed" => Unfollowed::GaveUp {
            consumer: "compendium.fill",
            athanor: sanctum::testing::athanor_of(sanctum::testing::people().seated[0]),
            why: None,
        }
        .into(),
        "release_changed" => {
            let version = prima::EntryRef::parse("t:local.canvas:0.15.6").unwrap();
            Unfollowed::Changed(version).into()
        }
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

/// The seed folder of a release at `at`: this checkout's own, as a copy, each
/// part where a release has it, with `more` written after the file at each
/// path.
pub(crate) fn releases(at: &std::path::Path, more: &[(&str, &str)]) -> PathBuf {
    let from = compendium::testkit::seed_folder();
    let mut folders = ["aqua", "entries"].map(PathBuf::from).to_vec();
    while let Some(folder) = folders.pop() {
        std::fs::create_dir_all(at.join(&folder)).unwrap();
        for item in std::fs::read_dir(from.join(&folder)).unwrap() {
            let item = item.unwrap();
            let path = folder.join(item.file_name());
            if item.file_type().unwrap().is_dir() {
                folders.push(path);
            } else {
                std::fs::copy(item.path(), at.join(path)).unwrap();
            }
        }
    }
    for (path, more) in more {
        let file = at.join(path);
        let held = std::fs::read(&file).unwrap();
        std::fs::write(file, [&held, more.as_bytes()].concat()).unwrap();
    }
    std::fs::canonicalize(at).unwrap()
}

fn a_folder(of: &str) -> Folder {
    let name = format!("cyfrd-follow-{of}-{}", std::process::id());
    Folder(std::env::temp_dir().join(name))
}

/// Opens the home in `folder` with the release in `seed`, and closes it. It
/// answers how that went, and what had begun of it.
async fn opens(folder: &Folder, seed: &std::path::Path) -> (Result<(), Stop>, Vec<String>) {
    let opening = opening_in(&folder.0, None, DOMAINS, &clock()).unwrap();
    let hello = Answer::Hello {
        v: VERSION.to_owned(),
        floor: None,
        intake: IntakeKey {
            kid: "k1".to_owned(),
            public_key: "p".repeat(87),
        },
    };
    let opened = Opened {
        store: opening.store.clone(),
        cap: opening.cap,
        standing: opening.standing,
        custody: FakeCustody::default().answers(Ok(hello)).custody(),
        patience: Patience::begins(),
    };
    let mut told = crate::description::tests::least();
    told["seed"] = seed.to_str().into();
    let mut description = crate::description::tests::described(&told).ok().unwrap();
    let prepared = Prepared::of(&mut description).unwrap_or_else(|why| panic!("{why}"));
    let root = Scope::root(tokio::runtime::Handle::current());
    let home = home(opened, description, prepared, root.clone()).await;
    let begun = root.names();
    let ended = match home {
        Ok(home) => {
            let until = Instant::now() + Duration::from_secs(20);
            // Nobody is left owed anything.
            while opening.store.is_behind().await != Ok(false) {
                assert!(Instant::now() < until, "somebody is behind");
                sleep(Duration::from_millis(20)).await;
            }
            drop(home);
            Ok(())
        }
        Err(stop) => Err(stop),
    };
    root.close(Instant::now() + Duration::from_secs(10)).await;
    opening.lease.release().await.unwrap();
    (ended, begun)
}

/// A home in `folder` with two people nobody gave anything yet.
async fn peopled(folder: &Folder) -> [prima::AthanorId; 2] {
    peopled_with(folder, DOMAINS).await
}

/// The same, whose tables are those `domains` declare.
async fn peopled_with(folder: &Folder, domains: &[arca::DomainSpec]) -> [prima::AthanorId; 2] {
    use sanctum::testing::{Parts, athanor_of, people, resident};
    let opening = opening_in(&folder.0, None, domains, &clock()).unwrap();
    let base = Foundation::new(opening.store, opening.cap);
    let sanctum = base.open(Parts::default().ports());
    let two = [0, 1].map(|nth| people().seated[nth]);
    for person in two {
        resident(&sanctum, person).await;
    }
    drop(sanctum);
    opening.lease.release().await.unwrap();
    two.map(athanor_of)
}

/// How many rows `of` has.
fn rows(folder: &Folder, of: &str) -> usize {
    let sql = format!("SELECT count(*) FROM {of}");
    let counted = arca::testkit::read_by_hand(&folder.0, &sql);
    counted[0][0].1.parse().unwrap()
}

/// Every athanor has the whole of the release before anybody is let in. The
/// next opening of the same release writes no version and no blob, and one
/// that changed what it shipped before opens nothing, and says what it is.
#[tokio::test]
async fn a_home_opens_once_every_athanor_has_its_release_and_not_with_one_that_changed() {
    let (folder, seed) = (a_folder("home"), a_folder("seed"));
    peopled(&folder).await;
    let shipped = releases(&seed.0, &[]);
    let written = |folder: &Folder| {
        ["compendium_versions", "aqua_crew_revisions", "blobs"].map(|of| rows(folder, of))
    };
    let (opened, _) = opens(&folder, &shipped).await;
    assert_eq!(opened, Ok(()));
    let first = written(&folder);
    assert_eq!(first[0], 2 * compendium::SHIPPED.len());
    // Each is told the soul and the rules.
    assert_eq!(first[1], 2 * 2);
    let (opened, _) = opens(&folder, &shipped).await;
    assert_eq!((opened, written(&folder)), (Ok(()), first));

    // What a reagent runs, with a section more that is of nobody's, and what
    // one says of itself.
    for (version, path, more) in [
        (
            "r:local.http:2.0.4",
            "entries/local/r/http/2.0.4/reagent.wasm",
            "\0\u{4}\u{3}abc",
        ),
        (
            "r:local.files:1.0.3",
            "entries/local/r/files/1.0.3/wit/files.wit",
            "// One more.\n",
        ),
    ] {
        let other = a_folder("other");
        let changed = releases(&other.0, &[(path, more)]);
        let owed = rows(&folder, "outbox");
        let (opened, begun) = opens(&folder, &changed).await;
        let stop = opened.unwrap_err();
        assert_eq!(stop.code(), 78);
        assert!(stop.to_string().contains(version), "{stop}");
        // Nothing is at work, nobody is listened for, and nothing was written.
        let at_work =
            |name: &&String| name.starts_with("listeners.") || name.starts_with("domains.");
        assert_eq!(begun.iter().find(at_work), None);
        assert_eq!((written(&folder), rows(&folder, "outbox")), (first, owed));
    }
    // As it was shipped, it opens again.
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
}

/// Either consumer that gives up on an athanor ends the opening by its name
/// and the athanor's. What was given up on then ends no later one.
#[tokio::test]
async fn a_release_that_cannot_be_brought_to_somebody_opens_nothing_until_it_can() {
    let (folder, seed) = (a_folder("stuck"), a_folder("stuck-seed"));
    let [one, other] = peopled(&folder).await;
    let shipped = releases(&seed.0, &[]);
    for (consumer, table, theirs) in [
        ("compendium.fill", "compendium_versions", one),
        ("aqua.fill", "aqua_crew", other),
    ] {
        let stuck = format!(
            "CREATE TRIGGER stuck BEFORE INSERT ON {table} WHEN NEW.athanor_id = '{theirs}' \
             BEGIN SELECT RAISE(ABORT, 'stuck'); END"
        );
        arca::testkit::by_hand(&folder.0, &stuck);
        let (opened, begun) = opens(&folder, &shipped).await;
        // Who, whose, and what it failed by.
        let said = format!(
            "{consumer} could not bring this release to {theirs}: store_conflict: Something else \
             changed this first."
        );
        assert_eq!(opened, Err(Stop::Faulted(said)));
        assert!(!begun.iter().any(|name| name.starts_with("listeners.")));
        arca::testkit::by_hand(&folder.0, "DROP TRIGGER stuck");
    }
    // The second was still owed what the first opening owed, and gave up on
    // that as well, which ended nothing.
    let parked = ["compendium_parked", "aqua_parked"];
    assert_eq!(parked.map(|of| rows(&folder, of)), [1, 2]);
    for _ in 0..2 {
        assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    }
    assert_eq!(parked.map(|of| rows(&folder, of)), [1, 2]);
    let versions = rows(&folder, "compendium_versions");
    assert_eq!(versions, 2 * compendium::SHIPPED.len());
}

/// Nobody who is full keeps the home shut. What is told of Aqua is brought to
/// them all the same, and the entries at the first opening they have room for
/// them.
#[tokio::test]
async fn a_home_opens_though_everybody_in_it_is_full() {
    let (folder, seed) = (a_folder("full"), a_folder("full-seed"));
    peopled(&folder).await;
    let shipped = releases(&seed.0, &[]);
    let caps = r#"INSERT INTO sanctum_settings (id, settings, revision)
        VALUES (1, '{"athanor_bytes":1}', 1)"#;
    arca::testkit::by_hand(&folder.0, caps);
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    let held = [
        "compendium_versions",
        "aqua_crew",
        "compendium_parked",
        "aqua_parked",
    ];
    assert_eq!(held.map(|of| rows(&folder, of)), [0, 4, 0, 0]);
    arca::testkit::by_hand(&folder.0, "DELETE FROM sanctum_settings");
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    let versions = 2 * compendium::SHIPPED.len();
    assert_eq!(held.map(|of| rows(&folder, of)), [versions, 4, 0, 0]);
}

/// A home whose crew had the files of a scroll, and whose person has no room
/// beside them, has the scroll as an entry once it is open: what its crew had
/// makes the room, and what they are told is as it was.
#[tokio::test]
async fn a_home_whose_crew_had_a_scroll_opens_with_it_as_an_entry_though_its_person_is_full() {
    use sanctum::testing::NoQuota;
    let (folder, seed) = (a_folder("older"), a_folder("older-seed"));
    let shipped = releases(&seed.0, &[]);
    // How much an athanor stores that has all of a release and nothing else.
    let beside = a_folder("older-beside");
    peopled(&beside).await;
    assert_eq!(opens(&beside, &shipped).await.0, Ok(()));
    let whole = |folder: &Folder| {
        let sql = "SELECT max(stored) FROM (SELECT sum(size) AS stored FROM blobs \
                   WHERE state = 'live' GROUP BY charged_to)";
        let read = arca::testkit::read_by_hand(&folder.0, sql);
        read[0][0].1.parse::<u64>().unwrap()
    };
    let release = whole(&beside);

    let domains = DOMAINS.iter().map(|domain| match domain.prefix {
        "aqua_" => aqua::testkit::older(),
        _ => *domain,
    });
    let domains: Vec<_> = domains.collect();
    let [mine, _] = peopled_with(&folder, &domains).await;
    let opening = opening_in(&folder.0, None, &domains, &clock()).unwrap();
    let store = &opening.store;
    let blobs = store.blobs(std::sync::Arc::new(NoQuota));
    let had = vec![b'x'; 4096];
    let charge = blobs.charge(mine, had.len() as u64).await.unwrap();
    let staged = blobs.stage(prima::ScopeId::Athanor(mine), &charge, had.clone());
    let staged = staged.await.unwrap();
    let told = store.write(arca::Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, mine));
        let ada = serde_json::json!({ "name": "ada", "text": "You count twice." });
        aqua::Crew::set(&rows, &serde_json::from_value(ada).unwrap())?;
        aqua::testkit::changes_rules(&rows, "Be kind.")?;
        aqua::testkit::keeps_file(&rows, "cyfr/skills/web/SKILL.md", (staged, charge))
    });
    told.await.unwrap();
    opening.lease.release().await.unwrap();
    drop((opening.store, opening.cap));

    // One byte short of the whole release beside what the crew had.
    let most = release + had.len() as u64 - 1;
    let caps = format!(
        r#"INSERT INTO sanctum_settings (id, settings, revision)
        VALUES (1, '{{"athanor_bytes":{most}}}', 1)"#
    );
    arca::testkit::by_hand(&folder.0, &caps);
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    let of = |sql: &str| rows(&folder, &format!("{sql} AND athanor_id = '{mine}'"));
    let versions = compendium::SHIPPED.len();
    assert_eq!(of("compendium_versions WHERE 1"), versions);
    let scroll = "compendium_activations WHERE entry = 's:local.cyfr' AND version = '1.0.0'";
    assert_eq!(of(scroll), 1);
    for (name, text) in [("ada", "You count twice."), ("rules", "Be kind.")] {
        let told = format!("aqua_crew_revisions WHERE name = '{name}' AND text = '{text}'");
        assert_eq!(of(&told), 1, "{name}");
    }
    let left = "blobs WHERE held_by LIKE 'aqua.crew:%'";
    assert_eq!((rows(&folder, left), whole(&folder)), (0, release));
}
