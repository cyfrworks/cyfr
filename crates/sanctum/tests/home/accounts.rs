// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home ends as it reads an account's log: a key that was taken away
//! and is there again, an account that was recovered, and one that is closed.

use sanctum::Greeted;
use sanctum::ops::{DoorDemote, DoorDeny, DoorHandlers, VaultList};

use super::door::{
    asks, bob_administers, brings, caller_of, comes_at, home_of_three, invites, lets_back, refused,
    signed, waiting_invitations,
};
use super::sessions::{bob_and_device, device_of, home_of_both};
use super::*;

const LOCAL: &str = "http://127.0.0.1:4000";
const DAY_MS: u64 = 24 * 60 * MINUTE_MS;

/// Whether whoever has `caller` was told that it is over.
fn is_over(caller: &Caller) -> bool {
    let session = caller.session().map(|it| it.revoked().is_cancelled());
    let device = caller.device().map(|it| it.revoked().is_cancelled());
    session.or(device).expect("a session or a device")
}

/// `caller` is over: told so, and refused as what ended is.
async fn ended(home: &Home, caller: &Caller, what: &str) {
    let why = asks(home, caller).await.expect_err(what);
    let why = (why.class, why.reason.as_str(), why.stage);
    let over = (Class::Unauthenticated, "right_ended", Stage::Whose);
    assert_eq!((why, is_over(caller)), (over, true), "{what}");
}

async fn goes_on(home: &Home, caller: &Caller, what: &str) {
    assert_eq!(asks(home, caller).await, Ok(()), "{what}");
    assert!(!is_over(caller), "{what}");
}

/// The device of `account` says hello, and whether it is let in.
async fn is_let_in(home: &Home, account: &Account) -> bool {
    match home.says_hello_as(account, "Laptop").await {
        Ok(Greeted::LetIn(_)) => true,
        // Its key is listed: it is out until its person signs there.
        Ok(Greeted::Waits(_)) => false,
        Err(why) => {
            assert_eq!(why.reason.as_str(), "device_not_let_in");
            false
        }
    }
}

/// `account` signs in, in work of its own.
async fn begins(
    home: &Home,
    account: &Account,
) -> JoinHandle<Result<sanctum::NewSession, Refusal>> {
    let (sanctum, answer) = (home.sanctum.clone(), signed(home, account).await);
    home.directory.asked();
    let begun = tokio::spawn(async move { sanctum.people().sign_in(answer).await });
    while home.directory.asked().is_empty() {
        tokio::task::yield_now().await;
    }
    begun
}

/// A key that is taken away and listed again before the home reads the log
/// next ended what it had opened: a session, a device it let in, and the
/// device whose own it is. Nothing the other keys opened ends with it.
#[tokio::test]
async fn a_key_that_is_listed_again_ended_what_it_had_opened() {
    for of_device in [false, true] {
        let home = home();
        let me = home.alice().await;
        let device = device_of(&home.lets_device_in(&alice()).await);
        let log = if of_device {
            alice().with_its_device_again()
        } else {
            alice().with_its_passkey_again()
        };
        home.directory.serve(&alice().identifier, log.clone());
        goes_on(&home, &me, "nothing was read yet").await;
        goes_on(&home, &device, "nothing was read yet").await;
        testing::follow_all(&home.sanctum).await;
        ended(&home, &device, "the device").await;
        if of_device {
            goes_on(&home, &me, "the passkey's session").await;
        } else {
            ended(&home, &me, "the passkey's session").await;
        }

        // The key signs whoever has it in again, and what it opens from then
        // on is ended by no reading of the same log, however often it comes.
        let again = home.alice().await;
        testing::follow_all(&home.sanctum).await;
        testing::reading_arrives(&home.sanctum, person_of(&me), &log).await;
        goes_on(&home, &again, "a session after").await;
        // A device is out until its person lets it back in.
        assert!(!is_let_in(&home, &alice()).await);
        drop(home.lets_device_in(&alice()).await);
        assert!(is_let_in(&home, &alice()).await);
        testing::follow_all(&home.sanctum).await;
        assert!(is_let_in(&home, &alice()).await);
    }
}

