// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a chat is shown of the cards that wait for its person, what it may
//! answer them, and what it is told of nothing.

use std::time::Duration;

use prima::chat::{BridgeError, ChatVerdict, Outbound, Press};
use prima::{CardId, OpName, RestoreId, StandingId};
use sanctum::BegunBy;
use sanctum::cards::{LineKind, StorageAction};
use sanctum::testing::beneath;
use serde_json::json;

use crate::chat::{Chats, NOT_PAIRED, wrote};
use crate::support::ORIGIN;

/// What a card that is shown as it is raised says of its time.
const WITHIN: &str = "Answer within 5 minutes.";

/// The verdicts below `out`, in order.
fn offers(out: &Outbound) -> Vec<ChatVerdict> {
    out.buttons.iter().map(|it| it.press.verdict).collect()
}

/// The same button with another verdict, as only somebody who made it
/// themselves would press.
fn forged(out: &Outbound, verdict: ChatVerdict) -> Press {
    Press {
        verdict,
        ..out.buttons[0].press
    }
}

fn said(body: &str) -> (String, String) {
    ("77".to_owned(), body.to_owned())
}

impl Chats {
    /// Has Alice's chat allow once, or not any more.
    async fn may_allow(&self, channel: StandingId, may: bool) {
        let args = json!({ "channel": channel, "allow_once": may });
        let updated = self.house.calls(&self.cookie, "channel.update", &args);
        assert_eq!(updated.await.status, 200);
    }

    /// Whether the card `press` names waits still, as its person's own page
    /// finds it.
    pub async fn waits(&self, card: CardId) -> bool {
        let args = json!({ "card": card, "revision": 0, "verdict": "deny" });
        let settled = self.house.calls(&self.cookie, "system.settle", &args);
        settled.await.status == 200
    }
}

/// A chat may say no to whatever its person could, and is told what became
/// of it. The buttons are what Sanctum says it may answer, and the link is
/// where its person answers the rest.
#[tokio::test]
async fn a_card_is_denied_by_its_button() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    let card = chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    let shown = chats.is_sent().await;
    assert_eq!(offers(&shown), [ChatVerdict::Deny]);
    assert_eq!(shown.buttons[0].press.card, card);
    assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
    let press = shown.buttons[0].press;
    assert_eq!(chats.presses("77", press).await, Ok(()));
    assert_eq!(chats.hears().await, said("Denied."));
    assert!(!chats.waits(card).await);
    // What was pressed is nobody's message.
    assert!(chats.sent().is_empty());
    // Pressed again it is another answer, which comes too late. What is said
    // of that is Sanctum's.
    assert_eq!(chats.presses("77", press).await, Ok(()));
    let (_, late) = chats.hears().await;
    assert!(late != "Denied." && !late.is_empty(), "{late}");
}

/// Whoever says no does so on a disk that is nearly full too, and once: how far the
/// chat was read is kept with it, whether or not what gives room back is still let
/// in, and what is pressed after it does not wait behind it. Cards that the chat was
/// not shown yet are all shown there as the home opens, each of them once.
#[tokio::test]
async fn a_card_is_denied_on_a_disk_that_is_nearly_full() {
    use arca::testkit::{KEPT, WRITE};

    for free in [KEPT + WRITE + 1, KEPT + WRITE, 0] {
        let mut chats = Chats::new().await;
        chats.paired().await;
        let mut waiting = vec![chats.house.asks_leave(&chats.cookie, "one.example").await];
        let mut presses = vec![chats.is_sent().await.buttons[0].press];
        chats.closes().await;
        for host in ["two.example", "three.example"] {
            waiting.push(chats.house.asks_leave(&chats.cookie, host).await);
        }
        let store = chats.house.sanctum.store();
        chats.house.clock.leave_free(free);
        arca::testkit::look_at_disk(store);
        assert_eq!(store.takes(arca::Lane::Room), free > KEPT + WRITE);
        chats.opens_again();
        for _ in 0..2 {
            presses.push(chats.is_sent().await.buttons[0].press);
        }
        let mut shown: Vec<_> = presses.iter().map(|press| press.card).collect();
        shown.sort_unstable();
        waiting.sort_unstable();
        assert_eq!(shown, waiting, "{free}");
        for press in presses {
            assert_eq!(chats.presses("77", press).await, Ok(()), "{free}");
            assert_eq!(chats.hears().await, said("Denied."));
            assert!(!chats.waits(press.card).await);
        }
        chats.hears_nothing().await;
        // What was shown is kept, and is shown by no later opening.
        chats.closes().await;
        chats.opens_again();
        chats.hears_nothing().await;
    }
}

