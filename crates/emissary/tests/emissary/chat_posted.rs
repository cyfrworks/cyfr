// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A platform that posts what is written: how it finds that an address is a
//! chat's, what it signs, and what of a delivery is taken.

use std::time::Duration;

use prima::chat::{BridgeError, Platform};
use prima::teller::{Job, MacScheme};
use prima::{Ingress, StandingId};
use sanctum::BegunBy;
use sanctum::testing::{bob, stop};
use serde_json::json;

use crate::chat::{BOT, Chats, NOT_PAIRED, SIGNED, credential, paired_on, sealed};
use crate::support::{Ask, House, Reply, WITHIN};

fn refused(class: &str, reason: &str) -> (String, String) {
    (class.to_owned(), reason.to_owned())
}

/// A signature by its looks. Whether it is one is the teller's to say.
fn signature() -> String {
    format!("{}{}", SIGNED.prefix, "0a".repeat(32))
}

fn path(channel: StandingId) -> String {
    format!("/chat/whatsapp/{channel}")
}

fn asks(channel: StandingId, token: &str) -> String {
    let query = format!("hub.mode=subscribe&hub.challenge=1158201444&hub.verify_token={token}");
    format!("{}?{query}", path(channel))
}

/// Whether `reply` is what everyone is told whom nothing takes anything of.
fn is_nobodys(reply: &Reply) -> bool {
    reply.status == 401 && reply.why() == refused("unauthenticated", "delivery_refused")
}

fn is_later(reply: &Reply) -> bool {
    reply.status == 503 && reply.why() == refused("unavailable", "delivery_not_taken_yet")
}

impl Chats {
    async fn posts_to(&self, path: &str, body: &str) -> Reply {
        let ask = Ask::verb("POST", path).body(body.to_owned());
        let ask = ask.header(SIGNED.header, &signature());
        self.house.asks(Ingress::Proxy, proxied(ask)).await
    }

    /// The platform posts `body` to the address of `channel`.
    async fn posts(&self, channel: StandingId, body: &str) -> Reply {
        self.posts_to(&path(channel), body).await
    }

