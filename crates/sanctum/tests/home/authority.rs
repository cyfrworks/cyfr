// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The settlement table of `contracts/authority.json`, answered by a home's
//! own Gate: each card a home raises, from each surface it is answered
//! from, with every verdict there is, while its storage has room and while
//! it has none. A verdict is taken exactly where the table lists it, and
//! refused everywhere else with the refusal of its reason.
//!
//! A home raises a line and a confirmation, and is answered from its kernel
//! and from a paired chat. The other cards and a key's surface are held to
//! the table where it is read (`tests/sanctum/authority.rs`).

use sanctum::authority::{Card as Asked, Circumstances, Surface, tables};

use super::*;

fn word(verdict: Verdict) -> String {
    let word = serde_json::to_value(verdict).unwrap();
    word.as_str().unwrap().to_owned()
}

/// One cell of the table: a card that waits, whoever answers it, from
/// where, and with what.
struct Cell {
    asked: Asked,
    surface: Surface,
    verdict: Verdict,
    card: CardId,
    /// What its person's passkey signed, for a card that is signed.
    signed: Option<String>,
}

/// Every cell a home has, each with a card of its own, answered while the
/// home's storage is `depleted` or not. It says which were taken.
async fn answered(depleted: bool) -> BTreeSet<(String, String, String)> {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));

    // Each is raised while there is room: a card takes room to ask.
    let mut cells = Vec::new();
    let mut number = 1;
    for of in [Asked::Line, Asked::FreshConfirmation] {
        for surface in [Surface::Kernel, Surface::Channel] {
            for verdict in tables().all_verdicts() {
                number += 1;
                let card = match of {
                    Asked::FreshConfirmation => {
                        let name = format!("Key {number}");
                        asked(
                            home.put(&me, raw(a_key(&name, "api_key", KEY, number)))
                                .await,
                        )
                    }
                    _ => {
                        let code = format!("code {number}");
                        asked_card(home.checks(http(run, person, number, &code)).await)
                    }
                };
                // Signed where it is shown to be signed, whoever sends it.
                let signing = home.card(&me, card).await.signing;
                cells.push(Cell {
                    asked: of,
                    surface,
                    verdict: *verdict,
                    card,
                    signed: signing.map(|it| alice().passkey_signs(&it)),
                });
            }
        }
    }
    if depleted {
        let store = home.sanctum.store();
        home.clock.leave_free(0);
        arca::testkit::look_at_disk(store);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
    }

    let mut taken = BTreeSet::new();
    for cell in cells {
        let caller = match cell.surface {
            Surface::Kernel => &me,
            _ => &chat,
        };
        let now = Circumstances {
            channel_allows_once: false,
            depleted,
            reduces_authority: false,
        };
        let on = format!("{:?} from {:?}, {now:?}", cell.asked, cell.surface);
        let shown = home.card(caller, cell.card).await;
        let offered = tables().verdicts(cell.asked, cell.surface, now);
        assert_eq!(shown.verdicts, offered, "{on}");

        let mut args = json!({
            "card": cell.card, "revision": shown.revision, "verdict": word(cell.verdict),
        });
        // A signature goes with the verdict that names one, whatever the
        // card: where there is nothing to sign, it is of nothing.
        if cell.verdict == Verdict::Sign {
            let signed = cell.signed.unwrap_or_else(|| "bm90aGluZw".to_owned());
            args["signed"] = json!(signed);
        }
        let outcome = home.settle(caller, raw(args)).await;
        let listed = tables().settles(cell.asked, cell.surface, cell.verdict, now);
        let on = format!("{on}, {:?}", cell.verdict);
        if listed {
            answer(outcome);
            let named = (format!("{:?}", cell.asked), format!("{:?}", cell.surface));
            taken.insert((named.0, named.1, word(cell.verdict)));
            continue;
        }
        // What has room nowhere is no answer there, and what only has none
        // now says so.
        let with_room = Circumstances {
            depleted: false,
            ..now
        };
        let with_room = tables().settles(cell.asked, cell.surface, cell.verdict, with_room);
        let refused = match (cell.verdict, cell.asked, cell.surface) {
            (_, _, _) if with_room => (Class::Unavailable, "storage_depleted"),
            // A signature is looked at before the verdict is: a chat has no
            // session to sign in, and a line holds nothing to sign.
            (Verdict::Sign, _, Surface::Channel) => {
                (Class::Forbidden, "confirmation_needs_session")
            }
            (Verdict::Sign, Asked::Line, _) => (Class::InvalidArgument, "signature_missing"),
            _ => (Class::Forbidden, "verdict_not_allowed_here"),
        };
        assert_eq!(
            why(outcome),
            at(refused.0, refused.1, Stage::Handler),
            "{on}"
        );
        // A refused answer leaves the card as it was.
        assert_eq!(home.card(caller, cell.card).await.revision, shown.revision);
    }
    taken
}

/// The table's own rows for what a home raises and where it is answered,
/// as far as each is taken in these circumstances.
fn listed(depleted: bool) -> BTreeSet<(String, String, String)> {
    let now = Circumstances {
        channel_allows_once: false,
        depleted,
        reduces_authority: false,
    };
    let rows = tables().settlements().iter();
    rows.filter(|row| matches!(row.card, Asked::Line | Asked::FreshConfirmation))
        .filter(|row| matches!(row.surface, Surface::Kernel | Surface::Channel))
        .filter(|row| tables().settles(row.card, row.surface, row.verdict, now))
        .map(|row| {
            let named = (format!("{:?}", row.card), format!("{:?}", row.surface));
            (named.0, named.1, word(row.verdict))
        })
        .collect()
}

#[tokio::test]
async fn a_home_takes_each_answer_the_table_lists_and_no_other() {
    let taken = answered(false).await;
    assert_eq!(taken, listed(false));
    // A line is denied, allowed once and allowed always in the kernel, and
    // denied from a chat; a change is cancelled from either, and signed in
    // the kernel alone.
    assert_eq!(taken.len(), 7);
}

#[tokio::test]
async fn a_depleted_home_takes_each_answer_the_table_lists_for_one_and_no_other() {
    let taken = answered(true).await;
    assert_eq!(taken, listed(true));
    // What takes authority away, and nothing else: a denial and a
    // cancellation from either surface.
    assert_eq!(taken.len(), 4);
}