/// A card that ran out is not shown again, and whoever presses a button of it
/// then is told so: nothing they pressed is done.
#[tokio::test]
async fn a_card_nobody_answered_in_time_says_so_to_whoever_answers_it_late() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.may_allow(channel, true).await;
    chats.house.begins_by(BegunBy::Standing(channel));
    let card = chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    let shown = chats.is_sent().await;
    assert!(shown.body.ends_with(WITHIN), "{}", shown.body);
    chats.house.clock.advance_ms(sanctum::WAITS_MS);
    for verdict in [ChatVerdict::AllowOnce, ChatVerdict::Deny] {
        let press = forged(&shown, verdict);
        assert_eq!(chats.presses("77", press).await, Ok(()));
        assert_eq!(chats.hears().await, said("This card has timed out."));
    }
    assert!(!chats.waits(card).await);
    chats.hears_nothing().await;
}

/// What waits and was asked for in CYFR, by a schedule or in another chat is
/// said to wait, and may be denied from here: and nothing is said of what it
/// is, which may be what its person wrote there. Nor is it allowed from here,
/// though the chat allows once what it asked for itself.
#[tokio::test]
async fn a_card_of_what_was_asked_elsewhere_says_nothing_of_what_it_is() {
    const PRIVATE: &str = "maple-95.example";
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.may_allow(channel, true).await;
    let own = BegunBy::Standing(channel);
    let another = BegunBy::Standing(StandingId::mint(1, [9; 10]));
    for (begun_by, from) in [
        (BegunBy::Person, "Asked from: CYFR\n"),
        (another, ""),
        (own, "Asked from: A chat\n"),
    ] {
        chats.house.begins_by(begun_by);
        let card = chats.house.asks_leave(&chats.cookie, PRIVATE).await;
        let shown = chats.is_sent().await;
        assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
        if begun_by == own {
            assert!(shown.body.contains(PRIVATE) && shown.body.contains(from));
            assert_eq!(offers(&shown), [ChatVerdict::Deny, ChatVerdict::AllowOnce]);
        } else {
            let body = format!("Send a request\n{from}To allow this, open CYFR.\n{WITHIN}");
            assert_eq!(shown.body, body, "{begun_by:?}");
            assert_eq!(offers(&shown), [ChatVerdict::Deny]);
            let press = forged(&shown, ChatVerdict::AllowOnce);
            assert_eq!(chats.presses("77", press).await, Ok(()));
            assert_ne!(chats.hears().await, said("Allowed once."));
        }
        let press = shown.buttons[0].press;
        assert_eq!(chats.presses("77", press).await, Ok(()));
        assert_eq!(chats.hears().await, said("Denied."));
    }
}

/// A platform that delivers a press twice has it answered once.
#[tokio::test]
async fn a_press_that_comes_twice_is_one_answer() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    let press = chats.is_sent().await.buttons[0].press;
    for _ in 0..2 {
        let pressed = prima::chat::Inbound {
            said: prima::chat::Said::Pressed(press),
            ..wrote("77", "the same press", "")
        };
        assert_eq!(chats.comes(pressed, 50).await, Ok(()));
        assert_eq!(chats.hears().await, said("Denied."));
    }
}

