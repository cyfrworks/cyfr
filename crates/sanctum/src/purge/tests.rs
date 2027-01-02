// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an erased athanor had here goes so many rows at a time, all of it and
//! nobody else's, and so do the decisions that were kept long enough.

use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use arca::testkit::{by_hand, opening_in, read_by_hand};
use arca::{Delivery, Shape, Statements};
use prima::{AthanorId, PersonId};

use super::*;
use crate::tables::APART;
use crate::testing::{self, Parts, athanor_of, people};
use crate::{Foundation, Sanctum, deck, door};

/// A home's folder, which goes with the test however it ends.
struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let next = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = format!("sanctum-purge-{}-{next}", std::process::id());
        let folder = std::env::temp_dir().join(name);
        let made = std::fs::DirBuilder::new().mode(0o700).create(&folder);
        made.unwrap();
        Self(folder)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The one value each row of `sql` has.
fn asked(folder: &Path, sql: &str) -> Vec<String> {
    let rows = read_by_hand(folder, sql).into_iter();
    rows.map(|mut row| row.remove(0).1).collect()
}

fn count(folder: &Path, of: &str) -> u64 {
    let counted = asked(folder, &format!("SELECT count(*) FROM {of}"));
    counted[0].parse().unwrap()
}

/// Sanctum over the home in `folder`, and what keeps that open.
fn sanctum(folder: &Path) -> (Sanctum, arca::LeaseKeeper) {
    sanctum_of(folder, Parts::default())
}

fn sanctum_of(folder: &Path, parts: Parts) -> (Sanctum, arca::LeaseKeeper) {
    let opening = opening_in(folder, None, &parts.domains(), &parts.clock);
    let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
    let base = Foundation::new(opening.store, opening.cap);
    (base.open(parts.ports()), opening.lease)
}

/// Has `person` be of the home, with `many` rows in each table that keeps
/// something of an athanor or of its person's.
fn has(folder: &Path, person: PersonId, many: u32) {
    let athanor = athanor_of(person);
    let rows = |table: &str, columns: &str, values: &str| {
        format!(
            "INSERT INTO {table} ({columns})
             WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {many})
             SELECT {values} FROM n;\n"
        )
    };
    let mut sql = format!(
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
             account_log, read_at, paused)
         VALUES ('{person}', 'account of {person}', 0, 'denied', 1, '', 0, 0);
         INSERT INTO sanctum_athanors (athanor_id, person_id, name, state, security_rev)
         VALUES ('{athanor}', '{person}', 'It', 'archived', 1);\n"
    );
    for (table, columns, values) in [
        (
            "sanctum_sessions",
            "session_id, token_hash, person_id, address, signing_kid, ingress, opened_at,
             expires_at, ended",
            format!("'s{athanor}' || i, 't{athanor}' || i, '{person}', '', '', '', 0, 0, 1"),
        ),
        (
            "sanctum_devices",
            "device_kid, device_key, person_id, name, signing_kid, state, at, here_at",
            format!("'d{athanor}' || i, '', '{person}', '', '', 'removed', 0, 0"),
        ),
        (
            "sanctum_standings",
            "standing_id, athanor_id, kind, state, security_rev, made_at",
            format!("'n{athanor}' || i, '{athanor}', 'channel', 'revoked', 1, 0"),
        ),
        (
            "sanctum_channels",
            "standing_id, athanor_id, allow_once, code_tries, label, token_hash",
            format!("'n{athanor}' || i, '{athanor}', 0, 0, '', 'c{athanor}' || i"),
        ),
        (
            "sanctum_vault_entries",
            "entry_id, athanor_id, name, kind, destination, disclosable, preferred, state, revision,
             entered",
            format!("'e{athanor}' || i, '{athanor}', '', 'api_key', '', 0, 0, 'revoked', 1, 1"),
        ),
        (
            "sanctum_vault_envelopes",
            "entry_id, revision, athanor_id, binding, sealed",
            format!("'e{athanor}' || i, 1, '{athanor}', '', ''"),
        ),
        (
            "sanctum_shares",
            "share_id, athanor_id, entry_id, audience_kind, state, made_at",
            format!("'h{athanor}' || i, '{athanor}', '', 'everyone', 'revoked', 0"),
        ),
        (
            "sanctum_share_uses",
            "share_id, person_id, day, athanor_id, uses",
            format!("'h{athanor}' || i, '{person}', i, '{athanor}', 1"),
        ),
        (
            "sanctum_cards",
            "card_id, athanor_id, kind, asker, digest, shown, revision, state, seq",
            format!(
                "'k{athanor}' || i, '{athanor}', 'line', '', '', '', 1, 'spent',
                 (SELECT count(*) FROM sanctum_cards) + i"
            ),
        ),
        (
            "sanctum_card_events",
            "athanor_id, card_id, revision, state",
            format!("'{athanor}', 'k{athanor}' || i, 1, 'spent'"),
        ),
        (
            "sanctum_answers",
            "answer_id, athanor_id, caller, line, kind, named, about",
            format!("'a{athanor}' || i, '{athanor}', '', i, '', '', ''"),
        ),
        (
            "sanctum_disclosures",
            "athanor_id, recipient, entry_id, revision, field, at",
            format!("'{athanor}', 'r{athanor}' || i, 'e{athanor}' || i, 1, '', 0"),
        ),
    ] {
        sql.push_str(&rows(table, columns, &values));
    }
    by_hand(folder, &sql);
}

