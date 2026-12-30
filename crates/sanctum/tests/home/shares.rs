// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares in a home: what one person lets others use.

use std::sync::atomic::AtomicU64;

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
/// Another key of whoever keeps `KEY`.
const SPARE: &str = "ent_01a09fee-045b-770b-b745-a62792bb87a7";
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

    /// A key of the owner's, shared with `audience`.
    async fn with(&self, audience: Value) -> ShareId {
        self.home.lends(self.owner, audience).await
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
    /// Has the rows say that `owner` shares a key with `audience`, one that
    /// they keep for that alone.
    pub(super) async fn lends(&self, owner: PersonId, audience: Value) -> ShareId {
        self.lends_capped(owner, audience, json!({})).await
    }

    async fn lends_capped(&self, owner: PersonId, audience: Value, caps: Value) -> ShareId {
        static MADE: AtomicU64 = AtomicU64::new(1);
        // Of a time at which no test mints another.
        let drawn = testing::numbered(MADE.fetch_add(1, Ordering::Relaxed));
        let entry = EntryId::mint(3, drawn).to_string();
        let key = lendable(&format!("Key {entry}"), &entry, 1);
        testing::store(&self.sanctum, owner, CredentialKind::ApiKey, key).await;
        let args = json!({ "subject": entry, "audience": audience, "caps": caps });
        self.lent(owner, args).await
    }

    /// The same of `entry`, which they keep.
    pub(super) async fn lends_key(&self, owner: PersonId, entry: &str, with: Value) -> ShareId {
        let args = json!({ "subject": entry, "audience": with });
        self.lent(owner, args).await
    }

    async fn lent(&self, owner: PersonId, args: Value) -> ShareId {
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

    /// Whose `share` is, where `person` is told of it as one they may use.
    /// Whoever the home does not let in is told of none.
    pub(super) async fn offered(&self, person: PersonId, share: ShareId) -> Option<PersonId> {
        let first = self.sanctum.clone();
        let caller = testing::by_device(person);
        let listed = self.sanctum.gate().answer::<ShareList>(
            &caller,
            raw(json!({})),
            move |call| Box::pin(async move { ShareHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let listed: Value = serde_json::from_str(listed.await.ok()?.get()).unwrap();
        let mut offered = listed["shares"]["offered"].as_array().unwrap().iter();
        let found = offered.find(|it| it["share"] == json!(share))?;
        Some(serde_json::from_value(found["owner"].clone()).unwrap())
    }

    /// Has a run of `person`'s send a request with what is shared with them,
    /// which they let it do each time.
    async fn uses(&self, person: PersonId) -> Result<(), Refusal> {
        let mut checked = self.checks(to_send(person, asks())).await;
        if let Checked::Asked(card) = checked {
            answer(self.lets(person, card).await);
            checked = self.checks(to_send(person, asks())).await;
        }
        match checked {
            Checked::Allowed(_) => Ok(()),
            Checked::Refused(why) => Err(why),
            Checked::Asked(_) => panic!("they let it do that each time"),
        }
    }

    async fn lets(&self, person: PersonId, card: CardId) -> Outcome {
        self.says(&testing::by_device(person), card, "allow_always")
            .await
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
}

/// The number of a run's next question.
fn asks() -> u64 {
    static ASKED: AtomicU64 = AtomicU64::new(1);
    ASKED.fetch_add(1, Ordering::Relaxed)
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
    // They are shown which credential it is, by the name they gave it.
    let facts = home.card(&me, card).await.facts;
    let named = format!("OpenAI ({KEY})");
    assert!(facts.iter().any(|fact| fact.value == named), "{facts:?}");
    // Nothing is shared while nobody signed, even by naming the card.
    assert_eq!(
        asked(home.share_call(&me, with(card, args.clone())).await),
        card
    );
    let none = json!({ "shares": { "yours": [], "offered": [], "more": false } });
    assert_eq!(home.share_list(&me, json!({})).await, none);
    answer(home.signs(&me, &alice(), card).await);
    // Another share stands beside it, which is not the one that is told of.
    let spare = lendable("Spare", SPARE, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, spare).await;
    let beside = home.lends_key(owner, SPARE, EVERYONE()).await;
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
            mine(beside, SPARE, EVERYONE(), json!({})),
            mine(share, KEY, args["audience"].clone(), args["caps"].clone()),
        ],
        "offered": [],
        "more": false,
    } });
    assert_eq!(home.share_list(&me, json!({})).await, expected);
    assert_eq!(home.offered(bob, share).await, Some(owner));
}

/// Each audience has in it whom it names and nobody else, and its owner is in
/// none. Whoever is in one is told whose it is.
#[tokio::test]
async fn a_share_is_offered_to_its_audience_alone() {
    let three = Three::new().await;
    let (home, owner, bob, third) = (&three.home, three.owner, three.bob, three.third);
    let person = three.with(json!({ "person": bob })).await;
    let everyone = three.with(EVERYONE()).await;
    assert_eq!(home.offered(bob, person).await, Some(owner));
    assert_eq!(home.offered(third, person).await, None);
    for user in [bob, third] {
        assert_eq!(home.offered(user, everyone).await, Some(owner));
    }
    let stranger = PersonId::mint(1, [8; 10]);
    for nobody in [owner, stranger] {
        assert_eq!(home.offered(nobody, everyone).await, None);
    }
    // Someone the home lets in no more is of no audience.
    testing::deny(&home.sanctum, bob).await;
    for share in [person, everyone] {
        assert_eq!(home.offered(bob, share).await, None);
    }
    assert_eq!(home.offered(third, everyone).await, Some(owner));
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
    assert_eq!(home.offered(bob, share).await, None);
    for _ in 0..2 {
        testing::seat(&home.sanctum, thread, bob).await;
        assert!(home.offered(bob, share).await.is_some());
        assert_eq!(home.offered(three.third, share).await, None);
        testing::unseat(&home.sanctum, thread, bob).await;
        assert_eq!(home.offered(bob, share).await, None);
    }
    // It is for those its owner sits with, and who sits there without them is
    // nobody they shared it with.
    testing::seat(&home.sanctum, thread, bob).await;
    testing::unseat(&home.sanctum, thread, three.owner).await;
    assert_eq!(home.offered(bob, share).await, None);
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
    let there = home.lends_key(owner, KEY, with(thread)).await;
    let [elsewhere, to_bob] = [with(beside), json!({ "person": b })];
    let elsewhere = home.lends_key(owner, KEY, elsewhere).await;
    let to_bob = home.lends_key(owner, KEY, to_bob).await;
    let bobs = home.lends(b, with(thread)).await;
    assert!(home.offered(b, there).await.is_some());

    answer(home.removes(&bob, thread, owner).await);
    answer(home.adds(&bob, thread, eve).await);
    for person in [b, eve] {
        assert_eq!(home.offered(person, there).await, None);
    }
    for goes_on in [elsewhere, to_bob] {
        assert!(home.offered(b, goes_on).await.is_some());
    }
    assert!(home.offered(eve, bobs).await.is_some());

    // Its owner is told that it ended, and being seated again brings nothing
    // back.
    answer(home.adds(&bob, thread, owner).await);
    assert_eq!(home.offered(eve, there).await, None);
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
    let mine = home.lends(owner, json!({ "thread": pair })).await;
    let bobs = home.lends(b, json!({ "thread": pair })).await;
    assert!(home.offered(b, mine).await.is_some());
    assert!(home.offered(owner, bobs).await.is_some());
    testing::unseated(&home.sanctum, b).await;
    assert_eq!(home.pairs_up(&bob, owner).await, pair);
    assert_eq!(home.offered(b, mine).await, None);
    assert_eq!(home.offered(owner, bobs).await, None);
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
    home.lends_key(owner, KEY, json!({ "thread": thread }))
        .await;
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

    home.lends_key(owner, KEY, json!({ "person": b })).await;
    let card = asked_card(home.checks(to_send(b, 3)).await);
    answer(home.says(&bob, card, "allow_always").await);
    assert_eq!(home.stands(&bob).await.len(), 2);
    let sent = home.checks(to_send(b, 4)).await;
    assert!(matches!(sent, Checked::Allowed(_)));
}

/// Nobody is told of one that was revoked, one of another audience, one of a
/// credential that waits for its person and one whose owner stands no more.
#[tokio::test]
async fn a_share_nobody_can_use_is_offered_to_nobody() {
    let (home, me, bob) = owned().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let suspended = VaultEntry {
        live: false,
        ..lendable("OpenAI", KEY, 1)
    };
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, suspended).await;
    let with_bob = || json!({ "person": bob });
    let revoked = home.lends(owner, with_bob()).await;
    let of_another = home.lends(owner, json!({ "person": third })).await;
    let waits = home.lends_key(owner, KEY, with_bob()).await;
    let stands = home.lends(owner, with_bob()).await;
    answer(home.unshare(&me, revoked).await);
    for share in [revoked, of_another, waits] {
        assert_eq!(home.offered(bob, share).await, None);
    }
    assert!(home.offered(bob, stands).await.is_some());
    testing::deny(&home.sanctum, owner).await;
    assert_eq!(home.offered(bob, stands).await, None);
    assert_eq!(home.offered(third, of_another).await, None);
}