/// Allowing once is there only where its person has this very chat allow it,
/// and a button that says so all the same is refused by Sanctum.
#[tokio::test]
async fn a_chat_allows_once_only_where_its_person_lets_it() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    let first = chats.house.asks_leave(&chats.cookie, "one.example").await;
    let shown = chats.is_sent().await;
    let press = forged(&shown, ChatVerdict::AllowOnce);
    assert_eq!(chats.presses("77", press).await, Ok(()));
    let (_, refused) = chats.hears().await;
    assert_ne!(refused, "Allowed once.");
    assert!(chats.waits(first).await, "it was not answered");

    chats.may_allow(channel, true).await;
    chats.house.asks_leave(&chats.cookie, "two.example").await;
    let shown = chats.is_sent().await;
    assert_eq!(offers(&shown), [ChatVerdict::Deny, ChatVerdict::AllowOnce]);
    let press = shown.buttons[1].press;
    // Taken back since it was shown, it is gone though the button is there.
    chats.may_allow(channel, false).await;
    assert_eq!(chats.presses("77", press).await, Ok(()));
    assert_eq!(chats.hears().await.1, refused);
    chats.may_allow(channel, true).await;
    assert_eq!(chats.presses("77", press).await, Ok(()));
    assert_eq!(chats.hears().await, said("Allowed once."));
}

/// What cannot be taken back, a secret, a reagent's own question and what is
/// signed for: a chat may say no to each and yes to none, also where it may
/// allow other things once.
#[tokio::test]
async fn no_card_above_a_chats_ceiling_is_allowed_from_it() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.may_allow(channel, true).await;
    let operation = |name: &'static str| LineKind::Operation {
        operation: OpName::declared(name),
        on: "std_01a09fee-07cc-791f-a598-e7f90608c9e2".to_owned(),
        called: None,
        entry: None,
        registry: None,
        elsewhere: false,
    };
    for kind in [
        LineKind::Storage {
            path: "data/notes/a.md".to_owned(),
            action: StorageAction::Delete,
            declared: "data/notes/".to_owned(),
            writes: None,
        },
        operation("feed.delete"),
        operation("schedule.delete"),
    ] {
        let asked = format!("{kind:?}");
        let card = chats.house.turn_asks(&chats.cookie, kind).await;
        let shown = chats.is_sent().await;
        assert_eq!(offers(&shown), [ChatVerdict::Deny], "{asked}");
        assert!(shown.link.is_some(), "{asked}");
        let below = format!("To allow this, open CYFR.\n{WITHIN}");
        assert!(shown.body.ends_with(&below), "{asked}");
        let press = forged(&shown, ChatVerdict::AllowOnce);
        assert_eq!(chats.presses("77", press).await, Ok(()));
        assert_ne!(chats.hears().await.1, "Allowed once.", "{asked}");
        assert!(chats.waits(card).await, "{asked}");
    }

    // A confirmation is cancelled from a chat, and signed for on no button.
    let args = json!({ "label": "WeChat" });
    let asked = chats.house.calls(&chats.cookie, "channel.create", &args);
    assert_eq!(asked.await.status, 428);
    let shown = chats.is_sent().await;
    assert_eq!(offers(&shown), [ChatVerdict::Cancel]);
    for verdict in [ChatVerdict::AllowOnce, ChatVerdict::Deny] {
        let press = forged(&shown, verdict);
        assert_eq!(chats.presses("77", press).await, Ok(()));
        let (_, refused) = chats.hears().await;
        assert!(!["Allowed once.", "Denied."].contains(&&*refused));
    }
    let press = shown.buttons[0].press;
    assert_eq!(chats.presses("77", press).await, Ok(()));
    assert_eq!(chats.hears().await, said("Cancelled."));
}

