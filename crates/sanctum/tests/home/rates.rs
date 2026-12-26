// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home has room for: how much each person stores, what it takes on
//! while its disk is nearly full, and how often anyone may ask.

use std::net::IpAddr;

use arca::testkit::read_by_hand;
use prima::{Reason, ShareId, SharedThreadId};
use sanctum::Client;
use sanctum::ops::{
    AthanorErase, AthanorGet, ChannelList, ChannelRevoke, ChannelUpdate, DecisionList, DoorAllow,
    DoorDemote, DoorDeny, DoorList, DoorPromote, InvitationCreate, InvitationHandlers,
    InvitationRevoke, KeyCreate, KeyHandlers, KeyList, KeyRevoke, PairingReadmit, PairingRemove,
    PairingSettle, PairingWaiting, SessionEnd, SessionList, SessionLock, SessionUnlock,
    SettingsGet, SettingsHandlers, SettingsUpdate, ShareAudience, ShareCreate, ShareList,
    ShareRevoke, SharedThreadAdd, SharedThreadCreate, SharedThreadHandlers, SharedThreadPair,
    SharedThreadPeople, SharedThreadRemove, SharedThreadUpdate, SystemAnswers, SystemBroaden,
    SystemForget, SystemReenable, VaultAuthorize, VaultIntake, VaultList, VaultRevoke, VaultUpdate,
};

use super::*;

/// The most of each kind in one minute.
const CHALLENGES: usize = 30;
const SIGN_INS: usize = 30;
const OF_AN_ACCOUNT: usize = 20;
const INVITATIONS: usize = 20;
const KEYS: usize = 20;
const CODES: usize = 20;
const CALLS: usize = 120;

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
}

fn from(last: u8) -> Client {
    Client::Address(IpAddr::from([192, 0, 2, last]))
}

/// How everyone is refused who asked too often, while `left` seconds of the
/// minute are left.
fn too_often(left: u64) -> Refusal {
    Refusal {
        class: Class::RateLimited,
        reason: Reason::new("rate_limited"),
        message: format!("That was too often. Try again in {left} seconds.").into(),
        stage: Stage::Room,
    }
}

fn not_so(class: Class, reason: &'static str, message: &'static str) -> Refusal {
    Refusal::new(class, Reason::new(reason), message)
}

fn refusal(answered: Outcome) -> Refusal {
    answered.map(drop).unwrap_err().refusal().clone()
}

impl Home {
    /// Goes to where a minute of the home's clock begins, and says how many
    /// seconds of it are left then.
    fn at_a_minute(&self) -> u64 {
        self.clock
            .advance_ms(MINUTE_MS - self.clock.now().0 % MINUTE_MS);
        60
    }

    /// What `account` hands over from `client` to sign in, asked for from
    /// there.
    async fn signed_from(&self, client: Client, account: &Account) -> SignInAnswer {
        let asked = self.sanctum.people().at(client).challenge(ORIGIN).await;
        self.signed_with(account, &asked.unwrap().request)
    }

    fn signed_with(&self, account: &Account, request: &str) -> SignInAnswer {
        handed(&account.passkey_signs(request))
    }

    /// Why `account` does not sign in from `client`, or none when it does.
    async fn sign_in_from(&self, client: Client, account: &Account) -> Option<Refusal> {
        let answer = self.signed_from(client, account).await;
        let people = self.sanctum.people().at(client);
        people.sign_in(answer).await.err()
    }

    /// Who, what and how often, as the rows of a home in a file have it.
    fn rates(&self) -> Vec<(String, String, u64)> {
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        let rows = read_by_hand(&folder.0, "SELECT * FROM sanctum_rates");
        let mut rates: Vec<_> = rows
            .into_iter()
            .map(|row| {
                let row: BTreeMap<_, _> = row.into_iter().collect();
                assert_eq!(row.len(), 4);
                let count = row["count"].parse().unwrap();
                (row["caller"].clone(), row["bucket"].clone(), count)
            })
            .collect();
        rates.sort();
        rates
    }
}

/// `signed`, as a browser hands it over.
fn handed(signed: &str) -> SignInAnswer {
    SignInAnswer {
        signed: signed.to_owned(),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    }
}