/// Every table that says whose athanor a row is, but for the athanors' own.
fn of_an_athanor(folder: &Path) -> Vec<&'static str> {
    let names = |table: &&str| {
        let columns =
            format!("SELECT count(*) FROM pragma_table_info('{table}') WHERE name = 'athanor_id'");
        asked(folder, &columns) == ["1"]
    };
    let tables = crate::DOMAIN.tables.iter().map(|table| table.name);
    let mut named: Vec<_> = tables.filter(names).collect();
    named.retain(|table| *table != "sanctum_athanors");
    named
}

/// How many rows the home has of `athanor` and of its `person`, in each table
/// that says so.
fn kept(folder: &Path, athanor: AthanorId, person: PersonId) -> Vec<(&'static str, u64)> {
    let mut kept = Vec::new();
    for table in of_an_athanor(folder) {
        let of = format!("{table} WHERE athanor_id = '{athanor}'");
        kept.push((table, count(folder, &of)));
    }
    for table in ["sanctum_sessions", "sanctum_devices"] {
        let of = format!("{table} WHERE person_id = '{person}'");
        kept.push((table, count(folder, &of)));
    }
    kept
}

/// All the rows Sanctum has of anyone's.
fn rows(folder: &Path) -> u64 {
    let tables = crate::DOMAIN.tables.iter();
    let own = tables.filter(|table| table.scope == arca::TableScope::Security);
    own.map(|table| count(folder, table.name)).sum()
}

#[tokio::test]
async fn an_erased_athanor_goes_so_many_rows_at_a_time_and_whole() {
    const MANY: u32 = 700;
    let folder = Folder::new();
    let folder = folder.0.as_path();
    let (sanctum, _lease) = sanctum(folder);
    let [gone, stays, _] = people().seated;
    has(folder, gone, MANY);
    has(folder, stays, 3);
    let others = kept(folder, athanor_of(stays), stays);
    let all = kept(folder, athanor_of(gone), gone);
    assert!(all.len() >= 12, "{all:?}");
    for (table, count) in &all {
        assert!(*count >= u64::from(MANY), "{table} has {count}");
    }

    testing::purging(&sanctum, gone).await;
    let there = format!("sanctum_athanors WHERE athanor_id = '{}'", athanor_of(gone));
    let (mut left, mut commits) = (rows(folder), 0);
    loop {
        let delivered = testing::erase(&sanctum).await.unwrap();
        let now = rows(folder);
        commits += 1;
        match delivered {
            Delivery::More(_) => {
                assert_eq!(left - now, BATCH, "the commit {commits}");
                assert_eq!(count(folder, &there), 1, "it goes last");
            }
            Delivery::Passed(_) => {
                assert!(left - now <= BATCH, "{} went at once", left - now);
                break;
            }
            other => panic!("{other:?}"),
        }
        left = now;
    }
    assert!(commits > 12 * u64::from(MANY) / BATCH);

    assert_eq!(count(folder, &there), 0);
    for (table, count) in kept(folder, athanor_of(gone), gone) {
        assert_eq!(count, 0, "{table}");
    }
    assert_eq!(kept(folder, athanor_of(stays), stays), others);
    // The door knows them still.
    let known = format!("sanctum_people WHERE person_id = '{gone}'");
    assert_eq!(count(folder, &known), 1);
}