/// A card is its person's own. Whoever else presses what they were shown, in
/// that chat or in another, answers nothing.
#[tokio::test]
async fn nobody_but_its_person_answers_a_card() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    let card = chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    let press = chats.is_sent().await.buttons[0].press;
    assert_eq!(chats.presses("78", press).await, Ok(()));
    assert_eq!(
        chats.hears().await,
        ("78".to_owned(), NOT_PAIRED.to_owned())
    );
    let another = prima::chat::Inbound {
        user: "somebody else".to_owned(),
        said: prima::chat::Said::Pressed(press),
        ..wrote("77", "press 9", "")
    };
    assert_eq!(chats.comes(another, 9).await, Ok(()));
    assert_eq!(chats.hears().await, said(NOT_PAIRED));
    assert!(chats.waits(card).await);
}

/// Its person has more chats than one, and what each may answer is its own.
/// A button that was shown in one answers nothing in another, nor in the same
/// place once it is paired anew.
#[tokio::test]
async fn a_button_works_in_the_chat_it_was_shown_in_alone() {
    const NOT_SHOWN_HERE: &str =
        "That button doesn't belong to this chat. Open CYFR to answer the card.";
    let mut chats = Chats::new().await;
    let first = chats.paired().await;
    let code = chats.pairs_beside().await;
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(chats.hears().await.0, "78");
    chats.may_allow(first, true).await;
    chats.house.begins_by(BegunBy::Standing(first));
    let card = chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    let (one, other) = (chats.is_sent().await, chats.is_sent().await);
    let (hers, beside) = if one.chat == "77" {
        (one, other)
    } else {
        (other, one)
    };
    assert_eq!((&*hers.chat, &*beside.chat), ("77", "78"));
    let [_, allows] = &hers.buttons[..] else {
        panic!("the first allows once")
    };
    let presses = [
        ("78", allows.press),
        ("78", hers.buttons[0].press),
        ("77", beside.buttons[0].press),
    ];
    for (chat, press) in presses {
        assert_eq!(chats.presses(chat, press).await, Ok(()));
        let refused = (chat.to_owned(), NOT_SHOWN_HERE.to_owned());
        assert_eq!(chats.hears().await, refused);
    }
    // The first is paired anew, and is shown what waits as another chat.
    let (_, code) = chats.pairs().await;
    for _ in 0..2 {
        assert!(chats.hears().await.1.starts_with("Connect a chat\n"));
    }
    assert_eq!(chats.writes("77", &code).await, Ok(()));
    let shown = loop {
        let out = chats.is_sent().await;
        if !out.buttons.is_empty() {
            break out;
        }
    };
    assert_eq!((&*shown.chat, shown.buttons[0].press.card), ("77", card));
    assert_eq!(chats.presses("77", allows.press).await, Ok(()));
    assert_eq!(chats.hears().await, said(NOT_SHOWN_HERE));
    // It was answered by none of those, and is by its own.
    let press = shown.buttons[0].press;
    assert_eq!(chats.presses("77", press).await, Ok(()));
    assert_eq!(chats.hears().await, said("Denied."));
}

/// What is done in CYFR alone is said to be, and begins no turn.
#[tokio::test]
async fn a_command_for_what_is_done_in_cyfr_is_said_to_nobodys_aqua() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    for command in [
        "/new",
        " /threads ",
        "/crew",
        "/new Garden plans",
        "/crew\nnow",
    ] {
        assert_eq!(chats.writes("77", command).await, Ok(()));
        assert_eq!(
            chats.hears().await,
            said("Open CYFR to do that."),
            "{command}"
        );
    }
    assert!(chats.sent().is_empty());
    // What only begins alike, or has one in it, is a message.
    let messages = ["/newest first", "what does /new do?", "/crewing"];
    for message in messages {
        assert_eq!(chats.writes("77", message).await, Ok(()));
    }
    assert_eq!(chats.sent(), messages);
    chats.hears_nothing().await;
}

