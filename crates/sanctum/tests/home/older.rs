// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that was made before one of its migrations, opened as it is now:
//! what that migration takes away is gone, and all else is as it was.

use std::collections::HashMap;

use arca::testkit::{by_hand, clock, read_by_hand};
use arca::{Table, TableScope};

use super::restore::closed;
use super::*;

/// Sanctum's domain as its first `many` migrations leave a home, with the
/// tables that are `gone` since. It is written to by hand alone, and has no
/// statement of now's: those are of tables as they are now.
fn before(many: usize, gone: &[&'static str]) -> DomainSpec {
    let now = sanctum::DOMAIN;
    let gone = gone.iter().map(|&name| Table {
        name,
        scope: TableScope::Security,
    });
    let migrations = &now.migrations[..many];
    // A table that a later one makes was not there yet.
    let is_made = |table: &Table| migrations.iter().any(|it| it.sql.contains(table.name));
    let kept = now.tables.iter().copied().filter(is_made);
    DomainSpec {
        migrations,
        tables: kept.chain(gone).collect::<Vec<_>>().leak(),
        statements: &[],
        ..now
    }
}

/// Opens the home in `folder` as `domain` has it, and closes it.
async fn opens(folder: &Folder, clock: &Clock, domain: DomainSpec) {
    let opening = opening_in(&folder.0, None, &[domain], clock);
    let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
    drop((opening.store, opening.cap));
    opening.lease.release().await.unwrap();
}

/// What each row of `table` has under `column`, in order.
fn named(folder: &Folder, column: &str, table: &str) -> Vec<String> {
    let sql = format!("SELECT {column} AS named FROM {table} ORDER BY named");
    let rows = read_by_hand(&folder.0, &sql).into_iter();
    rows.map(|mut row| row.remove(0).1).collect()
}

/// One of each kind of card there was, two of them a frame's; a share of each
/// kind of thing, used once; an answer that names each share, or none; and a
/// decision, with how often its caller called.
const HELD: &str = "
    INSERT INTO sanctum_people VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
    INSERT INTO sanctum_athanors VALUES ('ath', 'usr', 'Mine', 'live', 1, NULL);
    INSERT INTO sanctum_sessions VALUES ('ses', 'hash', 'usr', '', '', 'loopback', NULL, 1, 2, 0);
    INSERT INTO sanctum_frames
        VALUES ('frm', 'usr', 'ath', 'ses', 't:local.a:1.0.0', '', '', NULL, 2, 'open');
    INSERT INTO sanctum_cards (card_id, athanor_id, kind, asker, digest, shown, stored_call,
            frame, revision, state, seq)
        VALUES ('line', 'ath', 'line', 'run', '', '{}', NULL, NULL, 0, 'open', 1),
               ('request', 'ath', 'frame_request', 'frm', '', '{}', '{}', 'frm', 0, 'open', 2),
               ('signed', 'ath', 'fresh_confirmation', 'frm', '', '{}', '{}', 'frm', 1, 'settled', 3),
               ('fresh', 'ath', 'fresh_confirmation', 'usr', '', '{}', NULL, NULL, 0, 'open', 4);
    INSERT INTO sanctum_card_events (seq, athanor_id, card_id, revision, state)
        SELECT seq, athanor_id, card_id, revision, state FROM sanctum_cards;
    INSERT INTO sanctum_shares
        VALUES ('of-key', 'ath', 'entry', 'ent', 'everyone', NULL, NULL, NULL, 'live', 1),
               ('of-page', 'ath', 'tincture', 't:local.a', 'everyone', NULL, NULL, NULL, 'live', 1),
               ('of-code', 'ath', 'reagent', 'r:local.a', 'everyone', NULL, NULL, NULL, 'live', 1);
    INSERT INTO sanctum_share_uses SELECT share_id, 'usr', 1, 'ath', 1 FROM sanctum_shares;
    INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, verdict, share,
            named, about)
        SELECT share_id, 'ath', '', share_id, 'credential', 'allow', share_id, 'Your Aqua', ''
        FROM sanctum_shares
        UNION ALL SELECT 'none', 'ath', '', 'none', 'http', 'allow', NULL, 'Your Aqua', '';
    INSERT INTO sanctum_rates VALUES ('usr', 'call_write', 1, 1);
    INSERT INTO sanctum_decisions (decision_id, person_id, named, stream, digest, bytes, keyed,
            admitted, at, answer_bytes)
        VALUES (1, 'usr', 'door.list', 0, '', 0, 0, 1, 1, 0);";

