// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The door of a home: who may come in, who is in it, and what ends when someone leaves.

use sanctum::ops::{
    AthanorErase, AthanorGet, AthanorHandlers, DecisionHandlers, DecisionList, DoorAllow,
    DoorDemote, DoorDeny, DoorHandlers, DoorList, DoorPromote, InvitationCreate,
    InvitationHandlers, InvitationRevoke, SettingsGet, SettingsHandlers, SettingsUpdate,
    ShareHandlers, ShareList, SharedThreadHandlers, SharedThreadPair, SystemHandlers,
    SystemReenable,
};

/// How long the home keeps what nobody reads any more.
const KEPT_MS: u64 = 30 * 24 * 60 * MINUTE_MS;

use std::time::Duration;

use arca::testkit::{by_hand, read_by_hand};
use prima::SharedThreadId;
use prima::device::wire::Admission;
use prima::task::Exit;
use sanctum::testing::{Inline, carol};
use sanctum::{Greeted, LetIn, Reach, Waits};

use super::restore::{Row, kept};
use super::setup::peer;
use super::*;

/// Makes one call of `$op` as `$caller`, answered by the home's own handler.
macro_rules! call {
    ($home:expr, $caller:expr, $op:ty, $handlers:ident::$first:ident, $args:expr) => {{
        let first = $home.sanctum.clone();
        let gate = $home.sanctum.gate();
        gate.answer::<$op>(
            $caller,
            $args,
            move |call| Box::pin(async move { $handlers::$first(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }};
    ($home:expr, $caller:expr, $op:ty, $handlers:ident::$first:ident / $again:ident, $args:expr) => {{
        let (first, again) = ($home.sanctum.clone(), $home.sanctum.clone());
        let gate = $home.sanctum.gate();
        gate.answer::<$op>(
            $caller,
            $args,
            move |call| Box::pin(async move { $handlers::$first(&*first, call).await }),
            move |call| Box::pin(async move { $handlers::$again(&*again, call).await }),
        )
        .await
    }};
}

pub(super) use call;

/// What an account that signs in at the test's address hands over.
pub(super) async fn signed(home: &Home, account: &Account) -> SignInAnswer {
    let asked = home.sanctum.people().challenge(ORIGIN).await.unwrap();
    SignInAnswer {
        signed: account.passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    }
}

/// The caller of a session that was just opened.
pub(super) async fn caller_of(home: &Home, opened: sanctum::NewSession) -> Caller {
    let people = home.sanctum.people();
    let caller = people.session(&opened.token, ORIGIN, Ingress::Loopback);
    caller.await.unwrap().into()
}

/// Invites someone as `admin`, and says the invitation and its code.
pub(super) async fn invites(home: &Home, admin: &Caller) -> (String, String) {
    let args = raw(json!({ "label": "Bob" }));
    let invited = answer(call!(
        home,
        admin,
        InvitationCreate,
        InvitationHandlers::create,
        args
    ));
    let invited = &invited["invited"];
    let said = |name: &str| invited[name].as_str().unwrap().to_owned();
    (said("invitation"), said("code"))
}

/// Takes the invitation `invitation` back, as `admin`.
pub(super) async fn takes_back(home: &Home, admin: &Caller, invitation: &str) {
    let named = raw(json!({ "invitation": invitation }));
    answer(call!(
        home,
        admin,
        InvitationRevoke,
        InvitationHandlers::revoke,
        named
    ));
}

/// Lets `account` in no more, as `admin`.
pub(super) async fn keeps_out(home: &Home, admin: &Caller, account: &Account) {
    let named = raw(json!({ "account": account.identifier }));
    answer(call!(home, admin, DoorDeny, DoorHandlers::deny, named));
}

/// Lets `account` in again, as `admin`.
pub(super) async fn lets_back(home: &Home, admin: &Caller, account: &Account) {
    let let_in = answer(allows(home, admin, account).await);
    assert!(let_in.get("allowed").is_some(), "{let_in}");
}

/// What it comes to that `admin` lets `account` in, as they stand now.
pub(super) async fn allows(home: &Home, admin: &Caller, account: &Account) -> Outcome {
    let seen = testing::revision(&home.sanctum, &account.identifier).await;
    allows_seen(home, admin, account, seen).await
}

/// The same as they were at the revision `seen`.
async fn allows_seen(home: &Home, admin: &Caller, account: &Account, seen: u64) -> Outcome {
    let args = raw(json!({ "account": account.identifier, "seen": seen }));
    call!(home, admin, DoorAllow, DoorHandlers::allow, args)
}

/// Has `account` administer the home no more, as `admin`.
pub(super) async fn demotes(home: &Home, admin: &Caller, account: &Account) {
    let named = raw(json!({ "account": account.identifier }));
    answer(call!(home, admin, DoorDemote, DoorHandlers::demote, named));
}

/// Bob comes in by an invitation of `admin`'s.
async fn bob_joins(home: &Home, admin: &Caller) -> Caller {
    let (_, code) = invites(home, admin).await;
    let people = home.sanctum.people();
    let code = Secret::new(code);
    let opened = people.join(signed(home, &bob()).await, &code);
    caller_of(home, opened.await.unwrap()).await
}

fn not_admitted() -> (Class, String) {
    (Class::Forbidden, "not_admitted".to_owned())
}

/// What a home says to whoever was removed from it: that what they kept is
/// there, being erased or was.
const REMOVED: (&str, &str) = (
    "removed",
    "This CYFR's administrators took you out of it. What you kept is still here.",
);
const ERASING: (&str, &str) = (
    "removed",
    "This CYFR's administrators took you out of it, and what you kept is being erased.",
);
const ERASED: (&str, &str) = (
    "removed",
    "This CYFR's administrators took you out of it, and what you kept was erased.",
);

fn said((reason, words): (&str, &str)) -> (String, String) {
    (reason.to_owned(), words.to_owned())
}

/// Why nobody was signed in, and what they were told.
fn told(opened: Result<sanctum::NewSession, Refusal>) -> (String, String) {
    let why = opened.map(drop).unwrap_err();
    (why.reason.as_str().to_owned(), why.message.into_owned())
}

/// Why a sign-in was refused.
pub(super) fn refused(opened: Result<sanctum::NewSession, Refusal>) -> (Class, String) {
    let why = opened.map(drop).unwrap_err();
    (why.class, why.reason.as_str().to_owned())
}

/// One page of the door, as `admin` is shown it.
pub(super) async fn door(home: &Home, admin: &Caller, show: &str) -> Value {
    let args = raw(json!({ "show": show }));
    let page = answer(call!(home, admin, DoorList, DoorHandlers::list, args));
    assert_eq!(page[show]["more"], false);
    page[show][show].clone()
}

#[tokio::test]
async fn an_invitation_lets_one_account_in_once_and_until_its_time() {
    let home = home();
    let admin = home.alice().await;
    let people = home.sanctum.people();
    // Nobody the home has not met comes in by signing alone, or by a code
    // nobody was given.
    let alone = people.sign_in(signed(&home, &bob()).await).await;
    assert_eq!(refused(alone), not_admitted());
    let guessed = Secret::new("no-such-code-was-ever-said".to_owned());
    let by_guess = people.join(signed(&home, &bob()).await, &guessed).await;
    assert_eq!(refused(by_guess), not_admitted());

    // One whose time is up lets nobody in, and is shown to nobody.
    let (late, code) = invites(&home, &admin).await;
    let shown = door(&home, &admin, "invitations").await;
    assert_eq!(shown[0]["invitation"], late);
    assert_eq!(shown[0]["label"], "Bob");
    assert_eq!(shown[0].as_object().unwrap().len(), 3, "no code is shown");
    home.clock.advance_ms(7 * 24 * 60 * MINUTE_MS);
    let code = Secret::new(code);
    let too_late = people.join(signed(&home, &bob()).await, &code);
    assert_eq!(refused(too_late.await), not_admitted());
    assert_eq!(door(&home, &admin, "invitations").await, json!([]));

    // One that is taken back lets nobody in either.
    let (taken, code) = invites(&home, &admin).await;
    let back = raw(json!({ "invitation": taken }));
    answer(call!(
        home,
        &admin,
        InvitationRevoke,
        InvitationHandlers::revoke,
        back.clone()
    ));
    let unknown = at(Class::NotFound, "invitation_not_found", Stage::Handler);
    let again = call!(
        home,
        &admin,
        InvitationRevoke,
        InvitationHandlers::revoke,
        back
    );
    assert_eq!(why(again), unknown);
    let code = Secret::new(code);
    let by_taken = people.join(signed(&home, &bob()).await, &code);
    assert_eq!(refused(by_taken.await), not_admitted());

    // Whoever brings one that waits comes in, has an athanor of their own
    // and administers nothing. The code is good once.
    let (_, code) = invites(&home, &admin).await;
    let code = Secret::new(code.clone());
    let opened = people.join(signed(&home, &bob()).await, &code);
    let bob_here = caller_of(&home, opened.await.unwrap()).await;
    let args = raw(json!({}));
    let who = answer(call!(
        home,
        &bob_here,
        AthanorGet,
        AthanorHandlers::get,
        args
    ));
    let who = &who["athanor"];
    assert_eq!(who["person"], json!(person_of(&bob_here)));
    assert_eq!(
        (&who["administrator"], &who["state"]),
        (&json!(false), &json!("live"))
    );
    assert_ne!(who["athanor"], json!(null));
    assert_eq!(door(&home, &admin, "invitations").await, json!([]));
    assert_eq!(
        door(&home, &admin, "people")
            .await
            .as_array()
            .unwrap()
            .len(),
        2
    );
    // He signs in again with no code, since the home knows him now.
    assert!(people.sign_in(signed(&home, &bob()).await).await.is_ok());
}

/// A home whose storage is full is still signed in to by whom it knows, who
/// alone can take away what fills it. It lets in nobody new.
#[tokio::test]
async fn a_depleted_home_lets_in_whom_it_knows_and_nobody_new() {
    let home = home();
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    assert_eq!(home.sanctum.store().reserve(), arca::ReserveState::Depleted);

    let people = home.sanctum.people();
    let opened = people.sign_in(signed(&home, &alice()).await).await.unwrap();
    let again = caller_of(&home, opened).await;
    assert_eq!(person_of(&again), person_of(&admin));
    // What she does there takes away: she removes someone, and invites
    // nobody.
    let named = raw(json!({ "account": bob().identifier }));
    answer(call!(home, &again, DoorDeny, DoorHandlers::deny, named));
    let code = Secret::new(code);
    let joined = people.join(signed(&home, &bob()).await, &code).await;
    let depleted = (Class::Unavailable, "storage_depleted".to_owned());
    assert_eq!(refused(joined), depleted);
}

#[tokio::test]
async fn the_door_lets_in_whom_a_rule_allows_and_nobody_a_rule_denies() {
    let home = home();
    let admin = home.alice().await;
    let people = home.sanctum.people();
    let bob_account = bob().identifier;
    let named = || raw(json!({ "account": bob_account }));

    // A rule that denies an account keeps it out though it brings a code.
    let denied = answer(call!(home, &admin, DoorDeny, DoorHandlers::deny, named()));
    assert_eq!(denied, json!({ "denied": { "account": bob_account } }));
    let (_, code) = invites(&home, &admin).await;
    let code = Secret::new(code);
    let by_code = people.join(signed(&home, &bob()).await, &code);
    assert_eq!(refused(by_code.await), not_admitted());
    let rules = json!([her_own(&admin), { "account": bob_account, "rule": "deny" }]);
    assert_eq!(door(&home, &admin, "rules").await, rules);

    // One that allows it lets it in when it next signs in.
    let allowed = answer(allows(&home, &admin, &bob()).await);
    assert_eq!(allowed, json!({ "allowed": { "account": bob_account } }));
    let rules = json!([her_own(&admin), { "account": bob_account, "rule": "allow" }]);
    assert_eq!(door(&home, &admin, "rules").await, rules);
    let opened = people.sign_in(signed(&home, &bob()).await).await.unwrap();
    // Once somebody came in by it, it says who.
    let him = person_of(&caller_of(&home, opened).await);
    let its = json!({ "account": bob_account, "person": him, "rule": "allow" });
    let rules = json!([her_own(&admin), its]);
    assert_eq!(door(&home, &admin, "rules").await, rules);

    // What is no account is no rule.
    let nobody = raw(json!({ "account": "bob" }));
    let no_account = at(Class::InvalidArgument, "not_an_account", Stage::Handler);
    let allows = raw(json!({ "account": "bob", "seen": 0 }));
    assert_eq!(
        why(call!(home, &admin, DoorAllow, DoorHandlers::allow, allows)),
        no_account
    );
    assert_eq!(
        why(call!(home, &admin, DoorDeny, DoorHandlers::deny, nobody)),
        no_account
    );
}

#[tokio::test]
async fn removing_someone_ends_what_they_had_and_letting_them_in_again_gives_none_of_it_back() {
    let home = home();
    let admin = home.alice().await;
    let bob_here = bob_joins(&home, &admin).await;
    let person = person_of(&bob_here);
    let session = bob_here.session().unwrap().clone();
    let working = home.sanctum.watch_execution(person, None);
    let held = home
        .sanctum
        .gate()
        .admit::<Probe>(&bob_here, raw(json!({})));
    let held = Arc::new(held.await.unwrap());
    assert_eq!(enters(&home, &held).await, Ok(()));

    let named = || raw(json!({ "account": bob().identifier }));
    let denied = answer(call!(home, &admin, DoorDeny, DoorHandlers::deny, named()));
    assert_eq!(denied["denied"]["person"], json!(person));
    // His session ended, what he started is told, and nothing of his enters
    // a transaction any more.
    assert!(session.revoked().is_cancelled() && working.is_cancelled());
    assert_eq!(enters(&home, &held).await, Err("right_ended".to_owned()));
    assert_eq!(
        why(home.probe(&bob_here, raw(json!({}))).await).0,
        Class::Unauthenticated
    );
    let people = home.sanctum.people();
    // He alone is told so, once he has signed, and not who did it.
    let again = people.sign_in(signed(&home, &bob()).await).await;
    assert_eq!(told(again), said(REMOVED));
    // An invitation is no way back either, and is still good for another.
    let (_, code) = invites(&home, &admin).await;
    let code = Secret::new(code);
    let by_code = people.join(signed(&home, &bob()).await, &code).await;
    assert_eq!(told(by_code), said(REMOVED));
    assert_eq!(
        door(&home, &admin, "invitations")
            .await
            .as_array()
            .unwrap()
            .len(),
        1
    );
    // His athanor is archived, and administers nothing.
    let shown = door(&home, &admin, "people").await;
    let his = shown
        .as_array()
        .unwrap()
        .iter()
        .find(|it| it["person"] == json!(person));
    let his = his.unwrap();
    assert_eq!(
        (&his["state"], &his["administrator"]),
        (&json!("archived"), &json!(false))
    );

    // Let in again, he signs in to the athanor he had. Nothing that ended
    // with him goes on.
    let allowed = answer(allows(&home, &admin, &bob()).await);
    assert_eq!(allowed["allowed"]["person"], json!(person));
    assert_eq!(enters(&home, &held).await, Err("right_ended".to_owned()));
    let opened = people.sign_in(signed(&home, &bob()).await).await.unwrap();
    let back = caller_of(&home, opened).await;
    assert_eq!(person_of(&back), person);
    let who = answer(call!(
        home,
        &back,
        AthanorGet,
        AthanorHandlers::get,
        raw(json!({}))
    ));
    assert_eq!(who["athanor"]["state"], "live");
    assert!(home.probe(&back, raw(json!({}))).await.is_ok());
}

/// The pair `caller` has with `other`, made or opened again.
async fn pairs_with(home: &Home, caller: &Caller, other: PersonId) -> SharedThreadId {
    let args = raw(json!({ "person": other }));
    let paired = call!(
        home,
        caller,
        SharedThreadPair,
        SharedThreadHandlers::pair,
        args
    );
    serde_json::from_value(answer(paired)["paired"]["thread"].clone()).unwrap()
}

/// Has `caller` sign for `item` to be in use again, and asks for it.
pub(super) async fn gives_back(
    home: &Home,
    caller: &Caller,
    account: &Account,
    item: String,
) -> Outcome {
    let args = || json!({ "item": item });
    let asked_for = call!(
        home,
        caller,
        SystemReenable,
        SystemHandlers::reenable / reenable_repeat,
        raw(args())
    );
    let card = asked(asked_for);
    answer(home.signs(caller, account, card).await);
    call!(
        home,
        caller,
        SystemReenable,
        SystemHandlers::reenable / reenable_repeat,
        with(card, args())
    )
}

#[tokio::test]
async fn one_commit_ends_the_seats_shares_cards_and_standings_of_whoever_is_removed() {
    let home = home();
    let admin = home.alice().await;
    let bob_here = bob_joins(&home, &admin).await;
    let (me, him) = (person_of(&admin), person_of(&bob_here));
    let sanctum = &home.sanctum;
    // He sits in a group with her and in one alone, and the two have a pair.
    let [both, alone] = [1, 2].map(|n| SharedThreadId::mint(1, [n; 10]));
    testing::sits(sanctum, both, &[me, him]).await;
    testing::sits(sanctum, alone, &[him]).await;
    let pair = pairs_with(&home, &admin, him).await;
    // A chat acts for him, he shares a key with everyone, and a card waits
    // for him.
    let chat = testing::chat_of(sanctum, him).await;
    let share = home.lends(him, json!({ "everyone": {} })).await;
    let run = RunId::mint(1, [7; 10]);
    asked_card(home.checks(http(run, him, 1, "a manifest")).await);
    let acting = sanctum.watch_execution(him, Some(chat));

    let named = || raw(json!({ "account": bob().identifier }));
    answer(call!(home, &admin, DoorDeny, DoorHandlers::deny, named()));
    let threads = || testing::kept_threads(sanctum, vec![both, alone, pair]);
    let kept = threads().await;
    let seats = |id| {
        kept[&id]
            .seats
            .iter()
            .map(|seat| seat.0)
            .collect::<Vec<_>>()
    };
    // She still sits where others do. A group nobody is left in closes, and
    // so does the pair: nobody sits in either.
    assert_eq!((kept[&both].open, seats(both)), (true, vec![me]));
    assert_eq!((kept[&alone].open, seats(alone)), (false, vec![]));
    assert_eq!((kept[&pair].open, seats(pair)), (false, vec![]));
    let facts = testing::standing(sanctum, chat).await.unwrap();
    let suspended = ("suspended", Some("person_denied".to_owned()));
    assert_eq!((facts.state, facts.reason), suspended);
    assert!(acting.is_cancelled());

    // Let in again, he has none of it back by that: no seat, no share, no
    // card, and nothing acts for him.
    lets_back(&home, &admin, &bob()).await;
    let people = sanctum.people();
    let opened = people.sign_in(signed(&home, &bob()).await).await.unwrap();
    let back = caller_of(&home, opened).await;
    assert_eq!(threads().await, kept);
    assert!(home.waiting(&back).await.is_empty());
    let listed = call!(home, &back, ShareList, ShareHandlers::list, raw(json!({})));
    let listed = answer(listed);
    let his = listed["shares"]["yours"].as_array().unwrap();
    let states: Vec<_> = his.iter().map(|it| (&it["share"], &it["state"])).collect();
    assert_eq!(states, [(&json!(share), &json!("revoked"))]);
    let facts = testing::standing(sanctum, chat).await.unwrap();
    assert_eq!((facts.state, facts.reason), suspended);

    // What acted for him does again once he signs for it, and for nobody
    // else's asking.
    let hers = gives_back(&home, &admin, &alice(), chat.to_string()).await;
    let nothing = at(Class::NotFound, "nothing_suspended", Stage::Handler);
    assert_eq!(why(hers), nothing);
    let given = gives_back(&home, &back, &bob(), chat.to_string()).await;
    assert_eq!(answer(given), json!({ "reenabled": { "item": chat } }));
    assert_eq!(
        testing::standing(sanctum, chat).await.unwrap().state,
        "active"
    );
    // It is in use: there is nothing of that name to give back.
    let again = gives_back(&home, &back, &bob(), chat.to_string()).await;
    assert_eq!(why(again), nothing);

    // The two pair again in the thread they had.
    assert_eq!(pairs_with(&home, &admin, him).await, pair);
    assert!(threads().await[&pair].open);
}

#[tokio::test]
async fn a_thread_nobody_sits_in_is_erased_once_it_was_kept_long_enough() {
    let home = home();
    let admin = home.alice().await;
    let bob_here = bob_joins(&home, &admin).await;
    let (me, him) = (person_of(&admin), person_of(&bob_here));
    let sanctum = &home.sanctum;
    let [open, empty] = [1, 2].map(|n| SharedThreadId::mint(1, [n; 10]));
    testing::sits(sanctum, open, &[me]).await;
    testing::sits(sanctum, empty, &[him]).await;
    let pair = pairs_with(&home, &admin, him).await;
    let named = || raw(json!({ "account": bob().identifier }));
    answer(call!(home, &admin, DoorDeny, DoorHandlers::deny, named()));
    let kept = || async {
        let threads = testing::kept_threads(sanctum, vec![open, empty, pair]);
        threads.await.into_keys().collect::<Vec<_>>()
    };
    let mut all = vec![open, empty, pair];
    all.sort();

    // Before its time nothing is erased.
    home.clock.advance_ms(KEPT_MS - MINUTE_MS);
    assert_eq!(testing::sweep(sanctum).await, 0);
    // At its time the group nobody sits in is, by Sanctum last. The pair
    // stays while one of its two is let in: it opens again when both are.
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(testing::sweep(sanctum).await, 1);
    assert_eq!(kept().await, all);
    while testing::erase(sanctum).await.unwrap() != Delivery::Idle {}
    all.retain(|id| *id != empty);
    assert_eq!(kept().await, all);
    // It is looked for again, and nothing is found.
    assert_eq!(testing::sweep(sanctum).await, 0);
}

/// However many closed pairs there are that stay, a thread that was kept
/// long enough is found behind them.
#[tokio::test]
async fn closed_pairs_that_stay_hide_no_thread_that_goes() {
    let home = home();
    let admin = home.alice().await;
    let sanctum = &home.sanctum;
    let (gone, account) = testing::lodger(sanctum, 1, false).await;
    let stay = testing::closed_pairs(sanctum, person_of(&admin), 0..120).await;
    let over = testing::closed_pairs(sanctum, gone, 120..121).await;
    let group = SharedThreadId::mint(1, [1; 10]);
    testing::sits(sanctum, group, &[gone]).await;
    let denied = raw(json!({ "account": account }));
    answer(home.asks(&admin, "door.deny", denied).await);
    home.clock.advance_ms(KEPT_MS);

    // Neither of the last pair's two is let in, and nobody sits in the group.
    assert_eq!(testing::sweep(sanctum).await, 2);
    while testing::erase(sanctum).await.unwrap() != Delivery::Idle {}
    let all: Vec<_> = stay.iter().copied().chain(over).chain([group]).collect();
    let kept = testing::kept_threads(sanctum, all).await;
    assert_eq!(kept.into_keys().collect::<Vec<_>>(), stay);
    assert_eq!(testing::sweep(sanctum).await, 0);
}

#[tokio::test]
async fn a_home_keeps_one_administrator() {
    let home = home();
    let admin = home.alice().await;
    let bob_here = bob_joins(&home, &admin).await;
    let (alices, bobs) = (alice().identifier, bob().identifier);
    let named = |account: &str| raw(json!({ "account": account }));
    let last = at(Class::Conflict, "last_administrator", Stage::Handler);

    // The only one can neither step down nor be removed.
    let demoted = call!(
        home,
        &admin,
        DoorDemote,
        DoorHandlers::demote,
        named(&alices)
    );
    assert_eq!(why(demoted), last);
    assert_eq!(
        why(call!(
            home,
            &admin,
            DoorDeny,
            DoorHandlers::deny,
            named(&alices)
        )),
        last
    );

    // Making another is signed for.
    let promote = call!(
        home,
        &admin,
        DoorPromote,
        DoorHandlers::promote / promote_repeat,
        named(&bobs)
    );
    let card = asked(promote);
    let shown = home.card(&admin, card).await;
    assert_eq!(shown.verdicts, [Verdict::Cancel, Verdict::Sign]);
    // Whoever signs is told that it may be turned on them.
    assert!(
        shown
            .sentence
            .unwrap()
            .contains("remove them, you among them")
    );
    answer(home.signs(&admin, &alice(), card).await);
    let promoted = call!(
        home,
        &admin,
        DoorPromote,
        DoorHandlers::promote / promote_repeat,
        with(card, json!({ "account": bobs }))
    );
    let person = json!(person_of(&bob_here));
    assert_eq!(
        answer(promoted),
        json!({ "promoted": { "account": bobs, "person": person } })
    );

    // He administers in the session he had opened before.
    let bob_admin = bob_here;
    assert_eq!(
        door(&home, &bob_admin, "people")
            .await
            .as_array()
            .unwrap()
            .len(),
        2
    );
    // Now she may step down, and then he is the last.
    let demoted = answer(call!(
        home,
        &bob_admin,
        DoorDemote,
        DoorHandlers::demote,
        named(&alices)
    ));
    assert_eq!(demoted["demoted"]["account"], alices);
    assert_eq!(
        why(call!(
            home,
            &bob_admin,
            DoorDemote,
            DoorHandlers::demote,
            named(&bobs)
        )),
        last
    );
    // Nobody of an account the home has not met is made anything.
    let nobody = format!("per_{}", "0".repeat(64));
    let unknown = at(Class::NotFound, "person_not_found", Stage::Handler);
    assert_eq!(
        why(call!(
            home,
            &bob_admin,
            DoorDemote,
            DoorHandlers::demote,
            named(&nobody)
        )),
        unknown
    );
}

/// Whoever is made an administrator, by a setup link or by another, and
/// whoever is one no more goes on with all they have open: what they read,
/// what they asked for of their own, what works for them and their session.
#[tokio::test]
async fn what_someone_has_open_goes_on_as_they_come_to_administer_the_home_and_as_they_cease_to() {
    let home = home();
    let admin = home.alice().await;
    let bob_here = bob_joins(&home, &admin).await;
    let (sanctum, him) = (&home.sanctum, person_of(&bob_here));
    let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let gate = sanctum.gate();
    let stream = gate.open::<SystemCards>(&bob_here, subject).await.unwrap();
    let call = gate.admit::<Probe>(&bob_here, raw(json!({}))).await;
    let open = Arc::new((stream, call.unwrap()));
    let works = sanctum.watch_execution(him, None);
    let goes_on = async |administers: bool| {
        let held = open.clone();
        let read = sanctum.store().read(move |tx| {
            let (stream, call) = &*held;
            stream.read(tx)?;
            call.administers(tx)
        });
        assert_eq!(read.await, Ok(administers));
        assert!(!open.0.revoked().is_cancelled() && !works.is_cancelled());
        assert_eq!(asks(&home, &bob_here).await, Ok(()));
    };
    let made = async |administers: bool| {
        let sanctum = sanctum.clone();
        let made = home.sanctum.store().write(Lane::Normal, move |tx| {
            testing::administers(&sanctum, tx, him, administers)
        });
        made.await.unwrap();
    };
    goes_on(false).await;

    let token = sanctum.mint_setup_token().await.unwrap();
    let people = sanctum.people();
    people
        .setup(signed(&home, &bob()).await, &token)
        .await
        .unwrap();
    goes_on(true).await;
    demotes(&home, &admin, &bob()).await;
    goes_on(false).await;
    made(true).await;
    goes_on(true).await;
    made(false).await;
    goes_on(false).await;
}

/// What is the home's own is entered while whoever asks administers it, as the
/// transaction that enters has it, whichever crate asks for it there and
/// whether the call is its first or is made again.
#[tokio::test]
async fn a_call_for_the_homes_own_is_over_once_its_person_administers_the_home_no_more() {
    let home = home();
    let admin = home.alice().await;
    let bob_admin = bob_administers(&home, &admin).await;
    let him = person_of(&bob_admin);
    let (gate, store) = (home.sanctum.gate(), home.sanctum.store());
    let over = Err("right_ended".to_owned());
    let entered =
        |entered: Result<(), Refusal>| entered.map_err(|why| why.reason.as_str().to_owned());

    let reads = gate.admit::<SettingsGet>(&bob_admin, raw(json!({}))).await;
    let reads = Arc::new(reads.unwrap());
    let enters = async || {
        let call = reads.clone();
        entered(store.read(move |tx| call.enter(tx).map(drop)).await)
    };
    assert_eq!(enters().await, Ok(()));
    demotes(&home, &admin, &bob()).await;
    assert_eq!(enters().await, over);

    // The same of a call that is made again under its key.
    let made = |administers: bool| {
        let sanctum = home.sanctum.clone();
        home.sanctum.store().write(Lane::Normal, move |tx| {
            testing::administers(&sanctum, tx, him, administers)
        })
    };
    made(true).await.unwrap();
    let account = json!({ "account": alice().identifier });
    let promotes = async |call: RawCall| {
        call!(
            home,
            &bob_admin,
            DoorPromote,
            DoorHandlers::promote / promote_repeat,
            call
        )
    };
    let card = asked(promotes(keyed("once", account.clone())).await);
    answer(home.signs(&bob_admin, &bob(), card).await);
    let mut call = keyed("once", account);
    call.confirmation = Some(card);
    answer(promotes(call.clone()).await);
    let (sanctum, came) = (home.sanctum.clone(), Arc::new(Mutex::new(Vec::new())));
    let told = came.clone();
    let again = gate.answer::<DoorPromote>(
        &bob_admin,
        call,
        |_| Box::pin(async { panic!("it was done") }),
        move |call| {
            Box::pin(async move {
                let call = Arc::new(call);
                for administers in [true, false] {
                    let (held, by) = (sanctum.clone(), call.clone());
                    let made = sanctum.store().write(Lane::Normal, move |tx| {
                        testing::administers(&held, tx, him, administers)
                    });
                    made.await?;
                    let entered = sanctum.store().read(move |tx| by.enter(tx).map(drop));
                    let entered = entered.await;
                    told.lock().unwrap().push(entered);
                }
                Err(sanctum::Repeat::<DoorPromote>::unanswerable())
            })
        },
    );
    again.await.unwrap_err();
    let came = std::mem::take(&mut *came.lock().unwrap());
    let came: Vec<_> = came.into_iter().map(entered).collect();
    assert_eq!(came, [Ok(()), over]);
}

#[tokio::test]
async fn whoever_does_not_administer_the_home_finds_nothing_of_it() {
    let home = home();
    let admin = home.alice().await;
    let member = bob_joins(&home, &admin).await;
    let account = json!({ "account": alice().identifier });
    let nothing = at(Class::NotFound, "not_found", Stage::Where);
    let refusals = [
        why(call!(
            home,
            &member,
            DoorList,
            DoorHandlers::list,
            raw(json!({ "show": "people" }))
        )),
        why(call!(
            home,
            &member,
            DoorDeny,
            DoorHandlers::deny,
            raw(account.clone())
        )),
        why(allows(&home, &member, &alice()).await),
        why(call!(
            home,
            &member,
            DoorDemote,
            DoorHandlers::demote,
            raw(account.clone())
        )),
        why(call!(
            home,
            &member,
            DoorPromote,
            DoorHandlers::promote / promote_repeat,
            raw(account.clone())
        )),
        why(call!(
            home,
            &member,
            InvitationCreate,
            InvitationHandlers::create,
            raw(json!({ "label": "x" }))
        )),
        why(call!(
            home,
            &member,
            InvitationRevoke,
            InvitationHandlers::revoke,
            raw(json!({ "invitation": "inv_x" }))
        )),
        why(call!(
            home,
            &member,
            SettingsGet,
            SettingsHandlers::get,
            raw(json!({}))
        )),
        why(call!(
            home,
            &member,
            SettingsUpdate,
            SettingsHandlers::update,
            raw(json!({ "revision": 0, "caps": {} }))
        )),
        why(call!(
            home,
            &member,
            AthanorErase,
            AthanorHandlers::erase / erase_repeat,
            raw(account)
        )),
    ];
    for refused in refusals {
        assert_eq!(refused, nothing);
    }
    // Nothing was raised for any of it, and nothing changed.
    assert!(home.waiting(&member).await.is_empty());
    assert_eq!(door(&home, &admin, "rules").await, json!([her_own(&admin)]));
    assert_eq!(door(&home, &admin, "invitations").await, json!([]));
}

/// The rule by which whoever set the home up is let in.
fn her_own(her: &Caller) -> Value {
    json!({ "account": alice().identifier, "person": person_of(her), "rule": "allow" })
}

/// The home's settings, as `admin` reads them.
async fn settings(home: &Home, admin: &Caller) -> Value {
    let args = raw(json!({}));
    let read = call!(home, admin, SettingsGet, SettingsHandlers::get, args);
    answer(read)["settings"].clone()
}

async fn updates(home: &Home, admin: &Caller, revision: u64, caps: Value) -> Outcome {
    let args = raw(json!({ "revision": revision, "caps": caps }));
    call!(home, admin, SettingsUpdate, SettingsHandlers::update, args)
}

#[tokio::test]
async fn the_homes_settings_change_one_revision_at_a_time() {
    let home = home();
    let admin = home.alice().await;
    let read = || settings(&home, &admin);
    // A home nobody set anything in caps nothing.
    assert_eq!(read().await, json!({ "revision": 0, "caps": {} }));
    let caps = json!({ "seats_per_thread": 8, "athanor_bytes": 1_000_000 });
    let update = |revision: u64, caps: &Value| updates(&home, &admin, revision, caps.clone());
    assert_eq!(
        answer(update(0, &caps).await),
        json!({ "updated": { "revision": 1 } })
    );
    assert_eq!(read().await, json!({ "revision": 1, "caps": caps }));
    // Whoever read them before they changed changes nothing.
    let stale = at(Class::Conflict, "settings_changed", Stage::Handler);
    assert_eq!(why(update(0, &json!({})).await), stale);
    assert_eq!(read().await, json!({ "revision": 1, "caps": caps }));
    // A cap that is left out is no cap any more.
    let fewer = json!({ "seats_per_thread": 8 });
    assert_eq!(
        answer(update(1, &fewer).await),
        json!({ "updated": { "revision": 2 } })
    );
    assert_eq!(read().await, json!({ "revision": 2, "caps": fewer }));
}

/// What was decided of `caller`'s calls, as they are shown it.
pub(super) async fn decisions(home: &Home, caller: Caller, args: Value) -> Vec<Value> {
    let listed = call!(
        home,
        &caller,
        DecisionList,
        DecisionHandlers::list,
        raw(args)
    );
    answer(listed)["decisions"]["decisions"]
        .as_array()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn a_person_reads_what_was_decided_of_their_calls_and_nothing_that_was_asked() {
    let home = home();
    let admin = home.alice().await;
    let member = bob_joins(&home, &admin).await;
    let secret_text = "nobody-is-to-read-this-back";
    assert!(
        home.probe(&member, raw(json!({ "said": secret_text })))
            .await
            .is_ok()
    );
    let refused = call!(
        home,
        &member,
        DoorList,
        DoorHandlers::list,
        raw(json!({ "show": "people" }))
    );
    assert!(refused.is_err());

    let list = |caller: &Caller, args: Value| decisions(&home, caller.clone(), args);
    let all = list(&member, json!({})).await;
    let named: Vec<_> = all
        .iter()
        .map(|it| it["operation"].as_str().unwrap())
        .collect();
    // The newest first: what was refused, and what was let through.
    assert_eq!(named, ["door.list", "test.probe"]);
    assert_eq!(all[0]["admitted"], false);
    assert_eq!(all[0]["class"], "not_found");
    let told = refused.map(drop).unwrap_err().refusal().message.clone();
    assert_eq!(all[0]["why"], json!(told));
    assert_eq!(
        (&all[0]["came_to"], &all[0]["title"]),
        (&json!("refused"), &json!("Looked at who is here"))
    );
    assert_eq!(
        (&all[1]["admitted"], &all[1]["actor"]),
        (&json!(true), &json!("person"))
    );
    assert!(all[1]["ended_at"].is_u64() && all[1].get("class").is_none());
    assert_eq!(all[1]["came_to"], "done");
    assert!(all[1].get("why").is_none());
    assert!(!serde_json::to_string(&all).unwrap().contains(secret_text));

    // By what was asked for, by how it came out, and before a place.
    let probes = list(&member, json!({ "operation": "test.probe" })).await;
    assert_eq!(probes, [all[1].clone()]);
    let refused = list(&member, json!({ "outcome": "refused" })).await;
    assert_eq!(refused, [all[0].clone()]);
    let before = list(&member, json!({ "before": all[0]["decision"], "limit": 1 })).await;
    assert_eq!(before, [all[1].clone()]);
    // Nobody reads another person's.
    let hers = list(&admin, json!({})).await;
    assert!(hers.iter().all(|it| it["operation"] != "test.probe"));
}

/// A call that waits for its person's signature was not refused, and one that
/// its owner refused failed. What the home has no name for is said without one.
#[tokio::test]
async fn a_person_reads_what_came_of_each_call() {
    let home = home();
    let me = home.alice().await;
    let args = || a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(args())).await);
    answer(home.signs(&me, &alice(), card).await);
    home.seals();
    answer(home.put(&me, with(card, args())).await);
    let again = home.put(&me, with(card, args())).await;
    let again = again.map(drop).unwrap_err().refusal().message.clone();
    let unknown = OpName::parse("nobody.knows").unwrap();
    let unknown = home.sanctum.gate().dispatch(&me, unknown, raw(json!({})));
    let unknown = unknown.await.map(drop).unwrap_err();
    let unknown = unknown.refusal().message.clone();

    let listed = decisions(&home, me.clone(), json!({ "limit": 5 })).await;
    let said: Vec<_> = listed
        .iter()
        .map(|it| [&it["title"], &it["came_to"], &it["why"]].map(Value::as_str))
        .collect();
    let (stores, answers) = (Some("Store this credential"), Some("Answer"));
    let first = "Confirm this change first.";
    assert_eq!(
        said,
        [
            [None, Some("refused"), Some(&*unknown)],
            [stores, Some("failed"), Some(&*again)],
            [stores, Some("done"), None],
            [answers, Some("done"), None],
            [stores, Some("unsigned"), Some(first)],
        ]
    );
}

/// An unproven sign-in that names an account the home knows leaves no trace
/// in the home's reading of it: what it read before is what stands.
#[tokio::test]
async fn nothing_is_kept_of_an_account_before_its_key_has_signed() {
    let home = home();
    let me = home.alice().await;
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let hour = 60 * MINUTE_MS;
    home.clock.advance_ms(23 * hour);
    // Someone who is not her asks to sign in as her, at an address of
    // theirs: the directory is read, and the answer is not believed.
    let people = home.sanctum.people();
    let asked_for = people.challenge(ORIGIN).await.unwrap();
    let forged = SignInAnswer {
        signed: alice().passkey_signs_at(&asked_for.request, "https://evil.example"),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Proxy,
    };
    let unproven = people.sign_in(forged).await;
    assert_eq!(refused(unproven).1, "signature_refused");

    // The directory goes away. What the home read when she last signed is
    // a day old by now, and no key of hers is believed at an address others
    // reach, as it would be had the attempt been kept as a reading.
    home.directory.reachable(false);
    home.clock.advance_ms(2 * hour);
    let again = asked(home.put(&me, raw(a_key("Other", "api_key", KEY, 1))).await);
    let unread = at(Class::Unavailable, "directory_unread", Stage::Handler);
    assert_eq!(why(home.signs(&me, &alice(), again).await), unread);
    let _ = card;
}

async fn erases(home: &Home, admin: &Caller, args: RawCall) -> Outcome {
    call!(
        home,
        admin,
        AthanorErase,
        AthanorHandlers::erase / erase_repeat,
        args
    )
}

/// Two readings of an account may be on their way at once. Whichever comes
/// last, the home keeps the one that read further: a key that was taken
/// from the account does not sign again because an older reading was slow.
#[tokio::test]
async fn a_slower_reading_of_an_account_never_replaces_one_that_read_further() {
    let home = home();
    let me = home.alice().await;
    let (person, session) = (person_of(&me), me.session().unwrap().clone());
    let (older, newer) = (alice().log.clone(), alice().without_its_passkey());
    let far = newer.len() as u64 - 1;
    assert_eq!(
        testing::reading_arrives(&home.sanctum, person, &newer).await,
        far
    );
    assert!(session.revoked().is_cancelled());
    // The one that was asked for before it arrives after, and changes
    // nothing.
    assert_eq!(
        testing::reading_arrives(&home.sanctum, person, &older).await,
        far
    );
    home.directory.serve(&alice().identifier, newer);
    let people = home.sanctum.people();
    let gone = people.sign_in(signed(&home, &alice()).await).await;
    assert_eq!(refused(gone).1, "signature_refused");
}

/// `account`'s person signs in anew.
async fn comes(home: &Home, account: &Account) -> Caller {
    let people = home.sanctum.people();
    let opened = people.sign_in(signed(home, account).await).await;
    caller_of(home, opened.unwrap()).await
}

/// How `account`'s person stands, as an administrator is shown it.
async fn stands(home: &Home, admin: &Caller, account: &Account) -> Value {
    let people = door(home, admin, "people").await;
    let mut people = people.as_array().unwrap().iter();
    let its = people.find(|it| it["account"] == json!(account.identifier));
    its.expect("they came in").clone()
}

/// Has all that `account`'s person kept be erased, as `admin`, whose passkey is
/// Alice's: it goes on after that.
async fn erases_all(home: &Home, admin: &Caller, account: &Account) {
    let named = || json!({ "account": account.identifier });
    let card = asked(erases(home, admin, raw(named())).await);
    answer(home.signs(admin, &alice(), card).await);
    answer(erases(home, admin, with(card, named())).await);
}

/// An administrator lets in whom they were shown, as they were shown them. Where
/// another did anything about that person since, nobody is let in and nothing is
/// changed: they are told at which revision that person is, and say so anew.
#[tokio::test]
async fn an_administrators_yes_is_to_whom_they_were_shown() {
    let home = home_of_three(None);
    let one = home.alice().await;
    let other = bob_administers(&home, &one).await;
    let who = carol();
    let seen = async |admin: &Caller| stands(&home, admin, &who).await["revision"].as_u64();
    // What comes of the yes of whoever was shown her at `shown`, which is not
    // how she is.
    let is_told = async |admin: &Caller, shown: u64| {
        let before = stands(&home, admin, &who).await;
        let rules = door(&home, admin, "rules").await;
        let came = answer(allows_seen(&home, admin, &who, shown).await);
        let now = json!({ "changed": { "revision": before["revision"] } });
        assert_eq!(came, now);
        assert_eq!(stands(&home, admin, &who).await, before);
        assert_eq!(door(&home, admin, "rules").await, rules);
    };

    // Nobody had come in by her account as one was shown that it is kept out.
    // The other lets her in, she comes, and the other removes her.
    keeps_out(&home, &one, &who).await;
    let changed = answer(allows_seen(&home, &one, &who, 1).await);
    assert_eq!(changed, json!({ "changed": { "revision": 0 } }));
    lets_back(&home, &other, &who).await;
    comes(&home, &who).await;
    is_told(&one, 0).await;
    keeps_out(&home, &other, &who).await;
    assert_eq!(stands(&home, &one, &who).await["state"], "archived");
    is_told(&one, 0).await;

    // One lets her back in, and the other says so of how she was before.
    let removed = seen(&other).await.unwrap();
    answer(allows_seen(&home, &one, &who, removed).await);
    is_told(&other, removed).await;

    // What she kept is erased while the other is shown that it is there.
    keeps_out(&home, &one, &who).await;
    home.clock.advance_ms(KEPT_MS);
    let (one, other) = (comes(&home, &alice()).await, comes(&home, &bob()).await);
    let kept = stands(&home, &other, &who).await;
    assert_eq!(
        (&kept["state"], &kept["erasable"]),
        (&json!("archived"), &json!(true))
    );
    let kept = kept["revision"].as_u64().unwrap();
    erases_all(&home, &one, &who).await;
    let going = stands(&home, &other, &who).await;
    assert_eq!(going["state"], "purging");
    is_told(&other, kept).await;
    // Nor is she let in while that goes on, by whoever was shown that it does.
    let going = going["revision"].as_u64().unwrap();
    let busy = at(Class::Conflict, "athanor_erasing", Stage::Handler);
    assert_eq!(why(allows_seen(&home, &other, &who, going).await), busy);
    while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
    assert_eq!(stands(&home, &one, &who).await["state"], "erased");
    is_told(&other, kept).await;
    is_told(&other, going).await;
    // She begins anew and is removed once more: what she kept is another.
    lets_back(&home, &one, &who).await;
    comes(&home, &who).await;
    keeps_out(&home, &one, &who).await;
    let now = stands(&home, &other, &who).await;
    assert_eq!(
        (&now["state"], &now["erasable"]),
        (&json!("archived"), &json!(false))
    );
    is_told(&other, kept).await;
    let shown = now["revision"].as_u64().unwrap();
    let let_in = answer(allows_seen(&home, &other, &who, shown).await);
    assert_eq!(let_in["allowed"]["person"], now["person"]);
    assert_eq!(stands(&home, &other, &who).await["admitted"], true);
}

/// A thread of two is kept by itself: it is there though what one of them kept
/// was erased, and may be gone where both kept all of theirs.
#[tokio::test]
async fn a_pair_that_comes_back_finds_its_thread_as_long_as_that_is_kept() {
    let home = home();
    let admin = home.alice().await;
    lets_back(&home, &admin, &bob()).await;
    let him = comes(&home, &bob()).await;
    let thread = home.pairs_up(&admin, person_of(&him)).await;
    keeps_out(&home, &admin, &bob()).await;
    home.clock.advance_ms(KEPT_MS);
    let admin = comes(&home, &alice()).await;
    assert_eq!(testing::sweep(&home.sanctum).await, 0);
    erases_all(&home, &admin, &bob()).await;
    while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
    lets_back(&home, &admin, &bob()).await;
    let him = comes(&home, &bob()).await;
    assert_eq!(home.pairs_up(&him, person_of(&admin)).await, thread);

    let home = home_of_three(None);
    let admin = home.alice().await;
    for who in [bob(), carol()] {
        lets_back(&home, &admin, &who).await;
    }
    let (him, her) = (comes(&home, &bob()).await, comes(&home, &carol()).await);
    let thread = home.pairs_up(&her, person_of(&him)).await;
    for who in [bob(), carol()] {
        keeps_out(&home, &admin, &who).await;
    }
    home.clock.advance_ms(KEPT_MS);
    let admin = comes(&home, &alice()).await;
    assert_eq!(testing::sweep(&home.sanctum).await, 1);
    while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
    for who in [bob(), carol()] {
        assert_eq!(stands(&home, &admin, &who).await["state"], "archived");
        lets_back(&home, &admin, &who).await;
    }
    let (him, her) = (comes(&home, &bob()).await, comes(&home, &carol()).await);
    assert_ne!(home.pairs_up(&her, person_of(&him)).await, thread);
}

#[tokio::test]
async fn what_someone_who_was_removed_left_behind_is_erased_unread_and_they_begin_again() {
    let home = home();
    let admin = home.alice().await;
    let member = bob_joins(&home, &admin).await;
    let person = person_of(&member);
    let named = || json!({ "account": bob().identifier });
    let erase = |args: RawCall| erases(&home, &admin, args);

    // Nothing of someone the home lets in is erased.
    let card = asked(erase(raw(named())).await);
    answer(home.signs(&admin, &alice(), card).await);
    let here = at(Class::Conflict, "athanor_not_archived", Stage::Handler);
    assert_eq!(why(erase(with(card, named())).await), here);

    answer(call!(
        home,
        &admin,
        DoorDeny,
        DoorHandlers::deny,
        raw(named())
    ));
    // What someone left is kept for a time before anyone may erase it. By
    // then she has signed in anew.
    home.clock.advance_ms(KEPT_MS - MINUTE_MS);
    let people = home.sanctum.people();
    let opened = people.sign_in(signed(&home, &alice()).await).await.unwrap();
    let admin = caller_of(&home, opened).await;
    // She is told from when on it can be, and of nobody who is here.
    let from = home.clock.now().0 + MINUTE_MS;
    let shown = door(&home, &admin, "people").await;
    let shown = shown.as_array().unwrap().iter();
    let shown: Vec<_> = shown.filter_map(|it| it.get("erasable_at")).collect();
    assert_eq!(shown, [&json!(from)]);
    let erasable = async || {
        let shown = door(&home, &admin, "people").await;
        let shown = shown.as_array().unwrap().iter();
        shown.filter(|it| it["erasable"] == true).count()
    };
    assert_eq!(erasable().await, 0);
    let erase = |args: RawCall| erases(&home, &admin, args);
    let card = asked(erase(raw(named())).await);
    answer(home.signs(&admin, &alice(), card).await);
    let kept = at(Class::Conflict, "athanor_kept", Stage::Handler);
    assert_eq!(why(erase(with(card, named())).await), kept);
    home.clock.advance_ms(MINUTE_MS);
    // The home says that it can be by now, and by its own clock.
    assert_eq!(erasable().await, 1);
    // What she signed stands: the call that was refused used none of it up.
    let erasing = json!({ "erasing": { "account": bob().identifier } });
    assert_eq!(answer(erase(with(card, named())).await), erasing);
    let shown = async || {
        let shown = door(&home, &admin, "people").await;
        let mut people = shown.as_array().unwrap().iter();
        let his = people.find(|it| it["person"] == json!(person)).unwrap();
        assert_eq!(
            (&his["erasable"], his.get("erasable_at")),
            (&json!(false), None)
        );
        ["state", "admitted", "bytes"].map(|name| his[name].clone())
    };
    assert_eq!(shown().await[..2], [json!("purging"), json!(false)]);
    let gone = people.sign_in(signed(&home, &bob()).await).await;
    assert_eq!(told(gone), said(ERASING));
    // While it is being erased he is not let in again.
    let busy = at(Class::Conflict, "athanor_erasing", Stage::Handler);
    assert_eq!(why(allows(&home, &admin, &bob()).await), busy);

    // Sanctum deletes its own rows of it last, and the athanor with them.
    while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
    // It is said to be over, and there is nothing left to erase.
    let erased = |admitted: bool| [json!("erased"), json!(admitted), json!(0)];
    assert_eq!(shown().await, erased(false));
    let gone = people.sign_in(signed(&home, &bob()).await).await;
    assert_eq!(told(gone), said(ERASED));
    let card = asked(erase(raw(named())).await);
    answer(home.signs(&admin, &alice(), card).await);
    let nobody = at(Class::NotFound, "person_not_found", Stage::Handler);
    assert_eq!(why(erase(with(card, named())).await), nobody);
    // Let in again, he has nothing here until he signs in, and may be kept out
    // again before he does.
    for admitted in [true, false, true] {
        answer(if admitted {
            allows(&home, &admin, &bob()).await
        } else {
            call!(home, &admin, DoorDeny, DoorHandlers::deny, raw(named()))
        });
        assert_eq!(shown().await, erased(admitted));
    }
    // He has an athanor then that is another, and nothing in it.
    let opened = people.sign_in(signed(&home, &bob()).await).await.unwrap();
    let back = caller_of(&home, opened).await;
    let who = answer(call!(
        home,
        &back,
        AthanorGet,
        AthanorHandlers::get,
        raw(json!({}))
    ));
    assert_eq!(who["athanor"]["state"], "live");
    assert_eq!(person_of(&back), person);
    assert_eq!(shown().await[..2], [json!("live"), json!(true)]);
}

/// Every row of every table that is an athanor's, or its person's by what
/// they signed in with, goes with it, and nothing else does: their own row is at
/// another revision as that begins, and at another as it is over. A table that
/// refers to an athanor and has no row of one here fails this.
#[tokio::test]
async fn all_that_is_kept_of_an_athanor_goes_with_it_and_nothing_else() {
    let home = home_in_a_file();
    home.alice().await;
    let filled = testing::fill(&home.sanctum, &bob()).await;
    let folder = home.file.as_ref().unwrap().0.0.clone();
    let referring = read_by_hand(
        &folder,
        "SELECT t.name AS name, k.\"from\" AS by FROM sqlite_schema t
         JOIN pragma_foreign_key_list(t.name) k
         WHERE t.type = 'table' AND k.\"table\" = 'sanctum_athanors'",
    );
    let referring: Vec<Row> = referring
        .into_iter()
        .map(|row| row.into_iter().collect())
        .collect();
    assert!(referring.iter().any(|it| it["name"] == "sanctum_shares"));
    // The one who has something of everything, and one who has little.
    for person in [filled.administrator, filled.other] {
        let mut expected = kept(&folder);
        let person_is = person.to_string();
        let mut athanors = expected["sanctum_athanors"].iter();
        let own = athanors.find(|row| row["person_id"] == person_is).unwrap();
        let own = own["athanor_id"].clone();
        if person == filled.administrator {
            for it in &referring {
                let mut rows = expected[&it["name"]].iter();
                assert!(rows.any(|row| row[&it["by"]] == own), "{it:?}");
            }
        }
        testing::purging(&home.sanctum, person).await;
        while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
        let now = kept(&folder);
        for (table, rows) in &mut expected {
            let of_person = ["sanctum_sessions", "sanctum_devices", "sanctum_link_peers"];
            let of_person = of_person.contains(&table.as_str());
            rows.retain(|row| {
                let theirs = of_person && row["person_id"] == person_is;
                !theirs && row.get("athanor_id") != Some(&own)
            });
        }
        let mut people = expected.get_mut("sanctum_people").unwrap().iter_mut();
        let its = people.find(|row| row["person_id"] == person_is).unwrap();
        let revision: u64 = its["security_rev"].parse().unwrap();
        its.insert("security_rev".to_owned(), (revision + 2).to_string());
        // The record of it was owed, and Sanctum's place is past it.
        for moves in ["outbox", "sanctum_cursors"] {
            expected.remove(moves);
        }
        for (table, rows) in &expected {
            assert_eq!(&now[table], rows, "{table}");
        }
    }
}
/// An account every home of these tests can read beside Alice's and Bob's.
pub(super) fn home_of_three(folder: Option<Folder>) -> Home {
    let directory = Directory::holding(&[&alice(), &bob(), &carol()]);
    home_with(folder, directory, &[])
}

/// Bob, whom `admin` invited, as an administrator beside her.
pub(super) async fn bob_administers(home: &Home, admin: &Caller) -> Caller {
    let bob_admin = bob_joins(home, admin).await;
    let (sanctum, him) = (home.sanctum.clone(), person_of(&bob_admin));
    let promoted = move |tx: &arca::WriteTx<'_>| testing::administers(&sanctum, tx, him, true);
    let store = home.sanctum.store();
    store.write(Lane::Normal, promoted).await.unwrap();
    bob_admin
}

/// The whole of what Carol, whom the home has not met, is refused with when
/// she brings `code`.
pub(super) async fn brings(home: &Home, code: &str) -> Refusal {
    let people = home.sanctum.people();
    let code = Secret::new(code.to_owned());
    let joined = people.join(signed(home, &carol()).await, &code).await;
    joined.map(drop).unwrap_err()
}

/// The ids of the invitations that wait, as `admin` is shown them.
pub(super) async fn waiting_invitations(home: &Home, admin: &Caller) -> Vec<String> {
    let shown = door(home, admin, "invitations").await;
    let shown = shown.as_array().unwrap().iter();
    let id = |it: &Value| it["invitation"].as_str().unwrap().to_owned();
    shown.map(id).collect()
}

/// What an administrator who is one no more invited is taken back by the
/// commit that says so, however it came about, and nobody else's is.
#[tokio::test]
async fn an_invitation_ends_with_its_givers_right_to_give_it() {
    let named = || raw(json!({ "account": bob().identifier }));
    for ends in ["denied", "demoted", "left"] {
        let home = home_of_three(None);
        let admin = home.alice().await;
        let bob_admin = bob_administers(&home, &admin).await;
        let (hers, by_her) = invites(&home, &admin).await;
        let (_, by_him) = invites(&home, &bob_admin).await;
        invites(&home, &bob_admin).await;
        assert_eq!(waiting_invitations(&home, &admin).await.len(), 3);

        match ends {
            "denied" => {
                let denied = call!(home, &admin, DoorDeny, DoorHandlers::deny, named());
                answer(denied);
            }
            "demoted" => {
                let demoted = call!(home, &admin, DoorDemote, DoorHandlers::demote, named());
                answer(demoted);
            }
            _ => {
                let (sanctum, him) = (home.sanctum.clone(), person_of(&bob_admin));
                let left = move |tx: &arca::WriteTx<'_>| testing::departs(&sanctum, tx, him);
                let store = home.sanctum.store();
                store.write(Lane::Control, left).await.unwrap();
            }
        }
        let left = waiting_invitations(&home, &admin).await;
        assert_eq!(left, std::slice::from_ref(&hers), "{ends}");
        // It is refused as one that its giver took back is.
        let back = raw(json!({ "invitation": hers }));
        answer(call!(
            home,
            &admin,
            InvitationRevoke,
            InvitationHandlers::revoke,
            back
        ));
        let revoked = brings(&home, &by_her).await;
        assert_eq!(brings(&home, &by_him).await, revoked, "{ends}");
    }
}

/// Whoever brings an invitation is let in by the right its giver has then,
/// whatever its own row says.
#[tokio::test]
async fn an_invitation_that_is_still_there_lets_nobody_in_once_its_giver_has_no_right() {
    let home = home_of_three(Some(Folder::new()));
    let admin = home.alice().await;
    let bob_admin = bob_administers(&home, &admin).await;
    let (hers, by_her) = invites(&home, &admin).await;
    let (his, code) = invites(&home, &bob_admin).await;
    let back = raw(json!({ "invitation": hers }));
    answer(call!(
        home,
        &admin,
        InvitationRevoke,
        InvitationHandlers::revoke,
        back
    ));
    let revoked = brings(&home, &by_her).await;
    let (folder, _) = home.file.as_ref().unwrap();
    let by_hand = |change: &str| {
        let bobs = bob().identifier;
        let sql = format!("UPDATE sanctum_people SET {change} WHERE account = '{bobs}'");
        arca::testkit::by_hand(&folder.0, &sql);
    };
    let whole = "administrator = 1, state = 'admitted', paused = 0, read_at = 1";
    let closed = "paused = 2, read_at = 0";
    for lost in ["administrator = 0", "state = 'denied'", closed] {
        by_hand(lost);
        // Nor does it let a stranger's installation come as far as to say who
        // they are.
        assert_eq!(home.reach(&peer(1)).await, Reach::Refused, "{lost}");
        let waiting = waiting_invitations(&home, &admin).await;
        assert_eq!(waiting, std::slice::from_ref(&his));
        assert_eq!(brings(&home, &code).await, revoked, "{lost}");
        by_hand(whole);
    }
    // It was refused for that alone.
    let people = home.sanctum.people();
    let code = Secret::new(code);
    let joined = people.join(signed(&home, &carol()).await, &code).await;
    assert!(joined.is_ok());
}

/// However many invitations' time is up, those that wait are listed whole and
/// alone, a page after another, and a page says that more follows where some do.
#[tokio::test]
async fn invitations_whose_time_is_up_hide_none_that_wait() {
    let home = home();
    let admin = home.alice().await;
    for _ in 0..101 {
        invites(&home, &admin).await;
    }
    home.clock.advance_ms(7 * 24 * 60 * MINUTE_MS);
    assert_eq!(waiting_invitations(&home, &admin).await, [""; 0]);
    let mut wait = Vec::new();
    for _ in 0..100 {
        wait.push(invites(&home, &admin).await.0);
    }
    wait.sort();
    assert_eq!(waiting_invitations(&home, &admin).await, wait);

    wait.push(invites(&home, &admin).await.0);
    wait.sort();
    let after = async |after: &str| {
        let args = raw(json!({ "show": "invitations", "after": after }));
        let page = answer(call!(home, &admin, DoorList, DoorHandlers::list, args));
        let page = page["invitations"].clone();
        let listed = page["invitations"].as_array().unwrap().iter();
        let listed: Vec<_> = listed.map(|it| it["invitation"].clone()).collect();
        (listed, page["more"] == json!(true))
    };
    assert_eq!(after("inv_").await, (json_of(&wait[..100]), true));
    assert_eq!(after(&wait[99]).await, (json_of(&wait[100..]), false));
}

fn json_of(ids: &[String]) -> Vec<Value> {
    ids.iter().map(|id| json!(id)).collect()
}

/// Two readings of the same log may be on their way at once. Whichever comes
/// last, the account was read when the later of them was.
#[tokio::test]
async fn a_slower_reading_of_the_same_log_makes_an_account_no_older() {
    let home = home();
    let person = person_of(&home.alice().await);
    let (sanctum, log) = (&home.sanctum, alice().log);
    let first = home.clock.now();
    home.clock.advance_ms(MINUTE_MS);
    let second = home.clock.now();
    home.clock.advance_ms(MINUTE_MS);
    let mut read = Vec::new();
    for at in [second, first] {
        let far = testing::reading_of(sanctum, person, &log, at).await;
        read.push((far, testing::read_at(sanctum, person).await));
    }
    let far = log.len() as u64 - 1;
    assert_eq!(read, [(far, second), (far, second)]);
}

/// The caller of a session `account` opens at `origin`, by `code` where it
/// brings one.
pub(super) async fn comes_at(
    home: &Home,
    account: &Account,
    origin: &str,
    code: Option<String>,
) -> Caller {
    let people = home.sanctum.people();
    let opened = match code {
        None => testing::signs_in(&home.sanctum, account, origin).await,
        Some(code) => {
            let asked = people.challenge(origin).await.unwrap();
            let answer = SignInAnswer {
                signed: account.passkey_signs(&asked.request),
                origin: origin.to_owned(),
                ingress: Ingress::Loopback,
            };
            people.join(answer, &Secret::new(code)).await
        }
    };
    let token = opened.unwrap().token;
    let caller = people.session(&token, origin, Ingress::Loopback);
    caller.await.unwrap().into()
}

/// What `caller` is answered as they ask for something.
pub(super) async fn asks(home: &Home, caller: &Caller) -> Result<(), Refusal> {
    let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let gate = home.sanctum.gate();
    gate.open::<SystemCards>(caller, subject).await.map(drop)
}

/// A key that is gone at the directory ends what it had opened here by the
/// home's next reading, though nobody signs in or signs anything.
#[tokio::test]
async fn a_key_that_is_gone_at_the_directory_ends_what_it_opened_though_nobody_signs() {
    let home = home();
    let admin = home.alice().await;
    let again = home.alice().await;
    let let_in = home.lets_device_in(&admin, &alice()).await;
    let device = sessions::device_of(&let_in);
    let bob_here = bob_joins(&home, &admin).await;
    let hers = [&admin, &again, &device];
    let newer = alice().without_its_passkey();
    home.directory.serve(&alice().identifier, newer);
    for caller in hers {
        assert_eq!(asks(&home, caller).await, Ok(()));
    }

    // Each account is asked for once, however much of theirs goes on.
    home.directory.asked();
    testing::follow_all(&home.sanctum).await;
    let mut asked = home.directory.asked();
    asked.sort();
    let mut both = [alice().identifier, bob().identifier];
    both.sort();
    assert_eq!(asked, both);
    // Each of hers is refused as what ended is, and told.
    let ended = |caller: &Caller| {
        let over = caller.session().map(|it| it.revoked().is_cancelled());
        over.or(caller.device().map(|it| it.revoked().is_cancelled()))
    };
    for caller in hers {
        let why = asks(&home, caller).await.unwrap_err();
        let why = (why.class, why.reason.as_str(), why.stage);
        assert_eq!(why, (Class::Unauthenticated, "right_ended", Stage::Whose));
        assert_eq!(ended(caller), Some(true));
    }
    // His log says what it did, and he goes on.
    assert_eq!(asks(&home, &bob_here).await, Ok(()));
    assert_eq!(ended(&bob_here), Some(false));
    // Nobody is here for her any more, and her log is not read.
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.directory.asked(), [bob().identifier]);
}

/// While the directory cannot be read for too long, whoever is here at an
/// address others reach, in a session or by a device, waits with everything
/// that acts for them, and whoever is on the home's own machine goes on.
/// Nothing of anyone's ends.
#[tokio::test]
async fn a_person_whose_account_nobody_can_read_waits_until_it_is_read_again() {
    const LOCAL: &str = "http://127.0.0.1:4000";
    for by_device in [false, true] {
        let home = home();
        let origin = if by_device { LOCAL } else { ORIGIN };
        let admin = comes_at(&home, &alice(), origin, None).await;
        if by_device {
            home.lets_device_in(&admin, &alice()).await;
        }
        let (_, code) = invites(&home, &admin).await;
        let local = comes_at(&home, &bob(), LOCAL, Some(code)).await;
        let me = person_of(&admin);
        let chat = testing::chat_of(&home.sanctum, me).await;
        let by_chat = testing::channel(chat, me);
        let watched = home.sanctum.watch_execution(me, Some(chat));
        // Whoever claims work for the chat holds it so.
        let holds = || {
            let standings = home.sanctum.standings();
            home.sanctum.store().write(Lane::Normal, move |tx| {
                standings.hold(tx, chat).map(|live| live.person())
            })
        };
        let everyone = [&admin, &by_chat, &local];

        home.directory.reachable(false);
        home.clock.advance_ms(24 * 60 * MINUTE_MS - 1);
        testing::follow_all(&home.sanctum).await;
        for caller in everyone {
            assert_eq!(asks(&home, caller).await, Ok(()), "{by_device}");
        }
        assert_eq!(holds().await, Ok(me));

        home.clock.advance_ms(1);
        testing::follow_all(&home.sanctum).await;
        let unread = asks(&home, &admin).await.unwrap_err();
        assert_eq!(
            (unread.class, unread.reason.as_str(), unread.stage),
            (Class::Unavailable, "directory_unread", Stage::Whose)
        );
        assert_eq!(asks(&home, &by_chat).await, Err(unread.clone()));
        assert_eq!(holds().await, Err(unread));
        assert_eq!(asks(&home, &local).await, Ok(()));
        // Nothing of hers was told that it is over.
        assert!(!watched.is_cancelled());
        assert!(!admin.session().unwrap().revoked().is_cancelled());

        // Read again, all of it goes on.
        home.directory.reachable(true);
        testing::follow_all(&home.sanctum).await;
        for caller in everyone {
            assert_eq!(asks(&home, caller).await, Ok(()), "{by_device}");
        }
        assert_eq!(holds().await, Ok(me));
    }
}

/// A person whose account nobody can read may still take a device of theirs
/// away: they are asked to sign for it as ever.
#[tokio::test]
async fn a_device_is_taken_away_while_nobody_can_read_its_person_s_account() {
    let home = home();
    let admin = home.alice().await;
    home.lets_device_in(&admin, &alice()).await;
    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS);
    testing::follow_all(&home.sanctum).await;
    let unread = asks(&home, &admin).await.unwrap_err();
    assert_eq!(unread.reason.as_str(), "directory_unread");
    let args = json!({ "device": alice().device_kid() });
    let why = home.asks_removal(&admin, raw(args)).await.unwrap_err();
    assert_eq!(
        (why.class(), why.stage()),
        (Class::ConfirmationRequired, Stage::Fresh)
    );
}

/// A home that is told to hold accounts to their directory more closely does:
/// it asks as often as it was told, and believes nobody for longer than that
/// without an answer, whether they are here already or only sign.
#[tokio::test]
async fn a_home_reads_its_accounts_as_often_and_believes_them_as_long_as_it_was_told() {
    let accounts = Directory::holding(&[&alice(), &bob()]);
    let home = home_of_parts(None, accounts, |parts| Parts {
        freshness: Freshness::of(20_000, 60_000).unwrap(),
        ..parts
    });
    let admin = home.alice().await;
    home.directory.reachable(false);
    home.clock.advance_ms(59_999);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&home, &admin).await, Ok(()));
    assert!(
        testing::signs_in(&home.sanctum, &alice(), ORIGIN)
            .await
            .is_ok()
    );

    home.clock.advance_ms(1);
    let late = testing::signs_in(&home.sanctum, &alice(), ORIGIN).await;
    assert_eq!(
        late.map(drop).unwrap_err().reason.as_str(),
        "directory_unread"
    );
    assert_eq!(asks(&home, &admin).await, Ok(()), "nobody has looked yet");
    testing::follow_all(&home.sanctum).await;
    let unread = asks(&home, &admin).await.unwrap_err();
    assert_eq!(unread.reason.as_str(), "directory_unread");
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&home, &admin).await, Ok(()));
}