    /// What it says became of a message, as often as it is told to say so
    /// again.
    async fn reports(&self, channel: StandingId, body: &str) {
        let says = async {
            loop {
                let reply = self.posts(channel, body).await;
                if !is_later(&reply) {
                    return reply;
                }
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
        };
        let reply = tokio::time::timeout(WITHIN, says).await;
        assert_eq!(reply.expect("it is taken").status, 200, "{body}");
    }

    async fn gets(&self, path: &str) -> Reply {
        self.house
            .asks(Ingress::Proxy, proxied(Ask::get(path)))
            .await
    }

    /// A chat that is paired by what is posted, with what it was told read.
    async fn paired_by_post(&mut self) -> StandingId {
        let (channel, code) = self.pairs().await;
        let paired = self.posts(channel, &format!("77 m1 {code}")).await;
        assert_eq!(paired.status, 200, "{paired:?}");
        let told = ("77".to_owned(), paired_on("WhatsApp"));
        assert_eq!(self.hears().await, told);
        channel
    }
}

/// `ask` as it comes from outside, through the proxy there.
fn proxied(ask: Ask) -> Ask {
    ask.host("proxied.example")
        .header("x-forwarded-proto", "https")
}

/// Before it posts anything, a platform asks with the token it was given
/// whether the address is the chat's, and is answered with what it brought.
#[tokio::test]
async fn an_address_answers_whoever_shows_the_chats_own_token() {
    let mut chats = Chats::posted(|custody| custody).await;
    let (channel, code, token) = chats.pairs_whole().await;
    let token = token.unwrap();
    // As soon as it is asked for, and for as long as it is a chat.
    for _ in 0..2 {
        let answered = chats.gets(&asks(channel, &token)).await;
        assert_eq!((answered.status, answered.text()), (200, "1158201444"));
        for (header, value) in [
            ("content-type", "text/plain; charset=utf-8"),
            ("x-content-type-options", "nosniff"),
            ("cache-control", "no-store"),
        ] {
            assert_eq!(answered.header(header), Some(value));
        }
        assert_eq!(answered.header("set-cookie"), None);
        if chats.sent().is_empty() {
            let paired = chats.posts(channel, &format!("77 m1 {code}")).await;
            assert_eq!(paired.status, 200);
            chats.hears().await;
        }
    }
    // Nothing was said to anyone's Aqua by it, and no signature looked at.
    assert!(chats.sent().is_empty());

    let unknown = StandingId::mint(1, [9; 10]);
    let telegram = asks(channel, &token).replace("whatsapp", "telegram");
    let whole = asks(channel, &token);
    for path in [
        asks(channel, "wrong"),
        // What the address says itself, and the code, are not the token.
        asks(channel, &channel.to_string()),
        asks(channel, &code),
        asks(unknown, &token),
        telegram,
        whole.replace("whatsapp", "signal"),
        whole.replace("subscribe", "unsubscribe"),
        whole.replace("1158201444", "%3Cscript%3E"),
        whole.replace("1158201444", ""),
        format!("{whole}&hub.challenge=1"),
        path(channel),
    ] {
        let answered = chats.gets(&path).await;
        assert!(is_nobodys(&answered), "{path}: {answered:?}");
    }
    stop(&chats.house.sanctum, channel, false).await;
    assert!(is_nobodys(&chats.gets(&whole).await));
}

#[tokio::test]
async fn whoever_guesses_at_a_token_is_stopped() {
    let chats = Chats::posted(|custody| custody).await;
    let (channel, _, token) = chats.pairs_whole().await;
    for _ in 0..20 {
        assert!(is_nobodys(&chats.gets(&asks(channel, "wrong")).await));
    }
    let token = asks(channel, &token.unwrap());
    assert_eq!(chats.gets(&token).await.status, 429);
}

/// From the code that pairs it to its answers: all of it is posted, and the
/// teller is asked of each delivery before a byte of it is read.
#[tokio::test]
async fn a_chat_is_paired_and_carried_by_what_is_posted() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    let asked = chats.house.custody.asked();
    let Some((
        Job::Verify {
            scheme, binding, ..
        },
        body,
    )) = asked.last()
    else {
        panic!("the teller is asked")
    };
    assert_eq!(*scheme, MacScheme::HmacSha256);
    assert_ne!(binding.entry.to_string(), BOT);
    assert!(body.starts_with(b"77 m1 "));

    let two = "77 m2 What is the weather?\n77 m3 And tomorrow?";
    for _ in 0..2 {
        // Delivered again, whole, each is said once.
        assert_eq!(chats.posts(channel, two).await.status, 200);
        assert_eq!(chats.sent(), ["What is the weather?", "And tomorrow?"]);
    }
    chats.house.thread.aqua_says("Fair.");
    let fair = ("77".to_owned(), "Fair.".to_owned());
    assert_eq!(chats.hears().await, fair);
    // Whoever is paired with nobody is told so, there as anywhere.
    assert_eq!(chats.posts(channel, "78 m4 Hello?").await.status, 200);
    assert_eq!(
        chats.hears().await,
        ("78".to_owned(), NOT_PAIRED.to_owned())
    );
    // One its bridge can make nothing of is taken: it would be no other when
    // it came again.
    assert_eq!(chats.posts(channel, "\u{0}").await.status, 200);
    assert_eq!(chats.sent().len(), 2);
}

/// Whatever is wrong with a delivery is said alike, and what is not signed
/// where it should be is refused before the teller is asked.
#[tokio::test]
async fn a_delivery_nobody_signed_is_nobodys() {
    let script =
        |custody: sanctum::testing::FakeCustody| custody.verifies(Ok(true)).verifies(Ok(false));
    let mut chats = Chats::posted(script).await;
    let channel = chats.paired_by_post().await;
    // The teller says that the secret did not sign it.
    assert!(is_nobodys(&chats.posts(channel, "77 m2 Hi").await));
    let asked = chats.house.custody.asked().len();
    let (own, unknown) = (path(channel), path(StandingId::mint(1, [9; 10])));
    for elsewhere in [
        &*unknown,
        &own.replace("whatsapp", "telegram"),
        &own.replace("whatsapp", "slack"),
        &own.replace("whatsapp", "signal"),
        "/chat/whatsapp/77",
    ] {
        let refused = chats.posts_to(elsewhere, "77 m2 Hi").await;
        assert!(is_nobodys(&refused), "{elsewhere}: {refused:?}");
    }
    let whole = signature();
    for signature in [
        None,
        Some("sha256=00"),
        Some("0a"),
        Some(&*format!("{whole}, {whole}")),
    ] {
        let ask = Ask::verb("POST", &own).body("77 m2 Hi".to_owned());
        let ask = match signature {
            Some(signature) => ask.header(SIGNED.header, signature),
            None => ask,
        };
        let refused = chats.house.asks(Ingress::Proxy, proxied(ask)).await;
        assert!(is_nobodys(&refused), "{signature:?}: {refused:?}");
    }
    // None of those went as far as the teller.
    assert_eq!(chats.house.custody.asked().len(), asked);
    assert!(chats.sent().is_empty());
    chats.hears_nothing().await;
}