/// Whoever recovers an account begins it anew: all it had opened ends, though
/// the very keys that opened it are listed again.
#[tokio::test]
async fn a_recovered_account_ends_all_it_had_opened_whichever_keys_it_lists() {
    let home = home();
    let me = home.alice().await;
    let device = device_of(&home.lets_device_in(&alice()).await);
    home.directory
        .serve(&alice().identifier, alice().recovered());
    // By whoever signs in next, and by no reading of the home's own.
    let again = home.alice().await;
    ended(&home, &me, "the session before").await;
    ended(&home, &device, "the device before").await;
    testing::follow_all(&home.sanctum).await;
    goes_on(&home, &again, "the session after").await;
    assert!(!is_let_in(&home, &alice()).await);
}

/// An account whose log has an entry of a kind that this release does not know
/// lets nobody in, whether or not the home knows it, and whoever is of it reads
/// that the home is what has to change. What it had opened stands.
#[tokio::test]
async fn an_account_with_an_entry_of_a_later_release_is_told_to_update_the_home() {
    let mut later = alice().recovered();
    let last = later.last_mut().unwrap();
    *last = last.replace("\"kind\":\"recover\"", "\"kind\":\"reclaim\"");
    for is_known in [false, true] {
        let home = home();
        let me = if is_known {
            Some(home.alice().await)
        } else {
            None
        };
        home.directory.serve(&alice().identifier, later.clone());
        let why = home.signs_in(&alice()).await.map(drop).unwrap_err();
        assert_eq!(why.reason.as_str(), "account_newer", "{is_known}");
        let says = "This CYFR has to be updated before this account can be used here.";
        assert_eq!(why.message, says, "{is_known}");
        if let Some(me) = &me {
            goes_on(&home, me, "what the home had read stands").await;
        }
    }
}

/// An account that a device's key changed lets nobody in, whether or not the
/// home knows it, and whoever is of it reads that their recovery code mends it.
/// Once it did they come in again, and all that was open before has ended. A
/// log that is broken otherwise is told as that, with no word of a code.
#[tokio::test]
async fn an_account_that_a_device_changed_is_told_what_mends_it_and_comes_in_once_it_did() {
    let refused = async |home: &Home, log: Vec<String>| {
        home.directory.serve(&alice().identifier, log);
        home.signs_in(&alice()).await.map(drop).unwrap_err()
    };
    let mut broken = alice().changed_by_its_device();
    let last = broken.last_mut().unwrap();
    *last = last.replace("\"seq\":3", "\"seq\":4");
    for is_known in [false, true] {
        let home = home();
        let me = if is_known {
            Some(home.alice().await)
        } else {
            None
        };
        let why = refused(&home, alice().changed_by_its_device()).await;
        assert_eq!(why.reason.as_str(), "account_spoiled", "{is_known}");
        assert!(
            why.message.contains("with your recovery code"),
            "{is_known}"
        );
        let why = refused(&home, broken.clone()).await;
        assert_eq!(why.reason.as_str(), "account_unfollowed", "{is_known}");
        assert!(!why.message.contains("recovery code"), "{is_known}");
        if let Some(me) = &me {
            goes_on(&home, me, "what the home had read stands").await;
        }

        home.directory.serve(&alice().identifier, alice().mended());
        let again = home.alice().await;
        goes_on(&home, &again, "the session after").await;
        if let Some(me) = &me {
            ended(&home, me, "the session before").await;
        }
    }
}