/// Whoever is asked something while another's athanor is being erased is asked
/// it at a place no card had before, however much of that is gone by then:
/// whoever reads on from the last there was is told of it.
#[tokio::test]
async fn a_card_that_is_raised_while_an_athanor_is_erased_has_a_place_of_its_own() {
    let [gone, stays, _] = people().seated;
    // While its changes to cards go, as soon as they are gone and its cards
    // are not, and once all of it is.
    for commits in [1, 2, 3, usize::MAX] {
        let folder = Folder::new();
        let folder = folder.0.as_path();
        let (sanctum, _lease) = sanctum(folder);
        // The last changes to any card are to those that go.
        has(folder, stays, 3);
        has(folder, gone, 700);
        let last = APART + 703;
        by_hand(
            folder,
            &format!("INSERT INTO sanctum_card_places VALUES (1, {last})"),
        );
        testing::purging(&sanctum, gone).await;
        for _ in 0..commits {
            let delivered = testing::erase(&sanctum).await.unwrap();
            if matches!(delivered, Delivery::Passed(_)) {
                assert_eq!(commits, usize::MAX);
                break;
            }
        }
        let core = sanctum.core.clone();
        let raised = sanctum.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows_mut(tx);
            let mut card = testing::a_card(0, athanor_of(stays));
            deck::raise(&rows, &mut card)?;
            Ok::<_, Refusal>(card.seq)
        });
        assert_eq!(raised.await, Ok(2 * APART), "after {commits} commits");
    }
}

/// `many` decisions, from the number `from` on, each of the time `at`.
fn decides(folder: &Path, from: u64, many: usize, at: u64) {
    let last = from + many as u64 - 1;
    by_hand(
        folder,
        &format!(
            "INSERT INTO sanctum_decisions (decision_id, person_id, named, stream, admitted, at)
             WITH RECURSIVE n (i) AS (SELECT {from} UNION ALL SELECT i + 1 FROM n WHERE i < {last})
             SELECT i, '', '', 0, 1, {at} FROM n;
             UPDATE sanctum_decision_places SET last = {last} WHERE person_id = '';"
        ),
    );
}

/// The old decisions go so many in one commit, from behind however many are
/// still being answered, and those and the young ones stay.
#[tokio::test]
async fn the_decisions_that_were_kept_long_enough_go_so_many_at_a_time() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    let parts = Parts::default();
    let clock = parts.clock.clone();
    let (sanctum, _lease) = sanctum_of(folder, parts);
    let (core, batch) = (sanctum.core.clone(), BATCH as usize);
    let made = clock.now().0;
    decides(folder, 1, 3 * batch, made);
    decides(folder, 3 * batch as u64 + 1, 7, made + 1);
    let at_work = 1..=BATCH + 1;
    let working: Vec<_> = at_work
        .clone()
        .map(|id| core.at_work.begin(RecordId(id)))
        .collect();
    clock.advance_ms(IDEMPOTENCY_RETENTION_MS);

    let held = core.clone();
    let first = core.store.write(Lane::Control, move |tx| {
        let over = over(&held, &held.rows_mut(tx), tx.now().0)?;
        Ok::<_, Refusal>(over)
    });
    let expected: Vec<_> = (BATCH + 2..=2 * BATCH + 1).collect();
    assert_eq!(first.await.unwrap(), expected);
    // A home that is closing begins none of it.
    let (closes, token) = Token::new();
    closes.cancel();
    assert_eq!(forget(&core, &token).await, Ok(0));
    assert_eq!(testing::forget(&sanctum).await, 2 * batch - 1);
    let left = asked(folder, "SELECT decision_id FROM sanctum_decisions");
    let stay = at_work.chain(3 * BATCH + 1..=3 * BATCH + 7);
    assert_eq!(left, stay.map(|id| id.to_string()).collect::<Vec<_>>());

    // They were interrupted: nobody is answering them any more.
    drop(working);
    assert_eq!(testing::forget(&sanctum).await, batch + 1);
    assert_eq!(count(folder, "sanctum_decisions"), 7);
}

