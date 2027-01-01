// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A declared restore: what it takes away, and that it takes all of it or
//! nothing.
//!
//! Each home here is kept in a file and has something of every kind in it
//! (`testing::fill`). What a restore made of it is read off that file, every
//! column of every table, and held to what was there before.
//!
//! This test's own program is started again as a process that restores such
//! a home and is ended at one of its writes, or finds the disk full.

use std::collections::BTreeMap;
use std::os::unix::process::ExitStatusExt as _;
use std::process::{Command, Output, Stdio};

use arca::testkit::{MARK, Point, by_hand, die_at, look_at_disk, read_by_hand};
use arca::{FileStanding, LeaseKeeper, ReserveState, StoreError};
use prima::RestoreId;
use sanctum::authority::{Machine, tables};
use sanctum::testing::{Filled, beneath, fill};
use sanctum::{RestoreError, Restored};

use super::*;

pub(super) type Row = BTreeMap<String, String>;
/// Every row of every table of a home, by the table's name.
pub(super) type Kept = BTreeMap<String, Vec<Row>>;

pub(super) fn declared() -> RestoreId {
    RestoreId::mint(3, [7; 10])
}

/// A home with something of every kind in it, closed, and who is in it.
async fn filled() -> (Folder, Filled) {
    let home = home_in_a_file();
    home.directory.names(&alice().identifier, "alice");
    home.alice().await;
    testing::reads_names(&home.sanctum).await;
    home.sanctum.ways().told().await.unwrap();
    let filled = fill(&home.sanctum, &bob()).await;
    (closed(home).await, filled)
}

pub(super) async fn closed(home: Home) -> Folder {
    let Home { sanctum, file, .. } = home;
    let (folder, lease) = file.expect("the home is in a file");
    drop(sanctum);
    lease.release().await.unwrap();
    folder
}

/// Has the file say it was put back from a snapshot.
pub(super) fn declare(folder: &Path, id: RestoreId) {
    let sql = format!("UPDATE server_meta SET restore_marker = '{id}' WHERE id = 1");
    by_hand(folder, &sql);
}

/// The first stage of the home in `folder`, before there is any port.
fn first_stage(folder: &Path, clock: &Clock) -> (Foundation, LeaseKeeper, FileStanding) {
    let opening = opening_in(folder, None, &[sanctum::DOMAIN], clock).unwrap();
    let base = Foundation::new(opening.store, opening.cap);
    (base, opening.lease, opening.standing)
}

/// Opens the home in `folder`, restores it by `id` and closes it.
pub(super) async fn restores(folder: &Path, id: RestoreId) -> Result<Restored, RestoreError> {
    let (base, lease, _) = first_stage(folder, &arca::testkit::clock());
    let restored = base.restore(id).await;
    drop(base);
    lease.release().await.unwrap();
    restored
}

fn rows(folder: &Path, table: &str) -> Vec<Row> {
    let rows = read_by_hand(folder, &format!("SELECT * FROM {table}"));
    let mut rows: Vec<Row> = rows
        .into_iter()
        .map(|row| row.into_iter().collect())
        .collect();
    rows.sort();
    rows
}

/// What the home's file keeps of Sanctum's, and what its commits owe.
pub(super) fn kept(folder: &Path) -> Kept {
    let own = sanctum::DOMAIN.tables.iter().map(|table| table.name);
    own.chain(["outbox"])
        .map(|table| (table.to_owned(), rows(folder, table)))
        .collect()
}

/// The restore the file declares, the last that was done, and how often the
/// home's authority changed.
fn meta(folder: &Path) -> [String; 3] {
    let meta = rows(folder, "server_meta").remove(0);
    ["restore_marker", "last_restore_id", "authority_rev"].map(|name| meta[name].clone())
}

fn raised(row: &mut Row, column: &str) {
    let value: u64 = row[column].parse().unwrap();
    set(row, column, &(value + 1).to_string());
}

fn set(row: &mut Row, column: &str, value: &str) {
    *row.get_mut(column).unwrap() = value.to_owned();
}

/// Where the tables of `contracts/authority.json` leave a row of `machine`
/// that is in `state` as this happens to it.
fn moved(machine: Machine, state: &str, on: &str) -> String {
    let to = tables().moved(machine, state, on);
    to.unwrap_or(state).to_owned()
}