#[tokio::test]
async fn a_home_from_when_frames_were_opened_keeps_all_that_was_not_a_frames() {
    let (folder, clock) = (Folder::new(), clock());
    let named = |column: &str, table: &str| named(&folder, column, table);
    let had = before(3, &["sanctum_frames", "sanctum_rates"]);
    opens(&folder, &clock, had).await;
    by_hand(&folder.0, HELD);
    assert_eq!(named("card_id", "sanctum_cards").len(), 4);

    opens(&folder, &clock, sanctum::DOMAIN).await;
    for table in ["sanctum_cards", "sanctum_card_events"] {
        assert_eq!(named("card_id", table), ["fresh", "line"], "{table}");
    }
    // What is shared is a key alone, whatever was before.
    for table in ["sanctum_shares", "sanctum_share_uses"] {
        assert_eq!(named("share_id", table), ["of-key"], "{table}");
    }
    let answers = named("answer_id", "sanctum_answers");
    assert_eq!(answers, ["none", "of-key"]);
    assert_eq!(named("session_id", "sanctum_sessions"), ["ses"]);
    // It stands for one call, as every decision did.
    assert_eq!(named("more", "sanctum_decisions"), ["0"]);
    let gone = "sqlite_schema WHERE name LIKE '%frame%' OR name LIKE '%rates%'";
    assert_eq!(named("name", gone), [] as [String; 0]);
}

/// An owner, who sits in one open thread, was taken out of another and has a
/// seat still in one that closed. They share a key with each, with a person and
/// with everyone, and shared it once more until they ended that. Somebody
/// allowed each for good.
const LEFT: &str = "
    INSERT INTO sanctum_people VALUES ('own', 'hers', 1, 'admitted', 1, '', 0, 0),
        ('oth', 'his', 0, 'admitted', 1, '', 0, 0);
    INSERT INTO sanctum_athanors VALUES ('ath', 'own', 'Hers', 'live', 1, NULL),
        ('his', 'oth', 'His', 'live', 1, NULL);
    INSERT INTO sanctum_shared_threads (shared_thread_id, kind, title, creator, state, audience_rev,
            security_rev, closed_at)
        VALUES ('sits', 'group', '', 'own', 'open', 1, 1, NULL),
               ('gone', 'group', '', 'own', 'open', 1, 1, NULL),
               ('shut', 'group', '', 'own', 'closed', 1, 1, 1);
    INSERT INTO sanctum_seats (shared_thread_id, person_id, aqua_listens, archived, seated_at, since)
        VALUES ('sits', 'own', 0, 0, 1, 1), ('sits', 'oth', 0, 0, 1, 1), ('gone', 'oth', 0, 0, 1, 1),
               ('shut', 'own', 0, 0, 1, 1);
    INSERT INTO sanctum_shares
        VALUES ('with-sits', 'ath', 'entry', 'ent', 'thread', 'sits', NULL, NULL, 'live', 1),
               ('with-gone', 'ath', 'entry', 'ent', 'thread', 'gone', NULL, NULL, 'live', 1),
               ('with-shut', 'ath', 'entry', 'ent', 'thread', 'shut', NULL, NULL, 'live', 1),
               ('with-one', 'ath', 'entry', 'ent', 'person', 'oth', NULL, NULL, 'live', 1),
               ('with-all', 'ath', 'entry', 'ent', 'everyone', NULL, NULL, NULL, 'live', 1),
               ('ended', 'ath', 'entry', 'ent', 'everyone', NULL, NULL, NULL, 'revoked', 1);
    INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, verdict, share,
            named, about)
        SELECT share_id, 'his', '', share_id, 'credential', 'allow', share_id, 'Your Aqua', ''
        FROM sanctum_shares
        UNION ALL SELECT 'none', 'his', '', 'none', 'http', 'allow', NULL, 'Your Aqua', '';";