fn client_of(address: &str) -> String {
    format!("client {}", Digest::of(address.as_bytes()))
}

#[tokio::test]
async fn a_person_stores_as_much_as_the_home_lets_each() {
    let home = home();
    let me = home.alice().await;
    let own = home.checks_own(&me).await;
    let quota = testing::beneath(&home.sanctum).quota();
    let blobs = home.sanctum.store().blobs(quota);
    let caps = async |revision: u64, caps: Value| {
        let args = raw(json!({ "revision": revision, "caps": caps }));
        answer(call!(
            home,
            &me,
            SettingsUpdate,
            SettingsHandlers::update,
            args
        ));
    };
    let over = not_so(
        Class::Forbidden,
        "storage_quota_reached",
        "There is no room left in this person's storage.",
    );
    // A home that sets no ceiling has none.
    drop(blobs.charge(own, 1_000).await.unwrap());

    caps(0, json!({ "athanor_bytes": 100 })).await;
    let held = blobs.charge(own, 60).await.unwrap();
    let _stored = blobs
        .stage(prima::ScopeId::Athanor(own), &held, vec![7; 60])
        .await
        .unwrap();
    assert_eq!(blobs.charge(own, 41).await.unwrap_err(), over);
    drop(blobs.charge(own, 40).await.unwrap());
    // The ceiling is each person's own.
    let another = testing::neighbour(&home.sanctum, 1).await;
    let another = home.athanor_of(another).await;
    drop(blobs.charge(another, 100).await.unwrap());
    assert_eq!(blobs.charge(another, 101).await.unwrap_err(), over);

    caps(1, json!({ "athanor_bytes": 101 })).await;
    drop(blobs.charge(own, 41).await.unwrap());
    // At nothing, nothing more is stored, however little.
    caps(2, json!({ "athanor_bytes": 0 })).await;
    assert_eq!(blobs.charge(own, 0).await.unwrap_err(), over);
    caps(3, json!({})).await;
    drop(blobs.charge(own, 1_000).await.unwrap());
}

impl Home {
    async fn checks_own(&self, caller: &Caller) -> prima::AthanorId {
        self.athanor_of(person_of(caller)).await
    }

    async fn athanor_of(&self, person: PersonId) -> prima::AthanorId {
        let gate = self.sanctum.gate();
        let caller = testing::by_device(person);
        let call = gate.admit::<Probe>(&caller, raw(json!({}))).await.unwrap();
        let store = self.sanctum.store();
        let own = store.read(move |tx| call.enter(tx).map(|own| own.athanor()));
        own.await.unwrap()
    }
}

/// What the Gate makes of one call.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Made {
    /// It is let through, or waits for its signature.
    Taken,
    /// The home has no such operation yet.
    NotHere,
    Refused(Refusal),
}

