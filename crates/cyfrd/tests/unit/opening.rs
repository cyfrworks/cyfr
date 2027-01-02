// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the domains are to each other, and why a home does not open.

use std::collections::BTreeSet;

use arca::LeaseKeeper;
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
        &[
            "aqua.next",
            "aqua.standing",
            "opus.standing",
            "opus.trigger",
        ],
    ),
    ("sanctum.seat.changed", &["aqua.seat", "opus.offer"]),
    ("sanctum.person.resumed", &["aqua.next"]),
    ("sanctum.authority.reduced", &["sanctum.witness"]),
    ("sanctum.card.settled", &["aqua.card", "opus.card"]),
    ("compendium.entry.activated", &["sanctum.entry"]),
    ("compendium.entry.deactivated", &["opus.entry"]),
    ("compendium.entry.removed", &["opus.entry"]),
    ("compendium.build.ended", &["aqua.work"]),
    (
        "opus.run.ended",
        &[
            "aqua.memory",
            "aqua.memory.publish",
            "aqua.work",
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
        &[
            "aqua.memory",
            "aqua.memory.publish",
            "aqua.next",
            "sanctum.run",
        ],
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

/// Each domain's paper says what each of its tables holds, and no paper has a
/// table that is not there.
#[test]
fn a_paper_names_every_table_of_its_domain_and_no_other() {
    macro_rules! paper {
        ($name:literal) => {
            include_str!(concat!("../../../../architecture/modules/", $name, ".md"))
        };
    }
    let papers = [
        ("sanctum_", paper!("sanctum")),
        ("compendium_", paper!("compendium")),
        ("opus_", paper!("opus")),
        ("canvas_", paper!("canvas")),
        ("aqua_", paper!("aqua")),
        ("aqua_memory_", paper!("aqua")),
        ("emissary_", paper!("emissary")),
    ];
    assert_eq!(papers.len(), DOMAINS.len());
    for domain in DOMAINS {
        let of = domain.prefix;
        let (_, paper) = papers.iter().find(|(prefix, _)| *prefix == of).unwrap();
        // The first cell of a row names them, each as code. A file's or a type's
        // name has more in it than a table's.
        let rows = paper.lines().filter_map(|line| line.strip_prefix("| "));
        let cells = rows.filter_map(|row| row.split(" |").next());
        let names = cells.flat_map(|cell| cell.split('`').skip(1).step_by(2));
        let ours = |name: &&str| {
            let whose = papers.iter().map(|(prefix, _)| *prefix);
            let whose = whose.filter(|prefix| name.starts_with(prefix));
            whose.max_by_key(|prefix| prefix.len()) == Some(of)
        };
        let is_plain = |name: &&str| name.bytes().all(|b| b.is_ascii_lowercase() || b == b'_');
        let names = names.filter(is_plain);
        let named: BTreeSet<&str> = names.filter(ours).collect();
        let tables = domain.tables.iter().map(|table| table.name);
        let indexes = domain.search.iter().map(|index| index.name);
        assert_eq!(named, tables.chain(indexes).collect(), "{of}");
    }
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
    // Greeted as the home opens, and told again of what the restore took away.
    let teller = FakeCustody::default()
        .answers(Ok(hello.clone()))
        .answers(Ok(hello));
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        witness: Keeper::of_teller(teller.custody(), prima::HomeId::mint([0; 10])),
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
    let teller = FakeCustody::default().answers(Ok(hello));
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        witness: Keeper::of_teller(teller.custody(), prima::HomeId::mint([0; 10])),
        custody: teller.custody(),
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
fn how_far_a_bot_was_read_and_what_a_chat_was_told_is_the_homes_own_to_keep() {
    let tables = DOMAINS.iter().flat_map(|domain| domain.tables);
    let held: Vec<_> = tables
        .filter(|table| table.name.starts_with("emissary_"))
        .map(|table| (table.name, table.scope))
        .collect();
    let expected = [
        "emissary_bot_cursors",
        "emissary_bridge_cursors",
        "emissary_bridge_owed",
        "emissary_bridge_sent",
        "emissary_idle_stops",
    ];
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
        authority_rev: 0,
    };
    // Within its time, and past all of it.
    for (opens_for, waited) in [(6, ANSWERED_WITHIN), (12, Duration::from_secs(12))] {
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

/// Whoever reads why a home ended learns which it was and for how long: the
/// one is mended by a machine that does less, the other by its disk.
#[test]
fn a_home_that_lost_its_lease_says_how() {
    let held = Duration::from_millis(16_900);
    let unrenewed = |why| LeaseLost::Unrenewed { held, why };
    for (lost, says) in [
        (LeaseLost::Taken, "another opening's"),
        (
            LeaseLost::StoodStill { held },
            "did nothing for 16 s, and a home is given up after 14: it was paused",
        ),
        (
            unrenewed(None),
            "not written for 16 s, and a home is given up after 14: the disk, or a change before this one, came to no end",
        ),
        (
            unrenewed(Some(StoreError::Unavailable)),
            "after 14: the store could not be written",
        ),
        (LeaseLost::GaveUp, "panicked, and once more"),
        (
            LeaseLost::Unreleased {
                why: StoreError::Unavailable,
            },
            "was closed, and its file could not be told so: the store could not be written",
        ),
    ] {
        let stop = Stop::from(lost);
        assert_eq!(stop.code(), 70);
        assert!(stop.to_string().contains(says), "{stop}");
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
        "lease_lost" => LeaseLost::Taken.into(),
        "stalled" | "panicked" => Stop::Faulted(because()),
        "corrupt" => OpenError::Failed(arca::StoreError::Corrupt {
            statement: "leases",
        })
        .into(),
        "held" => OpenError::Held.into(),
        "late" => OpenError::Late.into(),
        "teller_absent" => teller(refusal(Class::Unavailable)),
        "teller_silent" => teller(refusal(Class::Timeout)),
        "listener_taken" => Stop::Unavailable(because()),
        "claim_lost" => OpenError::Elsewhere.into(),
        "claim_unknown" => OpenError::Unreached.into(),
        "claim_too_large" => OpenError::ClaimTooLarge.into(),
        "unshipped" => arca::LeaseLost::Unshipped.into(),
        "unclaimed" => OpenError::Unclaimed.into(),
        "behind" => OpenError::Behind.into(),
        "unrestorable" => OpenError::Unrestorable.into(),
        "usage" | "description_refused" => Stop::Refused(because()),
        "restore_barred" => unbarred(Some(OsStr::new("1"))).unwrap_err(),
        "restore_uncommitted" => RestoreError::Full { needs_bytes: 1 }.into(),
        "teller_refused" => teller(refusal(Class::NotOwner)),
        "another_home" => OpenError::AnotherHome.into(),
        "exposed" => OpenError::Exposed.into(),
        "denied" => OpenError::Denied.into(),
        "rolled_back" => OpenError::RolledBack {
            row: None,
            floor: Mark::of(generation(2)),
        }
        .into(),
        "witness_silent" => unwitnessed(refusal(Class::Unavailable)),
        "witness_refused" => unwitnessed(refusal(Class::NotOwner)),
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

/// A file that is older than what is known of the home says so in the words that a hosting node goes
/// by, whichever of the two it lacks: an opening, or that somebody's rights were taken away.
#[test]
fn an_old_file_is_told_of_in_the_words_that_are_pinned() {
    let vectors = own_vectors("host_control");
    let ends = vectors.cases("ends");
    let says = |why: &str| {
        let end = ends.iter().find(|end| end["why"] == why).unwrap();
        text(&end["says"]).to_owned()
    };
    let mark = |generation, authority_rev| Mark {
        authority_rev,
        ..Mark::of(prima::Generation::new(generation).unwrap())
    };
    for (row, floor) in [
        (None, mark(2, 0)),
        (Some(mark(1, 0)), mark(2, 0)),
        (Some(mark(2, 0)), mark(2, 1)),
    ] {
        let stop: Stop = OpenError::RolledBack { row, floor }.into();
        assert_eq!(stop.code(), 78);
        assert!(stop.to_string().ends_with(&says("rolled_back")), "{stop}");
    }
    let stop: Stop = OpenError::Behind.into();
    assert!(stop.to_string().contains(&says("behind")), "{stop}");
}

/// A home that is not whole is told of in the words by which `cyfr restore`
/// goes over it or leaves it.
#[test]
fn a_restore_is_told_what_a_home_is_in_the_words_that_are_pinned() {
    let vectors = prima::testkit::vectors("restore_barrier");
    let migration = || ("sanctum".to_owned(), "0042".to_owned());
    for case in vectors.cases("homes") {
        let stop: Stop = match text(&case["error"]) {
            "corrupt" => OpenError::Failed(arca::StoreError::Corrupt {
                statement: "integrity_check",
            })
            .into(),
            "internal" => OpenError::Failed(arca::StoreError::Internal).into(),
            "absent" => OpenError::Absent.into(),
            "exposed" => OpenError::Exposed.into(),
            "denied" => OpenError::Denied.into(),
            "unknown_migration" => {
                let (domain, name) = migration();
                OpenError::UnknownMigration { domain, name }.into()
            }
            "changed_migration" => {
                let (domain, name) = migration();
                OpenError::ChangedMigration { domain, name }.into()
            }
            "description" => match Description::read("/srv/cyfr/home/home.json") {
                Err(stop) => stop,
                Ok(_) => panic!("there is a description on this machine"),
            },
            other => panic!("nothing here is {other}"),
        };
        assert_eq!(json!(stop.code()), case["code"], "{}", case["why"]);
        assert_eq!(stop.to_string(), text(&case["says"]), "{}", case["why"]);
    }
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
            Some(stop) => {
                assert_eq!(u64::from(stop.code()), code, "{why}");
                // What somebody goes by is said in these words.
                if let Some(says) = end.get("says") {
                    assert!(stop.to_string().contains(text(says)), "{why}: {stop}");
                }
            }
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

/// The home in `folder`, opened as far as its rows, and all that the rest of it
/// is opened with: the release in `seed` among it, where it has one.
fn opening(
    folder: &Folder,
    seed: Option<&std::path::Path>,
) -> (LeaseKeeper, Opened, Description, Prepared) {
    let opening = opening_in(&folder.0, None, DOMAINS, &clock()).unwrap();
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
        witness: Keeper::of_teller(teller.custody(), prima::HomeId::mint([0; 10])),
        custody: teller.custody(),
        patience: Patience::begins(),
    };
    let mut told = crate::description::tests::least();
    if let Some(seed) = seed {
        told["seed"] = seed.to_str().into();
    }
    let mut description = crate::description::tests::described(&told).ok().unwrap();
    let prepared = Prepared::of(&mut description).unwrap_or_else(|why| panic!("{why}"));
    (opening.lease, opened, description, prepared)
}

/// Opens the home in `folder` with the release in `seed`, and closes it. It
/// answers how that went, and what had begun of it.
async fn opens(folder: &Folder, seed: &std::path::Path) -> (Result<(), Stop>, Vec<String>) {
    opens_with(folder, Some(seed)).await
}

async fn opens_with(
    folder: &Folder,
    seed: Option<&std::path::Path>,
) -> (Result<(), Stop>, Vec<String>) {
    let (lease, opened, description, prepared) = opening(folder, seed);
    let store = opened.store.clone();
    let root = Scope::root(tokio::runtime::Handle::current());
    let home = home(opened, description, prepared, root.clone()).await;
    let begun = root.names();
    let ended = match home {
        Ok(home) => {
            let until = Instant::now() + Duration::from_secs(20);
            // Nobody is left owed anything.
            while store.is_behind().await != Ok(false) {
                assert!(Instant::now() < until, "somebody is behind");
                sleep(Duration::from_millis(20)).await;
            }
            drop(home);
            Ok(())
        }
        Err(stop) => Err(stop),
    };
    root.close(Instant::now() + Duration::from_secs(10)).await;
    lease.release().await.unwrap();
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
            "r:local.files:1.1.1",
            "entries/local/r/files/1.1.1/wit/files.wit",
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

/// Without a release nobody is left owed one, so that the home comes to rest.
/// The first opening that has one brings it to them all.
#[tokio::test]
async fn a_home_of_no_release_is_owed_nothing_and_follows_the_first_it_is_given() {
    let (folder, seed) = (a_folder("bare"), a_folder("bare-seed"));
    peopled(&folder).await;
    assert_eq!(opens_with(&folder, None).await.0, Ok(()));
    let held = ["compendium_versions", "aqua_crew"];
    assert_eq!(held.map(|of| rows(&folder, of)), [0, 0]);
    assert_eq!(opens(&folder, &releases(&seed.0, &[])).await.0, Ok(()));
    let versions = 2 * compendium::SHIPPED.len();
    assert_eq!(held.map(|of| rows(&folder, of)), [versions, 4]);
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
            "{consumer} couldn't bring this release to {theirs}: store_conflict: Something else \
             changed this first. Look at it again."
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

/// What the athanor that stores the most stores in the home in `folder`: its
/// blobs, and what the rows of its entries keep beside them.
fn stored(folder: &Folder) -> u64 {
    let sql = "SELECT max(stored) FROM (SELECT sum(bytes) AS stored FROM ( \
               SELECT charged_to AS payer, size AS bytes FROM blobs WHERE state = 'live' \
               UNION ALL SELECT athanor_id, stored_bytes FROM compendium_versions \
               UNION ALL SELECT athanor_id, stored_bytes FROM compendium_changes \
               ) GROUP BY payer)";
    let read = arca::testkit::read_by_hand(&folder.0, sql);
    read[0][0].1.parse().unwrap()
}

/// Each athanor of the home in `folder` may store `most` from here on.
fn may_store(folder: &Folder, most: u64) {
    let sql = format!(
        r#"INSERT OR REPLACE INTO sanctum_settings (id, settings, revision)
        VALUES (1, '{{"athanor_bytes":{most}}}', 1)"#
    );
    arca::testkit::by_hand(&folder.0, &sql);
}

/// A home whose crew had the files of the scroll that ships, and whose people
/// have every reagent. One of them changed what they are told.
async fn with_a_crew_s_scroll(folder: &Folder, shipped: &std::path::Path) -> prima::AthanorId {
    use std::sync::Arc;

    use compendium::testkit::{FakeBuilds, fill};
    use sanctum::testing::{NoQuota, Outside, Parts};

    let domains = DOMAINS.iter().map(|domain| match domain.prefix {
        "aqua_" => aqua::testkit::older(),
        _ => *domain,
    });
    let domains: Vec<_> = domains.collect();
    let both = peopled_with(folder, &domains).await;
    let opening = opening_in(&folder.0, None, &domains, &clock()).unwrap();
    let store = opening.store.clone();
    let sanctum = Foundation::new(opening.store, opening.cap).open(Parts::default().ports());
    let builds = Arc::new(FakeBuilds::default());
    let compendium = compendium::Compendium::new(
        Arc::new(sanctum),
        builds,
        Arc::new(Outside::default()),
        Arc::new(NoQuota),
        Vec::new(),
    );
    let compendium = Arc::new(compendium);
    let mut reagents = compendium::Shipped::all(shipped).unwrap();
    reagents.retain(|it| it.entry().kind == prima::entry::EntryKind::Reagent);
    for athanor in both {
        fill(&compendium, athanor, &reagents).await.unwrap();
    }

    let [mine, _] = both;
    let blobs = store.blobs(Arc::new(NoQuota));
    let root = shipped.join("entries/local/s/cyfr/1.2.9");
    let (mut folders, mut kept) = (vec![root.join("skills")], 0);
    while let Some(within) = folders.pop() {
        for item in std::fs::read_dir(within).unwrap() {
            let path = item.unwrap().path();
            if path.is_dir() {
                // The guide was none of what a crew had.
                folders.extend((!path.ends_with("references")).then_some(path));
                continue;
            }
            let bytes = std::fs::read(&path).unwrap();
            let charge = blobs.charge(mine, bytes.len() as u64).await.unwrap();
            let staged = blobs.stage(prima::ScopeId::Athanor(mine), &charge, bytes);
            let staged = staged.await.unwrap();
            let named = path.strip_prefix(&root).unwrap().to_str().unwrap();
            let named = format!("cyfr/{named}");
            let keeps = store.write(arca::Lane::Normal, move |tx| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, mine));
                aqua::testkit::keeps_file(&rows, &named, (staged, charge))
            });
            keeps.await.unwrap();
            kept += 1;
        }
    }
    assert!(kept > 50, "{kept}");
    drop((compendium, blobs, store));
    opening.lease.release().await.unwrap();
    // As a home of that time wrote them.
    for (name, kind, text) in [
        ("ada", "member", "You count twice."),
        ("rules", "rules", "Be kind."),
    ] {
        let told = format!(
            "INSERT INTO aqua_crew (athanor_id, name, kind, revision, retired, at)
            VALUES ('{mine}', '{name}', '{kind}', 1, 0, 1);
            INSERT INTO aqua_crew_revisions (athanor_id, name, revision, text, content, at)
            VALUES ('{mine}', '{name}', 1, '{text}', '{}', 1);",
            prima::digest::Digest::of(text.as_bytes())
        );
        arca::testkit::by_hand(&folder.0, &told);
    }
    mine
}

/// How often the scroll that ships is in use in the home in `folder`, and
/// whether `mine` is told all that it was, and this release's soul.
fn has_scroll_and_is_told(folder: &Folder, mine: prima::AthanorId) -> (usize, bool) {
    let scroll = "compendium_activations WHERE entry = 's:local.cyfr' AND version = '1.2.9'";
    let told = [
        "name = 'ada' AND text = 'You count twice.'",
        "name = 'rules' AND text = 'Be kind.'",
        "name = 'aqua' AND text LIKE '# Aqua%'",
    ];
    let is_told = |of: &&str| {
        let of = format!("aqua_crew_revisions WHERE {of} AND athanor_id = '{mine}'");
        rows(folder, &of) == 1
    };
    (rows(folder, scroll), told.iter().all(is_told))
}

/// How much an athanor stores that has all of the release in `shipped`, and
/// nothing else, as a new home in `beside` has it.
async fn whole_release(beside: &Folder, shipped: &std::path::Path) -> u64 {
    peopled(beside).await;
    assert_eq!(opens(beside, shipped).await.0, Ok(()));
    stored(beside)
}

const CREW_S: &str = "blobs WHERE held_by LIKE 'aqua.crew:%'";

/// A person who may store a release and not a byte more has all of it once
/// their home is open, though what their crew had is in its way until then:
/// that is collected, and makes the room.
#[tokio::test]
async fn what_a_crew_had_makes_room_for_the_scroll_at_the_same_opening() {
    let (folder, seed) = (a_folder("older"), a_folder("older-seed"));
    let shipped = releases(&seed.0, &[]);
    let whole = whole_release(&a_folder("older-beside"), &shipped).await;
    let mine = with_a_crew_s_scroll(&folder, &shipped).await;
    // They have room for what they had, and for the release, and not for both.
    assert!(stored(&folder) <= whole);
    may_store(&folder, whole);
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    assert_eq!(has_scroll_and_is_told(&folder, mine), (2, true));
    assert_eq!((rows(&folder, CREW_S), stored(&folder)), (0, whole));
}

/// A person who may store less than the release has their home open without
/// what there is no room for, told all that they were, and is given it at the
/// first opening they have room for it.
#[tokio::test]
async fn a_scroll_there_is_no_room_for_waits_for_the_opening_that_has_some() {
    let (folder, seed) = (a_folder("short"), a_folder("short-seed"));
    let shipped = releases(&seed.0, &[]);
    let whole = whole_release(&a_folder("short-beside"), &shipped).await;
    let mine = with_a_crew_s_scroll(&folder, &shipped).await;
    // They are full by what they had.
    let had = stored(&folder);
    assert!(had < whole, "{had} of {whole}");
    may_store(&folder, had);
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    assert_eq!(has_scroll_and_is_told(&folder, mine), (0, true));
    let versions = |each: usize| 2 * (compendium::SHIPPED.len() - 1 + each);
    assert_eq!(rows(&folder, "compendium_versions"), versions(0));

    // Each opening says that it is short, and of whom: of nothing told.
    let (lease, opened, _, prepared) = opening(&folder, Some(&shipped));
    let root = Scope::root(tokio::runtime::Handle::current());
    let base = Foundation::new(opened.store, opened.cap);
    let home = wiring::home(
        base,
        opened.custody,
        Arc::new(opened.witness),
        prepared,
        &root,
    );
    home.settle().await.unwrap();
    let [entries, aqua] = wiring::tests::follows(&home).await;
    assert_eq!((entries.brought, entries.full, entries.unstored), (0, 2, 0));
    assert!(entries.is_short() && !aqua.is_short());
    drop(home);
    root.close(Instant::now() + Duration::from_secs(10)).await;
    lease.release().await.unwrap();

    may_store(&folder, whole);
    assert_eq!(opens(&folder, &shipped).await.0, Ok(()));
    assert_eq!(has_scroll_and_is_told(&folder, mine), (2, true));
    assert_eq!(rows(&folder, "compendium_versions"), versions(1));
    assert_eq!((rows(&folder, CREW_S), stored(&folder)), (0, whole));
}
