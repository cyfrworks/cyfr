// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The settlement table of `contracts/authority.json`, answered by a home's
//! own Gate: each card a home raises, from each surface it is answered
//! from, with every verdict there is, while its storage has room and while
//! it has none. A verdict is taken exactly where the table lists it, and
//! refused everywhere else with the refusal of its reason.
//!
//! A home raises a line, one that shows a secret, an ask and a confirmation,
//! and is answered from its kernel, from a paired chat that may allow once
//! and one that may not, and by a key. The other cards are held to the table
//! where it is read (`tests/sanctum/authority.rs`).

use sanctum::authority::{Card as Asked, Circumstances, Surface, tables};

use super::*;

fn word(verdict: Verdict) -> String {
    let word = serde_json::to_value(verdict).unwrap();
    word.as_str().unwrap().to_owned()
}

/// What of the table a home raises.
const RAISED: [Asked; 4] = [
    Asked::Line,
    Asked::LineSecret,
    Asked::Ask,
    Asked::FreshConfirmation,
];

/// Where it is answered: a surface, and whether its person enabled it to
/// allow once.
const ANSWERED: [(Surface, bool); 4] = [
    (Surface::Kernel, false),
    (Surface::Channel, false),
    (Surface::Channel, true),
    (Surface::Key, false),
];

/// One card, one place to answer it from and one verdict.
type Cell = (String, String, String);

fn cell(asked: Asked, (surface, once): (Surface, bool), verdict: Verdict) -> Cell {
    let from = format!("{surface:?}{}", if once { ", allowing once" } else { "" });
    (format!("{asked:?}"), from, word(verdict))
}

fn so(once: bool, depleted: bool) -> Circumstances {
    Circumstances {
        channel_allows_once: once,
        depleted,
        reduces_authority: false,
    }
}