/// Two sign-ins of an account the home has not met may each read the whole of
/// its log. The one that read further ends what the other's key had opened,
/// where the key was taken away between them.
#[tokio::test]
async fn of_two_first_readings_the_later_ends_what_the_earlier_let_in() {
    let home = home_of_both();
    let admin = home.alice().await;
    let bob = bob_and_device();
    lets_back(&home, &admin, &bob).await;

    let (first, second) = (home.directory.slow(), home.directory.slow());
    let earlier = begins(&home, &bob).await;
    home.directory
        .serve(&bob.identifier, bob.with_its_passkey_again());
    let later = begins(&home, &bob).await;
    first.cancel();
    let earlier = caller_of(&home, earlier.await.unwrap().unwrap()).await;
    goes_on(&home, &earlier, "the first to come").await;
    second.cancel();
    let later = caller_of(&home, later.await.unwrap().unwrap()).await;
    ended(&home, &earlier, "the first to come").await;
    goes_on(&home, &later, "the other").await;
}

/// An account its directory says is closed ends here as the home hears of it,
/// by a reading of its own or as somebody signs in: every session and every
/// device of its person, and what a chat of theirs had started. Nobody is let
/// in by it any more, and nobody else is touched.
#[tokio::test]
async fn an_account_that_is_closed_ends_all_it_had_opened_at_once() {
    for by_sign_in in [false, true] {
        let home = home();
        let me = home.alice().await;
        let device = device_of(&home.lets_device_in(&alice()).await);
        let (_, code) = invites(&home, &me).await;
        let bob = comes_at(&home, &bob(), ORIGIN, Some(code)).await;
        let person = person_of(&me);
        let chat = testing::chat_of(&home.sanctum, person).await;
        let started = home.sanctum.watch_execution(person, Some(chat));
        assert!(!started.is_cancelled());

        home.directory.close(&alice().identifier);
        let sign_in = async || {
            let people = home.sanctum.people();
            refused(people.sign_in(signed(&home, &alice()).await).await)
        };
        let unknown = (Class::NotFound, "account_unknown".to_owned());
        if by_sign_in {
            assert_eq!(sign_in().await, unknown);
        } else {
            testing::follow_all(&home.sanctum).await;
        }
        ended(&home, &me, "the session").await;
        ended(&home, &device, "the device").await;
        assert!(started.is_cancelled());
        let waits = asks(&home, &testing::channel(chat, person)).await;
        assert_eq!(waits.unwrap_err().reason.as_str(), "directory_unread");
        goes_on(&home, &bob, "somebody else").await;
        // It is as closed the next time.
        testing::follow_all(&home.sanctum).await;
        assert_eq!(sign_in().await, unknown);
        assert_eq!(testing::read_at(&home.sanctum, person).await.0, 0);
    }
}

/// What others had of a closed account ends with it: nobody comes in by an
/// invitation its person gave, and nobody uses what they shared. None of it is
/// back once the account is open again, and nobody else's ends.
#[tokio::test]
async fn what_a_closed_account_invited_and_shared_ends_with_it() {
    let home = home_of_three(None);
    let me = home.alice().await;
    let him = bob_administers(&home, &me).await;
    let (her, b) = (person_of(&me), person_of(&him));
    let (_, by_her) = invites(&home, &me).await;
    let (his, by_him) = invites(&home, &him).await;
    let hers = home.lends(her, json!({ "everyone": {} })).await;
    let from_him = home.lends(b, json!({ "everyone": {} })).await;
    assert!(home.offered(b, hers).await.is_some());
    let unknown = brings(&home, "no-such-code-was-ever-said").await;

    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    for is_open in [false, true] {
        if is_open {
            home.directory
                .serve(&alice().identifier, alice().log.clone());
            home.alice().await;
        }
        assert_eq!(home.offered(b, hers).await, None);
        assert_eq!(brings(&home, &by_her).await, unknown);
        let wait = waiting_invitations(&home, &him).await;
        assert_eq!(wait, std::slice::from_ref(&his));
    }
    assert!(home.offered(her, from_him).await.is_some());
    let people = home.sanctum.people();
    let code = Secret::new(by_him);
    let carol = people.join(signed(&home, &testing::carol()).await, &code);
    assert!(carol.await.is_ok());
}