/// A row of `table` as a restore leaves it, or none where it leaves none.
fn after(table: &str, mut row: Row) -> Option<Row> {
    match table {
        "sanctum_people" => {
            raised(&mut row, "security_rev");
            // No device of theirs is let in until their account was read again.
            set(&mut row, "unread", "1");
        }
        "sanctum_athanors" | "sanctum_shared_threads" => raised(&mut row, "security_rev"),
        "sanctum_door" if row["kind"] == "invitation" => return None,
        "sanctum_answers" => return None,
        // It leads nowhere, and that is later than what it said before.
        "sanctum_ways" => {
            raised(&mut row, "at");
            set(&mut row, "addresses", "[]");
            set(&mut row, "link", "NULL");
        }
        "sanctum_sessions" => set(&mut row, "ended", "1"),
        "sanctum_devices" => {
            // One that was let in waits to be let back in, and one that only
            // waited waits on.
            if row["state"] == "admitted" {
                set(&mut row, "suspended", "1");
                let now = arca::testkit::clock().now().0;
                set(&mut row, "at", &now.to_string());
                set(&mut row, "state", "removed");
                set(&mut row, "certificate", "NULL");
            }
        }
        "sanctum_standings" => {
            raised(&mut row, "security_rev");
            let state = moved(Machine::Standing, &row["state"], "restore");
            if state == "suspended" {
                set(&mut row, "reason", "restore");
            }
            set(&mut row, "state", &state);
        }
        "sanctum_channels" => {
            set(&mut row, "code_hash", "NULL");
            set(&mut row, "code_expires_at", "NULL");
            set(&mut row, "code_tries", "0");
        }
        // A first sign-in that nobody finished is none.
        "sanctum_vault_entries" if row["state"] == "authorizing" => return None,
        "sanctum_vault_entries" => {
            if row["state"] != "revoked" {
                set(&mut row, "state", "suspended");
            }
            set(&mut row, "grant_hash", "NULL");
            set(&mut row, "grant_attempt", "NULL");
            set(&mut row, "grant_asked", "NULL");
            set(&mut row, "grant_expires_at", "NULL");
        }
        "sanctum_shares" => {
            let state = moved(Machine::Share, &row["state"], "revoke");
            if row["state"] != state {
                raised(&mut row, "revision");
            }
            set(&mut row, "state", &state);
        }
        // An installation is its device's way back. One of a device that its
        // person removed before is out with that still, and one that none came
        // through is listed no more.
        "sanctum_link_peers" => {
            let removed = prima::digest::Digest::of(b"device 3").to_string();
            if row["device_kid"] == "NULL" {
                return None;
            }
            if row["device_kid"] != removed {
                set(&mut row, "state", "suspended");
            }
        }
        // A token nobody opened is spent, at the time of the restore.
        "sanctum_setup" if row["spent_at"] == "NULL" => {
            let now = arca::testkit::clock().now().0;
            set(&mut row, "spent_at", &now.to_string());
        }
        "sanctum_seats"
        | "sanctum_door"
        | "sanctum_setup"
        | "sanctum_vault_envelopes"
        | "sanctum_share_uses"
        | "sanctum_disclosures"
        | "sanctum_decisions"
        | "sanctum_decision_places"
        | "sanctum_names"
        | "sanctum_settings"
        | "sanctum_cursors"
        | "sanctum_parked" => {}
        _ => panic!("nothing is said of what a restore makes of {table}"),
    }
    Some(row)
}

const CARDS: [&str; 4] = [
    "sanctum_cards",
    "sanctum_card_events",
    "sanctum_card_places",
    "outbox",
];