/// A share that lost its owner's seat before that ended it ends as the home is
/// opened, with what was allowed by it: it is not back once they sit there
/// again. All that somebody can use goes on.
#[tokio::test]
async fn a_home_whose_owners_left_their_threads_ends_what_they_shared_there() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(4, &["sanctum_rates"])).await;
    by_hand(&folder.0, LEFT);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let states = |state: &str| {
        let of = format!("sanctum_shares WHERE state = '{state}'");
        named(&folder, "share_id", &of)
    };
    assert_eq!(states("live"), ["with-all", "with-one", "with-sits"]);
    assert_eq!(states("revoked"), ["ended", "with-gone", "with-shut"]);
    let answers = named(&folder, "answer_id", "sanctum_answers");
    assert_eq!(answers, ["none", "with-all", "with-one", "with-sits"]);
}

/// Three people who share a key with everyone: one whose account is closed, one
/// whose account could not be read for too long, and one who is here. Somebody
/// allowed each for good.
const CLOSED: &str = "
    INSERT INTO sanctum_people VALUES ('closed', 'hers', 0, 'admitted', 1, '', 0, 2),
        ('waits', 'theirs', 0, 'admitted', 1, '', 7, 2), ('here', 'his', 1, 'admitted', 1, '', 7, 0);
    INSERT INTO sanctum_athanors SELECT person_id, person_id, '', 'live', 1, NULL
        FROM sanctum_people;
    INSERT INTO sanctum_shares SELECT person_id, person_id, 'entry', 'ent', 'everyone', NULL, NULL,
        NULL, 'live', 1 FROM sanctum_people;
    INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, verdict, share,
            named, about)
        SELECT share_id, 'here', '', share_id, 'credential', 'allow', share_id, 'Your Aqua', ''
        FROM sanctum_shares;";

/// What somebody shared whose account was closed before that ended it ends as
/// the home is opened, with what was allowed by it: it is not back once the
/// account is open again. An account that only waits to be read loses nothing.
#[tokio::test]
async fn a_home_with_a_closed_account_ends_what_its_person_shared() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(5, &["sanctum_rates"])).await;
    by_hand(&folder.0, CLOSED);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let live = "sanctum_shares WHERE state = 'live'";
    assert_eq!(named(&folder, "share_id", live), ["here", "waits"]);
    let ended = "sanctum_shares WHERE state = 'revoked'";
    assert_eq!(named(&folder, "share_id", ended), ["closed"]);
    let answers = named(&folder, "answer_id", "sanctum_answers");
    assert_eq!(answers, ["here", "waits"]);
}

/// Two owners who share a key by name with whoever was removed, whose account is
/// closed, whose account is only waited for, and who is here; and one of them
/// with a thread and with everyone. One more was ended before. Somebody allowed
/// each for good.
const NAMED: &str = "
    INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev, account_log,
            read_at, paused)
        VALUES ('own', 'hers', 1, 'admitted', 1, '', 7, 0), ('gone', 'his', 0, 'denied', 2, '', 7, 0),
               ('closed', 'theirs', 0, 'admitted', 1, '', 0, 2),
               ('waits', 'its', 0, 'admitted', 1, '', 7, 2), ('here', 'one', 0, 'admitted', 1, '', 7, 0);
    INSERT INTO sanctum_athanors
        VALUES ('own', 'own', '', 'live', 1, NULL), ('here', 'here', '', 'live', 1, NULL);
    INSERT INTO sanctum_shares (share_id, athanor_id, entry_id, audience_kind, audience, state,
            made_at)
        SELECT 'own-' || person_id, 'own', 'ent', 'person', person_id, 'live', 1
        FROM sanctum_people WHERE person_id <> 'own'
        UNION ALL VALUES ('here-gone', 'here', 'ent', 'person', 'gone', 'live', 1),
               ('thread', 'own', 'ent', 'thread', 'sth', 'live', 1),
               ('all', 'own', 'ent', 'everyone', NULL, 'live', 1),
               ('before', 'own', 'ent', 'person', 'gone', 'revoked', 1);
    INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, verdict, share,
            named, about)
        SELECT share_id, 'here', '', share_id, 'credential', 'allow', share_id, 'Your Aqua', ''
        FROM sanctum_shares WHERE state = 'live'
        UNION ALL SELECT 'none', 'here', '', 'none', 'http', 'allow', NULL, 'Your Aqua', '';";

