// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares in a home: what one person lets others use.

use arca::{Access, Tx as _};
use prima::teller::CredentialKind;
use prima::{ShareId, SharedThreadId};
use sanctum::VaultEntry;
use sanctum::ops::{
    ShareAudience, ShareCreate, ShareCreateArgs, ShareHandlers, ShareList, ShareRevoke,
};

use super::accounts::goes_and_is_back;
use super::door::comes_at;
use super::threads::two;
use super::vault::to_send;
use super::*;

const DAY_MS: u64 = 86_400_000;
const EVERYONE: fn() -> Value = || json!({ "everyone": {} });

/// A credential that may be shared.
pub(super) fn lendable(name: &str, entry: &str, revision: u64) -> VaultEntry {
    let mut destination = a_key(name, "api_key", entry, revision)["destination"].take();
    destination["paths"] = json!(["/v1"]);
    VaultEntry {
        entry: EntryId::parse(entry).unwrap(),
        revision,
        name: name.to_owned(),
        destination: serde_json::from_value(destination).unwrap(),
        disclosable: false,
        live: true,
        entered: revision,
        expires_at: None,
    }
}

/// Three people a home let in, none of whom signs in: one who shares, and two
/// others.
struct Three {
    home: Home,
    owner: PersonId,
    bob: PersonId,
    third: PersonId,
}

impl Three {
    async fn new() -> Self {
        let home = home();
        let [owner, bob, third] = [1, 2, 3].map(|n| PersonId::mint(1, [n; 10]));
        for person in [owner, bob, third] {
            testing::resident(&home.sanctum, person).await;
        }
        Self {
            home,
            owner,
            bob,
            third,
        }
    }

    /// A reagent, shared with `audience`.
    async fn with(&self, audience: Value) -> ShareId {
        self.home.lends(self.owner, WEATHER, audience).await
    }
}

/// Alice, signed in, and another person the home let in.
async fn owned() -> (Home, Caller, PersonId) {
    let home = home();
    let (me, bob) = (home.alice().await, PersonId::mint(1, [2; 10]));
    testing::resident(&home.sanctum, bob).await;
    (home, me, bob)
}

impl Home {
    /// Has the rows say that `owner` shares `subject` with `audience`.
    pub(super) async fn lends(&self, owner: PersonId, subject: &str, audience: Value) -> ShareId {
        self.lends_capped(owner, subject, audience, json!({})).await
    }

    async fn lends_capped(
        &self,
        owner: PersonId,
        subject: &str,
        audience: Value,
        caps: Value,
    ) -> ShareId {
        let args = json!({ "subject": subject, "audience": audience, "caps": caps });
        let args: ShareCreateArgs = serde_json::from_value(args).unwrap();
        testing::lend(&self.sanctum, owner, args).await
    }