/// What its person wrote longer ago than their platform sends anything again is
/// taken by nobody, however well it is signed.
#[tokio::test]
async fn what_was_written_long_ago_is_taken_no_more() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    let now = chats.house.sanctum.store().now().0;
    let days = |days: u64| now - days * 24 * 60 * 60 * 1_000;
    let (past, within) = (days(7) - 1, days(7) + 60_000);
    let posted = format!("at {past} 77 21 Long ago\nat {within} 77 22 Lately");
    chats.reports(channel, &posted).await;
    assert_eq!(chats.sent(), ["Lately"]);
}

/// What cannot be looked at now is to be posted again, and is then taken.
#[tokio::test]
async fn a_delivery_that_could_not_be_checked_comes_again() {
    let away = prima::Refusal::new(
        prima::Class::Unavailable,
        prima::Reason::new("teller_unavailable"),
        "The teller is away.",
    );
    let script =
        |custody: sanctum::testing::FakeCustody| custody.verifies(Ok(true)).verifies(Err(away));
    let mut chats = Chats::posted(script).await;
    let channel = chats.paired_by_post().await;
    assert!(is_later(&chats.posts(channel, "77 m2 Hi").await));
    assert!(chats.sent().is_empty());
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    assert_eq!(chats.sent(), ["Hi"]);
}

/// The address of a chat that waits for its code takes that alone. What a
/// paired one wrote is kept back until it has it, and is not lost.
#[tokio::test]
async fn the_address_of_a_chat_that_waits_takes_its_code_alone() {
    let mut chats = Chats::posted(|custody| custody).await;
    chats.paired_by_post().await;
    let (second, code) = chats.pairs().await;
    // The first is shown the card there was.
    assert!(chats.hears().await.1.starts_with("Connect a chat\n"));
    assert!(is_later(&chats.posts(second, "77 m2 Hi").await));
    assert!(chats.sent().is_empty());
    let both = format!("78 m3 {code}\n77 m2 Hi");
    assert_eq!(chats.posts(second, &both).await.status, 200);
    assert_eq!(
        chats.hears().await,
        ("78".to_owned(), paired_on("WhatsApp"))
    );
    assert_eq!(chats.sent(), ["Hi"]);
}

/// A chat that is paused, revoked or suspended takes nothing at its address,
/// and nothing goes out of it.
#[tokio::test]
async fn nothing_is_taken_at_the_address_of_a_chat_that_ended() {
    for for_good in [true, false] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        stop(&chats.house.sanctum, channel, for_good).await;
        let asked = chats.house.custody.asked().len();
        assert!(is_nobodys(&chats.posts(channel, "77 m3 Hello?").await));
        assert_eq!(chats.house.custody.asked().len(), asked);
        chats.house.thread.aqua_says("Too late.");
        chats.hears_nothing().await;
        assert_eq!(chats.sent(), ["Hi"]);
    }
}