/// What was shared by name with somebody who went before that ended it ends as
/// the home is opened, whoever shared it, with what was allowed by it: it is not
/// back once they are. All that somebody can use goes on.
#[tokio::test]
async fn a_home_that_somebody_was_removed_from_ends_what_was_shared_with_them_by_name() {
    let (folder, clock) = (Folder::new(), clock());
    let says = |it: &arca::Migration| it.sql.contains("audience_kind = 'person'");
    let had = sanctum::DOMAIN.migrations.iter().position(says).unwrap();
    opens(&folder, &clock, before(had, &[])).await;
    by_hand(&folder.0, NAMED);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    // Each at its revision, which rises as it ends.
    let states = |state: &str| {
        let of = format!("sanctum_shares WHERE state = '{state}'");
        named(&folder, "share_id || ' ' || revision", &of)
    };
    let stay = ["all", "own-here", "own-waits", "thread"];
    assert_eq!(states("live"), stay.map(|share| format!("{share} 1")));
    let ended = ["before 1", "here-gone 2", "own-closed 2", "own-gone 2"];
    assert_eq!(states("revoked"), ended);
    let answers = named(&folder, "answer_id", "sanctum_answers");
    assert_eq!(answers, ["all", "none", "own-here", "own-waits", "thread"]);
}

/// Of whose account was closed before that was written down, nobody can say
/// when. All they had asked for by the time this home opens was before it; of
/// whoever is only waited for, and of whoever is read, nothing is over.
#[tokio::test]
async fn a_home_with_a_closed_account_knows_that_all_there_was_came_before() {
    let (folder, clock) = (Folder::new(), clock());
    let says = |it: &arca::Migration| it.sql.contains("ADD COLUMN closed_after");
    let had = sanctum::DOMAIN.migrations.iter().position(says).unwrap();
    opens(&folder, &clock, before(had, &[])).await;
    let people = "INSERT INTO sanctum_people VALUES
        ('gone', 'hers', 0, 'admitted', 1, '', 0, 2),
        ('late', 'his', 0, 'admitted', 1, '', 5, 2),
        ('read', 'theirs', 0, 'admitted', 1, '', 5, 0);";
    by_hand(&folder.0, people);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let closed = "person_id || ' ' || coalesce(closed_after, 'never')";
    let closed = named(&folder, closed, "sanctum_people");
    assert_eq!(closed, ["gone 0", "late never", "read never"]);
}

/// A key, an account, one that its person asks for again, and one that was
/// never made: the last two wait for them at its provider's page.
const STORED: &str = "
    INSERT INTO sanctum_people VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0, NULL);
    INSERT INTO sanctum_athanors VALUES ('ath', 'usr', 'Mine', 'live', 1, NULL);
    INSERT INTO sanctum_vault_entries (entry_id, athanor_id, name, kind, destination,
            disclosable, preferred, state, revision, entered, grant_hash, grant_attempt,
            grant_asked, grant_expires_at)
        VALUES ('key', 'ath', 'Key', 'api_key', '{}', 0, 0, 'live', 1, 1, NULL, NULL, NULL, NULL),
               ('account', 'ath', 'Mail', 'oauth', '{}', 0, 0, 'live', 1, 1, NULL, NULL, NULL, NULL),
               ('again', 'ath', 'Files', 'oauth', '{}', 0, 0, 'live', 2, 2, 'a', 'b', '{}', 9),
               ('never', 'ath', 'Tools', 'oauth', '{}', 0, 0, 'authorizing', 1, 1, 'c', 'd', '{}', 9);";