/// A declared restore suspends every chat. None is told anything after, the
/// list of what was suspended above all, and none is heard.
#[tokio::test]
async fn a_restore_silences_every_chat_at_once() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    let code = {
        let (_, code) = chats.pairs().await;
        let (chat, card) = chats.hears().await;
        assert!(chat == "77" && card.starts_with("Connect a chat\n"));
        code
    };
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(chats.hears().await.0, "78");
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    chats.house.thread.aqua_says("Hello.");
    assert_eq!(chats.hears().await, said("Hello."));
    chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    // Each of the two is shown it, in no order.
    let (one, other) = (chats.is_sent().await, chats.is_sent().await);
    assert_ne!(one.chat, other.chat);
    let press = one.buttons[0].press;

    // A home is restored between two openings.
    chats.closes().await;
    let store = chats.house.sanctum.store();
    let restore = RestoreId::mint(3, [7; 10]);
    arca::testkit::declare_restore(store, restore);
    let restored = beneath(&chats.house.sanctum).restore(restore).await;
    restored.unwrap();
    chats.opens_again();
    chats.house.thread.aqua_says("Too late.");
    chats.hears_nothing().await;
    // Nobody asks the platform for more: what is written or pressed there
    // stays there.
    let late = async {
        chats.presses("77", press).await.unwrap();
    };
    let heard = tokio::time::timeout(Duration::from_millis(200), late).await;
    assert!(heard.is_err(), "nothing is read of any chat");
    chats.hears_nothing().await;
    assert_eq!(chats.sent(), ["Hi"]);
    let live = chats.house.sanctum.channels().live().await.unwrap();
    assert!(live.is_empty());
}

/// A platform may take a message only for a while after its person wrote.
/// What is to be said past that waits, and comes in its order once they do.
#[tokio::test]
async fn what_a_platform_takes_later_is_said_once_its_person_writes() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    thread.aqua_says("Hello.");
    assert_eq!(chats.hears().await, said("Hello."));

    chats.refuses([BridgeError::CannotWriteNow]);
    thread.aqua_says("Your plants.");
    thread.aqua_says("And your bins.");
    chats.hears_nothing().await;
    // A card that waits then, and is answered meanwhile, is not spoken of.
    let gone = chats.house.asks_leave(&chats.cookie, "gone.example").await;
    assert!(chats.waits(gone).await);
    chats.house.asks_leave(&chats.cookie, "here.example").await;
    chats.hears_nothing().await;

    assert_eq!(chats.writes("77", "I am back").await, Ok(()));
    let mut heard = Vec::new();
    for _ in 0..3 {
        heard.push(chats.hears().await.1);
    }
    let (cards, said): (Vec<_>, Vec<_>) = heard
        .iter()
        .partition(|text| text.starts_with("Send a request"));
    assert_eq!(said, ["Your plants.", "And your bins."]);
    assert!(cards[0].contains("here.example"), "{cards:?}");
    chats.hears_nothing().await;
}

/// What a chat is told in the place of what its platform refuses.
const NOT_TAKEN: &str = "This CYFR couldn't deliver a message to this chat. Open CYFR to read it.";

/// A platform may find something wrong with one answer, or with one card, and
/// goes on taking others. Its person is told that there is something, once,
/// and where.
#[tokio::test]
async fn what_a_platform_refuses_is_said_to_be_in_cyfr() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    chats.refuses([BridgeError::Refused]);
    thread.aqua_says("Something it does not like.");
    assert_eq!(chats.hears().await, said(NOT_TAKEN));
    thread.aqua_says("Your plants.");
    assert_eq!(chats.hears().await, said("Your plants."));

    chats.refuses([BridgeError::Refused]);
    let card = chats.house.asks_leave(&chats.cookie, "one.example").await;
    assert_eq!(chats.hears().await, said(NOT_TAKEN));
    // It waits as it did, and is not shown again as others come.
    assert!(chats.waits(card).await);
    chats.house.asks_leave(&chats.cookie, "two.example").await;
    assert!(chats.hears().await.1.contains("two.example"));
    chats.hears_nothing().await;

    // One that may have gone out is not said again, and not said to be
    // missing.
    for unknown in [BridgeError::Uncertain, BridgeError::Malformed] {
        chats.refuses([unknown]);
        thread.aqua_says("Perhaps.");
        thread.aqua_says("Surely.");
        assert_eq!(chats.hears().await, said("Surely."));
    }
}

