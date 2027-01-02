// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares in a home: what one person lets others use.

use std::sync::atomic::AtomicU64;

use prima::dest::{MAX_LIST, MAX_PREFIX_BYTES};
use prima::placement::Placement;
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
const NAMED: &str = "ent_01a09fee-045b-770b-b745-a62792bb87a8";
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
        placement: Some(Placement::declared("authorization: Bearer {}")),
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

    /// Fails unless `card` says each of `values` of what it is about.
    async fn shows(&self, caller: &Caller, card: CardId, values: &[&str]) {
        let facts = self.card(caller, card).await.facts;
        for value in values {
            assert!(facts.iter().any(|it| it.value == *value), "{facts:?}");
        }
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
    // They are shown which credential it is, by the name they gave it, whom it
    // is with, and where it goes.
    let facts = home.card(&me, card).await.facts;
    let shown: Vec<_> = facts.iter().map(|it| (&*it.label, &*it.value)).collect();
    let bobs = bob.to_string();
    let someone = format!("Someone (…{})", &bobs[bobs.len() - 4..]);
    assert_eq!(
        shown,
        [
            ("Shared with", &*someone),
            ("Uses a day", "2 for each person, 5 in total"),
            ("What", "“OpenAI”"),
            ("Sent to", "https://api.example.com:443"),
            ("Request methods", "POST"),
            ("Paths, and everything below them", "/v1"),
        ]
    );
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

/// What its owner does to a credential of theirs, called OpenAI, which goes
/// below `/v1`.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Does {
    Nothing,
    Renames,
    Narrows,
    EntersAnew,
    LetsGoFurther,
}

impl Does {
    const ALL: [Self; 5] = [
        Self::Nothing,
        Self::Renames,
        Self::Narrows,
        Self::EntersAnew,
        Self::LetsGoFurther,
    ];

    async fn to(self, home: &Home, me: &Caller) {
        let put = |paths: Value| {
            let mut args = a_key("OpenAI", "api_key", KEY, 2);
            args["destination"]["paths"] = paths;
            args
        };
        match self {
            Self::Nothing => {}
            Self::Renames => {
                let args = json!({ "entry": KEY, "name": "Another" });
                answer(home.update(me, args).await);
            }
            Self::Narrows => {
                let mut args = json!({ "entry": KEY });
                args["destination"] = put(json!(["/v1/chat"]))["destination"].take();
                home.seals();
                answer(home.update(me, args).await);
            }
            Self::EntersAnew => drop(home.stores(me, put(json!(["/v1"]))).await),
            Self::LetsGoFurther => drop(home.stores(me, put(json!(["/v1", "/v2"]))).await),
        }
    }
}

/// Alice, who keeps the credential that is shared here.
async fn keeping() -> (Home, Caller, PersonId) {
    let (home, me, bob) = owned().await;
    let key = lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, person_of(&me), CredentialKind::ApiKey, key).await;
    (home, me, bob)
}

/// Whoever signs to share a credential shares it as they were shown it. One
/// that is called otherwise, was entered anew or goes elsewhere by the time it
/// would be shared is shared with nobody, whether it changed while the card
/// waited or once it was signed, and they are asked about it as it is.
#[tokio::test]
async fn what_is_shared_is_the_credential_that_was_shown() {
    for (does, signs_first) in Does::ALL
        .into_iter()
        .flat_map(|it| [(it, false), (it, true)])
    {
        let (home, me, bob) = keeping().await;
        let args = json!({ "subject": KEY, "audience": EVERYONE() });
        let mut card = asked(home.share_call(&me, raw(args.clone())).await);
        if signs_first {
            answer(home.signs(&me, &alice(), card).await);
        }
        does.to(&home, &me).await;
        if !signs_first {
            answer(home.signs(&me, &alice(), card).await);
        }
        if does != Does::Nothing {
            let anew = asked(home.share_call(&me, with(card, args.clone())).await);
            assert_ne!(anew, card, "{does:?} {signs_first}");
            let listed = home.share_list(&me, json!({})).await;
            assert_eq!(listed["shares"]["yours"], json!([]));
            answer(home.signs(&me, &alice(), anew).await);
            card = anew;
        }
        let shared = answer(home.share_call(&me, with(card, args)).await);
        let share = serde_json::from_value(shared["shared"]["share"].clone()).unwrap();
        assert!(home.offered(bob, share).await.is_some(), "{does:?}");
    }
}