    async fn share_call(&self, caller: &Caller, call: RawCall) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        gate.answer::<ShareCreate>(
            caller,
            call,
            move |call| Box::pin(async move { ShareHandlers::create(&*first, call).await }),
            move |call| Box::pin(async move { again.create_repeat(call).await }),
        )
        .await
    }

    async fn audience_call(&self, caller: &Caller, call: RawCall) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        gate.answer::<ShareAudience>(
            caller,
            call,
            move |call| Box::pin(async move { ShareHandlers::audience(&*first, call).await }),
            move |call| Box::pin(async move { again.audience_repeat(call).await }),
        )
        .await
    }

    async fn unshare(&self, caller: &Caller, share: ShareId) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ShareRevoke>(
            caller,
            raw(json!({ "share": share })),
            move |call| Box::pin(async move { ShareHandlers::revoke(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    async fn share_list(&self, caller: &Caller, args: Value) -> Value {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        let listed = gate.answer::<ShareList>(
            caller,
            raw(args),
            move |call| Box::pin(async move { ShareHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answer(listed.await)
    }

    /// Enters by a share, and says whose athanor that opens, for whom and
    /// under what right.
    pub(super) async fn enters(
        &self,
        person: PersonId,
        share: ShareId,
    ) -> Result<(PersonId, PersonId, prima::ScopeId, Access), Refusal> {
        let shares = self.sanctum.shares();
        let entered = self.sanctum.store().read(move |tx| {
            let used = shares.enter(tx, person, share)?;
            assert_eq!(used.share(), share);
            let opened = tx.read_athanor(used.grant()).scope();
            Ok((used.owner(), used.user(), opened, used.grant().access()))
        });
        entered.await
    }

    /// Uses a share once, in the transaction that enters by it.
    async fn uses(&self, person: PersonId, share: ShareId) -> Result<(), Refusal> {
        let shares = self.sanctum.shares();
        let used = self.sanctum.store().write(Lane::Normal, move |tx| {
            let used = shares.enter(tx, person, share)?;
            shares.count(tx, &used)
        });
        used.await
    }

    /// Who used `share` today, and how often.
    async fn used(&self, owner: &Caller, share: ShareId) -> Value {
        let said = self.share_list(owner, json!({ "share": share })).await;
        assert_eq!(said["uses"]["share"], json!(share));
        said["uses"]["uses"].clone()
    }

    /// Leaves the home's storage no room.
    pub(super) fn depletes(&self) {
        self.clock.leave_free(0);
        arca::testkit::look_at_disk(self.sanctum.store());
        let reserve = self.sanctum.store().reserve();
        assert_eq!(reserve, arca::ReserveState::Depleted);
    }

    /// How a share that never was is refused.
    pub(super) async fn nothing(&self, person: PersonId) -> Refusal {
        let never_was = ShareId::mint(1, [9; 10]);
        let refused = self.enters(person, never_was).await.unwrap_err();
        assert_eq!(refused.class, Class::NotFound);
        refused
    }
}

/// A share is made once, by whoever signed for it, and the same call again is
/// told of the share its first made.
#[tokio::test]
async fn a_share_is_signed_for_and_made_once() {
    let (home, me, bob) = owned().await;
    let owner = person_of(&me);
    let key = lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, key).await;
    let args = json!({
        "subject": KEY, "audience": { "person": bob },
        "caps": { "each_person": 2, "everyone": 5 },
    });
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    // Nothing is shared while nobody signed, even by naming the card.
    assert_eq!(
        asked(home.share_call(&me, with(card, args.clone())).await),
        card
    );
    let none = json!({ "shares": { "yours": [], "offered": [], "more": false } });
    assert_eq!(home.share_list(&me, json!({})).await, none);
    answer(home.signs(&me, &alice(), card).await);
    // Another share stands beside it, which is not the one that is told of.
    let beside = home.lends(owner, WEATHER, EVERYONE()).await;
    let signed = || RawCall {
        idem: Some("share-1".to_owned()),
        ..with(card, args.clone())
    };
    let shared = answer(home.share_call(&me, signed()).await);
    home.clock.advance_ms(5);
    assert_eq!(answer(home.share_call(&me, signed()).await), shared);
    let share: ShareId = serde_json::from_value(shared["shared"]["share"].clone()).unwrap();
    assert_ne!(share, beside);
    // The signature is used up.
    let reused = why(home.share_call(&me, with(card, args.clone())).await);
    let used = at(Class::Conflict, "confirmation_used", Stage::Handler);
    assert_eq!(reused, used);

    let mine = |share, subject, audience, caps| {
        json!({
            "share": share, "subject": subject, "audience": audience, "caps": caps,
            "state": "live", "used_today": 0,
        })
    };
    let expected = json!({ "shares": {
        "yours": [
            mine(beside, WEATHER, EVERYONE(), json!({})),
            mine(share, KEY, args["audience"].clone(), args["caps"].clone()),
        ],
        "offered": [],
        "more": false,
    } });
    assert_eq!(home.share_list(&me, json!({})).await, expected);
    let athanor = home.enters(bob, share).await.unwrap().2;
    let entered = Ok((owner, bob, athanor, Access::Share));
    assert_eq!(home.enters(bob, share).await, entered);
}

/// Each audience has in it whom it names and nobody else, and its owner is in
/// none: they are told what anyone is of a share that never was. What opens
/// is the owner's athanor, whoever asks.
#[tokio::test]
async fn a_share_opens_its_owners_athanor_to_its_audience_alone() {
    let three = Three::new().await;
    let (home, owner, bob, third) = (&three.home, three.owner, three.bob, three.third);
    let nothing = home.nothing(bob).await;
    let person = three.with(json!({ "person": bob })).await;
    let everyone = three.with(EVERYONE()).await;
    let theirs = prima::ScopeId::Athanor(testing::athanor_of(owner));
    let entered = |user| Ok((owner, user, theirs, Access::Share));
    assert_eq!(home.enters(bob, person).await, entered(bob));
    assert_eq!(home.enters(third, person).await, Err(nothing.clone()));
    for user in [bob, third] {
        assert_eq!(home.enters(user, everyone).await, entered(user));
    }
    let stranger = PersonId::mint(1, [8; 10]);
    for nobody in [owner, stranger] {
        assert_eq!(home.enters(nobody, everyone).await, Err(nothing.clone()));
    }
    // Someone the home lets in no more is of no audience.
    testing::deny(&home.sanctum, bob).await;
    for share in [person, everyone] {
        assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    }
    assert_eq!(home.enters(third, everyone).await, entered(third));
}

/// Whoever sits in the thread may use what is shared with it, from when they
/// are seated until they are not.
#[tokio::test]
async fn a_threads_audience_is_whoever_sits_there_at_each_use() {
    let three = Three::new().await;
    let (home, bob) = (&three.home, three.bob);
    let [thread, other] = [1, 2].map(|n| SharedThreadId::mint(1, [n; 10]));
    testing::seat(&home.sanctum, thread, three.owner).await;
    testing::seat(&home.sanctum, other, bob).await;
    let share = three.with(json!({ "thread": thread })).await;
    let nothing = home.nothing(bob).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    for _ in 0..2 {
        testing::seat(&home.sanctum, thread, bob).await;
        assert!(home.enters(bob, share).await.is_ok());
        assert_eq!(home.enters(three.third, share).await, Err(nothing.clone()));
        testing::unseat(&home.sanctum, thread, bob).await;
        assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    }
    // It is for those its owner sits with, and who sits there without them is
    // nobody they shared it with.
    testing::seat(&home.sanctum, thread, bob).await;
    testing::unseat(&home.sanctum, thread, three.owner).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing));
}

/// Whoever is taken out of a thread shares nothing with it any more: not with
/// whoever stays, not with whoever comes after, and not once they are back.
/// What they share otherwise goes on, and so does what others share there.
#[tokio::test]
async fn what_someone_shares_with_a_thread_ends_with_their_seat() {
    let home = home();
    let me = home.alice().await;
    let owner = person_of(&me);
    let [(bob, b), (_, eve)] = two(&home).await;
    let key = lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, key).await;
    let thread = home.group(&me, &[b]).await;
    let beside = home.group(&me, &[b]).await;
    let with = |thread: SharedThreadId| json!({ "thread": thread });
    let there = home.lends(owner, KEY, with(thread)).await;
    let [elsewhere, to_bob] = [with(beside), json!({ "person": b })];
    let elsewhere = home.lends(owner, KEY, elsewhere).await;
    let to_bob = home.lends(owner, KEY, to_bob).await;
    let bobs = home.lends(b, WEATHER, with(thread)).await;
    assert!(home.enters(b, there).await.is_ok());

    answer(home.removes(&bob, thread, owner).await);
    answer(home.adds(&bob, thread, eve).await);
    let nothing = home.nothing(b).await;
    for person in [b, eve] {
        assert_eq!(home.enters(person, there).await, Err(nothing.clone()));
    }
    for goes_on in [elsewhere, to_bob] {
        assert!(home.enters(b, goes_on).await.is_ok());
    }
    assert!(home.enters(eve, bobs).await.is_ok());

    // Its owner is told that it ended, and being seated again brings nothing
    // back.
    answer(home.adds(&bob, thread, owner).await);
    assert_eq!(home.enters(eve, there).await, Err(nothing));
    let listed = home.share_list(&me, json!({})).await;
    let yours = listed["shares"]["yours"].as_array().unwrap().iter();
    let ended = yours.filter(|share| share["state"] == "revoked");
    let ended: Vec<_> = ended.map(|share| share["share"].clone()).collect();
    assert_eq!(ended, [json!(there)]);
}

/// A pair closes when either goes, and what the two shared with it ends: the
/// thread they have when they pair again is shared nothing by itself.
#[tokio::test]
async fn what_two_share_with_their_pair_ends_as_it_closes() {
    let home = home();
    let me = home.alice().await;
    let owner = person_of(&me);
    let [(bob, b), _] = two(&home).await;
    let pair = home.pairs_up(&me, b).await;
    let mine = home.lends(owner, WEATHER, json!({ "thread": pair })).await;
    let bobs = home.lends(b, WEATHER, json!({ "thread": pair })).await;
    assert!(home.enters(b, mine).await.is_ok());
    assert!(home.enters(owner, bobs).await.is_ok());
    testing::unseated(&home.sanctum, b).await;
    assert_eq!(home.pairs_up(&bob, owner).await, pair);
    let nothing = home.nothing(b).await;
    assert_eq!(home.enters(b, mine).await, Err(nothing.clone()));
    assert_eq!(home.enters(owner, bobs).await, Err(nothing));
}

/// Whoever answers a card for good once what it would use is shared with them no
/// more leaves nothing standing, and what asked is told that there is no
/// credential. What else they allowed stands, and so does an answer to a share
/// that goes on.
#[tokio::test]
async fn an_answer_for_good_to_a_share_that_ended_leaves_nothing_standing() {
    let home = home();
    let me = home.alice().await;
    let owner = person_of(&me);
    let [(bob, b), _] = two(&home).await;
    let key = lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, key).await;
    let thread = home.group(&me, &[b]).await;
    home.lends(owner, KEY, json!({ "thread": thread })).await;
    let beside = http(RunId::mint(1, [1; 10]), b, 1, "a reagent");
    let beside = asked_card(home.checks(beside).await);
    answer(home.says(&bob, beside, "allow_always").await);
    let stands = home.stands(&bob).await;
    assert_eq!(stands.len(), 1);

    let card = asked_card(home.checks(to_send(b, 2)).await);
    answer(home.removes(&bob, thread, owner).await);
    answer(home.says(&bob, card, "allow_always").await);
    assert_eq!(home.stands(&bob).await, stands);
    assert_eq!(
        refused(home.checks(to_send(b, 2)).await),
        "no_credential_fits"
    );

    home.lends(owner, KEY, json!({ "person": b })).await;
    let card = asked_card(home.checks(to_send(b, 3)).await);
    answer(home.says(&bob, card, "allow_always").await);
    assert_eq!(home.stands(&bob).await.len(), 2);
    let sent = home.checks(to_send(b, 4)).await;
    assert!(matches!(sent, Checked::Allowed(_)));
}

/// One that was revoked, one of another audience, one of a credential that
/// waits for its person, one whose owner stands no more and one that never
/// was are refused with the very same refusal.
#[tokio::test]
async fn every_share_that_opens_nothing_is_refused_alike() {
    let (home, me, bob) = owned().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let suspended = VaultEntry {
        live: false,
        ..lendable("OpenAI", KEY, 1)
    };
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, suspended).await;
    let with_bob = || json!({ "person": bob });
    let revoked = home.lends(owner, WEATHER, with_bob()).await;
    let of_another = home.lends(owner, WEATHER, json!({ "person": third })).await;
    let waits = home.lends(owner, KEY, with_bob()).await;
    let stands = home.lends(owner, WEATHER, with_bob()).await;
    answer(home.unshare(&me, revoked).await);
    let nothing = home.nothing(bob).await;
    for share in [revoked, of_another, waits] {
        assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    }
    assert!(home.enters(bob, stands).await.is_ok());
    testing::deny(&home.sanctum, owner).await;
    assert_eq!(home.enters(bob, stands).await, Err(nothing.clone()));
    assert_eq!(home.enters(third, of_another).await, Err(nothing));
}