/// Whoever blocks a bot is told nothing by it. What their Aqua said meanwhile
/// waits for them to come back, and nothing is tried until they do.
#[tokio::test]
async fn a_chat_that_takes_nothing_is_told_all_of_it_once_its_person_writes() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    chats.refuses([BridgeError::Refused; 2]);
    thread.aqua_says("Your plants.");
    thread.aqua_says("And your bins.");
    chats.hears_nothing().await;

    assert_eq!(chats.writes("77", "I am back").await, Ok(()));
    assert_eq!(chats.hears().await, said("Your plants."));
    assert_eq!(chats.hears().await, said("And your bins."));
    chats.hears_nothing().await;
}

/// The same of a card: it is shown once they write, if it waits still.
#[tokio::test]
async fn a_card_waits_for_whoever_takes_nothing() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    chats.refuses([BridgeError::Refused; 2]);
    let card = chats.house.asks_leave(&chats.cookie, "one.example").await;
    chats.hears_nothing().await;
    assert_eq!(chats.writes("77", "I am back").await, Ok(()));
    assert!(chats.hears().await.1.contains("one.example"));
    chats.hears_nothing().await;
    assert!(chats.waits(card).await);
}

/// The notice is a message like any other: one that is taken later waits with
/// what it is of, and one that may have gone out is not said again.
#[tokio::test]
async fn what_becomes_of_the_notice_is_no_other_than_of_an_answer() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    chats.refuses([BridgeError::Refused, BridgeError::CannotWriteNow]);
    thread.aqua_says("One.");
    chats.hears_nothing().await;
    assert_eq!(chats.writes("77", "I am back").await, Ok(()));
    assert_eq!(chats.hears().await, said("One."));

    chats.refuses([BridgeError::Refused, BridgeError::Uncertain]);
    thread.aqua_says("Two.");
    thread.aqua_says("Three.");
    assert_eq!(chats.hears().await, said("Three."));
    chats.hears_nothing().await;
}

/// What went out of an answer is never sent again. Whatever stopped the rest,
/// the notice is all that is owed from there on, whoever opens the home next.
#[tokio::test]
async fn what_went_out_of_an_answer_is_never_sent_again() {
    use BridgeError::{CannotWriteNow, Refused, Unavailable};
    for (stopped, opens_again) in [
        (Refused, false),
        (Refused, true),
        (Unavailable, false),
        (CannotWriteNow, false),
        (CannotWriteNow, true),
    ] {
        let mut chats = Chats::new().await;
        chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        let thread = chats.house.thread.clone();
        chats.takes_in_parts(1, Some(stopped));
        // The notice is tried at once where it may go, and its person has
        // blocked the bot by then.
        if stopped != CannotWriteNow {
            chats.takes_in_parts(0, Some(Refused));
        }
        thread.aqua_says("Long.");
        assert_eq!(chats.hears().await, said("Long."));
        if stopped != CannotWriteNow {
            assert_eq!(chats.hears().await, said(NOT_TAKEN), "{stopped:?}");
        }
        thread.aqua_says("Next.");
        chats.hears_nothing().await;
        if opens_again {
            chats.closes().await;
            chats.opens_again();
        } else {
            assert_eq!(chats.writes("77", "I am back").await, Ok(()));
        }
        assert_eq!(chats.hears().await, said(NOT_TAKEN), "{stopped:?}");
        assert_eq!(chats.hears().await, said("Next."));
        chats.hears_nothing().await;
    }
}