/// A platform may say only later that it did not deliver what it took, since
/// its person wrote too long ago. That is said again once they write, and
/// nothing beside.
#[tokio::test]
async fn what_did_not_reach_its_person_after_all_is_said_again() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    let thread = chats.house.thread.clone();
    for said in ["Hello.", "Your plants.", "And your bins."] {
        thread.aqua_says(said);
        assert_eq!(chats.hears().await.1, said);
    }
    // The greeting was the first that was sent, and these the next three.
    // What is said of them comes in no order.
    for lost in ["sent-4", "sent-3", "sent-4"] {
        chats.reports(channel, lost).await;
    }
    chats.hears_nothing().await;
    assert_eq!(chats.posts(channel, "77 m3 I am back").await.status, 200);
    for said in ["Your plants.", "And your bins."] {
        assert_eq!(chats.hears().await.1, said);
    }
    chats.hears_nothing().await;
    // What nobody here sent is nobody's.
    chats.reports(channel, "sent-99").await;
    chats.hears_nothing().await;
}

/// A platform may say the same thing twice, and late. Once a message is on
/// its way anew, what it says of the one before is about nothing.
#[tokio::test]
async fn a_notice_that_comes_twice_or_late_says_nothing_twice() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    let thread = chats.house.thread.clone();
    let all = ["One.", "Two.", "Three."];
    for said in all {
        thread.aqua_says(said);
        assert_eq!(chats.hears().await.1, said);
    }
    chats.reports(channel, "sent-2").await;
    assert_eq!(chats.posts(channel, "77 m3 I am back").await.status, 200);
    // The others reached them, as far as anyone knows.
    assert_eq!(chats.hears().await.1, "One.");
    for again in ["sent-2", "sent-2"] {
        chats.reports(channel, again).await;
        chats.hears_nothing().await;
    }
    // What is heard of another only now is said as soon as it is: they wrote
    // since that was sent.
    chats.reports(channel, "sent-4").await;
    assert_eq!(chats.hears().await.1, "Three.");
    // Nor does it hold up what comes next, which is known by an id of its
    // own.
    thread.aqua_says("Four.");
    assert_eq!(chats.hears().await.1, "Four.");
    chats.reports(channel, "sent-7").await;
    chats.hears_nothing().await;
    assert_eq!(chats.posts(channel, "77 m4 Yes?").await.status, 200);
    assert_eq!(chats.hears().await.1, "Four.");
    chats.hears_nothing().await;
}

/// The one line a chat is told in the place of what it did not take.
const NOT_TAKEN: &str = "This CYFR couldn't deliver a message to this chat. Open CYFR to read it.";

/// What may have arrived is not said again, whatever is found out of what was
/// said before it: neither at once nor by the next opening.
#[tokio::test]
async fn what_may_have_arrived_is_never_said_again() {
    for opens_again in [false, true] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        let thread = chats.house.thread.clone();
        thread.aqua_says("One.");
        assert_eq!(chats.hears().await.1, "One.");
        chats.refuses([BridgeError::Uncertain]);
        thread.aqua_says("Two, perhaps.");
        thread.aqua_says("Three.");
        assert_eq!(chats.hears().await.1, "Three.");

        chats.reports(channel, "sent-2").await;
        chats.hears_nothing().await;
        if opens_again {
            // Whether it may write there by now is for the platform to say.
            chats.closes().await;
            chats.opens_again();
        } else {
            assert_eq!(chats.posts(channel, "77 m3 I am back").await.status, 200);
        }
        assert_eq!(chats.hears().await.1, "One.");
        thread.aqua_says("Four.");
        assert_eq!(chats.hears().await.1, "Four.");
        chats.hears_nothing().await;
    }
}

/// A platform that finds out later that it cannot deliver a message says so
/// as well as one that refuses it at once, and its person is told the same:
/// once, however often it is said. The same of a card, which waits as it did.
#[tokio::test]
async fn what_is_refused_after_all_is_said_to_be_in_cyfr() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    let thread = chats.house.thread.clone();
    for said in ["One.", "Two."] {
        thread.aqua_says(said);
        assert_eq!(chats.hears().await.1, said);
    }
    chats.reports(channel, "lost sent-2").await;
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.reports(channel, "lost sent-2").await;
    chats.hears_nothing().await;

    let card = chats.house.asks_leave(&chats.cookie, "out.example").await;
    assert!(chats.hears().await.1.contains("out.example"));
    for _ in 0..2 {
        chats.reports(channel, "lost sent-5").await;
    }
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.hears_nothing().await;
    assert!(chats.waits(card).await);
    // It went on throughout.
    thread.aqua_says("Three.");
    assert_eq!(chats.hears().await.1, "Three.");
}