/// Holds a home that had `before` to be wholly restored: every table but
/// the cards' row by row, and of the cards those that waited withdrawn, those
/// that allowed what was not done with nothing left to do by them, the others
/// as they were, and one checklist for each of `athanors`.
fn assert_restored(before: &Kept, now: &Kept, athanors: &[String]) {
    for (table, rows) in before {
        if CARDS.contains(&table.as_str()) {
            continue;
        }
        let rows = rows.iter().cloned();
        let mut expected: Vec<_> = rows.filter_map(|row| after(table, row)).collect();
        expected.sort();
        assert_eq!(now[table], expected, "{table}");
    }

    // Each change to a card has a place of its own, after those there were.
    let last = |kept: &Kept| {
        kept["sanctum_card_places"][0]["last"]
            .parse::<usize>()
            .unwrap()
    };
    let events = |kept: &Kept| kept["sanctum_card_events"].len();
    let more = events(now) - events(before);
    assert_eq!(last(now), last(before) + more * APART as usize);

    let by_id = |kept: &Kept| -> BTreeMap<String, Row> {
        let cards = kept["sanctum_cards"].iter();
        cards
            .map(|card| (card["card_id"].clone(), card.clone()))
            .collect()
    };
    let (were, mut cards) = (by_id(before), by_id(now));
    let (mut changed, mut withdrawn) = (BTreeMap::new(), Vec::new());
    for (id, mut card) in were {
        let now = cards.remove(&id).unwrap();
        let state = moved(Machine::Card, &card["state"], "withdraw");
        let waited = state != card["state"];
        let allowed =
            card["state"] == "settled" && matches!(&*card["verdict"], "allow_once" | "sign");
        if waited {
            set(&mut card, "state", &state);
            withdrawn.push(id.clone());
        } else if allowed {
            set(&mut card, "deadline", "0");
        }
        if waited || allowed {
            raised(&mut card, "revision");
            // Wherever it is among the changes, it is after all before it.
            set(&mut card, "seq", &now["seq"]);
            changed.insert(id, now.clone());
        }
        assert_eq!(now, card);
    }
    assert_eq!((withdrawn.len(), changed.len()), (3, 5));
    let given: Vec<_> = cards
        .values()
        .map(|card| (card["kind"].as_str(), card["state"].as_str()))
        .collect();
    assert_eq!(given, vec![("news", "open"); athanors.len()]);
    let mut whose: Vec<_> = cards
        .values()
        .map(|card| card["athanor_id"].clone())
        .collect();
    whose.sort();
    assert_eq!(whose, athanors);

    // Each of those changes is told once after all that were told before,
    // and whoever asked what was withdrawn is owed an ending.
    changed.extend(cards);
    let new = |table: &str| -> Vec<Row> {
        let rows = now[table].iter();
        let new: Vec<_> = rows
            .filter(|row| !before[table].contains(row))
            .cloned()
            .collect();
        assert_eq!(now[table].len(), before[table].len() + new.len(), "{table}");
        new
    };
    let told = new("sanctum_card_events");
    assert_eq!(told.len(), changed.len());
    let last = before["sanctum_card_events"].iter();
    let last = last.map(|event| event["seq"].parse::<u64>().unwrap()).max();
    for event in told {
        let card = &changed[&event["card_id"]];
        assert!(event["seq"].parse::<u64>().ok() > last);
        for (column, value) in &event {
            assert_eq!(value, &card[column], "{column}");
        }
    }
    // Every standing it leaves suspended is told of once, whoever's it is.
    let of = |kind: arca::RecordKind| move |record: &Row| record["kind"] == kind.name();
    let (reduced, rest): (Vec<_>, Vec<_>) = new("outbox")
        .into_iter()
        .partition(of(sanctum::AUTHORITY_REDUCED));
    // It is one reduction, however much it takes, and nobody's in particular.
    let [reduced] = &reduced[..] else {
        panic!("{reduced:?}");
    };
    assert_eq!(reduced["scope_id"], "NULL");
    let said: Value = serde_json::from_str(&reduced["payload"]).unwrap();
    assert_eq!(
        said["authority_rev"].to_string(),
        reduced["source_revision"]
    );
    let (owed, mut told): (Vec<_>, Vec<_>) = rest.into_iter().partition(of(sanctum::CARD_SETTLED));
    let people: BTreeMap<_, _> = now["sanctum_athanors"]
        .iter()
        .map(|row| (&row["athanor_id"], &row["person_id"]))
        .collect();
    let standings = now["sanctum_standings"].iter();
    let suspended = standings.filter(|row| row["state"] == "suspended");
    let mut expected: Vec<_> = suspended
        .map(|row| {
            let (athanor, standing) = (&row["athanor_id"], &row["standing_id"]);
            let said = json!({
                "person": people[athanor], "standing": standing, "change": "suspended",
            });
            let kind = sanctum::STANDING_CHANGED.name();
            let named = [athanor, kind, standing, &row["security_rev"]].map(str::to_owned);
            (named, said)
        })
        .collect();
    assert!(expected.len() > 1);
    let mut told: Vec<_> = told
        .drain(..)
        .map(|record| {
            let named = ["scope_id", "kind", "source_id", "source_revision"];
            let said: Value = serde_json::from_str(&record["payload"]).unwrap();
            (named.map(|name| record[name].clone()), said)
        })
        .collect();
    told.sort_by(|one, other| one.0.cmp(&other.0));
    expected.sort_by(|one, other| one.0.cmp(&other.0));
    assert_eq!(told, expected);

    let mut owed: Vec<_> = owed
        .iter()
        .map(|record| {
            let said: Value = serde_json::from_str(&record["payload"]).unwrap();
            let card = record["source_id"].clone();
            assert_eq!(said, json!({ "card": card, "allowed": false }));
            card
        })
        .collect();
    owed.sort();
    assert_eq!(owed, withdrawn);
}

/// Whose checklists a filled home's restore raises: all but the idle one's.
fn given_a_checklist(before: &Kept, filled: &Filled) -> Vec<String> {
    let people = [filled.administrator, filled.other, filled.denied].map(|it| it.to_string());
    let mut athanors: Vec<_> = before["sanctum_athanors"]
        .iter()
        .filter(|row| people.contains(&row["person_id"]))
        .map(|row| row["athanor_id"].clone())
        .collect();
    athanors.sort();
    athanors
}

#[tokio::test]
async fn a_restore_takes_from_every_table_what_acts_by_itself_and_leaves_the_rest() {
    let (folder, filled) = filled().await;
    let before = kept(&folder.0);
    // Each table has rows, and where a restore takes some it leaves others,
    // so that neither is said of nothing.
    for (table, rows) in &before {
        let quiet = [
            "sanctum_cursors",
            "sanctum_parked",
            "sanctum_decisions",
            "outbox",
        ];
        assert!(
            quiet.contains(&table.as_str()) || !rows.is_empty(),
            "{table}"
        );
    }
    for table in [
        "sanctum_door",
        "sanctum_shares",
        "sanctum_devices",
        "sanctum_sessions",
        "sanctum_channels",
        "sanctum_vault_entries",
        "sanctum_link_peers",
    ] {
        let rows = &before[table];
        let stay = rows
            .iter()
            .filter(|row| after(table, (*row).clone()).as_ref() == Some(*row));
        assert!((1..rows.len()).contains(&stay.count()), "{table}");
    }

    declare(&folder.0, declared());
    let [_, _, authority_rev] = meta(&folder.0);
    let (base, lease, standing) = first_stage(&folder.0, &arca::testkit::clock());
    assert_eq!(standing, FileStanding::RestoreDeclared(declared()));
    let restored = base.restore(declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 3 }));
    let now = kept(&folder.0);
    assert_restored(&before, &now, &given_a_checklist(&before, &filled));
    let authority_rev = authority_rev.parse::<u64>().unwrap() + 1;
    let done = [
        "NULL".to_owned(),
        declared().to_string(),
        authority_rev.to_string(),
    ];
    assert_eq!(meta(&folder.0), done);

    // It is done once: there is no marker for a second.
    let again = base.restore(declared()).await;
    assert_eq!(again, Err(RestoreError::Failed(StoreError::Internal)));
    assert_eq!((kept(&folder.0), meta(&folder.0)), (now, done));
    drop(base);
    lease.release().await.unwrap();
    let (_, _, standing) = first_stage(&folder.0, &arca::testkit::clock());
    assert_eq!(standing, FileStanding::Continued);
}