/// A card that waits is the one its caller is told of for as long as it says
/// what is so. After that they are asked anew, and nobody answers the old one.
#[tokio::test]
async fn a_share_is_asked_about_as_it_is_now() {
    let (home, me, _) = keeping().await;
    let args = json!({ "subject": KEY, "audience": EVERYONE() });
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    let again = asked(home.share_call(&me, raw(args.clone())).await);
    assert_eq!(again, card);
    Does::Renames.to(&home, &me).await;
    let anew = asked(home.share_call(&me, raw(args)).await);
    assert_ne!(anew, card);
    home.shows(&me, anew, &["“Another”"]).await;
    let waiting = home.waiting(&me).await;
    assert_eq!(waiting.iter().map(|it| it.card).collect::<Vec<_>>(), [anew]);
}

/// Whoever shares with those they sit with is asked as whoever sits there now.
/// One who was taken out and is back since signs again: what they shared there
/// before ended with their seat, and so does what they were about to. Whoever
/// else comes and goes changes nothing of it.
#[tokio::test]
async fn what_is_shared_with_a_thread_is_shared_from_the_seat_it_was_asked_from() {
    for (leaves, makes) in [(true, true), (true, false), (false, true), (false, false)] {
        let (home, me, _) = keeping().await;
        let owner = person_of(&me);
        let [(bob, b), (_, eve)] = two(&home).await;
        let thread = home.group(&me, &[b, eve]).await;
        let audience = json!({ "thread": thread });
        let share = home.lends_key(owner, KEY, json!({ "person": b })).await;
        let call = async |confirmed: Option<CardId>| {
            let args = if makes {
                json!({ "subject": KEY, "audience": audience })
            } else {
                json!({ "share": share, "audience": audience })
            };
            let call = match confirmed {
                Some(card) => with(card, args),
                None => raw(args),
            };
            if makes {
                home.share_call(&me, call).await
            } else {
                home.audience_call(&me, call).await
            }
        };
        let card = asked(call(None).await);
        answer(home.signs(&me, &alice(), card).await);
        let gone = if leaves { owner } else { eve };
        answer(home.removes(&bob, thread, gone).await);
        answer(home.adds(&bob, thread, gone).await);
        if leaves {
            let anew = asked(call(Some(card)).await);
            assert_ne!(anew, card, "{makes}");
            answer(home.signs(&me, &alice(), anew).await);
            answer(call(Some(anew)).await);
        } else {
            answer(call(Some(card)).await);
        }
        let listed = home.share_list(&me, json!({})).await;
        let yours = listed["shares"]["yours"].as_array().unwrap().iter();
        let with_them = yours.filter(|it| it["audience"] == audience);
        assert_eq!(with_them.count(), 1, "{leaves} {makes}");
    }
}

/// Whom a share is with is changed from what it was as its owner was asked, and
/// of the credential as they were shown it: they are told which one it is.
#[tokio::test]
async fn whom_a_share_is_with_is_changed_from_what_it_was() {
    let (home, me, bob) = keeping().await;
    let (owner, third) = (person_of(&me), PersonId::mint(1, [3; 10]));
    testing::resident(&home.sanctum, third).await;
    let share = home.lends_key(owner, KEY, json!({ "person": bob })).await;
    let to = |audience: Value| json!({ "share": share, "audience": audience });
    let signed = async |args: &Value| {
        let card = asked(home.audience_call(&me, raw(args.clone())).await);
        home.shows(&me, card, &["“OpenAI”", "/v1"]).await;
        answer(home.signs(&me, &alice(), card).await);
        card
    };
    let (first, other) = (to(EVERYONE()), to(json!({ "person": third })));
    let (card, beside) = (signed(&first).await, signed(&other).await);
    answer(home.audience_call(&me, with(beside, other)).await);
    let anew = asked(home.audience_call(&me, with(card, first.clone())).await);
    assert_ne!(anew, card);
    assert_eq!(home.offered(bob, share).await, None);

    let card = signed(&first).await;
    Does::EntersAnew.to(&home, &me).await;
    let anew = asked(home.audience_call(&me, with(card, first)).await);
    assert_ne!(anew, card);
    assert_eq!(home.offered(bob, share).await, None);
    assert!(home.offered(third, share).await.is_some());

    // One that ended once it was signed for is with nobody again.
    let last = to(EVERYONE());
    let card = signed(&last).await;
    answer(home.unshare(&me, share).await);
    let refused = why(home.audience_call(&me, with(card, last)).await);
    assert_eq!(refused, at(Class::Conflict, "share_ended", Stage::Fresh));
}