/// How often the logs are asked for is what the home was told, and the usual
/// where it was told nothing.
#[tokio::test(start_paused = true)]
async fn the_logs_are_asked_for_as_often_as_the_home_was_told() {
    let told = Freshness::of(20_000, 60_000).unwrap();
    for freshness in [told, Freshness::default()] {
        let accounts = Directory::holding(&[&alice(), &bob()]);
        let home = home_of_parts(None, accounts, |parts| Parts { freshness, ..parts });
        home.alice().await;
        home.directory.asked();
        // Once as it opens, and three times after.
        let lasts = Duration::from_millis(freshness.poll_ms() * 7 / 2);
        let over = tokio::time::timeout(lasts, testing::follows(&home.sanctum)).await;
        assert!(over.is_err(), "it follows for as long as the home is open");
        assert_eq!(home.directory.asked(), vec![alice().identifier; 4]);
    }
}

/// The name a home has by its link, which `cyfr` gives to the tunnel alone.
const LINKED: &str = "http://h-xeypbemm44chehc5.localhost:4000";

/// Each way to a home, and whether whoever came by it is at the machine itself.
/// A home in a container is reached there through a listener for a proxy, and the
/// tunnel brings people from anywhere. Whoever describes the home says which
/// listener has which name: the rule holds for each at any.
const WAYS: [(&str, Ingress, bool); 11] = [
    ("http://localhost:4000", Ingress::Loopback, true),
    ("http://localhost:4000", Ingress::Proxy, true),
    ("http://127.0.0.1:4000", Ingress::Loopback, true),
    ("http://127.0.0.1:4000", Ingress::Proxy, true),
    (LINKED, Ingress::Loopback, true),
    (LINKED, Ingress::Proxy, true),
    (LINKED, Ingress::Tunnel, false),
    (ORIGIN, Ingress::Loopback, false),
    (ORIGIN, Ingress::Proxy, false),
    (ORIGIN, Ingress::Tunnel, false),
    (ORIGIN, Ingress::HomeSocket, false),
];