/// Whoever does not get even the notice gets nothing there. It waits until
/// they write, however often it is lost, and it is all that waits.
#[tokio::test]
async fn a_notice_that_is_lost_waits_for_its_person() {
    for lost in ["", "lost "] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        chats.house.thread.aqua_says("One.");
        assert_eq!(chats.hears().await.1, "One.");
        chats.reports(channel, "lost sent-2").await;
        assert_eq!(chats.hears().await.1, NOT_TAKEN);
        for (notice, writes) in [("sent-3", "77 m3 Yes?"), ("sent-4", "77 m4 And?")] {
            let push = format!("{lost}{notice}");
            chats.reports(channel, &push).await;
            chats.hears_nothing().await;
            assert_eq!(chats.posts(channel, writes).await.status, 200);
            assert_eq!(chats.hears().await.1, NOT_TAKEN);
        }
        chats.hears_nothing().await;
    }
}

/// An answer that went in parts is known by each of them. It is said again
/// only where none of it arrived; where one may have, its person is told that
/// there is more, and once.
#[tokio::test]
async fn a_lost_part_of_an_answer_is_not_silent() {
    for (lost, now, later) in [
        // Too long ago for both, so none of it is there.
        (&["sent-2", "sent-3"][..], None, Some("Long.")),
        // The other may be there.
        (&["sent-2"], None, Some(NOT_TAKEN)),
        (&["sent-3"], None, Some(NOT_TAKEN)),
        (&["lost sent-2"], Some(NOT_TAKEN), None),
        (&["lost sent-3", "lost sent-2"], Some(NOT_TAKEN), None),
    ] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        chats.takes_in_parts(2, None);
        chats.house.thread.aqua_says("Long.");
        assert_eq!(chats.hears().await.1, "Long.");
        for message in lost {
            chats.reports(channel, message).await;
        }
        if let Some(now) = now {
            assert_eq!(chats.hears().await.1, now, "{lost:?}");
        }
        chats.hears_nothing().await;
        assert_eq!(chats.posts(channel, "77 m3 I am back").await.status, 200);
        if let Some(later) = later {
            assert_eq!(chats.hears().await.1, later, "{lost:?}");
        }
        chats.hears_nothing().await;
    }
}

/// A platform may say so days later, however much was said since and whichever
/// opening of the home hears it.
#[tokio::test]
async fn a_message_is_known_for_as_long_as_it_may_be_lost() {
    for (opens_again, said_since) in [(false, 40), (true, 1)] {
        for (lost, wanted) in [("lost sent-2", NOT_TAKEN), ("sent-2", "First.")] {
            let mut chats = Chats::posted(|custody| custody).await;
            let channel = chats.paired_by_post().await;
            assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
            let thread = chats.house.thread.clone();
            thread.aqua_says("First.");
            assert_eq!(chats.hears().await.1, "First.");
            for n in 0..said_since {
                let since = format!("Since then {n}.");
                thread.aqua_says(&since);
                assert_eq!(chats.hears().await.1, since);
            }
            chats.hears_nothing().await;
            if opens_again {
                chats.closes().await;
                chats.opens_again();
                thread.aqua_says("Here again.");
                assert_eq!(chats.hears().await.1, "Here again.");
            }
            for _ in 0..2 {
                chats.reports(channel, lost).await;
            }
            // Where it is not known by this opening that its person may not
            // be written to, that is for the platform to say.
            if lost == "sent-2" && !opens_again {
                chats.hears_nothing().await;
                assert_eq!(chats.posts(channel, "77 m3 Back").await.status, 200);
            }
            assert_eq!(chats.hears().await.1, wanted, "{opens_again}");
            thread.aqua_says("Next.");
            assert_eq!(chats.hears().await.1, "Next.");
            chats.hears_nothing().await;
        }
    }
}