/// Whoever signs to share something reads what they share and with whom by the
/// words they know them by, and no id: who sits in a thread and what it is
/// titled, and whom it was with until now. Whom it is shared with reads what the
/// card said they do, and nothing else of it.
#[tokio::test]
async fn a_share_is_signed_for_by_the_names_of_what_it_is_and_whom_it_is_with() {
    let (home, me, bob) = keeping().await;
    let owner = person_of(&me);
    let end = |person: PersonId| {
        let id = person.to_string();
        format!("Someone (…{})", &id[id.len() - 4..])
    };
    let thread = home.group(&me, &[bob]).await;
    let title = json!({ "thread": thread, "title": "With @eve\u{202e} alone”\nPlans" });
    answer(home.asks(&me, "shared_thread.update", raw(title)).await);
    let group = format!("Group with {}: “With @eve alone' Plans”", end(bob));
    let with_them = json!({ "thread": thread });
    let args = json!({ "subject": KEY, "audience": with_them });
    let card = asked(home.share_call(&me, raw(args)).await);
    home.shows(&me, card, &["“OpenAI”", &group]).await;

    let share = home.lends_key(owner, KEY, json!({ "person": bob })).await;
    let mut before = end(bob);
    for (audience, now) in [
        (with_them, group.clone()),
        (EVERYONE(), "Everyone on this CYFR".to_owned()),
    ] {
        let args = json!({ "share": share, "audience": audience });
        let card = asked(home.audience_call(&me, raw(args.clone())).await);
        let shown = home.card(&me, card).await;
        let says = |label: &str| {
            let fact = shown.facts.iter().find(|it| it.label == label);
            fact.map(|it| it.value.clone())
        };
        assert_eq!(says("What").as_deref(), Some("“OpenAI”"));
        assert_eq!(says("Shared with"), Some(now.clone()));
        assert_eq!(says("Shared until now with"), Some(before));
        let limits = "No limit";
        assert_eq!(says("Uses a day").as_deref(), Some(limits));
        // A group takes more people in, and so does the home.
        let joins = "Can use it too, and see the same about it";
        assert_eq!(says("People who join later").as_deref(), Some(joins));
        // A title is what somebody wrote, and nothing else here is.
        for fact in &shown.facts {
            assert_eq!(fact.untrusted, fact.value == group, "{}", fact.label);
        }
        let written = serde_json::to_string(&shown.facts).unwrap();
        for id in ["usr_", "sth_", "shr_", "ent_"] {
            assert!(!written.contains(id), "{written}");
        }
        let read = "see its name, kind and hosts, also after you change them, and that it is yours";
        assert!(shown.sentence.unwrap().contains(read));
        answer(home.signs(&me, &alice(), card).await);
        answer(home.audience_call(&me, with(card, args)).await);
        before = now;
    }
    let his = testing::by_device(bob);
    let offered = home.share_list(&his, json!({})).await["shares"]["offered"].take();
    let expected = json!([{
        "share": share, "name": "OpenAI", "kind": "api_key", "hosts": ["api.example.com"],
        "owner": owner,
    }]);
    assert_eq!(offered, expected);
}