/// What someone shares goes by their account though they are signed in nowhere
/// any more: it waits while the account cannot be read, ends as it closes, and
/// is not back once it is open again.
#[tokio::test]
async fn a_share_of_one_who_is_signed_in_nowhere_goes_by_their_account() {
    let home = home_of_three(None);
    let me = home.alice().await;
    let b = person_of(&bob_administers(&home, &me).await);
    let hers = home.lends(person_of(&me), json!({ "everyone": {} })).await;
    home.clock.advance_ms(14 * DAY_MS);
    let reads = async |goes_on: bool| {
        testing::follow_all(&home.sanctum).await;
        assert_eq!(home.offered(b, hers).await.is_some(), goes_on);
    };
    reads(true).await;
    home.directory.reachable(false);
    home.clock.advance_ms(DAY_MS);
    reads(false).await;
    home.directory.reachable(true);
    reads(true).await;
    home.directory.close(&alice().identifier);
    reads(false).await;
    home.directory
        .serve(&alice().identifier, alice().log.clone());
    reads(false).await;
}

/// The same of an invitation, but that whoever has its code comes in by it for
/// as long as its giver's account is not said to be closed.
#[tokio::test]
async fn an_invitation_of_one_who_is_signed_in_nowhere_ends_with_their_account() {
    let home = home_of_three(None);
    let me = home.alice().await;
    bob_administers(&home, &me).await;
    home.clock.advance_ms(13 * DAY_MS);
    let (hers, by_her) = invites(&home, &me).await;
    home.clock.advance_ms(DAY_MS);
    let him = home.signs_in(&bob()).await.unwrap().0;
    let unknown = brings(&home, "no-such-code-was-ever-said").await;

    home.directory.reachable(false);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(waiting_invitations(&home, &him).await, [hers]);
    home.directory.reachable(true);
    home.directory.close(&alice().identifier);
    for is_open in [false, true] {
        if is_open {
            home.directory
                .serve(&alice().identifier, alice().log.clone());
        }
        testing::follow_all(&home.sanctum).await;
        assert_eq!(waiting_invitations(&home, &him).await, [""; 0]);
        assert_eq!(brings(&home, &by_her).await, unknown);
    }
}

/// `account`'s person goes and is back, signed in anew: their directory closes
/// the account and serves it again, or the home lets them in no more and then
/// does, as `admin` says.
pub(super) async fn goes_and_is_back(
    home: &Home,
    admin: &Caller,
    account: &Account,
    closes: bool,
) -> Caller {
    if closes {
        home.directory.close(&account.identifier);
        testing::follow_all(&home.sanctum).await;
        home.directory
            .serve(&account.identifier, account.log.clone());
        testing::follow_all(&home.sanctum).await;
    } else {
        let named = raw(json!({ "account": account.identifier }));
        answer(super::door::call!(
            home,
            admin,
            DoorDeny,
            DoorHandlers::deny,
            named
        ));
        lets_back(home, admin, account).await;
    }
    home.signs_in(account).await.unwrap().0
}

/// A call that was let on before its person went writes nothing once they are
/// back: what they were let in to then is over.
#[tokio::test]
async fn a_call_from_before_an_account_closed_is_over_once_it_is_open_again() {
    for closes in [true, false] {
        let home = home();
        let admin = home.alice().await;
        let him = home.bob_comes(&admin).await;
        // As a run of his calls, which no session of his is asked of.
        let caller = testing::by_device(person_of(&him));
        let lists = async || {
            let gate = home.sanctum.gate();
            let call = gate.admit::<VaultList>(&caller, raw(json!({}))).await;
            call.unwrap()
        };
        let store = home.sanctum.store();
        let before = lists().await;
        goes_and_is_back(&home, &admin, &bob(), closes).await;
        let after = lists().await;
        let enters = |call: Admitted<VaultList>| store.read(move |tx| call.enter(tx).map(drop));
        let over = enters(before).await.unwrap_err();
        assert_eq!(over.reason.as_str(), "right_ended", "closes: {closes}");
        assert_eq!(enters(after).await, Ok(()));
    }
}