#[tokio::test]
async fn a_restore_nobody_declared_and_another_than_the_declared_change_nothing() {
    let (folder, _) = filled().await;
    let before = kept(&folder.0);
    let refused = Err(RestoreError::Failed(StoreError::Internal));
    assert_eq!(restores(&folder.0, declared()).await, refused);
    assert_eq!(kept(&folder.0), before);
    assert_eq!(meta(&folder.0)[..2], ["NULL", "NULL"]);

    declare(&folder.0, declared());
    let marked = meta(&folder.0);
    let other = RestoreId::mint(3, [8; 10]);
    assert_eq!(restores(&folder.0, other).await, refused);
    assert_eq!((kept(&folder.0), meta(&folder.0)), (before, marked));
}

/// Each change a restore makes fails once, whatever went well before it.
#[tokio::test]
async fn a_restore_that_fails_at_any_change_made_none_and_the_next_makes_all() {
    let (folder, filled) = filled().await;
    declare(&folder.0, declared());
    let (before, marked) = (kept(&folder.0), meta(&folder.0));
    let (base, _lease, _) = first_stage(&folder.0, &arca::testkit::clock());
    for (change, table) in [
        ("UPDATE", "sanctum_people"),
        ("UPDATE", "sanctum_athanors"),
        ("UPDATE", "sanctum_shared_threads"),
        ("UPDATE OF security_rev", "sanctum_standings"),
        ("UPDATE OF state", "sanctum_standings"),
        ("UPDATE", "sanctum_vault_entries"),
        ("UPDATE", "sanctum_shares"),
        ("DELETE", "sanctum_answers"),
        ("UPDATE", "sanctum_channels"),
        ("DELETE", "sanctum_door"),
        ("UPDATE", "sanctum_devices"),
        ("UPDATE", "sanctum_sessions"),
        ("UPDATE", "sanctum_cards"),
        ("INSERT", "outbox"),
        ("INSERT", "sanctum_cards"),
        ("INSERT", "sanctum_card_events"),
        ("UPDATE", "server_meta"),
    ] {
        by_hand(
            &folder.0,
            &format!(
                "PRAGMA synchronous = OFF; DROP TRIGGER IF EXISTS never; \
                 CREATE TRIGGER never AFTER {change} ON {table} \
                 BEGIN SELECT RAISE(ABORT, 'never'); END"
            ),
        );
        let failed = base.restore(declared()).await;
        assert!(
            matches!(
                failed,
                Err(RestoreError::Failed(StoreError::Constraint { .. }))
            ),
            "{change} {table}: {failed:?}"
        );
        assert_eq!(kept(&folder.0), before, "{change} {table}");
        assert_eq!(meta(&folder.0), marked, "{change} {table}");
    }
    by_hand(&folder.0, "DROP TRIGGER never");
    let restored = base.restore(declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 3 }));
    let athanors = given_a_checklist(&before, &filled);
    assert_restored(&before, &kept(&folder.0), &athanors);
}

/// What the other process is told by its environment: the home's folder,
/// and where it ends.
const FOLDER: &str = "SANCTUM_TEST_FOLDER";
const ENDS: &str = "SANCTUM_TEST_ENDS_AT";

/// Runs the test `named` in `folder` as a process of its own. It is not
/// ended for a file that may grow no more, as a disk that is full ends
/// nobody.
fn process(named: &str, folder: &Path, ends: &str) -> Output {
    Command::new("sh")
        .args(["-c", "trap '' XFSZ; exec \"$0\" \"$@\""])
        .arg(std::env::current_exe().unwrap())
        .args(["--exact", named, "--nocapture"])
        .env(FOLDER, folder)
        .env(ENDS, ends)
        .stdin(Stdio::null())
        .output()
        .unwrap()
}

/// That process. It does nothing where nobody started it as one.
#[tokio::test]
async fn the_process_that_is_ended() {
    let (Some(folder), Ok(ends)) = (std::env::var_os(FOLDER), std::env::var(ENDS)) else {
        return;
    };
    let ends: Vec<usize> = ends.split(' ').map(|it| it.parse().unwrap()).collect();
    die_at(Point::ALL[ends[0]], ends[1] == 1, ends[2] as u32);
    restores(Path::new(&folder), declared()).await.unwrap();
}

fn copy(from: &Path) -> Folder {
    let to = Folder::new();
    std::fs::create_dir(&to.0).unwrap();
    std::fs::set_permissions(&to.0, from.metadata().unwrap().permissions()).unwrap();
    for file in std::fs::read_dir(from).unwrap() {
        let file = file.unwrap();
        if file.path().is_file() {
            std::fs::copy(file.path(), to.0.join(file.file_name())).unwrap();
        }
    }
    to
}