/// How long the home believes an account it cannot read.
const DAY_MS: u64 = 24 * 60 * MINUTE_MS;

/// Holds `came` to be as ever for whoever is at the machine itself, and to wait
/// until the account is read for anybody else.
#[track_caller]
fn goes_on<T>(came: Result<T, Refusal>, is_here: bool, said: &str) {
    let why = came.err().map(|why| why.reason.as_str().to_owned());
    let waits = (!is_here).then(|| "directory_unread".to_owned());
    assert_eq!(why, waits, "{said}");
}

impl Home {
    /// Alice's answer to being asked to sign in at `origin`, where she came by
    /// `ingress`.
    async fn alice_signs(&self, (origin, ingress): (&str, Ingress)) -> SignInAnswer {
        let asked = self.sanctum.people().challenge(origin).await.unwrap();
        SignInAnswer {
            signed: alice().passkey_signs(&asked.request),
            origin: origin.to_owned(),
            ingress,
        }
    }

    /// Alice, who sets the home up there, and her session's token.
    async fn alice_sets_up(&self, at: (&str, Ingress)) -> (Caller, SessionToken) {
        let people = self.sanctum.people();
        let setup = self.sanctum.mint_setup_token().await.unwrap();
        let opened = people.setup(self.alice_signs(at).await, &setup).await;
        let token = opened.unwrap().token;
        let her = people.session(&token, at.0, at.1).await.unwrap();
        (her.into(), token)
    }