/// Every operation of Sanctum's, asked for by the home's administrator with
/// arguments that read, of `thread`. One whose arguments decide whether it
/// gives is asked for with ones that only take away.
async fn every_operation(
    home: &Home,
    me: &Caller,
    thread: SharedThreadId,
) -> BTreeMap<String, Made> {
    let gate = home.sanctum.gate();
    let mut made = BTreeMap::new();
    macro_rules! asks {
        ($($op:ty: $args:expr,)+) => {$(
            let admitted = gate.admit::<$op>(me, raw($args)).await;
            let is = match admitted {
                Ok(_) => Made::Taken,
                // What signs for it is asked after the home had room.
                Err(why) if why.stage() == Stage::Fresh => Made::Taken,
                Err(why) if why.stage() == Stage::Known => Made::NotHere,
                Err(why) => Made::Refused(why.refusal().clone()),
            };
            made.insert(<$op>::NAME.to_string(), is);
        )+};
    }
    let (entry, standing) = (KEY, StandingId::mint(1, [1; 10]));
    let (share, card) = (ShareId::mint(1, [1; 10]), CardId::mint(1, [1; 10]));
    let person = person_of(me);
    let destination = a_key("a", "api_key", KEY, 1)["destination"].clone();
    let mut narrower = destination.clone();
    narrower["paths"] = json!(["/v1/chat"]);
    asks! {
        AthanorErase: json!({ "account": "a" }),
        AthanorGet: json!({}),
        ChannelPair: a_pairing(),
        ChannelList: json!({}),
        ChannelRevoke: json!({ "channel": standing }),
        ChannelUpdate: json!({ "channel": standing, "paused": true }),
        DecisionList: json!({}),
        DoorAllow: json!({ "account": "a" }),
        DoorDemote: json!({ "account": "a" }),
        DoorDeny: json!({ "account": "a" }),
        DoorList: json!({ "show": "people" }),
        DoorPromote: json!({ "account": "a" }),
        InvitationCreate: json!({ "label": "a" }),
        InvitationRevoke: json!({ "invitation": "a" }),
        KeyCreate: json!({ "label": "a", "may": ["read"] }),
        KeyList: json!({}),
        KeyRevoke: json!({ "key": standing }),
        PairingReadmit: json!({ "device": "a" }),
        PairingRemove: json!({ "device": "a" }),
        PairingSettle: json!({ "device": "a", "verdict": "refuse" }),
        PairingWaiting: json!({}),
        SessionEnd: json!({}),
        SessionList: json!({}),
        SessionLock: json!({ "proof": {} }),
        SessionUnlock: json!({}),
        SettingsGet: json!({}),
        SettingsUpdate: json!({ "caps": {}, "revision": 0 }),
        ShareAudience: json!({ "share": share, "audience": { "person": person } }),
        ShareCreate: json!({ "subject": entry, "audience": { "person": person } }),
        ShareList: json!({}),
        ShareRevoke: json!({ "share": share }),
        SharedThreadAdd: json!({ "thread": thread, "person": person }),
        SharedThreadCreate: json!({ "title": "a" }),
        SharedThreadPair: json!({ "person": person }),
        SharedThreadPeople: json!({ "thread": thread }),
        SharedThreadRemove: json!({ "thread": thread, "person": person }),
        SharedThreadUpdate: json!({ "thread": thread }),
        SystemAnswers: json!({}),
        SystemBroaden: json!({ "answer": "a" }),
        SystemForget: json!({ "answer": "a" }),
        SystemReenable: json!({ "item": standing }),
        SystemSettle: json!({ "card": card, "revision": 0, "verdict": "deny" }),
        VaultAuthorize: json!({
            "entry": entry, "revision": 1, "name": "a", "provider": "a",
            "destination": destination,
        }),
        VaultIntake: json!({}),
        VaultList: json!({}),
        VaultPut: a_key("a", "api_key", KEY, 1),
        VaultRevoke: json!({ "entry": entry }),
        VaultUpdate: json!({ "entry": entry, "destination": narrower }),
    }
    made
}

/// Every operation the catalog declares for Sanctum, asked of a home with
/// room and of one without. A depleted home takes a read and what is
/// declared to take authority away, tells a card's answers apart where the
/// card is settled, and refuses every other in one way.
#[tokio::test]
async fn a_depleted_home_takes_of_the_catalog_what_takes_nothing_on() {
    let home = home();
    let me = home.alice().await;
    let made = call!(
        home,
        &me,
        SharedThreadCreate,
        SharedThreadHandlers::create,
        raw(json!({ "title": "Studio" }))
    );
    let thread = answer(made)["created"]["thread"].clone();
    let thread = serde_json::from_value(thread).unwrap();
    // A credential of hers, which is narrowed.
    let kind = prima::teller::CredentialKind::ApiKey;
    let key = shares::lendable("OpenAI", KEY, 1);
    testing::store(&home.sanctum, person_of(&me), kind, key).await;
    let with_room = every_operation(&home, &me, thread).await;
    home.depletes();
    let without = every_operation(&home, &me, thread).await;

    let catalog = sanctum::ops::declare(Catalog::default());
    let no_room = Refusal::from(arca::StoreError::Depleted).at(Stage::Room);
    let declared: BTreeMap<String, Made> = catalog
        .operations()
        .map(|decl| {
            let name = decl.name.to_string();
            let taken = with_room.get(&name).cloned();
            let taken = taken.unwrap_or_else(|| panic!("{name} is not asked for"));
            assert!(!matches!(taken, Made::Refused(_)), "{name}: {taken:?}");
            let takes_on = decl.effect != Effect::Read && decl.reduces_authority == Reduces::No;
            let is = match taken {
                Made::Taken if takes_on => Made::Refused(no_room.clone()),
                taken => taken,
            };
            (name, is)
        })
        .collect();
    assert_eq!(without, declared);
    // Some of each, so that neither side is held to nothing.
    let of = |is: &Made| without.values().filter(|it| *it == is).count();
    assert!(of(&Made::Taken) >= 18 && of(&Made::Refused(no_room)) >= 15);
}