#[tokio::test]
async fn a_share_ends_with_its_owners_athanor() {
    let three = Three::new().await;
    let share = three.with(EVERYONE()).await;
    assert!(three.home.offered(three.bob, share).await.is_some());
    testing::archive(&three.home.sanctum, three.owner).await;
    assert_eq!(three.home.offered(three.bob, share).await, None);
}

/// What someone shares waits from the moment that their account cannot be
/// believed any more, whether or not the home has asked for it since, and goes
/// on once it is read again.
#[tokio::test]
async fn a_share_waits_while_its_owners_account_cannot_be_read() {
    let (home, me, bob) = owned().await;
    let share = home.lends(person_of(&me), EVERYONE()).await;
    home.directory.reachable(false);
    home.clock.advance_ms(DAY_MS - 1);
    testing::follow_all(&home.sanctum).await;
    assert!(home.offered(bob, share).await.is_some());
    home.clock.advance_ms(1);
    assert_eq!(home.offered(bob, share).await, None);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.offered(bob, share).await, None);
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert!(home.offered(bob, share).await.is_some());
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
    home.directory.reachable(false);
    home.clock.advance_ms(DAY_MS);
    testing::follow_all(&home.sanctum).await;
    let share = home.lends(person_of(&me), EVERYONE()).await;
    assert_eq!(home.offered(bob, share).await, None);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.offered(bob, share).await, None);
    let listed = home.share_list(&me, json!({})).await;
    assert_eq!(listed["shares"]["yours"][0]["state"], "live");
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert!(home.offered(bob, share).await.is_some());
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
    let share = home.lends(owner, json!({ "person": bob })).await;
    let args = json!({ "share": share, "audience": { "person": third } });
    let card = asked(home.audience_call(&me, raw(args.clone())).await);
    assert!(home.offered(bob, share).await.is_some());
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
    assert_eq!(home.offered(bob, share).await, None);
    assert!(home.offered(third, share).await.is_some());

    let ended = json!({ "revoked": { "share": share } });
    for _ in 0..2 {
        assert_eq!(answer(home.unshare(&me, share).await), ended);
    }
    assert_eq!(home.offered(third, share).await, None);
}