    /// What the hello of Alice's device comes to there, with what it brings.
    async fn device_greets(
        &self,
        (origin, ingress): (&str, Ingress),
        admission: Option<Admission>,
    ) -> Greeted {
        let devices = self.sanctum.devices();
        let hello = alice().device_hello("Laptop", admission);
        let asking = devices.hello(origin, ingress, hello).unwrap();
        let answer = alice().device_answers(asking.request());
        devices.answer(asking, &answer).await.unwrap()
    }

    /// Alice's device, which sets the home up there.
    async fn device_sets_up(&self, at: (&str, Ingress)) -> LetIn {
        let token = self.sanctum.mint_setup_token().await.unwrap();
        match self.device_greets(at, Some(Admission::Setup(token))).await {
            Greeted::LetIn(let_in) => *let_in,
            Greeted::Waits(_) => panic!("it is let in with its person"),
        }
    }

    /// The same of the home that `her` is in already: it came there, and waits
    /// since she let it in.
    async fn device_is_let_in(&self, her: &Caller, at: (&str, Ingress)) -> Waits {
        let Greeted::Waits(waits) = self.device_greets(at, None).await else {
            panic!("its person is asked")
        };
        answer(self.settles(her, &alice(), "admit").await);
        waits
    }

    /// The device that was `let_in` connects there: under its certificate, or
    /// for another where it has none.
    async fn device_connects(
        &self,
        (origin, ingress): (&str, Ingress),
        let_in: &LetIn,
    ) -> Result<LetIn, Refusal> {
        let (devices, client) = (self.sanctum.devices(), &let_in.standing.client_id);
        let proving = match let_in.certificate.as_deref() {
            Some(held) => devices.connect(origin, ingress, client, held.clone()).await,
            None => devices.renew(origin, ingress, client).await,
        };
        let proving = proving?;
        let proof = alice().device_proves(proving.challenge());
        devices.proven(proving, &proof).await
    }
}