#[tokio::test]
async fn a_share_ends_with_its_owners_athanor() {
    let three = Three::new().await;
    let share = three.with(EVERYONE()).await;
    assert!(three.home.enters(three.bob, share).await.is_ok());
    testing::archive(&three.home.sanctum, three.owner).await;
    let nothing = three.home.nothing(three.bob).await;
    assert_eq!(three.home.enters(three.bob, share).await, Err(nothing));
}

/// What someone shares waits from the moment that their account cannot be
/// believed any more, whether or not the home has asked for it since, and goes
/// on once it is read again.
#[tokio::test]
async fn a_share_waits_while_its_owners_account_cannot_be_read() {
    let (home, me, bob) = owned().await;
    let share = home.lends(person_of(&me), WEATHER, EVERYONE()).await;
    let nothing = home.nothing(bob).await;
    home.directory.reachable(false);
    home.clock.advance_ms(DAY_MS - 1);
    testing::follow_all(&home.sanctum).await;
    assert!(home.enters(bob, share).await.is_ok());
    home.clock.advance_ms(1);
    assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing));
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert!(home.enters(bob, share).await.is_ok());
}

/// On a home its owner reaches from its own machine alone, what they share waits
/// the same, though they shared it only once their account was believed no more:
/// it is others who use it. The owner goes on.
#[tokio::test]
async fn a_share_waits_though_its_owner_is_on_the_homes_own_machine() {
    let home = home();
    let me = comes_at(&home, &alice(), "http://127.0.0.1:4000", None).await;
    let bob = PersonId::mint(1, [2; 10]);
    testing::resident(&home.sanctum, bob).await;
    let nothing = home.nothing(bob).await;
    home.directory.reachable(false);
    home.clock.advance_ms(DAY_MS);
    testing::follow_all(&home.sanctum).await;
    let share = home.lends(person_of(&me), WEATHER, EVERYONE()).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing));
    let listed = home.share_list(&me, json!({})).await;
    assert_eq!(listed["shares"]["yours"][0]["state"], "live");
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert!(home.enters(bob, share).await.is_ok());
}