/// Invitations whose time is up go, however many they are, and those that wait
/// stay. Nothing is taken away with them: they let nobody in.
#[tokio::test]
async fn the_invitations_whose_time_is_up_go_and_those_that_wait_stay() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    let parts = Parts::default();
    let clock = parts.clock.clone();
    let (sanctum, _lease) = sanctum_of(folder, parts);
    let core = sanctum.core.clone();
    let by = PersonId::mint(1, [1; 10]);
    testing::resident(&sanctum, by).await;
    let invites = async |many: u64| {
        let held = core.clone();
        let invited = core.store.write(Lane::Normal, move |tx| {
            (0..many).try_for_each(|_| door::invite(&held, tx, by, "Bob").map(drop))
        });
        invited.await.unwrap();
    };
    invites(BATCH + 1).await;
    clock.advance_ms(door::INVITATION_MS - 1);
    invites(2).await;
    let token = Token::default();
    assert_eq!(lapse(&core, &token).await, Ok(0));
    clock.advance_ms(1);
    let taken = core.store.mark().await.unwrap().authority_rev;
    assert_eq!(lapse(&core, &token).await, Ok(BATCH + 1));
    assert_eq!(count(folder, "sanctum_door"), 2);
    let after = core.store.mark().await.unwrap().authority_rev;
    assert_eq!(after, taken);
}

/// Makes `folder` the home of a release that had the first `many` of these
/// migrations, the tables that have gone since, and none of the tables of
/// `later`.
async fn was(folder: &Path, parts: &Parts, many: usize, later: &[&str]) {
    let gone = ["sanctum_frames", "sanctum_rates"].map(|name| arca::Table {
        name,
        scope: arca::TableScope::Security,
    });
    let tables = crate::DOMAIN.tables.iter().copied();
    let tables = tables.filter(|table| !later.contains(&table.name));
    let release = arca::DomainSpec {
        tables: Vec::leak(tables.chain(gone).collect()),
        statements: &[],
        migrations: &crate::DOMAIN.migrations[..many],
        ..crate::DOMAIN
    };
    let opening = opening_in(folder, None, &[release], &parts.clock).unwrap();
    opening.lease.release().await.unwrap();
}

/// A home that had decisions before their numbers were counted goes on after
/// the last of them, and tells each person theirs by numbers of their own, in
/// the order they stood in.
#[tokio::test]
async fn the_numbers_of_decisions_go_on_from_the_last_there_was() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    let parts = Parts::default();
    was(
        folder,
        &parts,
        2,
        &["sanctum_decision_places", "sanctum_names", "sanctum_ways"],
    )
    .await;
    by_hand(
        folder,
        "INSERT INTO sanctum_decisions (decision_id, person_id, named, stream, digest, bytes,
             keyed, admitted, at, answer_bytes)
         VALUES (3, 'a', '', 0, '', 0, 0, 1, 0, 0), (7, 'b', '', 0, '', 0, 0, 1, 0, 0),
             (19, 'a', '', 0, '', 0, 0, 1, 0, 0), (41, 'b', '', 0, '', 0, 0, 1, 0, 0)",
    );
    let (sanctum, _lease) = sanctum_of(folder, parts);
    assert_eq!(testing::last_decision(&sanctum).await, 41);
    let places = "SELECT person_id || place FROM sanctum_decisions ORDER BY decision_id";
    assert_eq!(asked(folder, places), ["a1", "b1", "a2", "b2"]);
    let last = "SELECT person_id || last FROM sanctum_decision_places ORDER BY person_id";
    assert_eq!(asked(folder, last), ["41", "a2", "b2"]);
}