/// A person at the machine itself goes on while their account cannot be read,
/// signs for what they ask for and signs in there again. One who came from
/// anywhere else waits, with all of it.
#[tokio::test]
async fn whoever_is_at_the_machine_itself_goes_on_by_whichever_listener_they_came() {
    for (origin, ingress, is_here) in WAYS {
        let (home, at, said) = (home(), (origin, ingress), format!("{origin} {ingress:?}"));
        let (her, _) = home.alice_sets_up(at).await;
        assert_eq!(asks(&home, &her).await, Ok(()), "{said}");

        home.directory.reachable(false);
        home.clock.advance_ms(DAY_MS);
        let key = raw(a_key("Telegram bot", "chat", BOT, 1));
        let card = asked(home.put(&her, key).await);
        let signed = home.signs(&her, &alice(), card).await;
        let signed = signed.map_err(|why| why.refusal().clone());
        goes_on(signed, is_here, &said);
        let (people, signs) = (home.sanctum.people(), home.alice_signs(at).await);
        goes_on(people.sign_in(signs).await, is_here, &said);
        testing::follow_all(&home.sanctum).await;
        goes_on(asks(&home, &her).await, is_here, &said);
    }
}

/// The same of a person who is there by their device alone: it goes on, and is
/// let in there again.
#[tokio::test]
async fn a_device_at_the_machine_itself_goes_on_by_whichever_listener_it_came() {
    for (origin, ingress, is_here) in WAYS {
        let (home, at, said) = (home(), (origin, ingress), format!("{origin} {ingress:?}"));
        let mut device = home.device_sets_up(at).await;
        home.directory.reachable(false);
        // It renews its certificate, which is good for an hour, for as long as
        // the home believes its account wherever it is.
        home.clock.advance_ms(DAY_MS - 30 * MINUTE_MS);
        device.certificate = None;
        let device = home.device_connects(at, &device).await.unwrap();
        let her = Caller::from(device.caller.clone());
        assert_eq!(asks(&home, &her).await, Ok(()), "{said}");

        home.clock.advance_ms(30 * MINUTE_MS);
        testing::follow_all(&home.sanctum).await;
        goes_on(asks(&home, &her).await, is_here, &said);
        let again = home.device_connects(at, &device).await;
        goes_on(again, is_here, &said);
    }
}

