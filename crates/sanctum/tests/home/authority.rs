// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The settlement table of `contracts/authority.json`, answered by a home's
//! own Gate: a card of every kind there is, from each surface it is answered
//! from, with every verdict there is, while its storage has room and while
//! it has none, whether it is open or was left for its person. A verdict is
//! taken exactly where the table lists it, and refused everywhere else with
//! the refusal of its reason. A card that waits no more, and one that is
//! somebody else's, is answered from nowhere.

use prima::teller::CredentialKind;
use sanctum::VaultEntry;
use sanctum::authority::{Card as Asked, Circumstances, StandingKind, Surface, tables};
use sanctum::cards::StorageAction;

use super::frames::{Apps, Pin, apps_of};
use super::shares::lendable;
use super::*;

fn word(verdict: Verdict) -> String {
    let word = serde_json::to_value(verdict).unwrap();
    word.as_str().unwrap().to_owned()
}

const VERDICTS: [Verdict; 7] = [
    Verdict::Deny,
    Verdict::AllowOnce,
    Verdict::AllowAlways,
    Verdict::Approve,
    Verdict::Cancel,
    Verdict::Sign,
    Verdict::Dismiss,
];

/// Every kind of card, and of the changes that are signed for one that only
/// takes authority away.
const RAISED: [(Asked, bool); 8] = [
    (Asked::Line, false),
    (Asked::LineOnce, false),
    (Asked::LineSecret, false),
    (Asked::Ask, false),
    (Asked::FrameRequest, false),
    (Asked::FreshConfirmation, false),
    (Asked::FreshConfirmation, true),
    (Asked::RestoreChecklist, false),
];

/// Where it is answered: a surface, and whether its person enabled it to
/// allow once. A home has one checklist for its person, so the surface that
/// may dismiss it comes last.
const ANSWERED: [(Surface, bool); 3] = [
    (Surface::Channel, false),
    (Surface::Channel, true),
    (Surface::Kernel, false),
];

/// One card, one place to answer it from and one verdict.
type Cell = (String, String, String);

fn cell((of, reduces): (Asked, bool), (surface, once): (Surface, bool), verdict: Verdict) -> Cell {
    let from = format!("{surface:?}{}", if once { ", allowing once" } else { "" });
    let of = format!("{of:?}{}", if reduces { ", reducing" } else { "" });
    (of, from, word(verdict))
}

fn so(reduces: bool, once: bool, depleted: bool) -> Circumstances {
    Circumstances {
        channel_allows_once: once,
        depleted,
        reduces_authority: reduces,
    }
}

/// A home that was restored, with a frame of its person's open since: the
/// checklist waits, and whoever answers is there as `ANSWERED` has them.
struct Answering {
    apps: Apps,
    me: Caller,
    chat: Caller,
    /// The chat's own standing.
    standing: StandingId,
    frame: FrameId,
}

impl Answering {
    async fn new() -> Self {
        let apps = apps_of(|parts| LiveGate.sanctum(parts));
        let home = &apps.home;
        // What a restore suspends is what its checklist is about.
        testing::chat_of(&home.sanctum, person_of(&home.alice().await)).await;
        home.is_restored().await;
        home.clock.advance_ms(1);
        let me = home.alice().await;
        let person = person_of(&me);
        let shown = VaultEntry {
            disclosable: true,
            ..lendable("Shown", KEY, 1)
        };
        testing::store(&home.sanctum, person, CredentialKind::ApiKey, shown).await;
        let bot = EntryId::parse(BOT).unwrap();
        let standing = testing::Made {
            number: 1,
            kind: StandingKind::Channel,
            by_token: false,
            suspended: None,
            revoked: false,
        };
        let standing = testing::stands(&home.sanctum, person, bot, standing).await;
        let chat = testing::channel(standing, person);
        // The table says what a chat may do with a card of its own. Of any
        // other it is told nothing, and allows nothing.
        home.begins_by(BegunBy::Standing(standing));
        let frame = apps.showing(&me, manifest()).await;
        Self {
            apps,
            me,
            chat,
            standing,
            frame,
        }
    }

    fn from(&self, surface: Surface) -> &Caller {
        match surface {
            Surface::Kernel => &self.me,
            Surface::Channel => &self.chat,
        }
    }