/// What someone signed for and nobody did yet is over once they go, and is
/// signed for again when they are back.
#[tokio::test]
async fn a_signature_is_good_for_nothing_once_its_person_was_gone() {
    for closes in [true, false] {
        let home = home();
        let admin = home.alice().await;
        let him = testing::let_in(&home.sanctum, &bob()).await;
        let before = home.signs_in(&bob()).await.unwrap().0;
        let key = lendable("OpenAI", KEY, 1);
        testing::store(&home.sanctum, him, CredentialKind::ApiKey, key).await;
        let args = json!({ "subject": KEY, "audience": { "person": person_of(&admin) } });
        let card = asked(home.share_call(&before, raw(args.clone())).await);
        answer(home.signs(&before, &bob(), card).await);

        let back = goes_and_is_back(&home, &admin, &bob(), closes).await;
        let anew = asked(home.share_call(&back, with(card, args.clone())).await);
        assert_ne!(anew, card);
        let listed = home.share_list(&back, json!({})).await;
        assert_eq!(listed["shares"]["yours"], json!([]), "closes: {closes}");
        answer(home.signs(&back, &bob(), anew).await);
        answer(home.share_call(&back, with(anew, args)).await);
    }
}

/// Changing whom a thing is shared with is signed for, and ending it is not:
/// what it opens follows either at once, and one that ended stays so.
#[tokio::test]
async fn a_share_is_changed_and_ended_by_its_owner() {
    let (home, me, bob) = owned().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let share = home.lends(owner, WEATHER, json!({ "person": bob })).await;
    let args = json!({ "share": share, "audience": { "person": third } });
    let card = asked(home.audience_call(&me, raw(args.clone())).await);
    assert!(home.enters(bob, share).await.is_ok());
    answer(home.signs(&me, &alice(), card).await);
    let changed = json!({ "shared": { "share": share } });
    for _ in 0..2 {
        let signed = RawCall {
            idem: Some("audience-1".to_owned()),
            ..with(card, args.clone())
        };
        assert_eq!(answer(home.audience_call(&me, signed).await), changed);
    }
    // The signature is used up.
    let reused = why(home.audience_call(&me, with(card, args)).await);
    let used = at(Class::Conflict, "confirmation_used", Stage::Handler);
    assert_eq!(reused, used);
    let nothing = home.nothing(bob).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing.clone()));
    assert!(home.enters(third, share).await.is_ok());

    let ended = json!({ "revoked": { "share": share } });
    for _ in 0..2 {
        assert_eq!(answer(home.unshare(&me, share).await), ended);
    }
    assert_eq!(home.enters(third, share).await, Err(nothing));
}