/// A home on its own machine alone goes by the keys it has while a directory
/// answers nobody, and by none of an account that was closed.
#[tokio::test]
async fn no_home_goes_by_the_keys_of_a_closed_account_while_its_directory_is_down() {
    let home = home();
    let me = comes_at(&home, &alice(), LOCAL, None).await;
    let (_, code) = invites(&home, &me).await;
    comes_at(&home, &bob(), LOCAL, Some(code)).await;
    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    home.directory.reachable(false);
    for later in [0, 48 * 60 * MINUTE_MS] {
        home.clock.advance_ms(later);
        testing::follow_all(&home.sanctum).await;
        let closed = testing::signs_in(&home.sanctum, &alice(), LOCAL).await;
        assert_eq!(refused(closed).1, "directory_unread");
        let other = testing::signs_in(&home.sanctum, &bob(), LOCAL).await;
        assert!(other.is_ok(), "the control: his keys are gone by");
    }
}

/// An answer that says an account's log, and was on its way as the home heard
/// that it is closed, opens nothing: neither for whoever signs in by it nor
/// as a reading of the home's own.
#[tokio::test]
async fn no_answer_from_before_opens_an_account_that_was_closed_since() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let stays_closed = async || {
        let read_at = testing::read_at(&home.sanctum, person).await;
        assert_eq!(read_at.0, 0);
        ended(&home, &me, "her session").await;
    };

    let arrives = home.directory.slow();
    let signing = begins(&home, &alice()).await;
    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    stays_closed().await;
    arrives.cancel();
    let unknown = (Class::NotFound, "account_unknown".to_owned());
    assert_eq!(refused(signing.await.unwrap()), unknown);
    stays_closed().await;

    // Open again, and closed as the home reads it by itself.
    home.directory
        .serve(&alice().identifier, alice().log.clone());
    let me = home.alice().await;
    let arrives = home.directory.slow();
    home.directory.asked();
    let sanctum = home.sanctum.clone();
    let following = tokio::spawn(async move { testing::follow_all(&sanctum).await });
    while home.directory.asked().is_empty() {
        tokio::task::yield_now().await;
    }
    home.directory.close(&alice().identifier);
    let people = home.sanctum.people();
    let closed = people.sign_in(signed(&home, &alice()).await).await;
    assert_eq!(refused(closed), unknown);
    arrives.cancel();
    following.await.unwrap();
    stays_closed().await;
    ended(&home, &me, "the one after").await;
}

/// Two sign-ins of an account the home has not met may be told different
/// things of it. That it is closed holds whichever answer comes last: it ends
/// what the other let in, and nobody is let in by the other after it.
async fn two_first_readings(closed_comes_first: bool) {
    let unknown = (Class::NotFound, "account_unknown".to_owned());
    let home = home();
    let admin = home.alice().await;
    lets_back(&home, &admin, &bob()).await;
    let (log, closed) = (home.directory.slow(), home.directory.slow());
    let by_log = begins(&home, &bob()).await;
    home.directory.close(&bob().identifier);
    let by_closed = begins(&home, &bob()).await;
    if closed_comes_first {
        closed.cancel();
        assert_eq!(refused(by_closed.await.unwrap()), unknown);
        log.cancel();
        assert_eq!(refused(by_log.await.unwrap()), unknown);
        let here = super::door::door(&home, &admin, "people").await;
        assert_eq!(here.as_array().unwrap().len(), 1, "he was let in");
    } else {
        log.cancel();
        let him = caller_of(&home, by_log.await.unwrap().unwrap()).await;
        goes_on(&home, &him, "the control: he was let in").await;
        closed.cancel();
        assert_eq!(refused(by_closed.await.unwrap()), unknown);
        ended(&home, &him, "his session").await;
        let read_at = testing::read_at(&home.sanctum, person_of(&him)).await;
        assert_eq!(read_at.0, 0);
    }
    // Open again, he comes in as anyone the door lets in does.
    home.directory.serve(&bob().identifier, bob().log.clone());
    let people = home.sanctum.people();
    let opened = people.sign_in(signed(&home, &bob()).await).await;
    let him = caller_of(&home, opened.unwrap()).await;
    goes_on(&home, &him, "once it is open").await;
}