/// Where it is not known whether the rest went out, nothing is owed.
#[tokio::test]
async fn an_answer_whose_rest_is_not_known_is_left_at_that() {
    for unknown in [BridgeError::Uncertain, BridgeError::Malformed] {
        let mut chats = Chats::new().await;
        chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        chats.takes_in_parts(1, Some(unknown));
        chats.house.thread.aqua_says("Long.");
        assert_eq!(chats.hears().await, said("Long."));
        chats.hears_nothing().await;
        assert_eq!(chats.writes("77", "And?").await, Ok(()));
        chats.hears_nothing().await;
    }
}

/// What came while a chat took nothing may be further back than its thread is
/// sent again by the time its person writes. They are told once that there was
/// something, and hear what comes after.
#[tokio::test]
async fn what_waited_too_long_to_be_read_is_not_silent() {
    for opens_again in [false, true] {
        let mut chats = Chats::new().await;
        chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        let thread = chats.house.thread.clone();
        chats.refuses([BridgeError::CannotWriteNow]);
        thread.aqua_says("One.");
        chats.hears_nothing().await;
        let gone = thread.aqua_says("Two.");
        thread.forgets(gone);
        chats.hears_nothing().await;
        if opens_again {
            chats.closes().await;
            chats.opens_again();
        } else {
            assert_eq!(chats.writes("77", "I am back").await, Ok(()));
            // It was read before.
            assert_eq!(chats.hears().await, said("One."));
        }
        assert_eq!(chats.hears().await, said(NOT_TAKEN), "{opens_again}");
        thread.aqua_says("Three.");
        assert_eq!(chats.hears().await, said("Three."));
        chats.hears_nothing().await;
    }
}

/// The same of a chat for which nothing had waited: its home was away for so
/// long, or lost its place in the thread. It is told so each time that happens,
/// and hears what comes after.
#[tokio::test]
async fn what_a_chat_missed_is_not_silent_though_nothing_waited_for_it() {
    for opens_again in [false, true] {
        let mut chats = Chats::new().await;
        chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        let thread = chats.house.thread.clone();
        thread.aqua_says("One.");
        assert_eq!(chats.hears().await, said("One."));
        for (missed, after) in [("Two.", "Three."), ("Four.", "Five.")] {
            chats.hears_nothing().await;
            if opens_again {
                chats.closes().await;
            }
            // Nobody reads between the two.
            let gone = thread.aqua_says(missed);
            thread.forgets(gone);
            if opens_again {
                chats.opens_again();
            }
            assert_eq!(chats.hears().await, said(NOT_TAKEN), "{opens_again}");
            thread.aqua_says(after);
            assert_eq!(chats.hears().await, said(after));
        }
        chats.hears_nothing().await;
    }
}

/// It is said of one loss once, however often its home opens again, and also
/// where nothing came after it. What is lost after that is another.
#[tokio::test]
async fn what_a_chat_missed_is_said_once_however_often_it_opens_again() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    thread.aqua_says("One.");
    assert_eq!(chats.hears().await, said("One."));
    chats.hears_nothing().await;
    for _ in 0..2 {
        chats.closes().await;
        thread.aqua_says("Lost.");
        let gone = thread.aqua_says("And lost.");
        thread.forgets(gone);
        chats.opens_again();
        assert_eq!(chats.hears().await, said(NOT_TAKEN));
        for _ in 0..2 {
            chats.hears_nothing().await;
            chats.closes().await;
            chats.opens_again();
        }
        chats.hears_nothing().await;
    }
    thread.aqua_says("Two.");
    assert_eq!(chats.hears().await, said("Two."));
}