/// Nobody is told that the home is short of room who may not ask at all.
#[tokio::test]
async fn room_is_looked_at_once_its_caller_may_ask() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let member = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    home.depletes();
    let gate = home.sanctum.gate();
    let caps = json!({ "caps": {}, "revision": 0 });
    let asked = gate.admit::<SettingsUpdate>(&member, raw(caps)).await;
    let nothing = asked.map(drop).unwrap_err().refusal().clone();
    let nowhere = not_so(Class::NotFound, "not_found", "There is nothing here.");
    assert_eq!(nothing, nowhere.at(Stage::Where));

    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    let ended = at(Class::Unauthenticated, "right_ended", Stage::Whose);
    assert_eq!(why(home.probe(&me, raw(json!({}))).await), ended);
}

#[tokio::test]
async fn so_many_challenges_are_asked_for_from_one_place_in_a_minute() {
    let home = home_in_a_file();
    let left = home.at_a_minute();
    let people = |client| home.sanctum.people().at(client);
    let asks = async |client| people(client).challenge(ORIGIN).await.map(drop);
    for _ in 0..CHALLENGES {
        asks(from(1)).await.unwrap();
    }
    let counted = |address: &str, count| (client_of(address), "challenge".to_owned(), count);
    let full = [counted("192.0.2.1", 30)];
    assert_eq!(home.rates(), full);
    // Whoever is refused is counted no more, and nobody else is refused.
    for _ in 0..3 {
        assert_eq!(asks(from(1)).await, Err(too_often(left)));
    }
    assert_eq!(home.rates(), full);
    asks(from(2)).await.unwrap();
    asks(Client::Here).await.unwrap();
    let mut all = [
        counted("192.0.2.1", 30),
        counted("192.0.2.2", 1),
        counted("here", 1),
    ];
    all.sort();
    assert_eq!(home.rates(), all);
    // The rows say it, and not this opening's memory.
    let again = testing::beneath(&home.sanctum).open(Parts::default().ports());
    let asked = again.people().at(from(1)).challenge(ORIGIN).await;
    assert_eq!(asked.map(drop), Err(too_often(left)));

    home.clock.advance_ms(MINUTE_MS - 1_500);
    assert_eq!(asks(from(1)).await, Err(too_often(2)));
    home.clock.advance_ms(1_500);
    // Whoever is first in a minute clears away the minutes before.
    asks(from(3)).await.unwrap();
    assert_eq!(home.rates(), [counted("192.0.2.3", 1)]);
    asks(from(1)).await.unwrap();
    // A clock that is set back keeps nobody out.
    home.clock.set_back_ms(30 * MINUTE_MS);
    asks(from(1)).await.unwrap();
    assert_eq!(home.rates(), [counted("192.0.2.1", 1)]);
}

/// What does not sign anybody in is counted like what does, by where it is
/// from, and an account is not spent by whoever only names it.
#[tokio::test]
async fn so_many_answers_are_handed_over_from_one_place_in_a_minute() {
    let home = home();
    home.alice().await;
    let left = home.at_a_minute();
    let people = |client| home.sanctum.people().at(client);
    let asked = people(from(9)).challenge(ORIGIN).await.unwrap();
    // Alice's name, over a request this home never made.
    let signed = home.signed_with(&alice(), &asked.request).signed;
    let forged = || handed(&signed);
    let not_believed = not_so(
        Class::Unauthenticated,
        "signature_refused",
        "That did not sign you in. Try again.",
    );
    let hands = async |client| people(client).sign_in(forged()).await.map(drop);
    // The first is what was asked for, and every other is no answer.
    hands(from(1)).await.unwrap();
    for _ in 1..SIGN_INS {
        assert_eq!(hands(from(1)).await, Err(not_believed.clone()));
    }
    assert_eq!(hands(from(1)).await, Err(too_often(left)));
    // Garbage from there is told the same, and so is a true answer.
    let garbage = people(from(1)).sign_in(handed("nothing")).await;
    assert_eq!(garbage.map(drop), Err(too_often(left)));
    let refused = home.sign_in_from(from(1), &alice()).await;
    assert_eq!(refused, Some(too_often(left)));
    // Alice was named as often as anyone could, and signs in elsewhere.
    assert_eq!(home.sign_in_from(from(2), &alice()).await, None);
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(home.sign_in_from(from(1), &alice()).await, None);
}