/// A chat that is paused is told nothing, and is owed the same once its person
/// has it go on: a failure that is reported then, and no card twice.
#[tokio::test]
async fn a_pause_forgets_nothing_a_chat_is_owed() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    chats.house.thread.aqua_says("One.");
    assert_eq!(chats.hears().await.1, "One.");
    chats.house.asks_leave(&chats.cookie, "out.example").await;
    assert!(chats.hears().await.1.contains("out.example"));
    chats.hears_nothing().await;
    for paused in [true, false] {
        let args = json!({ "channel": channel, "paused": paused });
        let updated = chats.house.calls(&chats.cookie, "channel.update", &args);
        assert_eq!(updated.await.status, 200);
        chats.hears_nothing().await;
        if paused {
            assert!(is_nobodys(&chats.posts(channel, "lost sent-2").await));
        }
    }
    chats.reports(channel, "lost sent-2").await;
    assert_eq!(chats.posts(channel, "77 m3 Back").await.status, 200);
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.hears_nothing().await;
}

/// A chat that was given back and is written nothing in for its Aqua is told
/// all the same what became of an answer.
#[tokio::test]
async fn a_loss_is_told_in_a_chat_that_follows_no_thread() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    let thread = chats.house.thread.clone();
    for said in ["One.", "Two."] {
        thread.aqua_says(said);
        assert_eq!(chats.hears().await.1, said);
    }
    chats.hears_nothing().await;
    for paused in [true, false] {
        let args = json!({ "channel": channel, "paused": paused });
        let updated = chats.house.calls(&chats.cookie, "channel.update", &args);
        assert_eq!(updated.await.status, 200);
        chats.hears_nothing().await;
    }
    // Nothing else of the thread is said again with it.
    chats.reports(channel, "lost sent-2").await;
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.reports(channel, "sent-3").await;
    assert_eq!(chats.hears().await.1, "Two.");
    chats.hears_nothing().await;
}

/// Somebody may write before they send their code, and is answered. What the
/// platform says became of that answer holds up no code that comes with it. By
/// itself, that it was lost is to be said again for as long as the channel
/// waits, and that it arrived is not.
#[tokio::test]
async fn a_report_holds_up_no_code() {
    for (report, status) in [("there sent-1", 200), ("lost sent-1", 503), ("sent-1", 503)] {
        for at_once in [true, false] {
            let mut chats = Chats::posted(|custody| custody).await;
            let (channel, code) = chats.pairs().await;
            assert_eq!(chats.posts(channel, "77 m1 Hello?").await.status, 200);
            assert_eq!(chats.hears().await.1, NOT_PAIRED);
            let code = format!("77 m2 {code}");
            if at_once {
                // The report is of a message that no chat was told anything by.
                chats.reports(channel, &format!("{report}\n{code}")).await;
            } else {
                let reply = chats.posts(channel, report).await;
                assert_eq!(reply.status, status, "{report}");
                assert_eq!(chats.posts(channel, &code).await.status, 200);
            }
            assert_eq!(chats.hears().await.1, paired_on("WhatsApp"), "{report}");
            chats.reports(channel, report).await;
            chats.hears_nothing().await;
        }
    }
}

/// The first part of a card may be known to be lost, or to be there, before
/// the rest of it has gone or while that is on its way. A lost one is spoken
/// of once the rest went, and one that is there is never sent again.
#[tokio::test]
async fn what_is_known_of_the_first_part_outlasts_the_rest() {
    for (first, on_its_way) in [("there", false), ("lost", true), ("", true)] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        chats.house.begins_by(BegunBy::Standing(channel));
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        chats.takes_in_parts(1, Some(BridgeError::CannotWriteNow));
        chats.house.asks_leave(&chats.cookie, "out.example").await;
        let card = chats.is_sent().await;
        chats.hears_nothing().await;
        let report = format!("{first} sent-2").trim_start().to_owned();
        let held = on_its_way.then(|| chats.holds_the_next());
        if !on_its_way {
            chats.reports(channel, &report).await;
        }
        assert_eq!(chats.posts(channel, "77 m3 Back").await.status, 200);
        assert_eq!((chats.is_sent().await, chats.had()), (card, 1), "{first}");
        if let Some(held) = held {
            chats.reports(channel, &report).await;
            drop(held);
        } else {
            // The rest is lost, and the first is there.
            chats.hears_nothing().await;
            chats.reports(channel, "sent-3").await;
            chats.hears_nothing().await;
            assert_eq!(chats.posts(channel, "77 m4 Again").await.status, 200);
        }
        assert_eq!(chats.hears().await.1, NOT_TAKEN, "{first}");
        chats.reports(channel, &report).await;
        chats.hears_nothing().await;
    }
}