/// Ending a share takes authority away, which a home without room still does.
#[tokio::test]
async fn a_depleted_home_still_ends_a_share() {
    let (home, me, bob) = owned().await;
    let share = home.lends(person_of(&me), WEATHER, EVERYONE()).await;
    home.depletes();
    answer(home.unshare(&me, share).await);
    let nothing = home.nothing(bob).await;
    assert_eq!(home.enters(bob, share).await, Err(nothing));
}

/// That a use was refused because its share is used up for the day.
fn used_up(used: Result<(), Refusal>) {
    let why = used.unwrap_err();
    assert_eq!(why.class, Class::RateLimited);
    assert_eq!(why.reason.as_str(), "share_used_up");
}

#[tokio::test]
async fn a_share_is_capped_by_the_caps_it_has() {
    let (home, me, bob) = owned().await;
    let owner = person_of(&me);
    // None is no cap.
    let free = home.lends(owner, WEATHER, EVERYONE()).await;
    for _ in 0..20 {
        assert_eq!(home.uses(bob, free).await, Ok(()));
    }
    let used = json!([{ "person": bob, "count": 20 }]);
    assert_eq!(home.used(&me, free).await, used);
    // Nothing is used under one of zero.
    for caps in [json!({ "each_person": 0 }), json!({ "everyone": 0 })] {
        let share = home.lends_capped(owner, WEATHER, EVERYONE(), caps).await;
        used_up(home.uses(bob, share).await);
        assert_eq!(home.used(&me, share).await, json!([]));
    }
}