/// A device's certificate is good for its home's address, whichever way it
/// comes there: where it is goes by the way it came last.
#[tokio::test]
async fn a_device_is_where_it_came_from_last_under_the_certificate_it_had() {
    let (here, away) = (Ingress::Loopback, Ingress::Tunnel);
    for (first, then, is_here) in [(here, away, false), (away, here, true)] {
        let (home, said) = (home(), format!("{first:?}, then {then:?}"));
        let first = home.device_sets_up((LINKED, first)).await;
        let device = home.device_connects((LINKED, then), &first).await;
        let device = device.unwrap();
        assert!(
            device.certificate.is_none(),
            "it stands under the one it had"
        );

        home.directory.reachable(false);
        home.clock.advance_ms(DAY_MS);
        testing::follow_all(&home.sanctum).await;
        let again = home.device_connects((LINKED, then), &device).await;
        let asked = match &again {
            Ok(device) => asks(&home, &device.caller.clone().into()).await,
            Err(why) => Err(why.clone()),
        };
        goes_on(asked, is_here, &said);
    }
}

/// A device that waits is nowhere yet. Its person lets it in at the machine
/// itself and goes on there, until it comes: by the tunnel, so it is where
/// others reach it, and what is theirs waits.
#[tokio::test]
async fn a_person_at_the_machine_goes_on_until_a_device_they_let_in_comes_from_elsewhere() {
    for (ingress, is_here) in [(Ingress::Loopback, true), (Ingress::Tunnel, false)] {
        let home = home();
        let (her, _) = home.alice_sets_up((LINKED, Ingress::Loopback)).await;
        let waits = home.device_is_let_in(&her, (LINKED, ingress)).await;
        home.directory.reachable(false);
        home.clock.advance_ms(DAY_MS);
        testing::follow_all(&home.sanctum).await;
        assert_eq!(asks(&home, &her).await, Ok(()), "{ingress:?}");

        let settled = home.sanctum.devices().settled(&waits).await;
        assert!(settled.unwrap().is_some(), "{ingress:?}");
        testing::follow_all(&home.sanctum).await;
        goes_on(asks(&home, &her).await, is_here, &format!("{ingress:?}"));
    }
}