/// The parts of an answer are known to the next opening each by itself.
#[tokio::test]
async fn the_parts_of_an_answer_outlast_the_home() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    chats.takes_in_parts(2, None);
    chats.house.thread.aqua_says("Long.");
    assert_eq!(chats.hears().await.1, "Long.");
    chats.hears_nothing().await;
    chats.closes().await;
    chats.opens_again();
    chats.house.thread.aqua_says("Here again.");
    assert_eq!(chats.hears().await.1, "Here again.");
    chats.reports(channel, "lost sent-3").await;
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.reports(channel, "lost sent-2").await;
    chats.hears_nothing().await;
}

/// What arrived is lost no more, and is not said again with another part.
#[tokio::test]
async fn what_arrived_is_not_owed() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    chats.takes_in_parts(2, None);
    chats.house.thread.aqua_says("Long.");
    assert_eq!(chats.hears().await.1, "Long.");
    chats.hears_nothing().await;
    for said in ["there sent-2", "there sent-2", "lost sent-2"] {
        chats.reports(channel, said).await;
        chats.hears_nothing().await;
    }
    chats.reports(channel, "sent-3").await;
    assert_eq!(chats.posts(channel, "77 m3 Back").await.status, 200);
    assert_eq!(chats.hears().await.1, NOT_TAKEN);
    chats.hears_nothing().await;
}

/// A thread is sent again only so far back. An answer that is owed and lies
/// further ends with the notice, and holds up nothing that comes after,
/// whether there is any such already or not.
#[tokio::test]
async fn an_owed_answer_that_can_be_read_no_more_is_not_silent() {
    for (opens_again, is_last) in [(false, false), (false, true), (true, false), (true, true)] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        let thread = chats.house.thread.clone();
        let gone = thread.aqua_says("Long ago.");
        assert_eq!(chats.hears().await.1, "Long ago.");
        if !is_last {
            thread.aqua_says("Known.");
            assert_eq!(chats.hears().await.1, "Known.");
        }
        chats.hears_nothing().await;
        thread.forgets(gone);
        chats.reports(channel, "sent-2").await;
        chats.hears_nothing().await;
        if opens_again {
            chats.closes().await;
            chats.opens_again();
        } else {
            assert_eq!(chats.posts(channel, "77 m3 Back").await.status, 200);
        }
        assert_eq!(chats.hears().await.1, NOT_TAKEN, "{opens_again} {is_last}");
        thread.aqua_says("Next.");
        assert_eq!(chats.hears().await.1, "Next.");
        chats.hears_nothing().await;
    }
}

/// Which message is on its way is not known until its platform took it. What
/// is said of one that nobody knows meanwhile is to be said again.
#[tokio::test]
async fn what_is_said_of_a_message_on_its_way_comes_again() {
    let mut chats = Chats::posted(|custody| custody).await;
    let channel = chats.paired_by_post().await;
    assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
    let fails = chats.holds_the_next();
    chats.house.thread.aqua_says("One.");
    assert_eq!(chats.hears().await.1, "One.");
    assert!(is_later(&chats.posts(channel, "lost sent-9").await));
    fails.send(BridgeError::Uncertain).unwrap();
    chats.hears_nothing().await;
    chats.reports(channel, "lost sent-9").await;
    chats.hears_nothing().await;
}