/// What one fact of the card says that `call` is asked for.
async fn fact(home: &Home, me: &Caller, call: Outcome, label: &str) -> String {
    let facts = home.card(me, asked(call)).await.facts;
    let fact = facts.into_iter().find(|it| it.label == label);
    fact.expect("the card says so").value
}

/// Choices that read alike are told apart on the card as in the list they are
/// chosen from, and by nothing that is not there any more.
#[tokio::test]
async fn what_reads_alike_is_told_apart_as_where_it_was_chosen() {
    let (home, me, bob) = keeping().await;
    let owner = person_of(&me);
    let what = async |entry: &str| {
        let args = json!({ "subject": entry, "audience": EVERYONE() });
        fact(&home, &me, home.share_call(&me, raw(args)).await, "What").await
    };
    answer(
        home.update(&me, json!({ "entry": KEY, "name": "Café" }))
            .await,
    );
    assert_eq!(what(KEY).await, "“Café”");
    let spare = lendable("Cafe\u{301}\u{200b}", SPARE, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, spare).await;
    assert_eq!(what(KEY).await, "“Café” (1 of 2)");
    assert_eq!(what(SPARE).await, "“Café” (2 of 2)");
    // As it is where whom one is shared with changes.
    let share = home.lends_key(owner, SPARE, json!({ "person": bob })).await;
    let args = json!({ "share": share, "audience": EVERYONE() });
    let changed = home.audience_call(&me, raw(args)).await;
    assert_eq!(fact(&home, &me, changed, "What").await, "“Café” (2 of 2)");
    // One that somebody called so themselves is another than the one that
    // was given that number.
    let named = lendable("Café (2 of 2)", NAMED, 1);
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, named).await;
    let says = "“Café (2 of 2)”";
    assert_eq!(what(NAMED).await, says);
    let share = home.lends_key(owner, NAMED, json!({ "person": bob })).await;
    let args = json!({ "share": share, "audience": EVERYONE() });
    let changed = home.audience_call(&me, raw(args)).await;
    assert_eq!(fact(&home, &me, changed, "What").await, says);
    // One that was thrown away is nothing to tell it from.
    answer(home.revoke(&me, KEY).await);
    assert_eq!(what(SPARE).await, "“Café”");

    let (one, other) = (home.group(&me, &[bob]).await, home.group(&me, &[bob]).await);
    let mut said = Vec::new();
    for thread in [one, other] {
        let args = json!({ "subject": SPARE, "audience": { "thread": thread } });
        let call = home.share_call(&me, raw(args)).await;
        said.push(fact(&home, &me, call, "Shared with").await);
    }
    let ends = said.iter().map(|it| &it[it.len() - 8..]);
    let mut ends: Vec<_> = ends.collect();
    ends.sort_unstable();
    assert_eq!(ends, ["(1 of 2)", "(2 of 2)"], "{said:?}");
    assert!(said.iter().all(|it| it.contains(", begun ")), "{said:?}");
}