/// Ending a share takes authority away, which a home without room still does.
#[tokio::test]
async fn a_depleted_home_still_ends_a_share() {
    let (home, me, bob) = owned().await;
    let share = home.lends(person_of(&me), EVERYONE()).await;
    home.depletes();
    answer(home.unshare(&me, share).await);
    assert_eq!(home.offered(bob, share).await, None);
}

/// That a use was refused because its share is used up for the day.
fn used_up(used: Result<(), Refusal>) {
    let why = used.unwrap_err();
    assert_eq!(why.class, Class::RateLimited);
    assert_eq!(why.reason.as_str(), "share_used_up");
}

#[tokio::test]
async fn a_share_is_capped_by_the_caps_it_has() {
    // None is no cap.
    let (home, me, bob) = owned().await;
    let free = home.lends(person_of(&me), EVERYONE()).await;
    for _ in 0..20 {
        assert_eq!(home.uses(bob).await, Ok(()));
    }
    let used = json!([{ "person": bob, "count": 20 }]);
    assert_eq!(home.used(&me, free).await, used);
    // Nothing is used under one of zero.
    for caps in [json!({ "each_person": 0 }), json!({ "everyone": 0 })] {
        let (home, me, bob) = owned().await;
        let share = home.lends_capped(person_of(&me), EVERYONE(), caps).await;
        used_up(home.uses(bob).await);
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
    let share = home.lends_capped(owner, EVERYONE(), caps).await;
    for _ in 0..2 {
        assert_eq!(home.uses(bob).await, Ok(()));
    }
    for _ in 0..2 {
        used_up(home.uses(bob).await);
    }
    assert_eq!(home.uses(third).await, Ok(()));
    let used = json!([{ "person": bob, "count": 2 }, { "person": third, "count": 1 }]);
    assert_eq!(home.used(&me, share).await, used);

    let left = DAY_MS - home.sanctum.store().now().0 % DAY_MS;
    home.clock.advance_ms(left);
    assert_eq!(home.used(&me, share).await, json!([]));
    assert_eq!(home.uses(bob).await, Ok(()));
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
    home.lends_capped(owner, EVERYONE(), caps).await;
    for person in [bob, third, bob] {
        assert_eq!(home.uses(person).await, Ok(()));
    }
    used_up(home.uses(third).await);
    let listed = home.share_list(&me, json!({})).await;
    assert_eq!(listed["shares"]["yours"][0]["used_today"], 3);
    let left = DAY_MS - home.sanctum.store().now().0 % DAY_MS;
    home.clock.advance_ms(left - 1);
    used_up(home.uses(third).await);
    home.clock.advance_ms(1);
    assert_eq!(home.uses(third).await, Ok(()));
}

/// A use whose transaction comes to nothing is not counted.
#[tokio::test]
async fn a_use_is_counted_by_the_commit_it_is_of() {
    let three = Three::new().await;
    let (home, bob) = (&three.home, three.bob);
    let caps = json!({ "everyone": 1 });
    home.lends_capped(three.owner, EVERYONE(), caps).await;
    let card = asked_card(home.checks(to_send(bob, asks())).await);
    answer(home.lets(bob, card).await);
    let (cards, line) = (home.sanctum.cards(), to_send(bob, asks()));
    let failed = home.sanctum.store().write(Lane::Normal, move |tx| {
        assert!(matches!(cards.check(tx, line)?, Checked::Allowed(_)));
        Err::<(), _>(Refusal::from(arca::StoreError::Internal))
    });
    assert!(failed.await.is_err());
    assert_eq!(home.uses(bob).await, Ok(()));
    used_up(home.uses(bob).await);
}