/// One past a person's cap is refused and counted nowhere, leaves the others
/// theirs, and the next day begins anew.
#[tokio::test]
async fn each_person_uses_a_share_as_often_a_day_as_its_cap() {
    let (home, me, bob) = owned().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let caps = json!({ "each_person": 2 });
    let share = home.lends_capped(owner, WEATHER, EVERYONE(), caps).await;
    for _ in 0..2 {
        assert_eq!(home.uses(bob, share).await, Ok(()));
    }
    for _ in 0..2 {
        used_up(home.uses(bob, share).await);
    }
    assert_eq!(home.uses(third, share).await, Ok(()));
    let used = json!([{ "person": bob, "count": 2 }, { "person": third, "count": 1 }]);
    assert_eq!(home.used(&me, share).await, used);

    let left = DAY_MS - home.sanctum.store().now().0 % DAY_MS;
    home.clock.advance_ms(left);
    assert_eq!(home.used(&me, share).await, json!([]));
    assert_eq!(home.uses(bob, share).await, Ok(()));
    let used = json!([{ "person": bob, "count": 1 }]);
    assert_eq!(home.used(&me, share).await, used);
}

/// The third has one of their own left, and there is none for anyone, to the
/// last moment of the day.
#[tokio::test]
async fn everyone_together_uses_a_share_as_often_a_day_as_its_cap() {
    let (home, me, bob) = owned().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let caps = json!({ "each_person": 2, "everyone": 3 });
    let share = home.lends_capped(owner, WEATHER, EVERYONE(), caps).await;
    for person in [bob, third, bob] {
        assert_eq!(home.uses(person, share).await, Ok(()));
    }
    used_up(home.uses(third, share).await);
    let listed = home.share_list(&me, json!({})).await;
    assert_eq!(listed["shares"]["yours"][0]["used_today"], 3);
    let left = DAY_MS - home.sanctum.store().now().0 % DAY_MS;
    home.clock.advance_ms(left - 1);
    used_up(home.uses(third, share).await);
    home.clock.advance_ms(1);
    assert_eq!(home.uses(third, share).await, Ok(()));
}