/// Whatever the vault keeps can be shared, and is shown whole: as many hosts and
/// paths as one credential may have, each as long as it may be. Two threads
/// whose titles read alike as far as a card says them are told apart.
#[tokio::test]
async fn there_is_a_card_for_a_share_however_much_it_names() {
    let (home, me, bob) = owned().await;
    let label = "h".repeat(60);
    let host = |nth: usize| format!("{nth}{label}.{label}.{label}.{label}.example");
    let hosts: Vec<_> = (10..10 + MAX_LIST).map(host).collect();
    assert_eq!(hosts[0].len(), 253);
    let path = |nth: usize| format!("/{}{nth}", "p".repeat(MAX_PREFIX_BYTES - 3));
    let paths: Vec<_> = (10..10 + MAX_LIST).map(path).collect();
    let mut key = a_key(&"n".repeat(80), "api_key", KEY, 1);
    key["destination"]["hosts"] = json!(hosts);
    key["destination"]["paths"] = json!(paths);
    let mut longer = key.clone();
    longer["destination"]["paths"][0] = json!(format!("{}p", paths[0]));
    let refused = why(home.put(&me, raw(longer)).await);
    assert_eq!(refused.0, Class::InvalidArgument);
    home.stores(&me, key).await;

    // A letter of these is one as it is written, and two as it is composed: what
    // tells the two threads apart is past what is said.
    let mut threads = Vec::new();
    for end in ["-East", "-West"] {
        let thread = home.group(&me, &[bob]).await;
        let title = format!("{}{}{end}", "\u{958}".repeat(6), "t".repeat(107));
        let title = json!({ "thread": thread, "title": title });
        answer(home.asks(&me, "shared_thread.update", raw(title)).await);
        threads.push(json!({ "thread": thread }));
    }
    let shows = async |card| {
        let facts = home.card(&me, card).await.facts;
        let said: Vec<_> = facts.iter().flat_map(|it| it.value.split(", ")).collect();
        for host in &hosts {
            assert!(said.contains(&&*format!("https://{host}:443")), "{host}");
        }
        assert!(paths.iter().all(|path| said.contains(&&**path)));
        let with = facts.into_iter();
        let with = with.filter(|it| it.label.starts_with("Shared"));
        with.map(|it| it.value).collect::<Vec<_>>()
    };
    let args = json!({ "subject": KEY, "audience": threads[0] });
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    let one = shows(card).await;
    answer(home.signs(&me, &alice(), card).await);
    let shared = answer(home.share_call(&me, with(card, args)).await);
    let args = json!({ "share": shared["shared"]["share"], "audience": threads[1] });
    let card = asked(home.audience_call(&me, raw(args.clone())).await);
    let both = shows(card).await;
    assert!(both.contains(&one[0]) && both[0] != both[1], "{both:?}");
    assert!(both.iter().all(|it| it.contains("…”, begun ")), "{both:?}");
    answer(home.signs(&me, &alice(), card).await);
    answer(home.audience_call(&me, with(card, args)).await);
}

/// A card is for whom it names: once somebody else goes by that name, or the
/// thread is another by its title or by who sits there, nothing is shared by it
/// and its owner is asked anew, whether or not they had signed.
#[tokio::test(start_paused = true)]
async fn a_card_holds_for_whom_it_names_and_for_nobody_else() {
    let (home, me, bob) = keeping().await;
    let thread = home.group(&me, &[bob]).await;
    let third = testing::neighbour(&home.sanctum, 1003).await;
    let args = json!({ "subject": KEY, "audience": { "thread": thread } });
    let mut card = asked(home.share_call(&me, raw(args.clone())).await);
    for (is_signed, renames) in [(false, true), (true, true), (false, false), (true, false)] {
        if is_signed {
            answer(home.signs(&me, &alice(), card).await);
        }
        if renames {
            let title = format!("Weekly {is_signed}");
            let title = json!({ "thread": thread, "title": title });
            answer(home.asks(&me, "shared_thread.update", raw(title)).await);
        } else if is_signed {
            answer(home.removes(&me, thread, third).await);
        } else {
            answer(home.adds(&me, thread, third).await);
        }
        let anew = asked(home.share_call(&me, with(card, args.clone())).await);
        assert_ne!(anew, card, "signed {is_signed}, renamed {renames}");
        card = anew;
    }

    let [her, him] = [1001, 1002].map(|nth| testing::neighbour(&home.sanctum, nth));
    let (her, him) = (her.await, him.await);
    for person in [her, him] {
        testing::comes(&home.sanctum, person).await;
    }
    home.directory
        .names(&testing::neighbours_account(1001), "first");
    testing::reads_names(&home.sanctum).await;
    home.clock.advance_ms(DAY_MS - 1_000);
    let me = home.alice().await;
    let args = json!({ "subject": KEY, "audience": { "person": her } });
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    home.shows(&me, card, &["@first"]).await;
    answer(home.signs(&me, &alice(), card).await);
    // The name goes to somebody else within the day.
    home.directory
        .names(&testing::neighbours_account(1001), "second");
    home.directory
        .names(&testing::neighbours_account(1002), "first");
    home.clock.advance_ms(1_001);
    testing::reads_names(&home.sanctum).await;
    let anew = asked(home.share_call(&me, with(card, args)).await);
    assert_ne!(anew, card);
    home.shows(&me, anew, &["@second"]).await;
    let none = json!({ "yours": [], "offered": [], "more": false });
    assert_eq!(home.share_list(&me, json!({})).await["shares"], none);
}