/// An account signs in so often, wherever from. One the home knows and one
/// it does not are refused in the very same way.
#[tokio::test]
async fn an_account_signs_in_so_often_and_nobody_is_told_whether_it_is_known() {
    let home = home();
    home.alice().await;
    let left = home.at_a_minute();
    let not_admitted = not_so(
        Class::Forbidden,
        "not_admitted",
        "This home does not let this account in.",
    );
    let mut refused = Vec::new();
    for (account, before) in [(alice(), None), (bob(), Some(not_admitted))] {
        for nth in 0..OF_AN_ACCOUNT {
            let from = from(nth as u8);
            assert_eq!(home.sign_in_from(from, &account).await, before, "{nth}");
        }
        refused.push(home.sign_in_from(from(99), &account).await.unwrap());
    }
    assert_eq!(refused, [too_often(left), too_often(left)]);
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(home.sign_in_from(from(99), &alice()).await, None);
}

/// Whoever brought too many invitations that are none is told the same of
/// one that is.
#[tokio::test]
async fn so_many_invitations_are_brought_from_one_place_in_a_minute() {
    let home = home();
    let me = home.alice().await;
    let args = raw(json!({ "label": "Bob" }));
    let invited = answer(call!(
        home,
        &me,
        InvitationCreate,
        InvitationHandlers::create,
        args
    ));
    let code = invited["invited"]["code"].as_str().unwrap();
    let left = home.at_a_minute();
    let joins = async |client, code: &str| {
        let answer = home.signed_from(client, &bob()).await;
        let people = home.sanctum.people().at(client);
        let joined = people.join(answer, &Secret::new(code.to_owned())).await;
        joined.map(drop).map_err(|why| (why.class, why))
    };
    for nth in 0..INVITATIONS {
        let people = home.sanctum.people().at(from(1));
        let guess = Secret::new(format!("guess {nth}"));
        let joined = people.join(handed("nothing"), &guess).await;
        assert_eq!(joined.map(drop).unwrap_err().class, Class::Unauthenticated);
    }
    let late = Err((Class::RateLimited, too_often(left)));
    assert_eq!(joins(from(1), "a guess").await, late);
    assert_eq!(joins(from(1), code).await, late);
    // What was refused was not counted as a sign-in either: there are ten
    // left of those.
    for _ in INVITATIONS..SIGN_INS {
        let answer = home.sanctum.people().at(from(1));
        let answer = answer.sign_in(handed("nothing")).await;
        assert_eq!(answer.map(drop).unwrap_err().class, Class::Unauthenticated);
    }
    let answer = home.sanctum.people().at(from(1));
    let answer = answer.sign_in(handed("nothing")).await;
    assert_eq!(answer.map(drop), Err(too_often(left)));
    assert_eq!(joins(from(2), code).await, Ok(()));
}