#[tokio::test]
async fn a_first_sign_in_is_ended_by_another_that_hears_the_account_is_closed() {
    two_first_readings(false).await;
}

#[tokio::test]
async fn a_first_sign_in_opens_nothing_once_another_heard_the_account_is_closed() {
    two_first_readings(true).await;
}

/// An account may be closed, opened and closed again while an answer is on its
/// way. One that was asked for before the last closing opens nothing, though
/// the account was closed then too, and one asked for after it does.
async fn between_two_closings(by_sign_in: bool) {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let chat = testing::chat_of(&home.sanctum, person).await;
    let by_chat = testing::channel(chat, person);
    let closes = async || {
        home.directory.close(&alice().identifier);
        testing::follow_all(&home.sanctum).await;
        let read_at = testing::read_at(&home.sanctum, person).await;
        assert_eq!(read_at.0, 0);
    };
    let opens = || {
        let log = alice().log.clone();
        home.directory.serve(&alice().identifier, log);
    };
    closes().await;
    opens();
    let arrives = home.directory.slow();
    let (signing, following) = if by_sign_in {
        (Some(begins(&home, &alice()).await), None)
    } else {
        home.directory.asked();
        let sanctum = home.sanctum.clone();
        let following = tokio::spawn(async move { testing::follow_all(&sanctum).await });
        while home.directory.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        (None, Some(following))
    };
    let between = home.alice().await;
    goes_on(&home, &between, "the control: it was open").await;
    closes().await;

    arrives.cancel();
    if let Some(signing) = signing {
        let unknown = (Class::NotFound, "account_unknown".to_owned());
        assert_eq!(refused(signing.await.unwrap()), unknown);
    }
    if let Some(following) = following {
        following.await.unwrap();
    }
    let read_at = testing::read_at(&home.sanctum, person).await;
    assert_eq!(read_at.0, 0, "it is open again");
    ended(&home, &between, "the session between").await;
    let waits = asks(&home, &by_chat).await.unwrap_err();
    assert_eq!(waits.reason.as_str(), "directory_unread");

    opens();
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&home, &by_chat).await, Ok(()));
    let after = home.alice().await;
    goes_on(&home, &after, "the session after").await;
}

#[tokio::test]
async fn a_sign_in_from_between_two_closings_opens_nothing_after_the_second() {
    between_two_closings(true).await;
}

#[tokio::test]
async fn a_reading_from_between_two_closings_opens_nothing_after_the_second() {
    between_two_closings(false).await;
}

/// A home that hears no answer goes by the keys it has, and by none of an
/// account it heard is closed while it waited for one.
#[tokio::test]
async fn an_outage_from_before_a_closing_opens_nothing_after_it() {
    let home = home();
    let me = home.alice().await;
    home.directory.reachable(false);
    let fails = home.directory.slow();
    let signing = begins(&home, &alice()).await;
    home.directory.reachable(true);
    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    fails.cancel();
    let unknown = (Class::NotFound, "account_unknown".to_owned());
    assert_eq!(refused(signing.await.unwrap()), unknown);
    ended(&home, &me, "her session").await;
    let read_at = testing::read_at(&home.sanctum, person_of(&me)).await;
    assert_eq!(read_at.0, 0);
}