/// The opening that restores a home is ended by a kill at each write there
/// is, before it and after it, the first time it comes there and later. The
/// home then has all of the restore or none of it, and the next opening does
/// what is left.
#[test]
fn a_home_is_restored_wholly_or_not_at_all_wherever_its_process_ends() {
    let runtime = || {
        let mut runtime = tokio::runtime::Builder::new_current_thread();
        runtime.enable_all().build().unwrap()
    };
    let (served, filled) = runtime().block_on(filled());
    declare(&served.0, declared());
    let (before, marked) = (kept(&served.0), meta(&served.0));
    let athanors = given_a_checklist(&before, &filled);
    let points = 0..Point::ALL.len();
    let cases: Vec<_> = points.flat_map(|at| [(at, false), (at, true)]).collect();
    let (reached, next) = (Mutex::new(Vec::new()), AtomicUsize::new(0));
    std::thread::scope(|scope| {
        // Each waits for the disk more than it works.
        for _ in 0..8 {
            scope.spawn(|| {
                while let Some(case) = cases.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let (point, after) = *case;
                    // Each time it comes there, until it comes there no more.
                    for passes in 0.. {
                        let how = format!("{:?}, after: {after}, past {passes}", Point::ALL[point]);
                        let folder = copy(&served.0);
                        let ends = format!("{point} {} {passes}", u8::from(after));
                        let ended = process("restore::the_process_that_is_ended", &folder.0, &ends);
                        let killed = ended.status.signal() == Some(9);
                        let said = String::from_utf8_lossy(&ended.stderr);
                        assert!(killed || ended.status.success(), "{how}: {said}");

                        let done = meta(&folder.0)[0] == "NULL";
                        if !done {
                            assert!(killed, "{how}");
                            assert_eq!(kept(&folder.0), before, "{how}");
                            assert_eq!(meta(&folder.0), marked, "{how}");
                            let restored = runtime().block_on(restores(&folder.0, declared()));
                            assert_eq!(restored, Ok(Restored { checklists: 3 }), "{how}");
                        }
                        assert_restored(&before, &kept(&folder.0), &athanors);
                        if !killed {
                            break;
                        }
                        let at = (Point::ALL[point], after, passes, done);
                        reached.lock().unwrap().push(at);
                    }
                }
            });
        }
    });
    // The restore is the one thing written so: a kill before it leaves none
    // of it, and one after it all.
    let mut writes = reached.into_inner().unwrap();
    writes.retain(|(name, ..)| *name == Point::Write);
    writes.sort_by_key(|(_, after, passes, _)| (*after, *passes));
    let expected = [
        (Point::Write, false, 0, false),
        (Point::Write, true, 0, true),
    ];
    assert_eq!(writes, expected);
}

/// Lets no file of this process grow past `bytes`, or any length.
fn files_grow_to(bytes: Option<u64>) {
    let most = bytes.map_or("unlimited".to_owned(), |bytes| bytes.to_string());
    let set = Command::new("prlimit")
        .arg(format!("--pid={}", std::process::id()))
        .arg(format!("--fsize={most}:"))
        .status();
    assert!(set.unwrap().success());
}

/// A process whose files may not grow, as on a disk with nothing left.
#[tokio::test]
async fn the_process_that_finds_the_disk_full() {
    let (Some(folder), Ok(_)) = (std::env::var_os(FOLDER), std::env::var(ENDS)) else {
        return;
    };
    let (folder, clock) = (Path::new(&folder), arca::testkit::clock());
    let (before, marked) = (kept(folder), meta(folder));
    let opening = opening_in(folder, None, &[sanctum::DOMAIN], &clock).unwrap();
    let store = opening.store.clone();
    let base = Foundation::new(opening.store, opening.cap);
    let journal = folder.join("home.db-wal").metadata().unwrap().len();

    // It cannot be written, and nobody knows of a disk that is full.
    files_grow_to(Some(journal));
    assert_eq!(store.reserve(), ReserveState::Ok);
    let failed = base.restore(declared()).await;
    let unwritten = Err(RestoreError::Failed(StoreError::Unavailable));
    assert_eq!(failed, unwritten);

    // The disk is full, and what was kept from it is not enough.
    clock.leave_free(0);
    look_at_disk(&store);
    assert_eq!(store.reserve(), ReserveState::Depleted);
    let full = base.restore(declared()).await;
    let needs_bytes = 2 * MARK;
    assert_eq!(full, Err(RestoreError::Full { needs_bytes }));
    assert_eq!((kept(folder), meta(folder)), (before, marked));

    // What was kept from it is enough.
    files_grow_to(None);
    let restored = base.restore(declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 3 }));
    assert_eq!(store.reserve(), ReserveState::Depleted);
}

#[tokio::test]
async fn a_full_disk_leaves_the_restore_declared_until_its_reserve_holds_it() {
    let (folder, filled) = filled().await;
    declare(&folder.0, declared());
    let before = kept(&folder.0);
    let ended = process(
        "restore::the_process_that_finds_the_disk_full",
        &folder.0,
        "",
    );
    let said = String::from_utf8_lossy(&ended.stderr);
    assert!(ended.status.success(), "{said}");
    let athanors = given_a_checklist(&before, &filled);
    assert_restored(&before, &kept(&folder.0), &athanors);
}