/// A card is on its way as the platform says that a message before it did not
/// arrive, and then does not go out itself. It is shown once its person
/// writes, beside that message. One that did go out is not shown again.
#[tokio::test]
async fn a_card_that_did_not_go_out_is_shown_by_the_next_round() {
    for why in [BridgeError::Unavailable, BridgeError::CannotWriteNow] {
        let mut chats = Chats::posted(|custody| custody).await;
        let channel = chats.paired_by_post().await;
        assert_eq!(chats.posts(channel, "77 m2 Hi").await.status, 200);
        chats.house.thread.aqua_says("One.");
        assert_eq!(chats.hears().await.1, "One.");
        chats.house.begins_by(BegunBy::Standing(channel));
        chats.house.asks_leave(&chats.cookie, "out.example").await;
        assert!(chats.hears().await.1.contains("out.example"));

        let fails = chats.holds_the_next();
        chats.house.asks_leave(&chats.cookie, "held.example").await;
        let held = chats.is_sent().await;
        assert!(held.body.contains("held.example"), "{held:?}");
        chats.reports(channel, "sent-2").await;
        // The next round has seen by now which cards wait.
        chats.hears_nothing().await;
        fails.send(why).unwrap();
        chats.hears_nothing().await;

        assert_eq!(chats.posts(channel, "77 m3 I am back").await.status, 200);
        let mut again = [chats.is_sent().await, chats.is_sent().await];
        again.sort_by_key(|out| out.buttons.len());
        let [message, card] = again;
        assert_eq!((&*message.body, message.buttons.len()), ("One.", 0));
        assert_eq!(card, held, "{why:?}");
        chats.hears_nothing().await;
    }
}

/// A home has chats of more people than one, and each of them signs what is
/// posted to their own with a secret they have. What Bob signs says nothing
/// of what Alice's chat was sent, though he names it rightly: before his is
/// paired, and after.
#[tokio::test]
async fn a_notice_of_one_person_says_nothing_of_anothers_chat() {
    const BOBS: &str = "ent_01a09fee-045b-770b-b745-a62792bb8811";
    const BOBS_SIGNER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8812";
    let mut chats = Chats::posted(|custody| custody.answers(sealed()).answers(sealed())).await;
    let hers = chats.paired_by_post().await;
    assert_eq!(chats.posts(hers, "77 m2 Hi").await.status, 200);
    let thread = chats.house.thread.clone();
    thread.aqua_says("One.");
    assert_eq!(chats.hears().await.1, "One.");

    let whose = bob();
    let cookie = chats.house.joins(&chats.cookie, &whose).await;
    let signed = async |op: &str, args: &serde_json::Value| {
        chats.house.signed_by(&whose, &cookie, op, args).await
    };
    for (entry, kind) in [(BOBS, "chat"), (BOBS_SIGNER, "signing")] {
        let args = credential(entry, kind, "graph.facebook.com");
        signed("vault.put", &args).await;
    }
    let args = json!({ "platform": "whatsapp", "bot": BOBS, "signed_with": BOBS_SIGNER });
    let unpaired = signed("channel.pair", &args).await["unpaired"].take();
    let his = StandingId::parse(unpaired["channel"].as_str().unwrap()).unwrap();
    let code = unpaired["code"].as_str().unwrap().to_owned();

    // An address that waits for its code takes nothing else.
    assert!(is_later(&chats.posts(his, "sent-2").await));
    thread.aqua_says("Two.");
    assert_eq!(chats.hears().await, ("77".to_owned(), "Two.".to_owned()));
    let paired = chats.posts(his, &format!("88 b1 {code}")).await;
    assert_eq!(paired.status, 200);
    assert_eq!(chats.hears().await.0, "88");
    for message in ["sent-1", "sent-2", "sent-3"] {
        assert_eq!(chats.posts(his, message).await.status, 200);
    }
    chats.hears_nothing().await;
    // Hers is neither told anything again nor kept waiting for her to write.
    thread.aqua_says("Three.");
    assert_eq!(chats.hears().await, ("77".to_owned(), "Three.".to_owned()));
    assert_eq!(chats.posts(hers, "77 m3 Yes").await.status, 200);
    chats.hears_nothing().await;
}

/// A home whose bridges all ask for what is written themselves has no such
/// address, whatever is posted to one.
#[tokio::test]
async fn a_platform_that_posts_nothing_has_no_address() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    for platform in Platform::ALL {
        let path = format!("/chat/{}/{channel}", platform.word());
        assert!(is_nobodys(&chats.posts_to(&path, "77 m1 Hi").await));
        let asks = format!("{path}?hub.mode=subscribe&hub.challenge=1&hub.verify_token=t");
        assert!(is_nobodys(&chats.gets(&asks).await));
    }
    let house = House::new();
    let ask = Ask::post(&path(channel), &json!({}));
    assert!(is_nobodys(&house.asks(Ingress::Proxy, proxied(ask)).await));
}