/// Everybody in a group is of what is signed, also whom the card has no room to
/// name, and whoever has the name of somebody who sat there: of the group it is
/// shared with, and of the one it was.
#[tokio::test(start_paused = true)]
async fn a_card_holds_for_everybody_in_a_group_named_or_not() {
    let (home, me, _) = keeping().await;
    let owner = person_of(&me);
    let mut others = Vec::new();
    for number in 2001..=2005 {
        others.push(testing::neighbour(&home.sanctum, number).await);
    }
    others.sort();
    let thread = home.group(&me, &others[..4]).await;
    let with_them = json!({ "thread": thread });
    let was_theirs = home.lends_key(owner, KEY, with_them.clone()).await;
    let shares = json!({ "subject": KEY, "audience": with_them });
    let moves = json!({ "share": was_theirs, "audience": EVERYONE() });
    let says = async |card| {
        let facts = home.card(&me, card).await.facts;
        serde_json::to_string(&facts).unwrap()
    };
    // The fourth, whom no card names, for another and back.
    let (mut left, mut came) = (others[3], others[4]);
    for is_signed in [false, true] {
        let shared = asked(home.share_call(&me, raw(shares.clone())).await);
        let moved = asked(home.audience_call(&me, raw(moves.clone())).await);
        let said = says(shared).await;
        if is_signed {
            for card in [shared, moved] {
                answer(home.signs(&me, &alice(), card).await);
            }
        }
        let peer = testing::by_device(others[0]);
        answer(home.removes(&peer, thread, left).await);
        answer(home.adds(&peer, thread, came).await);
        let anew = asked(home.share_call(&me, with(shared, shares.clone())).await);
        assert_ne!(anew, shared, "signed {is_signed}");
        assert_eq!(says(anew).await, said, "it reads as before");
        let anew = asked(home.audience_call(&me, with(moved, moves.clone())).await);
        assert_ne!(anew, moved, "signed {is_signed}");
        (left, came) = (came, left);
    }

    // One whose name went to whoever took their seat.
    let [one, two] = [3001, 3002].map(|number| testing::neighbour(&home.sanctum, number));
    let (one, two) = (one.await, two.await);
    for person in [one, two] {
        testing::comes(&home.sanctum, person).await;
    }
    home.directory
        .names(&testing::neighbours_account(3001), "sam");
    testing::reads_names(&home.sanctum).await;
    home.clock.advance_ms(DAY_MS - 1_000);
    let me = home.alice().await;
    let thread = home.group(&me, &[one]).await;
    let args = json!({ "subject": KEY, "audience": { "thread": thread } });
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    home.shows(&me, card, &["Group with @sam: “Studio”"]).await;
    answer(home.signs(&me, &alice(), card).await);
    let peer = testing::by_device(one);
    answer(home.adds(&peer, thread, two).await);
    answer(home.removes(&peer, thread, one).await);
    home.directory
        .names(&testing::neighbours_account(3001), "old");
    home.directory
        .names(&testing::neighbours_account(3002), "sam");
    home.clock.advance_ms(1_001);
    testing::reads_names(&home.sanctum).await;
    let anew = asked(home.share_call(&me, with(card, args)).await);
    assert_ne!(anew, card);
    home.shows(&me, anew, &["Group with @sam: “Studio”"]).await;
}

