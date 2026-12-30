// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that was made before a migration, opened as it is now: what that
//! migration takes away is gone, and all else is as it was.

use arca::testkit::{by_hand, clock, read_by_hand};
use arca::{Table, TableScope};

use super::*;

/// Sanctum's domain as its first `migrations` leave a home. What it asks of
/// its tables now is asked of none of theirs.
fn before(migrations: usize) -> DomainSpec {
    let now = sanctum::DOMAIN;
    DomainSpec {
        migrations: &now.migrations[..migrations],
        statements: &[],
        ..now
    }
}

/// The same with the table of frames, when an entry still opened in one.
fn with_frames() -> DomainSpec {
    let before = before(3);
    let frames = Table {
        name: "sanctum_frames",
        scope: TableScope::Security,
    };
    DomainSpec {
        tables: [before.tables, &[frames]].concat().leak(),
        ..before
    }
}

/// Opens the home of `folder` with `domain`, and lets go of it.
async fn opens(folder: &Folder, domain: DomainSpec, clock: &Clock) {
    let opening = opening_in(&folder.0, None, &[domain], clock);
    let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
    drop((opening.store, opening.cap));
    opening.lease.release().await.unwrap();
}

/// One of each kind of card there was, two of them a frame's; a share of each
/// kind of thing, used once; and an answer that names each share, or none.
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
        SELECT share_id, 'ath', '', share_id, 'credential', 'allow', share_id, '', ''
        FROM sanctum_shares
        UNION ALL SELECT 'none', 'ath', '', 'none', 'http', 'allow', NULL, '', '';";

#[tokio::test]
async fn a_home_from_when_frames_were_opened_keeps_all_that_was_not_a_frames() {
    let (folder, clock) = (Folder::new(), clock());
    let named = |column: &str, table: &str| -> Vec<String> {
        let sql = format!("SELECT {column} AS named FROM {table} ORDER BY named");
        let rows = read_by_hand(&folder.0, &sql).into_iter();
        rows.map(|mut row| row.remove(0).1).collect()
    };
    opens(&folder, with_frames(), &clock).await;
    by_hand(&folder.0, HELD);
    assert_eq!(named("card_id", "sanctum_cards").len(), 4);

    opens(&folder, sanctum::DOMAIN, &clock).await;
    for table in ["sanctum_cards", "sanctum_card_events"] {
        assert_eq!(named("card_id", table), ["fresh", "line"], "{table}");
    }
    for table in ["sanctum_shares", "sanctum_share_uses"] {
        assert_eq!(named("share_id", table), ["of-code", "of-key"], "{table}");
    }
    let answers = named("answer_id", "sanctum_answers");
    assert_eq!(answers, ["none", "of-code", "of-key"]);
    assert_eq!(named("session_id", "sanctum_sessions"), ["ses"]);
    let gone = "sqlite_schema WHERE name LIKE '%frame%'";
    assert_eq!(named("name", gone), [] as [String; 0]);
}

/// A key, an account, one that its person asks for again, and one that was
/// never made: the last two wait for them at its provider's page.
const STORED: &str = "
    INSERT INTO sanctum_people VALUES ('usr', 'did', 1, 'admitted', 1, '', 0, 0);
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
    opens(&folder, before(4), &clock).await;
    by_hand(&folder.0, STORED);
    opens(&folder, sanctum::DOMAIN, &clock).await;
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