/// Of a device whose way in nobody kept, the home does not say that it is at
/// the machine itself.
#[tokio::test]
async fn a_device_that_came_by_nobody_knows_what_is_one_that_others_reach() {
    for (forgets, is_here) in [(false, true), (true, false)] {
        let home = home_in_a_file();
        let at = (LINKED, Ingress::Loopback);
        let (her, token) = home.alice_sets_up(at).await;
        let waits = home.device_is_let_in(&her, at).await;
        let settled = home.sanctum.devices().settled(&waits).await;
        assert!(settled.unwrap().is_some());
        let folder = super::restore::closed(home).await;
        if forgets {
            by_hand(&folder.0, "UPDATE sanctum_devices SET ingress = NULL");
        }
        let home = home_of(Some(folder));
        let her = home.sanctum.people().session(&token, at.0, at.1).await;
        let her = Caller::from(her.unwrap());
        home.directory.reachable(false);
        home.clock.advance_ms(DAY_MS);
        testing::follow_all(&home.sanctum).await;
        goes_on(asks(&home, &her).await, is_here, &format!("{forgets}"));
    }
}

/// A home that starts follows the accounts that are here by itself, until it
/// closes.
#[tokio::test]
async fn a_home_follows_its_peoples_accounts_from_its_start_to_its_close() {
    let (inline, directory) = (Arc::new(Inline::default()), Directory::holding(&[&alice()]));
    let directory = Arc::new(directory);
    let sanctum = LiveGate.sanctum(Parts {
        directory: directory.clone(),
        tasks: inline.clone(),
        ..Parts::default()
    });
    let people = sanctum.people();
    let session = testing::signs_in(&sanctum, &alice(), ORIGIN).await;
    let token = session.unwrap().token;
    let here = async || {
        people
            .session(&token, ORIGIN, Ingress::Loopback)
            .await
            .is_ok()
    };
    directory.serve(&alice().identifier, alice().without_its_passkey());
    assert!(here().await);

    sanctum.start();
    let (canceller, mut follows) = inline.take("sanctum.directory").unwrap();
    assert_eq!(ready(follows.as_mut()), None);
    assert!(!here().await);
    canceller.cancel();
    assert_eq!(ready(follows.as_mut()), Some(Exit::Done));
}