/// A home that had frames keeps the cards none of them raised, with what
/// became of each, and the shares of keys. One of a bundle ends, since nobody
/// can use it.
#[tokio::test]
async fn a_home_that_had_frames_keeps_all_that_was_not_of_one() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    let parts = Parts::default();
    was(folder, &parts, 3, &["sanctum_names", "sanctum_ways"]).await;
    by_hand(
        folder,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
             account_log, read_at, paused)
         VALUES ('me', 'mine', 1, 'admitted', 1, '', 0, 0);
         INSERT INTO sanctum_athanors (athanor_id, person_id, name, state, security_rev)
         VALUES ('home', 'me', 'It', 'live', 1);
         INSERT INTO sanctum_sessions (session_id, token_hash, person_id, address, signing_kid,
             ingress, opened_at, expires_at, ended)
         VALUES ('here', '', 'me', '', '', '', 0, 0, 0);
         INSERT INTO sanctum_frames (frame_id, person_id, athanor_id, session_id, entry,
             manifest, binding, expires_at, state)
         VALUES ('frame', 'me', 'home', 'here', '', '', '', 0, 'open');
         INSERT INTO sanctum_cards (card_id, athanor_id, kind, asker, digest, shown, stored_call,
             frame, revision, state, seq)
         VALUES ('line', 'home', 'line', '', '', '', NULL, NULL, 0, 'open', 1),
             ('request', 'home', 'frame_request', '', '', '', '{}', 'frame', 0, 'open', 2),
             ('signed', 'home', 'fresh_confirmation', '', '', '', '{}', 'frame', 0, 'open', 3);
         INSERT INTO sanctum_card_events (seq, athanor_id, card_id, revision, state)
         VALUES (1, 'home', 'line', 0, 'open'), (2, 'home', 'request', 0, 'open'),
             (3, 'home', 'signed', 0, 'open');
         INSERT INTO sanctum_shares (share_id, athanor_id, subject_kind, subject, audience_kind,
             state, made_at)
         VALUES ('key', 'home', 'entry', 'api_key', 'everyone', 'live', 0),
             ('bundle', 'home', 'entry', 'bundle', 'everyone', 'live', 0),
             ('reagent', 'home', 'reagent', '', 'everyone', 'live', 0),
             ('tincture', 'home', 'tincture', '', 'everyone', 'live', 0);
         INSERT INTO sanctum_vault_entries (entry_id, athanor_id, name, kind, destination,
             disclosable, preferred, state, revision, entered)
         SELECT kind, 'home', kind, kind, '', 0, 0, 'live', 1, 1
             FROM (SELECT 'api_key' AS kind UNION ALL SELECT 'bundle');
         INSERT INTO sanctum_share_uses (share_id, person_id, day, athanor_id, uses)
         VALUES ('key', 'me', 1, 'home', 1), ('reagent', 'me', 1, 'home', 1),
             ('tincture', 'me', 1, 'home', 1);",
    );
    drop(sanctum_of(folder, parts));
    let frames = "SELECT count(*) FROM sqlite_schema WHERE tbl_name = 'sanctum_frames'";
    assert_eq!(asked(folder, frames), ["0"]);
    for (table, left) in [
        ("sanctum_cards", "line"),
        ("sanctum_card_events", "line"),
        ("sanctum_shares WHERE state = 'live'", "key"),
        ("sanctum_shares WHERE state = 'revoked'", "bundle"),
        ("sanctum_share_uses", "key"),
    ] {
        let id = if table.contains("card") {
            "card_id"
        } else {
            "share_id"
        };
        let ids = asked(folder, &format!("SELECT {id} FROM {table}"));
        assert_eq!(ids, [left], "{table}");
    }
    let of_a_frame = "SELECT name FROM pragma_table_info('sanctum_cards')
         WHERE name IN ('stored_call', 'came_to', 'frame')";
    assert_eq!(asked(folder, of_a_frame), Vec::<String>::new());
}