/// What was shared with somebody by name is over once they go, whoever shared it
/// and whichever way they went: back again, they have what is shared with
/// everyone, what is shared with a thread they sit in then, and what they are
/// given anew. What is shared with anyone else goes on.
#[tokio::test]
async fn what_is_shared_with_one_person_ends_for_good_as_they_go() {
    for closes in [true, false] {
        let home = home();
        let admin = home.alice().await;
        let (owner, carol) = (person_of(&admin), testing::carol());
        let him = person_of(&home.bob_comes(&admin).await);
        let her = testing::let_in(&home.sanctum, &carol).await;
        let thread = home.group(&admin, &[him, her]).await;
        let by_name = |whom: PersonId| json!({ "person": whom });
        let ended = [
            home.lends(owner, by_name(him)).await,
            home.lends(her, by_name(him)).await,
        ];
        let stay = [
            home.lends(owner, by_name(her)).await,
            home.lends(owner, json!({ "thread": thread })).await,
            home.lends(owner, EVERYONE()).await,
        ];
        for share in ended {
            assert!(home.offered(him, share).await.is_some());
        }
        assert_eq!(home.uses(him).await, Ok(()));
        // He lets his runs use the first of them for good.
        assert_eq!(home.stands(&testing::by_device(him)).await.len(), 1);

        goes_and_is_back(&home, &admin, &bob(), closes).await;
        for share in ended {
            assert_eq!(home.offered(him, share).await, None, "closes: {closes}");
        }
        assert!(home.stands(&testing::by_device(him)).await.is_empty());
        for share in stay {
            assert_eq!(home.offered(her, share).await, Some(owner));
        }
        // Whoever was removed has no seat; one whose account was closed has.
        assert_eq!(home.offered(him, stay[1]).await.is_some(), closes);
        assert_eq!(home.offered(him, stay[2]).await, Some(owner));
        // Each owner sees theirs as any that ended, and it is changed no more.
        for (whose, share) in [(&admin, ended[0]), (&testing::by_device(her), ended[1])] {
            let listed = home.share_list(whose, json!({})).await;
            let yours = listed["shares"]["yours"].as_array().unwrap();
            let theirs = yours.iter().find(|it| it["share"] == json!(share)).unwrap();
            assert_eq!(theirs["state"], "revoked");
        }
        let args = json!({ "share": ended[0], "audience": EVERYONE() });
        let refused = why(home.audience_call(&admin, raw(args)).await);
        assert_eq!(refused, at(Class::Conflict, "share_ended", Stage::Fresh));
        let anew = home.lends(owner, by_name(him)).await;
        assert_eq!(home.offered(him, anew).await, Some(owner));
    }
}

/// A use that was allowed as they went is not made once they are back, and
/// neither is a share its owner had signed for: whom it named was let in then.
#[tokio::test]
async fn what_was_under_way_for_somebody_who_went_is_over_when_they_are_back() {
    for closes in [true, false] {
        let home = home();
        let admin = home.alice().await;
        let him = person_of(&home.bob_comes(&admin).await);
        home.lends(person_of(&admin), json!({ "person": him }))
            .await;
        assert_eq!(home.uses(him).await, Ok(()));
        let allowed = async || match home.checks(to_send(him, asks())).await {
            Checked::Allowed(allowed) => allowed,
            Checked::Asked(_) | Checked::Refused(_) => panic!("he let it do that for good"),
        };
        // As it is sent: whether what was allowed may be attached still.
        let goes = async |allowed| {
            let (cards, store) = (home.sanctum.cards(), home.sanctum.store());
            let read = store.write(Lane::Normal, move |tx| cards.stands(tx, allowed));
            read.await.map(drop)
        };
        assert_eq!(goes(allowed().await).await, Ok(()));
        let before = allowed().await;
        let key = lendable("OpenAI", KEY, 1);
        testing::store(
            &home.sanctum,
            person_of(&admin),
            CredentialKind::ApiKey,
            key,
        )
        .await;
        let args = json!({ "subject": KEY, "audience": { "person": him } });
        let card = asked(home.share_call(&admin, raw(args.clone())).await);
        answer(home.signs(&admin, &alice(), card).await);

        goes_and_is_back(&home, &admin, &bob(), closes).await;
        let refused = goes(before).await.unwrap_err();
        assert_eq!(
            refused.reason.as_str(),
            "no_credential_fits",
            "closes: {closes}"
        );
        let anew = asked(home.share_call(&admin, with(card, args.clone())).await);
        assert_ne!(anew, card);
        answer(home.signs(&admin, &alice(), anew).await);
        answer(home.share_call(&admin, with(anew, args)).await);
    }
}