/// Whoever reads the rows finds an account open until the transaction that
/// closes it has committed, and may have begun after that changed them. What
/// they found opens nothing either, though the directory answers nobody by
/// then and the home goes by the keys it has.
#[tokio::test]
async fn a_reading_that_begins_before_a_closing_commits_opens_nothing_after_it() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (person, account) = (person_of(&me), alice().identifier);

    // It has closed the account, and does not commit yet.
    let (closes, has_closed) = std::sync::mpsc::channel();
    let (commits, may_commit) = std::sync::mpsc::channel::<()>();
    let (sanctum, closed) = (home.sanctum.clone(), account.clone());
    let store = home.sanctum.store().clone();
    let closing = tokio::spawn(async move {
        let closing = store.write(Lane::Control, move |tx| {
            testing::closes_account(&sanctum, tx, &closed)?;
            closes.send(()).unwrap();
            may_commit.recv().unwrap();
            Ok::<_, Refusal>(())
        });
        closing.await
    });
    let begun = tokio::task::spawn_blocking(move || has_closed.recv()).await;
    begun.unwrap().unwrap();

    // It finds the account open, and waits for a directory that is down.
    home.directory.reachable(false);
    let fails = home.directory.slow();
    home.directory.asked();
    let sanctum = home.sanctum.clone();
    let reading =
        tokio::spawn(async move { testing::reads(&sanctum, person, &account, ORIGIN).await });
    while home.directory.asked().is_empty() {
        tokio::task::yield_now().await;
    }
    let found = testing::read_at(&home.sanctum, person).await;
    assert_ne!(found.0, 0, "the control: nothing has committed");

    commits.send(()).unwrap();
    assert_eq!(closing.await.unwrap(), Ok(()));
    assert_eq!(testing::read_at(&home.sanctum, person).await.0, 0);
    fails.cancel();
    let why = reading.await.unwrap().unwrap_err();
    assert_eq!(why.reason.as_str(), "account_unknown");
    let read_at = testing::read_at(&home.sanctum, person).await;
    assert_eq!(read_at.0, 0, "it is open again");
    ended(&home, &me, "her session").await;
}

/// A directory that serves the log again opens the account: what waited goes
/// on and its person signs in, and nothing that ended comes back.
#[tokio::test]
async fn an_account_whose_log_is_served_again_is_open_and_begins_anew() {
    let home = home();
    let me = home.alice().await;
    let device = device_of(&home.lets_device_in(&alice()).await);
    let person = person_of(&me);
    let chat = testing::chat_of(&home.sanctum, person).await;
    let by_chat = testing::channel(chat, person);
    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    assert!(asks(&home, &by_chat).await.is_err());

    home.directory
        .serve(&alice().identifier, alice().log.clone());
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&home, &by_chat).await, Ok(()));
    ended(&home, &me, "the session before").await;
    ended(&home, &device, "the device before").await;
    let again = home.alice().await;
    goes_on(&home, &again, "the session after").await;
    assert!(!is_let_in(&home, &alice()).await);
    drop(home.lets_device_in(&alice()).await);
    assert!(is_let_in(&home, &alice()).await);
}

/// Whoever's account is closed administers nothing: the one administrator who
/// is left stays, until there is another again, and may remove them.
#[tokio::test]
async fn a_closed_account_is_no_administrator_a_home_could_be_left_with() {
    for is_opened in [false, true] {
        let home = home();
        let admin = home.alice().await;
        let him = bob_administers(&home, &admin).await;
        let named = |account: &Account| raw(json!({ "account": account.identifier }));
        let last = at(Class::Conflict, "last_administrator", Stage::Handler);
        let steps_down = async || {
            super::door::call!(home, &him, DoorDemote, DoorHandlers::demote, named(&bob()))
        };
        let removes = async |account: &Account| {
            super::door::call!(home, &him, DoorDeny, DoorHandlers::deny, named(account))
        };
        home.directory.close(&alice().identifier);
        testing::follow_all(&home.sanctum).await;
        assert_eq!(why(steps_down().await), last);
        assert_eq!(why(removes(&bob()).await), last);
        if is_opened {
            home.directory
                .serve(&alice().identifier, alice().log.clone());
            testing::follow_all(&home.sanctum).await;
            answer(steps_down().await);
        } else {
            answer(removes(&alice()).await);
        }
    }
}