/// What was stored before a credential said where in a request it goes is
/// there still, and says that it goes in none. What its person was asked at a
/// provider's page is asked again.
#[tokio::test]
async fn a_credential_from_before_it_had_a_place_in_a_request_has_none() {
    let (folder, clock) = (Folder::new(), clock());
    let says = |it: &arca::Migration| it.sql.contains("ADD COLUMN placement");
    let had = sanctum::DOMAIN.migrations.iter().position(says).unwrap();
    opens(&folder, &clock, before(had, &[])).await;
    by_hand(&folder.0, STORED);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let kept = "SELECT entry_id, state, ifnull(placement, 'none') AS placement,
        ifnull(grant_hash, 'none') AS grant_hash
        FROM sanctum_vault_entries ORDER BY entry_id";
    let kept = read_by_hand(&folder.0, kept).into_iter();
    let kept: Vec<Vec<String>> = kept
        .map(|row| row.into_iter().map(|(_, value)| value).collect())
        .collect();
    let live = |entry: &str| [entry, "live", "none", "none"].map(str::to_owned).to_vec();
    assert_eq!(kept, ["account", "again", "key"].map(live));
}

/// What a run asked and was always allowed, by the version that asked; what an
/// Aqua was, any reagent, and a program by its person's signature; and a card of
/// each, two of them a run's that is over and one's that goes on.
const OF_A_VERSION: &str = "
    INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
            account_log, read_at, paused)
        VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
    INSERT INTO sanctum_athanors VALUES ('ath', 'usr', 'Mine', 'live', 1, NULL);
    INSERT INTO sanctum_answers (answer_id, athanor_id, caller, line, kind, verdict, named,
            about, definition)
        VALUES ('of-version', 'ath', 'sha256:1', 'http:a', 'http', 'allow', 'r:local.a:1.0.0', '', NULL),
               ('denied', 'ath', 'sha256:2', 'http:a', 'http', 'deny', 'Your Aqua', '', NULL),
               ('of-aqua', 'ath', 'sha256:2', 'tool:a', 'tool', 'allow', 'Your Aqua', '', NULL),
               ('of-any', 'ath', 'any', 'ask:a', 'ask', 'allow', 'Any reagent', '', NULL),
               ('signed', 'ath', 'sha256:3', 'secret:a', 'secret', 'allow', 'Program a', '', 'program:a');
    INSERT INTO sanctum_cards (card_id, athanor_id, kind, asker, digest, manifest, shown,
            revision, state, seq)
        VALUES ('left-a', 'ath', 'line', 'run:1:1', '', 'sha256:1', '{}', 1, 'left', 5),
               ('of-turn', 'ath', 'line', 'turn:1', '', 'sha256:2', '{}', 1, 'left', 6),
               ('goes-on', 'ath', 'line', 'run:2:1', '', 'sha256:1', '{}', 0, 'open', 7),
               ('left-b', 'ath', 'ask', 'run:3:1', '', 'sha256:1', '{}', 1, 'left', 8);
    INSERT INTO sanctum_card_events (seq, athanor_id, card_id, revision, state)
        SELECT seq, athanor_id, card_id, revision, state FROM sanctum_cards;
    INSERT INTO sanctum_card_places VALUES (1, 9);";

/// What one version was always allowed is allowed to no tool, and is asked about
/// again. What a run that is over waits for could not be allowed by its card any
/// more: it is withdrawn, as a change of its own that whoever shows cards is
/// told. All else is as it was.
#[tokio::test]
async fn a_home_from_when_each_version_was_allowed_for_itself_asks_again() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(18, &[])).await;
    by_hand(&folder.0, OF_A_VERSION);
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let answers = named(&folder, "answer_id", "sanctum_answers");
    assert_eq!(answers, ["of-any", "of-aqua", "signed"]);
    let cards = "card_id || ' ' || state || ' ' || revision || ' ' || seq || ' ' || code";
    assert_eq!(
        named(&folder, cards, "sanctum_cards"),
        [
            "goes-on open 0 7 sha256:1/",
            "left-a withdrawn 2 10 sha256:1/",
            "left-b withdrawn 2 11 sha256:1/",
            "of-turn left 1 6 sha256:2/sha256:2",
        ]
    );
    let told = "card_id || ' ' || state || ' ' || revision || ' ' || seq";
    let told = named(&folder, told, "sanctum_card_events WHERE seq > 9");
    assert_eq!(told, ["left-a withdrawn 2 10", "left-b withdrawn 2 11"]);
    assert_eq!(named(&folder, "last", "sanctum_card_places"), ["11"]);
}