/// What a share ends by is found by a key as well: somebody's live shares
/// without those they ended, those with one thread without the others, and the
/// answers that name a share without anybody else's.
#[test]
fn what_a_share_ends_by_is_found_by_key() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    drop(sanctum(folder));
    for (name, key) in [
        ("LIVE_SHARES_OF", "sanctum_shares_by_state"),
        ("LIVE_SHARES_WITH", "sanctum_shares_by_state"),
        ("DROP_ANSWERS_BY_SHARE", "sanctum_answers_by_share"),
    ] {
        for step in steps_of(folder, name) {
            assert!(
                step.starts_with("SEARCH") && step.contains(key),
                "{name}: {step}"
            );
        }
    }
}

/// A session keeps its row once it has ended. What a home asks of them as it opens it
/// asks of those alone that have not, so that no history keeps it from opening.
#[test]
fn what_ends_with_an_address_is_looked_for_among_what_goes_on() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    drop(sanctum(folder));
    for name in [
        "SIGNED_IN_AT",
        "END_SESSIONS_AT",
        "SESSIONS_OVER",
        "END_SESSIONS_OVER",
    ] {
        let steps = steps_of(folder, name);
        assert_eq!(steps.len(), 1, "{name}: {steps:?}");
        assert!(steps[0].contains("sanctum_sessions_going_on"), "{steps:?}");
    }
}

/// How the home of `folder` goes about the statement `name`, step by step.
fn steps_of(folder: &Path, name: &str) -> Vec<String> {
    let mut statements = SanctumTables::ALL.iter();
    let statement = statements.find(|it| it.name == name).unwrap();
    let mut asked = match &statement.shape {
        Shape::Query { sql } => (*sql).to_owned(),
        Shape::Delete { table, condition } => format!("DELETE FROM {table} WHERE {condition}"),
        Shape::Update {
            table,
            set,
            condition,
        } => format!("UPDATE {table} SET {set} WHERE {condition}"),
        Shape::Insert { .. } | Shape::Search { .. } => panic!("{name} is none of these"),
    };
    for param in [
        ":athanor_id",
        ":shared_thread_id",
        ":share",
        ":address",
        ":now",
    ] {
        asked = asked.replace(param, "'1'");
    }
    let plan = read_by_hand(folder, &format!("EXPLAIN QUERY PLAN {asked}"));
    let steps = plan.into_iter().flatten();
    let steps = steps.filter(|(column, _)| column == "detail");
    steps.map(|(_, step)| step).collect()
}

/// However much the home has of others, a batch looks at the rows it deletes
/// alone: they are found by a key, and so is whatever refers to one of them.
#[test]
fn what_is_erased_is_found_by_key() {
    let folder = Folder::new();
    let folder = folder.0.as_path();
    drop(sanctum(folder));
    let mut erased = Vec::new();
    for statement in SanctumTables::ALL {
        let whole = ["DROP_ATHANOR", "DROP_THREAD"].contains(&statement.name);
        let erases = whole || statement.name.starts_with("PURGE_");
        let Shape::Delete { table, condition } = &statement.shape else {
            continue;
        };
        if !erases {
            continue;
        }
        erased.push(*table);
        // It is planned whatever it is given.
        let mut condition = (*condition).to_owned();
        for param in [":athanor_id", ":person_id", ":shared_thread_id", ":most"] {
            condition = condition.replace(param, "1");
        }
        let plan = format!("EXPLAIN QUERY PLAN DELETE FROM {table} WHERE {condition}");
        for step in read_by_hand(folder, &plan) {
            let (_, step) = step.into_iter().find(|(name, _)| name == "detail").unwrap();
            assert!(!step.starts_with("SCAN"), "{}: {step}", statement.name);
        }
    }
    assert!(erased.len() >= 16, "{erased:?}");
    for table in crate::DOMAIN.tables {
        let unfound = format!(
            "SELECT f.\"table\" FROM pragma_foreign_key_list('{0}') f WHERE NOT EXISTS (
                 SELECT 1 FROM pragma_index_list('{0}') i JOIN pragma_index_info(i.name) c
                 WHERE i.partial = 0 AND c.seqno = 0 AND c.name = f.\"from\")",
            table.name
        );
        let mut unfound = asked(folder, &unfound);
        unfound.retain(|of| erased.contains(&of.as_str()));
        assert_eq!(unfound, Vec::<String>::new(), "{} refers to", table.name);
    }
}