/// The first opening that finds the disk full, as `cyfrd` meets it.
#[tokio::test]
async fn a_home_opened_on_a_full_disk_is_restored_all_the_same() {
    let (folder, _) = filled().await;
    declare(&folder.0, declared());
    let clock = arca::testkit::clock();
    clock.leave_free(0);
    let opening = opening_in(&folder.0, None, &[sanctum::DOMAIN], &clock).unwrap();
    assert_eq!(opening.store.reserve(), ReserveState::Depleted);
    let base = Foundation::new(opening.store, opening.cap);
    let restored = base.restore(declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 3 }));
}

/// The first `count` cards that wait for `caller`, in a home whose rows
/// another thread reads.
pub(super) async fn waiting<const COUNT: usize>(home: &Home, caller: &Caller) -> [Card; COUNT] {
    let mut cards = home.cards(caller).await;
    let mut waiting = Vec::new();
    while waiting.len() < COUNT {
        let next = tokio::time::timeout(std::time::Duration::from_secs(30), cards.next());
        waiting.push(next.await.expect("it waits").unwrap().data);
    }
    waiting.try_into().unwrap()
}

/// What a card shows, as its person reads it.
fn shown(card: &Card) -> Value {
    json!([card.title, card.facts, card.verdicts])
}

fn a_fact(label: &str, value: &str, untrusted: bool) -> Value {
    json!({ "label": label, "value": value, "untrusted": untrusted })
}

#[tokio::test]
async fn each_checklist_is_its_persons_alone_and_is_dismissed_in_the_kernel_alone() {
    let (folder, filled) = filled().await;
    declare(&folder.0, declared());
    restores(&folder.0, declared()).await.unwrap();
    let home = home_with(Some(folder), Directory::holding(&[&alice(), &bob()]), &[]);
    let me = home.alice().await;
    let (other, _) = home.signs_in(&bob()).await.unwrap();
    assert_eq!(person_of(&other), filled.other);

    let ([mine], [theirs]) = (waiting(&home, &me).await, waiting(&home, &other).await);
    let (mine, theirs) = (&mine, &theirs);
    for card in [mine, theirs] {
        assert_eq!(card.kind, CardKind::News);
        assert_eq!((card.deadline, card.signing.as_ref()), (None, None));
    }
    // The denied one is not let in, and the idle one is. Nobody here has a name.
    let mut let_in = [filled.other, filled.idle].map(without_a_name);
    let_in.sort();
    let let_in = format!("You, {}", let_in.join(", "));
    let title = "This CYFR was restored";
    let expected = json!([
        title,
        [
            a_fact(
                "Members (also anyone removed since the backup)",
                &let_in,
                false
            ),
            // Nobody finished the sign-in to “Mail”: it was none yet.
            a_fact(
                "Suspended credentials",
                "“OpenAI”, “Put away”, “Telegram bot”",
                false
            ),
            // The one the home let in until then, and one that an earlier
            // restore put out, each through its installation.
            a_fact("Suspended devices", "“Phone 2”, “Phone 4”", true),
            a_fact(
                "Suspended chats",
                "“Chat app 1”, “Chat app 2”, Telegram “chat-7”",
                true
            ),
            // Their names are Opus's to say, and the page has them.
            a_fact(
                "Suspended schedules",
                "1, in Security, except those whose only time has passed",
                false
            ),
            a_fact("Suspended webhooks", "1, in Security", false),
            a_fact("Suspended feeds", "1, in Security", false),
        ],
        ["dismiss"]
    ]);
    assert_eq!(shown(mine), expected);
    let expected = json!([
        title,
        [a_fact("Suspended credentials", "“Theirs”", false)],
        ["dismiss"]
    ]);
    assert_eq!(shown(theirs), expected);

    // Nobody answers another's, though they administer the home.
    let dismiss = |card: &Card| {
        raw(json!({ "card": card.card, "revision": card.revision, "verdict": "dismiss" }))
    };
    let not_found = at(Class::NotFound, "card_not_found", Stage::Handler);
    assert_eq!(why(home.settle(&me, dismiss(theirs)).await), not_found);
    assert_eq!(why(home.settle(&other, dismiss(mine)).await), not_found);

    // A chat that is paired since reads it, and answers it with nothing.
    home.stores(&me, a_key("New bot", "chat", BOT, 1)).await;
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    assert_eq!(home.card(&chat, mine.card).await.verdicts, []);
    let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
    for verdict in ["dismiss", "deny", "cancel"] {
        let answered = home.says(&chat, mine.card, verdict).await;
        assert_eq!(why(answered), not_here, "{verdict}");
    }
    for verdict in ["deny", "allow_once", "allow_always", "cancel"] {
        let answered = home.says(&me, mine.card, verdict).await;
        assert_eq!(why(answered), not_here, "{verdict}");
    }

    answer(home.says(&me, mine.card, "dismiss").await);
    answer(home.says(&other, theirs.card, "dismiss").await);
    let (folder, _) = home.file.as_ref().unwrap();
    for card in rows(&folder.0, "sanctum_cards") {
        let dismissed = [mine, theirs].map(|it| it.card.to_string());
        if dismissed.contains(&card["card_id"]) {
            assert_eq!((&*card["state"], &*card["verdict"]), ("settled", "dismiss"));
        }
    }
}