/// A key that is one is presented as often as its holder likes. Whoever
/// presented too many that are none is told the same of one that is.
#[tokio::test]
async fn so_many_keys_that_are_none_are_presented_from_one_place_in_a_minute() {
    let home = home();
    let me = home.alice().await;
    let args = json!({ "label": "CI", "may": ["read"] });
    let create = async |raw| call!(home, &me, KeyCreate, KeyHandlers::create, raw);
    let card = asked(create(raw(args.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let made = answer(create(with(card, args)).await);
    let token = made["created"]["token"].as_str().unwrap();
    let left = home.at_a_minute();
    let presents = async |client, token: &str| {
        let standings = home.sanctum.standings().at(client);
        let token = Secret::new(token.to_owned());
        standings.key(&token, Ingress::Proxy).await.map(drop)
    };
    for _ in 0..2 * KEYS {
        presents(from(1), token).await.unwrap();
    }
    let nobody = not_so(Class::Unauthenticated, "not_signed_in", "Sign in first.");
    for nth in 0..KEYS {
        let refused = presents(from(1), &format!("key {nth}")).await;
        assert_eq!(refused, Err(nobody.clone().at(Stage::Who)), "{nth}");
    }
    assert_eq!(presents(from(1), "another").await, Err(too_often(left)));
    assert_eq!(presents(from(1), token).await, Err(too_often(left)));
    presents(from(2), token).await.unwrap();
    home.clock.advance_ms(MINUTE_MS);
    presents(from(1), token).await.unwrap();
}

/// Whoever writes too many codes to a bot is told the same of the right one,
/// and where no code waits, and what they write then is no try at a code.
#[tokio::test]
async fn so_many_codes_are_written_to_a_bot_by_one_writer_in_a_minute() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let left = home.at_a_minute();
    let by = |user: &str, message: &str| Written {
        user: user.to_owned(),
        ..written(message)
    };
    let writes = async |written: Written, code: &str| {
        let paired = home.redeems_in(&written, code).await;
        paired.map(drop)
    };
    let not_paired = not_so(
        Class::Unauthenticated,
        "not_paired",
        "This chat is not paired with anyone here.",
    );
    // No code waits, and trying is counted all the same.
    for _ in 0..CODES {
        let refused = writes(by("guesser", "1"), "AAAAAAAAAA").await;
        assert_eq!(refused, Err(not_paired.clone()));
    }
    let late = Err(too_often(left));
    assert_eq!(writes(by("guesser", "1"), "AAAAAAAAAA").await, late);
    let (_, code) = home.pairs(&me).await;
    for _ in 0..CODES {
        assert_eq!(writes(by("guesser", "2"), "AAAAAAAAAA").await, late);
    }
    // In another chat they are the same writer.
    let elsewhere = Written {
        chat: "chat-2".to_owned(),
        ..by("guesser", "3")
    };
    assert_eq!(writes(elsewhere, &code).await, late);
    // None of that was a try at the code, which its person sends.
    assert_eq!(writes(written("4"), &code).await, Ok(()));
}

#[tokio::test]
async fn a_caller_calls_so_often_and_each_effect_is_counted_by_itself() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (frame_id, session) = frame(&home, &me).await.unwrap();
    let framed = home.sanctum.frames().caller(&session, frame_id).await;
    let framed = framed.unwrap();
    let person = person_of(&me);
    let key = testing::key_of(&home.sanctum, person).await;
    let other = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    let again = home.alice().await;
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(&me, raw(json!({}))).await);
    }
    let write = |of: String, count| (of, "call_write".to_owned(), count);
    let execute = |of: String, count| (of, "call_execute".to_owned(), count);
    assert_eq!(home.rates(), [write(person.to_string(), 120)]);
    for _ in 0..3 {
        let refused = home.probe(&me, raw(json!({}))).await;
        assert_eq!(refusal(refused), too_often(left));
    }
    // It is the person who called so often, and not one session of theirs.
    let refused = home.probe(&again, raw(json!({}))).await;
    assert_eq!(refusal(refused), too_often(left));
    // The refusal is written down as any other is.
    let last = testing::decided(&home.sanctum).await.pop().unwrap();
    assert_eq!(
        (last.named.as_str(), last.ended),
        ("test.probe", Some(Err(Class::RateLimited)))
    );

    // Nobody else is refused, and nothing of another effect.
    let gate = home.sanctum.gate();
    let invoke = raw(json!({ "entry": REAGENT }));
    drop(gate.admit::<Invoke>(&me, invoke.clone()).await.unwrap());
    drop(gate.admit::<Invoke>(&framed, invoke).await.unwrap());
    let holder = testing::channel(key, person);
    for caller in [&other, &holder] {
        answer(home.probe(caller, raw(json!({}))).await);
    }
    // What only takes authority away is asked for as often as anyone likes.
    for _ in 0..CALLS + 1 {
        asked(done::<Remove>(gate, &me, raw(json!({}))).await);
    }
    // A read that is not written down writes nothing.
    for _ in 0..CALLS + 1 {
        drop(gate.admit::<VaultList>(&me, raw(json!({}))).await.unwrap());
    }
    let mut counted = vec![
        write(person.to_string(), 120),
        write(person_of(&other).to_string(), 1),
        write(key.to_string(), 1),
        execute(person.to_string(), 1),
        execute(frame_id.to_string(), 1),
    ];
    counted.sort();
    assert_eq!(home.rates(), counted);

    home.clock.advance_ms(MINUTE_MS);
    answer(home.probe(&me, raw(json!({}))).await);
}