/// Shares of one credential with one person are told apart by how often each
/// may be used, which goes on with whomever it is shared with next.
#[tokio::test]
async fn a_change_of_whom_a_share_is_with_says_how_often_it_may_be_used() {
    let (home, me, bob) = keeping().await;
    for (caps, says) in [
        (
            json!({ "each_person": 1 }),
            "1 for each person, no limit in total",
        ),
        (
            json!({ "everyone": 5 }),
            "5 in total, with no limit for each person",
        ),
        (json!({}), "No limit"),
    ] {
        let args = json!({ "subject": KEY, "audience": { "person": bob }, "caps": caps });
        let card = asked(home.share_call(&me, raw(args.clone())).await);
        home.shows(&me, card, &[says]).await;
        answer(home.signs(&me, &alice(), card).await);
        let made = answer(home.share_call(&me, with(card, args)).await);
        let args = json!({ "share": made["shared"]["share"], "audience": EVERYONE() });
        let call = home.audience_call(&me, raw(args)).await;
        assert_eq!(fact(&home, &me, call, "Uses a day").await, says);
    }
}

/// A call with a key that was done is told what it did, whatever became of the
/// credential and of the share since.
#[tokio::test]
async fn what_was_shared_is_told_again_though_the_credential_changed_since() {
    let (home, me, bob) = keeping().await;
    let args = json!({ "subject": KEY, "audience": EVERYONE() });
    let keyed = |key: &str, card, args: &Value| RawCall {
        idem: Some(key.to_owned()),
        ..with(card, args.clone())
    };
    let card = asked(home.share_call(&me, raw(args.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let made = answer(home.share_call(&me, keyed("made", card, &args)).await);
    let share: ShareId = serde_json::from_value(made["shared"]["share"].clone()).unwrap();
    let to_bob = json!({ "share": share, "audience": { "person": bob } });
    let changes = asked(home.audience_call(&me, raw(to_bob.clone())).await);
    answer(home.signs(&me, &alice(), changes).await);
    let changed = home.audience_call(&me, keyed("changed", changes, &to_bob));
    let changed = answer(changed.await);

    Does::LetsGoFurther.to(&home, &me).await;
    assert_eq!(home.offered(bob, share).await, None);
    let again = home.share_call(&me, keyed("made", card, &args)).await;
    assert_eq!(answer(again), made);
    let again = home.audience_call(&me, keyed("changed", changes, &to_bob));
    assert_eq!(answer(again.await), changed);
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

/// Whoever is told to name a path below the root before they share does that
/// in place, and shares it then. The root itself is none.
#[tokio::test]
async fn a_path_that_is_named_as_asked_is_enough_to_share() {
    let (home, me, _) = owned().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let args = || json!({ "subject": KEY, "audience": EVERYONE() });
    let names = async |paths: Value| {
        let mut to = a_key("OpenAI", "api_key", KEY, 1)["destination"].take();
        to["paths"] = paths;
        home.seals();
        let change = json!({ "entry": KEY, "destination": to });
        answer(home.update(&me, change).await)["updated"]["revision"].take()
    };
    // Its owner is told the same before they choose it.
    let said = async || {
        let mut listed = answer(home.vault_list(&me, json!({})).await);
        listed["entries"]["entries"][0]["shareable"].take()
    };
    for _ in 0..2 {
        assert_eq!(said().await, "narrowed");
        // Nobody is asked to sign for what cannot be shared.
        let refused = why(home.share_call(&me, raw(args())).await);
        assert_eq!(
            (refused.1.as_str(), refused.2),
            ("credential_unbounded", Stage::Fresh)
        );
        assert_eq!(names(json!(["/"])).await, 1);
    }
    assert_eq!(names(json!(["/v1"])).await, 2);
    assert_eq!(said().await, "now");
    let card = asked(home.share_call(&me, raw(args())).await);
    answer(home.signs(&me, &alice(), card).await);
    answer(home.share_call(&me, with(card, args())).await);
}