    /// The card of `of`, about something of its own for each `number`.
    async fn raises(&self, (of, reduces): (Asked, bool), number: u64) -> CardId {
        let (home, me) = (&self.apps.home, &self.me);
        let run = RunId::mint(1, [1; 10]);
        let line = http(run, person_of(me), number, &format!("code {number}"));
        let kind = match of {
            Asked::Line => line.kind.clone(),
            Asked::LineOnce => LineKind::Storage {
                path: "data/notes/a.txt".to_owned(),
                action: StorageAction::Delete,
                declared: "data/notes/".to_owned(),
            },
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
            Asked::FrameRequest => {
                let args = json!({ "note": format!("n {number}") }).to_string();
                let asked = self.apps.asks(me, self.frame, Pin::NAME, &args);
                return asked.await.unwrap();
            }
            Asked::FreshConfirmation if reduces => {
                let args = json!({ "account": format!("per_{number:064x}") });
                return asked(home.asks(me, "athanor.erase", raw(args)).await);
            }
            Asked::FreshConfirmation => {
                let name = format!("Key {number}");
                return asked(home.put(me, raw(a_key(&name, "api_key", KEY, 2))).await);
            }
            Asked::RestoreChecklist => {
                let waiting = home.waiting(me).await;
                let of = |it: &&Card| it.kind == CardKind::RestoreChecklist;
                return waiting.iter().find(of).unwrap().card;
            }
        };
        asked_card(home.checks(Line { kind, ..line }).await)
    }

    /// Leaves `card` for its person.
    async fn leaves(&self, card: CardId) {
        let sanctum = &self.apps.home.sanctum;
        let cards = sanctum.cards();
        let left = sanctum
            .store()
            .write(Lane::Normal, move |tx| cards.leave(tx, card));
        left.await.unwrap();
    }
}

