// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that was made before its last migrations, opened as it is now: what
//! those take away is gone, and all else is as it was.

use arca::testkit::{by_hand, clock, read_by_hand};
use arca::{Table, TableScope};

use super::*;

/// Sanctum's domain as its first three migrations leave a home, when an entry
/// still opened in a frame.
fn before() -> DomainSpec {
    let now = sanctum::DOMAIN;
    let gone = ["sanctum_frames", "sanctum_rates"].map(|name| Table {
        name,
        scope: TableScope::Security,
    });
    DomainSpec {
        migrations: &now.migrations[..3],
        tables: [now.tables, &gone].concat().leak(),
        statements: &[],
        ..now
    }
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
        SELECT share_id, 'ath', '', share_id, 'credential', 'allow', share_id, '', ''
        FROM sanctum_shares
        UNION ALL SELECT 'none', 'ath', '', 'none', 'http', 'allow', NULL, '', '';
    INSERT INTO sanctum_rates VALUES ('usr', 'call_write', 1, 1);
    INSERT INTO sanctum_decisions (decision_id, person_id, named, stream, digest, bytes, keyed,
            admitted, at, answer_bytes)
        VALUES (1, 'usr', 'door.list', 0, '', 0, 0, 1, 1, 0);";

#[tokio::test]
async fn a_home_from_when_frames_were_opened_keeps_all_that_was_not_a_frames() {
    let (folder, clock) = (Folder::new(), clock());
    let opens = async |domain: DomainSpec| {
        let opening = opening_in(&folder.0, None, &[domain], &clock);
        let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
        drop((opening.store, opening.cap));
        opening.lease.release().await.unwrap();
    };
    let named = |column: &str, table: &str| -> Vec<String> {
        let sql = format!("SELECT {column} AS named FROM {table} ORDER BY named");
        let rows = read_by_hand(&folder.0, &sql).into_iter();
        rows.map(|mut row| row.remove(0).1).collect()
    };
    opens(before()).await;
    by_hand(&folder.0, HELD);
    assert_eq!(named("card_id", "sanctum_cards").len(), 4);

    opens(sanctum::DOMAIN).await;
    for table in ["sanctum_cards", "sanctum_card_events"] {
        assert_eq!(named("card_id", table), ["fresh", "line"], "{table}");
    }
    for table in ["sanctum_shares", "sanctum_share_uses"] {
        assert_eq!(named("share_id", table), ["of-code", "of-key"], "{table}");
    }
    let answers = named("answer_id", "sanctum_answers");
    assert_eq!(answers, ["none", "of-code", "of-key"]);
    assert_eq!(named("session_id", "sanctum_sessions"), ["ses"]);
    // It stands for one call, as every decision did.
    assert_eq!(named("more", "sanctum_decisions"), ["0"]);
    let gone = "sqlite_schema WHERE name LIKE '%frame%' OR name LIKE '%rates%'";
    assert_eq!(named("name", gone), [] as [String; 0]);
}