/// A device that ended with a key was said to have ended by whose that was. It
/// says now that a key is gone, and no more, and the home reads it.
#[tokio::test]
async fn a_device_that_ended_with_a_key_says_no_more_whose_it_was() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(23, &[])).await;
    by_hand(
        &folder.0,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
                account_log, read_at, paused)
            VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
         INSERT INTO sanctum_devices (device_kid, person_id, name, state, at, ended_by)
            VALUES ('a', 'usr', 'A', 'removed', 1, '{\"key\":\"Laptop\"}'),
                   ('b', 'usr', 'B', 'removed', 1, '{\"key\":null}'),
                   ('c', 'usr', 'C', 'removed', 1,
                    '{\"person\":{\"kind\":\"device\",\"name\":\"key\"}}');",
    );
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let ended = named(&folder, "device_kid || ' ' || ended_by", "sanctum_devices");
    let person = "c {\"person\":{\"kind\":\"device\",\"name\":\"key\"}}";
    assert_eq!(ended, ["a \"key\"", "b \"key\"", person]);
}

/// A device that is let in, or that a restore put out, was let in here, and so was the
/// computer whose installation it has. Of one that waits or is out nothing says so.
#[tokio::test]
async fn the_place_of_a_device_that_is_let_in_says_that_it_was() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(27, &[])).await;
    by_hand(
        &folder.0,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
                account_log, read_at, paused)
            VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
         INSERT INTO sanctum_devices (device_kid, person_id, name, state, at, suspended)
            VALUES ('a', 'usr', 'A', 'admitted', 1, 0),
                   ('b', 'usr', 'B', 'removed', 1, 1),
                   ('c', 'usr', 'C', 'removed', 1, 0),
                   ('d', 'usr', 'D', 'waiting', 1, 0);
         INSERT INTO sanctum_link_peers (tunnel_key, person_id, device_kid, state, at)
            SELECT 'at ' || device_kid, 'usr', device_kid, 'standing', 1 FROM sanctum_devices;",
    );
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let says = "device_kid || ' ' || was_let_in";
    let places = named(&folder, says, "sanctum_link_peers");
    assert_eq!(places, ["a 1", "b 1", "c 0", "d 0"]);
}

/// A device said that its person's account was not read since a restore. The
/// account says it now, for every device of theirs.
#[tokio::test]
async fn an_account_that_a_device_said_was_not_read_says_so_itself() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(24, &[])).await;
    by_hand(
        &folder.0,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
                account_log, read_at, paused)
            VALUES ('a', 'hers', 1, 'admitted', 1, '', 0, 0),
                   ('b', 'his', 0, 'admitted', 1, '', 0, 0),
                   ('c', 'theirs', 0, 'admitted', 1, '', 0, 0);
         INSERT INTO sanctum_devices (device_kid, person_id, name, state, at, unread)
            VALUES ('1', 'a', 'A', 'removed', 1, 1), ('2', 'a', 'B', 'waiting', 1, 0),
                   ('3', 'b', 'C', 'admitted', 1, 0);",
    );
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let people = named(&folder, "person_id || ' ' || unread", "sanctum_people");
    assert_eq!(people, ["a 1", "b 0", "c 0"]);
}