/// Every cell a home has, answered while the home's storage is `depleted`
/// or not. It says which were taken. A verdict that has room somewhere is
/// given to a card of its own. The rest are tried on one card, which each of
/// them leaves as it was.
async fn answered(depleted: bool) -> BTreeSet<Cell> {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("Shown", "api_key", KEY, 1);
    key["disclosable"] = json!(true);
    home.stores(&me, key).await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let holder = testing::key_of(&home.sanctum, person).await;
    let holder = testing::channel(holder, person);

    // Each is raised while there is room: a card takes room to ask.
    let mut cards = Vec::new();
    let mut number = 1;
    for (surface, once) in ANSWERED {
        for of in RAISED {
            let with_room = tables().verdicts(of, surface, so(once, false));
            // One for each verdict that is given, and one for the rest.
            for given in with_room.into_iter().map(Some).chain([None]) {
                number += 1;
                let line = http(run, person, number, &format!("code {number}"));
                let kind = match of {
                    Asked::LineSecret => LineKind::Secret {
                        need: "Shown".to_owned(),
                        field: "api_key".to_owned(),
                        to: sanctum::Reader::Attempt {
                            run,
                            attempt: Generation::FIRST,
                        },
                    },
                    Asked::Ask => LineKind::Ask {
                        action: "act".to_owned(),
                        summary: "act".to_owned(),
                        payload: "act".to_owned(),
                    },
                    _ => line.kind.clone(),
                };
                let card = match of {
                    Asked::FreshConfirmation => {
                        let name = format!("Key {number}");
                        asked(home.put(&me, raw(a_key(&name, "api_key", KEY, 2))).await)
                    }
                    _ => asked_card(home.checks(Line { kind, ..line }).await),
                };
                // Signed where it is shown to be signed, whoever sends it.
                let signs = matches!(given, None | Some(Verdict::Sign));
                let signed = if of == Asked::FreshConfirmation && signs {
                    let signing = home.card(&me, card).await.signing;
                    signing.map(|it| alice().passkey_signs(&it))
                } else {
                    None
                };
                cards.push((of, (surface, once), given, card, signed));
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
    for from in ANSWERED {
        let (surface, once) = from;
        let caller = match surface {
            Surface::Kernel => &me,
            Surface::Channel => &chat,
            Surface::Key => &holder,
        };
        // It is the chat's row that says so, which a home without room does
        // not change.
        let once = once && !depleted;
        if surface == Surface::Channel && !depleted {
            testing::allows_once(&home.sanctum, standing, once).await;
        }
        let now = so(once, depleted);
        let shown = home.waiting(caller).await;
        let shown = |card| shown.iter().find(|it| it.card == card).unwrap();
        let here = || cards.iter().filter(|it| it.1 == from);
        for (of, _, given, card, signed) in here() {
            let (of, card) = (*of, *card);
            let offered = tables().verdicts(of, surface, now);
            assert_eq!(shown(card).verdicts, offered, "{of:?}, {from:?}, {now:?}");
            let revision = shown(card).revision;

            let verdicts = match given {
                Some(verdict) => vec![*verdict],
                None => {
                    let given = tables().verdicts(of, surface, so(from.1, false));
                    let rest = tables().all_verdicts().iter().copied();
                    rest.filter(|verdict| !given.contains(verdict)).collect()
                }
            };
            for verdict in verdicts {
                let mut args = json!({
                    "card": card, "revision": revision, "verdict": word(verdict),
                });
                // A signature goes with the verdict that names one, whatever
                // the card: where there is nothing to sign, it is of nothing.
                if verdict == Verdict::Sign {
                    let signed = signed.clone().unwrap_or_else(|| "bm90aGluZw".to_owned());
                    args["signed"] = json!(signed);
                }
                let outcome = home.settle(caller, raw(args)).await;
                if tables().settles(of, surface, verdict, now) {
                    answer(outcome);
                    taken.insert(cell(of, from, verdict));
                    continue;
                }
                // What has room nowhere is no answer there, and what only
                // has none now says so.
                let with_room = tables().settles(of, surface, verdict, so(once, false));
                let refused = match (verdict, of, surface) {
                    (_, _, _) if with_room => (Class::Unavailable, "storage_depleted"),
                    // A signature is looked at before the verdict is: neither
                    // a chat nor a key has a session to sign in, and only a
                    // confirmation holds something to sign.
                    (Verdict::Sign, _, Surface::Channel | Surface::Key) => {
                        (Class::Forbidden, "confirmation_needs_session")
                    }
                    (Verdict::Sign, Asked::Line | Asked::LineSecret | Asked::Ask, _) => {
                        (Class::InvalidArgument, "signature_missing")
                    }
                    _ => (Class::Forbidden, "verdict_not_allowed_here"),
                };
                let refused = at(refused.0, refused.1, Stage::Handler);
                let on = format!("{of:?} from {from:?}, {now:?}, {verdict:?}");
                assert_eq!(why(outcome), refused, "{on}");
            }
        }
        // A refused answer leaves its card as it was, and one that is taken
        // ends its card's waiting.
        let waiting = home.waiting(caller).await;
        for (of, _, given, card, _) in here() {
            let mut after = waiting.iter();
            let after = after.find(|it| it.card == *card);
            if given.is_none() {
                assert_eq!(after, Some(shown(*card)), "{of:?} from {from:?}");
            }
        }
    }
    taken
}

/// The table's own rows for what a home raises and where it is answered,
/// as far as each is taken in these circumstances.
fn listed(depleted: bool) -> BTreeSet<Cell> {
    let mut listed = BTreeSet::new();
    for row in tables().settlements() {
        for from in ANSWERED {
            let now = so(from.1, depleted);
            let taken = tables().settles(row.card, row.surface, row.verdict, now);
            if RAISED.contains(&row.card) && row.surface == from.0 && taken {
                listed.insert(cell(row.card, from, row.verdict));
            }
        }
    }
    listed
}

#[tokio::test]
async fn a_home_takes_each_answer_the_table_lists_and_no_other() {
    let taken = answered(false).await;
    assert_eq!(taken, listed(false));
    // In the kernel a line, a secret's and an ask are each denied, allowed
    // once and allowed always, and a change is cancelled and signed.
    // Elsewhere each is denied or cancelled, and a line alone is allowed
    // once, by the chat that may.
    assert_eq!(taken.len(), 11 + 3 * 4 + 1);
}

#[tokio::test]
async fn a_depleted_home_takes_each_answer_the_table_lists_for_one_and_no_other() {
    let taken = answered(true).await;
    assert_eq!(taken, listed(true));
    // What takes authority away, and nothing else: a denial or a
    // cancellation from everywhere.
    assert_eq!(taken.len(), 4 * 4);
}