/// A use whose transaction comes to nothing is not counted.
#[tokio::test]
async fn a_use_is_counted_by_the_commit_it_is_of() {
    let three = Three::new().await;
    let (home, bob) = (&three.home, three.bob);
    let caps = json!({ "everyone": 1 });
    let share = home.lends_capped(three.owner, WEATHER, EVERYONE(), caps);
    let (share, shares) = (share.await, home.sanctum.shares());
    let failed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let used = shares.enter(tx, bob, share)?;
        shares.count(tx, &used)?;
        Err::<(), _>(Refusal::from(arca::StoreError::Internal))
    });
    assert!(failed.await.is_err());
    assert_eq!(home.uses(bob, share).await, Ok(()));
    used_up(home.uses(bob, share).await);
}

/// What removes a thing ends what is shared of it: every version of an entry
/// by its reference, and one version by its own. Another person's removal of
/// the same is of theirs.
#[tokio::test]
async fn a_share_ends_with_what_it_is_of() {
    let (home, me, bob) = owned().await;
    let owner = person_of(&me);
    let mut made = Vec::new();
    for subject in [WEATHER, "r:local.weather-lookup", REAGENT] {
        made.push(home.lends(owner, subject, EVERYONE()).await);
    }
    let theirs = home.lends(bob, WEATHER, EVERYONE()).await;
    let live = async || {
        let mut live = Vec::new();
        for share in &made {
            live.push(home.enters(bob, *share).await.is_ok());
        }
        live
    };
    let removes = async |subject: &'static str| {
        let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
        let (call, shares) = (call.await.unwrap(), home.sanctum.shares());
        let removed = home.sanctum.store().write(Lane::Control, move |tx| {
            let grant = call.enter(tx)?;
            shares.revoke_of(tx, &grant, subject)
        });
        removed.await
    };
    // Text that names nothing is refused, and is not taken for done.
    assert!(removes("anything").await.is_err());
    assert_eq!(live().await, [true, true, true]);
    for (subject, left) in [
        (WEATHER, [false, true, true]),
        ("r:local.weather-lookup", [false, false, true]),
        ("r:local.http", [false, false, false]),
    ] {
        assert_eq!(removes(subject).await, Ok(()));
        assert_eq!(live().await, left, "{subject}");
    }
    assert!(home.enters(owner, theirs).await.is_ok());
}

/// Whoever entered by a share holds a grant that ends none of its owner's
/// and shows nothing of their vault.
#[tokio::test]
async fn a_share_opens_neither_its_owners_vault_nor_their_shares() {
    let three = Three::new().await;
    let (home, bob) = (&three.home, three.bob);
    let key = lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, three.owner, CredentialKind::ApiKey, key).await;
    let share = three.with(EVERYONE()).await;
    let (shares, vault) = (home.sanctum.shares(), home.sanctum.vault());
    let entry = EntryId::parse(KEY).unwrap();
    let tried = home.sanctum.store().write(Lane::Control, move |tx| {
        let used = shares.enter(tx, bob, share)?;
        let grant = used.grant();
        Ok::<_, Refusal>((
            shares.revoke_of(tx, grant, WEATHER).is_err(),
            vault.revoke(tx, grant, entry).is_err(),
            vault.entry(tx, grant, entry)?,
            vault.entries(tx, grant)?,
        ))
    });
    assert_eq!(tried.await, Ok((true, true, None, Vec::new())));
    assert!(home.enters(bob, share).await.is_ok());
}

/// Whoever is told to name a path below the root before they share does that
/// in place, and shares it then. The root itself is none.
#[tokio::test]
async fn a_path_that_is_named_as_asked_is_enough_to_share() {
    let (home, me, _) = owned().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let args = || json!({ "subject": KEY, "audience": EVERYONE() });
    let shares = async || {
        let card = asked(home.share_call(&me, raw(args())).await);
        answer(home.signs(&me, &alice(), card).await);
        home.share_call(&me, with(card, args())).await
    };
    let names = async |paths: Value| {
        let mut to = a_key("OpenAI", "api_key", KEY, 1)["destination"].take();
        to["paths"] = paths;
        home.seals();
        let change = json!({ "entry": KEY, "destination": to });
        answer(home.update(&me, change).await)["updated"]["revision"].take()
    };
    for _ in 0..2 {
        assert_eq!(why(shares().await).1, "credential_unbounded");
        assert_eq!(names(json!(["/"])).await, 1);
    }
    assert_eq!(names(json!(["/v1"])).await, 2);
    answer(shares().await);
}