/// A call that waits for a card has had the home raise it, and is counted.
/// One that is refused before the home was asked for room is not.
#[tokio::test]
async fn a_call_that_waits_for_its_card_is_counted_and_a_refused_one_is_not() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let left = home.at_a_minute();
    let put = || home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1)));
    let before = home.rates();
    for _ in 0..3 {
        let refused = home.put(&me, raw(json!({}))).await;
        assert_eq!(refusal(refused).stage, Stage::Shaped);
    }
    assert_eq!(home.rates(), before);
    for _ in 0..CALLS {
        asked(put().await);
    }
    let me = person_of(&me).to_string();
    assert_eq!(home.rates(), [(me, "call_write".to_owned(), 120)]);
    assert_eq!(refusal(put().await), too_often(left));
}

/// Calls that come at once are let through as often as calls in turn: each
/// is counted in the write that says it was.
#[tokio::test]
async fn calls_that_come_at_once_are_counted_one_by_one() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let left = home.at_a_minute();
    let calls = (0..CALLS + 20).map(|_| {
        let (gate, me) = (home.sanctum.gate().clone(), me.clone());
        tokio::spawn(async move { done::<Probe>(&gate, &me, raw(json!({}))).await.map(drop) })
    });
    let calls: Vec<JoinHandle<_>> = calls.collect();
    let mut refused = Vec::new();
    for call in calls {
        refused.extend(call.await.unwrap().err());
    }
    let late = GateRejection::from(too_often(left));
    assert_eq!(refused, vec![late; 20]);
}

/// A device's own calls are counted under its key. One that calls as often
/// as it may is refused, and its person still calls, and signs it away.
#[tokio::test]
async fn a_device_that_calls_too_often_keeps_nobody_from_removing_it() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&me, &alice).await;
    let device = sessions::device_of(&let_in);
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(&device, raw(json!({}))).await);
    }
    let refused = home.probe(&device, raw(json!({}))).await;
    assert_eq!(refusal(refused), too_often(left));
    let counted = (
        format!("device {}", alice.device_kid()),
        "call_write".to_owned(),
        CALLS as u64,
    );
    assert!(home.rates().contains(&counted), "{:?}", home.rates());

    answer(home.probe(&me, raw(json!({}))).await);
    home.removes_device(&me, &alice).await;
    let gone = home.probe(&device, raw(json!({}))).await;
    assert_eq!(refusal(gone).class, Class::Unauthenticated);
}

/// What a home with no room left refuses is counted against nobody,
/// whatever the call's arguments say, and a call that only takes authority
/// away by what it says never is: a person who was refused more often than
/// they may call still pauses their chat at once.
#[tokio::test]
async fn a_call_refused_for_want_of_room_is_not_counted_and_a_pause_never_is() {
    let home = home_in_a_file();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    home.at_a_minute();
    let before = home.rates();
    let update =
        async |args: Value| call!(home, &me, ChannelUpdate, ChannelHandlers::update, raw(args));
    home.has_room(false);
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    let gives = [
        json!({ "channel": channel, "paused": false }),
        json!({ "channel": channel, "allow_once": true }),
        json!({ "channel": channel }),
    ];
    for number in 0..CALLS + 10 {
        let refused = update(gives[number % gives.len()].clone()).await;
        assert_eq!(why(refused), no_room, "the call numbered {number}");
    }
    assert_eq!(home.rates(), before);
    let pauses = json!({ "channel": channel, "paused": true });
    let paused = json!({ "updated": { "channel": channel, "allow_once": false, "paused": true } });
    assert_eq!(answer(update(pauses.clone()).await), paused);
    for _ in 0..CALLS + 10 {
        answer(update(json!({ "channel": channel, "allow_once": false })).await);
    }
    assert_eq!(home.rates(), before);
}