/// A chat that a restore suspended is listed for its person by its id, so
/// that they give it back or end it, and for nobody else.
#[tokio::test]
async fn a_chat_that_a_restore_suspended_is_listed_for_its_person_alone() {
    let (folder, _) = filled().await;
    declare(&folder.0, declared());
    restores(&folder.0, declared()).await.unwrap();
    let home = home_with(Some(folder), Directory::holding(&[&alice(), &bob()]), &[]);
    let me = home.alice().await;
    let (other, _) = home.signs_in(&bob()).await.unwrap();

    let listed = answer(home.chats(&me).await)["channels"]["channels"].clone();
    let listed = listed.as_array().unwrap();
    let said = |chat: &Value| {
        let mut members: Vec<_> = chat.as_object().unwrap().keys().cloned().collect();
        members.sort();
        let name = chat["chat"].as_str().or(chat["label"].as_str());
        (
            name.map(str::to_owned),
            [&chat["state"], &chat["reason"], &chat["platform"]].map(|it| it.clone()),
            members.join(" "),
        )
    };
    let suspended = |platform: &str| [json!("suspended"), json!("restore"), json!(platform)];
    let ended = [json!("revoked"), json!(null), json!("external")];
    let with_a_token = "allow_once channel label made_at platform reason state";
    let named = "allow_once bot channel chat made_at platform reason state";
    let unnamed = "allow_once bot channel made_at platform reason state";
    let app = |at: u8| Some(format!("Chat app {at}"));
    assert_eq!(
        listed.iter().map(said).collect::<Vec<_>>(),
        [
            (app(1), suspended("external"), with_a_token.to_owned()),
            (app(2), suspended("external"), with_a_token.to_owned()),
            // One that had ended stays so.
            (app(3), ended, with_a_token.replace(" reason", "")),
            (
                Some("chat-7".to_owned()),
                suspended("telegram"),
                named.to_owned()
            ),
            (None, suspended("telegram"), unnamed.to_owned()),
        ]
    );
    assert_eq!(
        answer(home.chats(&other).await)["channels"]["channels"],
        json!([])
    );

    // Each is listed by the id its row has, in the order they were made.
    let (folder, _) = home.file.as_ref().unwrap();
    let mut kept: Vec<_> = rows(&folder.0, "sanctum_channels")
        .into_iter()
        .map(|row| json!(row["standing_id"]))
        .collect();
    kept.sort_by_key(Value::to_string);
    let ids: Vec<_> = listed.iter().map(|chat| chat["channel"].clone()).collect();
    assert_eq!(ids, kept);
}

/// What somebody is called whose account holds no name.
fn without_a_name(person: PersonId) -> String {
    let id = person.to_string();
    format!("Someone (…{})", &id[id.len() - 4..])
}

/// Whoever has nothing to look over is asked nothing. An administrator has
/// whoever else is let in, by the names the pages have for them.
#[tokio::test]
async fn an_administrator_with_nothing_suspended_is_shown_who_else_is_let_in() {
    let home = home_in_a_file();
    home.alice().await;
    let folder = closed(home).await;
    declare(&folder.0, declared());
    let restored = restores(&folder.0, declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 0 }));

    by_hand(
        &folder.0,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
                account_log, read_at, paused)
            VALUES ('usr_01a09fee-045b-770b-b745-a62792bb8798', 'per_else', 0, 'admitted', 1,
                    '{}', 0, 0),
                   ('usr_01a09fee-045b-770b-b745-a62792bb8799', 'per_nameless', 0, 'admitted', 1,
                    '{}', 0, 0);
         INSERT INTO sanctum_athanors (athanor_id, person_id, name, state, security_rev)
            SELECT 'ath' || substr(person_id, 4), person_id, 'Athanor', 'live', 1
            FROM sanctum_people WHERE account IN ('per_else', 'per_nameless');
         INSERT INTO sanctum_names
            VALUES ('usr_01a09fee-045b-770b-b745-a62792bb8798', 'mira', 1, 1)",
    );
    declare(&folder.0, declared());
    let restored = restores(&folder.0, declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 1 }));
    let home = home_with(Some(folder), Directory::holding(&[&alice()]), &[]);
    let me = home.alice().await;
    let [card] = waiting(&home, &me).await;
    let expected = json!([
        "This CYFR was restored",
        [a_fact(
            "Members (also anyone removed since the backup)",
            "You, @mira, Someone (…8799)",
            false
        )],
        ["dismiss"]
    ]);
    assert_eq!(shown(&card), expected);
}