/// Every cell a home has, answered while the home's storage is `depleted`
/// or not, and once what may be left for its person was `left` or while all
/// of it is open. It says which were taken. A verdict that has room somewhere
/// is given to a card of its own. The rest are tried on one card, which each
/// of them leaves as it was.
async fn answered(depleted: bool, left: bool) -> BTreeSet<Cell> {
    let at_home = Answering::new().await;
    let (home, account) = (&at_home.apps.home, alice());

    // Each is raised while there is room: a card takes room to ask.
    let mut cards = Vec::new();
    let mut number = 1;
    for from in ANSWERED {
        let (surface, once) = from;
        for of in RAISED {
            let with_room = tables().verdicts(of.0, surface, so(of.1, once, false));
            // One for the rest, and one for each verdict that is given.
            for given in [None].into_iter().chain(with_room.into_iter().map(Some)) {
                number += 1;
                let card = at_home.raises(of, number).await;
                // Signed where it is shown to be signed, whoever sends it.
                let signs = matches!(given, None | Some(Verdict::Sign));
                let signed = if of.0 == Asked::FreshConfirmation && signs {
                    let signing = home.card(&at_home.me, card).await.signing;
                    signing.map(|it| account.device_signs(&it))
                } else {
                    None
                };
                if left {
                    at_home.leaves(card).await;
                }
                cards.push((of, from, given, card, signed));
            }
        }
    }
    if depleted {
        home.depletes();
    }

    let mut taken = BTreeSet::new();
    for from in ANSWERED {
        let (surface, once) = from;
        let caller = at_home.from(surface);
        // It is the chat's row that says so, which a home without room does
        // not change.
        let once = once && !depleted;
        if surface == Surface::Channel && !depleted {
            testing::allows_once(&home.sanctum, at_home.standing, once).await;
        }
        let shown = home.waiting(caller).await;
        let shown = |card| shown.iter().find(|it| it.card == card).unwrap();
        for (of, _, given, card, signed) in cards.iter().filter(|it| it.1 == from) {
            let (of, card) = (*of, *card);
            let now = so(of.1, once, depleted);
            let offered = tables().verdicts(of.0, surface, now);
            let on = format!("{of:?} from {from:?}, {now:?}");
            assert_eq!(shown(card).verdicts, offered, "{on}");
            let may_be_left = matches!(
                of.0,
                Asked::Line | Asked::LineOnce | Asked::LineSecret | Asked::Ask
            );
            let state = if left && may_be_left {
                CardState::Left
            } else {
                CardState::Open
            };
            assert_eq!(shown(card).state, state, "{on}");
            let revision = shown(card).revision;

            let verdicts = match given {
                Some(verdict) => vec![*verdict],
                None => {
                    let given = tables().verdicts(of.0, surface, so(of.1, from.1, false));
                    let rest = VERDICTS.into_iter();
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
                if tables().settles(of.0, surface, verdict, now) {
                    answer(outcome);
                    taken.insert(cell(of, from, verdict));
                    continue;
                }
                // What has room nowhere is no answer there, and what only
                // has none now says so.
                let room = so(of.1, once, false);
                let with_room = tables().settles(of.0, surface, verdict, room);
                // Whether the surface may give the verdict is asked before
                // anything that came with it is looked at: a signature that
                // goes with an answer nobody may give is never read.
                // What is asked each time says so where it may be allowed at
                // all.
                let once = tables().settles(of.0, surface, Verdict::AllowOnce, room);
                let each_time = of.0 == Asked::LineOnce && verdict == Verdict::AllowAlways;
                let refused = if with_room {
                    (Class::Unavailable, "storage_depleted")
                } else if each_time && once {
                    (Class::Forbidden, "asked_each_time")
                } else {
                    (Class::Forbidden, "verdict_not_allowed_here")
                };
                let refused = at(refused.0, refused.1, Stage::Handler);
                assert_eq!(why(outcome), refused, "{on}, {verdict:?}");
            }
            // A refused answer leaves its card as it was.
            if given.is_none() {
                let after = home.card(caller, card).await;
                assert_eq!(&after, shown(card), "{on}");
            }
        }
    }
    taken
}

/// The table's own rows, as far as each is taken in these circumstances.
fn listed(depleted: bool) -> BTreeSet<Cell> {
    let mut listed = BTreeSet::new();
    for verdict in VERDICTS {
        for from in ANSWERED {
            for of in RAISED {
                let now = so(of.1, from.1, depleted);
                if tables().settles(of.0, from.0, verdict, now) {
                    listed.insert(cell(of, from, verdict));
                }
            }
        }
    }
    listed
}

#[tokio::test]
async fn a_home_takes_each_answer_the_table_lists_and_no_other() {
    let taken = answered(false, false).await;
    assert_eq!(taken, listed(false));
    // In the kernel a line, a secret's and an ask are each denied, allowed
    // once and allowed always, a line that is asked each time is denied and
    // allowed once, what a frame asks for is denied and approved, a change of
    // either kind is cancelled and signed, and the checklist is dismissed.
    // From a chat each but that is denied or cancelled, and a line that an
    // answer for good could cover is allowed once, by the chat that may.
    assert_eq!(taken.len(), 3 * 3 + 2 + 2 + 2 * 2 + 1 + 2 * 7 + 1);
}

#[tokio::test]
async fn a_card_that_was_left_takes_each_answer_an_open_one_does_and_no_other() {
    assert_eq!(answered(false, true).await, listed(false));
}

#[tokio::test]
async fn a_depleted_home_takes_each_answer_the_table_lists_for_one_and_no_other() {
    let taken = answered(true, false).await;
    assert_eq!(taken, listed(true));
    // What takes authority away, and nothing else: a denial or a
    // cancellation from everywhere, and a signature for a change that only
    // does that.
    assert_eq!(taken.len(), 7 * 3 + 1);
}

/// A card that was settled, used, withdrawn or that expired takes no verdict
/// from anywhere, and says what became of it to whoever could have answered
/// it so. One that is somebody else's takes none either, and is not there.
#[tokio::test]
async fn a_card_that_waits_for_nobody_or_for_another_is_answered_from_nowhere() {
    let at_home = Answering::new().await;
    let (home, sanctum) = (&at_home.apps.home, &at_home.apps.home.sanctum);
    let line = (Asked::Line, false);
    let settled = at_home.raises(line, 1).await;
    answer(home.says(&at_home.me, settled, "deny").await);
    let spent = at_home.raises(line, 2).await;
    answer(home.says(&at_home.me, spent, "allow_once").await);
    let run = RunId::mint(1, [1; 10]);
    let used = http(run, person_of(&at_home.me), 2, "code 2");
    assert!(matches!(home.checks(used).await, Checked::Allowed(_)));
    let expired = at_home.raises((Asked::FreshConfirmation, false), 3).await;
    let withdrawn = at_home.raises((Asked::FrameRequest, false), 4).await;
    let (frames, frame) = (sanctum.frames(), at_home.frame);
    let session = at_home.me.session().unwrap().clone();
    let closes = move |tx: &arca::WriteTx<'_>| frames.revoke(tx, &session, frame);
    sanctum.store().write(Lane::Normal, closes).await.unwrap();
    home.clock.advance_ms(6 * MINUTE_MS);
    home.waiting(&at_home.me).await;

    let theirs = testing::neighbour(sanctum, 1).await;
    let theirs = asked_card(home.checks(http(run, theirs, 5, "code")).await);
    let over = at(Class::Conflict, "card_settled", Stage::Handler);
    let not_there = at(Class::NotFound, "card_not_found", Stage::Handler);
    let mut told = BTreeSet::new();
    let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
    for (state, kind, card, refused) in [
        ("settled", Some(Asked::Line), settled, &over),
        ("spent", Some(Asked::Line), spent, &over),
        ("expired", Some(Asked::FreshConfirmation), expired, &over),
        ("withdrawn", Some(Asked::FrameRequest), withdrawn, &over),
        ("open", None, theirs, &not_there),
        ("", None, CardId::mint(9, [9; 10]), &not_there),
    ] {
        if !state.is_empty() {
            assert_eq!(testing::card_state(sanctum, card).await, state);
        }
        for surface in Surface::ALL {
            for verdict in &VERDICTS {
                let args = json!({
                    "card": card, "revision": 0, "verdict": word(*verdict),
                    "signed": "bm90aGluZw",
                });
                let outcome = home.settle(at_home.from(surface), raw(args)).await;
                let refusal = outcome.unwrap_err().refusal().clone();
                let is = at(refusal.class, refusal.reason.as_str(), refusal.stage);
                // What a surface may not answer a card of its person's with
                // is refused before anything of how the card stands is
                // said: whoever could not have answered it is not told what
                // became of it.
                let room = so(false, false, false);
                let may = |kind| tables().settles(kind, surface, *verdict, room);
                if !kind.is_none_or(may) {
                    assert_eq!(is, not_here, "{state} from {surface:?}, {verdict:?}");
                    continue;
                }
                assert_eq!(&is, refused, "{state} from {surface:?}, {verdict:?}");
                told.insert((state.is_empty() || state == "open", refusal.message));
            }
        }
        if !state.is_empty() {
            assert_eq!(testing::card_state(sanctum, card).await, state);
        }
    }
    // Four things became of the four, and nobody is told of another's what
    // they are not told of one that never was.
    let of_anothers = told.iter().filter(|(anothers, _)| *anothers).count();
    assert_eq!((told.len() - of_anothers, of_anothers), (4, 1), "{told:?}");
}

/// A person's device answers from the kernel, as their session does: it is
/// shown every verdict the table gives the kernel, and each is taken. What
/// it signs is held to the table by itself
/// (`a_device_is_asked_to_sign_as_a_session_is`).
#[tokio::test]
async fn a_device_answers_as_its_persons_session_does() {
    let at_home = Answering::new().await;
    let home = &at_home.apps.home;
    let device = testing::by_device(person_of(&at_home.me));
    let mut number = 0;
    for of in RAISED {
        let kernels = tables().verdicts(of.0, Surface::Kernel, so(of.1, false, false));
        for verdict in kernels.iter().filter(|it| **it != Verdict::Sign) {
            number += 1;
            let card = at_home.raises(of, number).await;
            let shown = home.card(&device, card).await;
            assert_eq!(shown.verdicts, kernels, "{of:?}");
            answer(home.says(&device, card, &word(*verdict)).await);
            assert_eq!(testing::card_state(&home.sanctum, card).await, "settled");
        }
    }
    assert_eq!(number, 3 * 3 + 2 + 2 + 2 + 1);
}