/// Where even that is not taken it waits, and is said once by the next opening.
#[tokio::test]
async fn that_a_chat_missed_something_is_said_once_by_the_next_opening() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    thread.aqua_says("One.");
    assert_eq!(chats.hears().await, said("One."));
    chats.hears_nothing().await;
    let fails = chats.holds_the_next();
    thread.aqua_says("Two.");
    let gone = thread.aqua_says("Three.");
    thread.forgets(gone);
    assert_eq!(chats.hears().await, said(NOT_TAKEN));
    fails.send(BridgeError::CannotWriteNow).unwrap();
    chats.hears_nothing().await;
    chats.closes().await;
    chats.opens_again();
    assert_eq!(chats.hears().await, said(NOT_TAKEN));
    chats.hears_nothing().await;
}

/// What a chat was shown of a card is known to the next opening: it is not
/// shown again, and nor is one that may have gone out. One that was not is.
#[tokio::test]
async fn a_card_that_went_out_is_not_shown_by_the_next_opening() {
    use BridgeError::{CannotWriteNow, Uncertain};
    for (why, again) in [(None, 0), (Some(Uncertain), 0), (Some(CannotWriteNow), 1)] {
        let mut chats = Chats::new().await;
        let channel = chats.paired().await;
        chats.house.begins_by(BegunBy::Standing(channel));
        if let Some(why) = why {
            chats.takes_in_parts(0, Some(why));
        }
        let card = chats.house.asks_leave(&chats.cookie, "one.example").await;
        assert!(chats.hears().await.1.contains("one.example"));
        chats.hears_nothing().await;
        chats.closes().await;
        chats.opens_again();
        for _ in 0..again {
            assert!(chats.hears().await.1.contains("one.example"), "{why:?}");
        }
        chats.hears_nothing().await;
        assert!(chats.waits(card).await);
    }
}

/// A card that went out in part is owed by its parts. The rest of it goes out
/// once that may, by whichever opening, and no part goes twice.
#[tokio::test]
async fn the_rest_of_a_card_is_sent_and_no_part_twice() {
    use BridgeError::{CannotWriteNow, Unavailable};
    for (stopped, opens_again) in [
        (Unavailable, false),
        (CannotWriteNow, false),
        (CannotWriteNow, true),
    ] {
        let mut chats = Chats::new().await;
        let channel = chats.paired().await;
        chats.house.begins_by(BegunBy::Standing(channel));
        chats.takes_in_parts(2, Some(stopped));
        chats.house.asks_leave(&chats.cookie, "one.example").await;
        let first = chats.is_sent().await;
        if stopped == CannotWriteNow {
            assert_eq!(chats.had(), 0);
            chats.hears_nothing().await;
            if opens_again {
                chats.closes().await;
                chats.opens_again();
            } else {
                assert_eq!(chats.writes("77", "I am back").await, Ok(()));
            }
        }
        let rest = chats.is_sent().await;
        assert_eq!((&rest, chats.had()), (&first, 2), "{stopped:?}");
        chats.hears_nothing().await;
        chats.closes().await;
        chats.opens_again();
        chats.hears_nothing().await;
    }
}

/// Where the rest of it is refused the notice is owed, and by the next
/// opening too it is all that is.
#[tokio::test]
async fn a_card_whose_rest_is_refused_is_owed_its_notice() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    chats.takes_in_parts(1, Some(BridgeError::Refused));
    chats.takes_in_parts(0, Some(BridgeError::Refused));
    chats.house.asks_leave(&chats.cookie, "one.example").await;
    assert!(chats.hears().await.1.contains("one.example"));
    assert_eq!(chats.hears().await, said(NOT_TAKEN));
    chats.hears_nothing().await;
    for heard in [Some(NOT_TAKEN), None] {
        chats.closes().await;
        chats.opens_again();
        if let Some(heard) = heard {
            assert_eq!(chats.hears().await, said(heard));
        }
        chats.hears_nothing().await;
    }
}