/// An athanor that is being erased is given nothing to look over, and an
/// administrator the home does not let in is not told whom it does.
#[tokio::test]
async fn a_checklist_waits_for_whoever_may_come_back_and_tells_them_only_what_is_theirs() {
    let (folder, filled) = filled().await;
    by_hand(
        &folder.0,
        &format!(
            "UPDATE sanctum_athanors SET state = 'purging' WHERE person_id = '{}'; \
             UPDATE sanctum_people SET state = 'denied' WHERE person_id = '{}'",
            filled.other, filled.administrator
        ),
    );
    declare(&folder.0, declared());
    let restored = restores(&folder.0, declared()).await;
    assert_eq!(restored, Ok(Restored { checklists: 2 }));
    let mut cards = rows(&folder.0, "sanctum_cards");
    cards.retain(|card| card["kind"] == "news");
    let labels = |card: &Row| -> Vec<String> {
        let shown: Value = serde_json::from_str(&card["shown"]).unwrap();
        let facts = shown["facts"].as_array().unwrap().iter();
        facts
            .map(|fact| fact["label"].as_str().unwrap().to_owned())
            .collect()
    };
    let mut told: Vec<_> = cards.iter().map(labels).collect();
    told.sort();
    let all = [
        "Suspended credentials",
        "Suspended devices",
        "Suspended chats",
        "Suspended schedules",
        "Suspended webhooks",
        "Suspended feeds",
    ];
    assert_eq!(told, [&all[..], &["Suspended schedules"]]);
}

/// A line that would use the credential `OpenAI` for a request it covers.
fn uses(run: RunId, person: PersonId, number: u64) -> Line {
    let destination = Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    };
    let to = To {
        method: Method::Post,
        host: "api.example.com".to_owned(),
        path: "/v1/chat".to_owned(),
    };
    Line {
        kind: LineKind::Credential {
            need: "OpenAI".to_owned(),
            destination,
            placement: Placement::declared("authorization: Bearer {}"),
            to,
        },
        ..http(run, person, number, "a manifest")
    }
}

/// What was let in before a restore is refused after it, by the rows alone:
/// a home that is restored has nobody in it to be told.
#[tokio::test]
async fn whatever_was_admitted_before_a_restore_is_refused_after_it() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    home.stores(&me, a_key("New bot", "chat", BOT, 1)).await;
    let (channel, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    fill(&home.sanctum, &bob()).await;
    let person = person_of(&me);

    let step = |at: u8, standing| {
        let turn = TurnId::mint(1, [at; 10]);
        home.open.turns.lock().unwrap().insert((turn, 1));
        Caller::Turn(TurnClaim::new(turn, Generation::FIRST, person, standing))
    };
    // By their session, by nothing but the person, and by a chat of theirs.
    let (own, chats) = (step(1, None), step(2, Some(channel)));
    let gate = home.sanctum.gate();
    let mut admitted = Vec::new();
    for caller in [&me, &own, &chats] {
        let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
        admitted.push(Arc::new(call));
    }
    let enters = async |call: &Arc<Admitted<Probe>>| {
        let call = call.clone();
        let entered = home
            .sanctum
            .store()
            .read(move |tx| call.enter(tx).map(drop));
        entered.await.map_err(|why| why.class)
    };
    for call in &admitted {
        assert_eq!(enters(call).await, Ok(()));
    }
    let run = RunId::mint(1, [1; 10]);
    asked_card(home.checks(uses(run, person, 1)).await);

    arca::testkit::declare_restore(home.sanctum.store(), declared());
    let standings = Head::of(sanctum::STANDING_CHANGED);
    let mut told = home.sanctum.store().signal(standings);
    told.borrow_and_update();
    beneath(&home.sanctum).restore(declared()).await.unwrap();
    assert!(told.has_changed().unwrap());
    for call in &admitted {
        assert_eq!(enters(call).await, Err(Class::Unauthenticated));
    }
    let nobody = |answered: Outcome| assert_eq!(why(answered).0, Class::Unauthenticated);
    for caller in [&me, &chats, &chat] {
        nobody(home.probe(caller, raw(json!({}))).await);
    }
    let people = home.sanctum.people();
    let session = people.session(&token, ORIGIN, Ingress::Loopback).await;
    assert_eq!(session.map(drop).unwrap_err().class, Class::Unauthenticated);
    for number in [1, 2] {
        let why = refused(home.checks(uses(run, person, number)).await);
        assert_eq!(why, "no_credential_fits");
    }
    assert!(home.carried().await.is_empty());

    // The person is let in as before, and their own work with them: what
    // refused it was how often their rights had changed.
    assert!(home.probe(&own, raw(json!({}))).await.is_ok());
    assert!(home.signs_in(&alice()).await.is_ok());
}

/// Whatever its person allowed before a restore, once or for good or under
/// their signature, and that was not done, is not done after it: each is
/// asked anew.
#[tokio::test]
async fn what_was_allowed_before_a_restore_allows_nothing_after_it() {
    let home = home();
    let me = home.alice().await;
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let line = |number, by| http(run, person, number, by);
    for (number, by, verdict) in [(1, "code", "allow_once"), (2, "other code", "allow_always")] {
        let card = asked_card(home.checks(line(number, by)).await);
        answer(home.says(&me, card, verdict).await);
    }
    let change = a_key("OpenAI", "api_key", KEY, 1);
    let signed = asked(home.put(&me, raw(change.clone())).await);
    answer(home.signs(&me, &alice(), signed).await);

    arca::testkit::declare_restore(home.sanctum.store(), declared());
    beneath(&home.sanctum).restore(declared()).await.unwrap();
    for (number, by) in [(1, "code"), (2, "other code")] {
        assert_eq!(refused(home.checks(line(number, by)).await), "line_denied");
        asked_card(home.checks(line(number + 2, by)).await);
    }
    let me = home.alice().await;
    let anew = asked(home.put(&me, with(signed, change)).await);
    assert_ne!(anew, signed);
}