/// A domain that is not rid of what it keeps of anybody until it is mended.
enum Keeps {}

impl arca::Domain for Keeps {
    const PREFIX: &'static str = "keeps_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [arca::Migration] = &[arca::Migration {
        name: "0001_places",
        sql: "CREATE TABLE keeps_cursors (consumer TEXT NOT NULL PRIMARY KEY, \
              seq INTEGER NOT NULL) STRICT; \
              CREATE TABLE keeps_parked (consumer TEXT NOT NULL, seq INTEGER NOT NULL, \
              at INTEGER NOT NULL, PRIMARY KEY (consumer, seq)) STRICT",
    }];
    const TABLES: &'static [arca::Table] = &[
        arca::Table {
            name: "keeps_cursors",
            scope: arca::TableScope::Home,
        },
        arca::Table {
            name: "keeps_parked",
            scope: arca::TableScope::Home,
        },
    ];
    const SEARCH: &'static [arca::SearchIndex] = &[];
}

impl arca::Statements for Keeps {
    const ALL: &'static [arca::Statement] = &[];
}

#[derive(Default)]
struct Stuck(std::sync::atomic::AtomicBool);

impl arca::Consumer for Stuck {
    type Domain = Keeps;
    const SPEC: arca::ConsumerSpec = arca::ConsumerSpec {
        name: "keeps.purge",
        subscribes: &[sanctum::ATHANOR_PURGING],
        cursors: "keeps_cursors",
        parked: "keeps_parked",
        undone: "What is kept there is still stored.",
    };

    fn react<'x>(
        &self,
        _: &arca::WriteTx<'x>,
        _: &arca::Delivered<'x>,
    ) -> Result<arca::Reaction, Refusal> {
        if self.0.load(std::sync::atomic::Ordering::SeqCst) {
            return Ok(arca::Reaction::Done);
        }
        Err(Refusal::new(
            Class::Internal,
            prima::Reason::new("keeps_stuck"),
            "No.",
        ))
    }
}

const KEEPS: arca::DomainSpec =
    arca::DomainSpec::of::<Keeps>().consuming(&[<Stuck as arca::Consumer>::SPEC]);

/// An erasure that a domain gave up on is nobody's to let go of: its person could
/// neither come back nor be erased from then on. It is tried again, and is done
/// once that domain is through. Its person may come back then.
#[tokio::test]
async fn an_erasure_that_was_given_up_on_is_tried_again_and_never_let_go_of() {
    let home = home_with(None, Directory::holding(&[&alice(), &bob()]), &[KEEPS]);
    let admin = home.alice().await;
    bob_joins(&home, &admin).await;
    let named = || json!({ "account": bob().identifier });
    answer(call!(
        home,
        &admin,
        DoorDeny,
        DoorHandlers::deny,
        raw(named())
    ));
    home.clock.advance_ms(KEPT_MS);
    let people = home.sanctum.people();
    let opened = people.sign_in(signed(&home, &alice()).await).await.unwrap();
    let admin = caller_of(&home, opened).await;
    let card = asked(erases(&home, &admin, raw(named())).await);
    answer(home.signs(&admin, &alice(), card).await);
    answer(erases(&home, &admin, with(card, named())).await);

    let (store, stuck) = (
        home.sanctum.store().clone(),
        std::sync::Arc::new(Stuck::default()),
    );
    let seq = loop {
        match store.deliver(&stuck).await.unwrap() {
            Delivery::Parked(seq) => break seq,
            Delivery::Failed(..) => {}
            other => panic!("{other:?}"),
        }
    };
    assert_eq!(
        testing::erase(&home.sanctum).await,
        Ok(Delivery::Parked(seq))
    );
    assert_eq!(store.dismiss(seq).await, Err(arca::Unseen::Erases));
    let allows = async || allows(&home, &admin, &bob()).await.map(drop);
    assert!(allows().await.is_err());

    stuck.0.store(true, std::sync::atomic::Ordering::SeqCst);
    assert_eq!(store.retry(seq).await.map(|both| both.len()), Ok(2));
    assert_eq!(store.deliver(&stuck).await, Ok(Delivery::Passed(seq)));
    let erased = async {
        loop {
            match testing::erase(&home.sanctum).await.unwrap() {
                Delivery::More(_) => {}
                other => break other,
            }
        }
    };
    assert_eq!(erased.await, Delivery::Passed(seq));
    assert_eq!(store.parked().await, Ok(Vec::new()));
    assert_eq!(
        allows().await.map_err(|why| why.refusal().reason.clone()),
        Ok(())
    );
}

/// An erasure that `sanctum.purge` alone gave up on is shown as erased once it is
/// tried again, and its person may be let in after that.
#[tokio::test]
async fn an_erasure_that_was_given_up_on_is_no_dead_end() {
    let home = home();
    let admin = home.alice().await;
    let member = bob_joins(&home, &admin).await;
    let named = || json!({ "account": bob().identifier });
    let denied = call!(home, &admin, DoorDeny, DoorHandlers::deny, raw(named()));
    answer(denied);
    testing::purging(&home.sanctum, person_of(&member)).await;
    let given_up = testing::gives_up_erasing(&home.sanctum).await;
    let store = home.sanctum.store();
    let refused = store.dismiss(given_up).await;
    assert_eq!(refused, Err(arca::Unseen::Erases));
    assert_eq!(store.parked().await.unwrap().len(), 1);
    store.retry(given_up).await.unwrap();
    while testing::erase(&home.sanctum).await.unwrap() != Delivery::Idle {}
    let shown = door(&home, &admin, "people").await;
    let mut his = shown.as_array().unwrap().iter();
    let his = his.find(|it| it["person"] == json!(person_of(&member)));
    assert_eq!(his.unwrap()["state"], json!("erased"));
    lets_back(&home, &admin, &bob()).await;
}