/// A device that was there before the home kept when each was here was last here,
/// as far as the home knows, as it came to stand as it does.
#[tokio::test]
async fn a_device_of_an_older_home_was_last_here_as_it_was_let_in() {
    let (folder, clock) = (Folder::new(), clock());
    opens(&folder, &clock, before(25, &[])).await;
    by_hand(
        &folder.0,
        "INSERT INTO sanctum_people (person_id, account, administrator, state, security_rev,
                account_log, read_at, paused)
            VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
         INSERT INTO sanctum_devices (device_kid, person_id, name, state, at)
            VALUES ('a', 'usr', 'A', 'admitted', 7);",
    );
    opens(&folder, &clock, sanctum::DOMAIN).await;
    let here = named(&folder, "device_kid || ' ' || here_at", "sanctum_devices");
    assert_eq!(here, ["a 7"]);
}

/// Sanctum's tables in the home of `folder`, each with its columns.
fn alike(folder: &Folder) -> Vec<(String, String)> {
    let names =
        "SELECT m.name, group_concat(c.name) FROM sqlite_schema m, pragma_table_info(m.name) c
        WHERE m.type = 'table' AND m.name LIKE 'sanctum_%' GROUP BY m.name";
    let rows = read_by_hand(&folder.0, names).into_iter();
    rows.map(|row| (row[0].1.clone(), row[1].1.clone()))
        .collect()
}

/// A call that was answered before an update, and is made again after it under
/// its key, is known by its row: it is answered as it was and not done twice,
/// and another call under that key is told that it is taken. What the version
/// before kept of every other call is gone.
#[tokio::test]
async fn a_call_made_again_across_an_update_is_known_by_its_row() {
    use super::kept::Owner;
    let (home, owner) = (home_in_a_file(), Owner::default());
    let me = home.alice().await;
    let args = |thread: u8| json!({ "thread": prima::ThreadId::mint(1, [thread; 10]) });
    let first = home.asks_of(&owner, &me, keyed("k1", args(1)), "one").await;
    let answered = first.unwrap().answer;
    answer(home.probe(&me, raw(json!({}))).await);
    let clock = home.clock.clone();
    let now = closed(home).await;

    // The same rows in a home as the version before has one: it says of each call
    // what it was asked with and how large that was, and in a word which hold a key.
    let was = Folder::new();
    opens(&was, &clock, before(28, &[])).await;
    let nothing = Digest::of(b"{}");
    // Every row is there in the end, in whichever order they come.
    let beside = now.0.join("home.db");
    let mut fills = format!(
        "PRAGMA foreign_keys = OFF; ATTACH '{}' AS now;",
        beside.display()
    );
    let there: HashMap<_, _> = alike(&now).into_iter().collect();
    for (table, columns) in alike(&was) {
        fills += &format!("DELETE FROM main.{table};");
        fills += &if table == "sanctum_decisions" {
            let same = columns
                .split(',')
                .filter(|it| !["digest", "bytes", "keyed", "answer_bytes"].contains(it));
            let same = same.collect::<Vec<_>>().join(",");
            format!(
                "INSERT INTO main.{table} ({same}, digest, bytes, keyed, answer_bytes)
                    SELECT {same}, coalesce(digest, '{nothing}'), 2, digest IS NOT NULL, 2
                    FROM now.{table};"
            )
        } else {
            // What only the version before has of a row is left as it makes one.
            let has: Vec<_> = there[&table].split(',').collect();
            let columns: Vec<_> = columns.split(',').filter(|it| has.contains(it)).collect();
            let columns = columns.join(",");
            format!("INSERT INTO main.{table} ({columns}) SELECT {columns} FROM now.{table};")
        };
    }
    by_hand(&was.0, &fills);
    let digests = "sanctum_decisions WHERE digest IS NOT NULL";
    assert!(named(&was, "named", digests).len() > 1);

    let home = home_of(Some(was));
    let me = home.today().await;
    let again = home.asks_of(&owner, &me, keyed("k1", args(1)), "two").await;
    let again = again.unwrap();
    assert!(again.is_repeat);
    assert_eq!(again.answer.get(), answered.get());
    let other = home.asks_of(&owner, &me, keyed("k1", args(2)), "two").await;
    let why = other.unwrap_err().refusal().reason.as_str().to_owned();
    assert_eq!(why, "idempotency_key_reused");
    let folder = closed(home).await;
    assert_eq!(named(&folder, "idem", digests), ["k1"]);
}
