// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home has room for: how much each person stores, what it takes on
//! while its disk is nearly full, and how often anyone may ask.

use std::net::IpAddr;

use prima::confirm::Reference;
use prima::device::came::READS;
use prima::teller::CredentialKind;
use prima::{EntryId, Reason, SessionId, ShareId, SharedThreadId};
use sanctum::Client;
use sanctum::ops::{
    AthanorErase, AthanorGet, ChannelCreate, ChannelList, ChannelRevoke, ChannelUpdate,
    DecisionList, DoorAllow, DoorDemote, DoorDeny, DoorExpect, DoorList, DoorPromote,
    InvitationCreate, InvitationHandlers, InvitationRevoke, PairingExpect, PairingHandlers,
    PairingRefuse, PairingRemove, PairingWaiting, SessionEnd, SessionList, SessionLock,
    SessionRevoke, SessionRevokeOthers, SessionUnlock, SessionWhose, SettingsGet, SettingsHandlers,
    SettingsUpdate, SettingsWays, ShareAudience, ShareCreate, ShareList, ShareRevoke,
    SharedThreadAdd, SharedThreadCreate, SharedThreadEveryone, SharedThreadHandlers,
    SharedThreadList, SharedThreadPair, SharedThreadPeople, SharedThreadRemove, SharedThreadUpdate,
    SystemAnswers, SystemBroaden, SystemCard, SystemForget, SystemReenable, VaultAuthorize,
    VaultIntake, VaultList, VaultProviders, VaultRevoke, VaultUpdate,
};

use super::*;

/// The most of each kind in one minute.
const CHALLENGES: usize = 30;
const SIGN_INS: usize = 30;
const OF_AN_ACCOUNT: usize = 20;
const INVITATIONS: usize = 20;
const TOKENS: usize = 20;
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

const DEVICE_TRIES: usize = 30;
const TICKETS: usize = 20;
const DELIVERIES: usize = 120;

/// The installation whose tunnel key is `byte` all over.
fn through(byte: u8) -> Client {
    let key = prima::link::PeerKey::parse(&format!("{byte:02x}").repeat(32));
    Client::Peer(key.unwrap())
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
}

/// `signed`, as a browser hands it over.
fn handed(signed: &str) -> SignInAnswer {
    SignInAnswer {
        signed: signed.to_owned(),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    }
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
        "Your storage here is full. Delete files you don't need, or ask an administrator for more \
         room. Then try again.",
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

    pub(super) async fn athanor_of(&self, person: PersonId) -> prima::AthanorId {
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
/// gives is asked for with ones that take away, of what is nobody's.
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
        ChannelCreate: json!({ "label": "a" }),
        ChannelPair: a_pairing(),
        ChannelList: json!({}),
        ChannelRevoke: json!({ "channel": standing }),
        ChannelUpdate: json!({ "channel": standing, "paused": true }),
        DecisionList: json!({}),
        DoorAllow: json!({ "account": "a", "seen": 0 }),
        DoorDemote: json!({ "account": "a" }),
        DoorDeny: json!({ "account": "a" }),
        DoorExpect: json!({ "account": "a", "open": true }),
        DoorList: json!({ "show": "people" }),
        DoorPromote: json!({ "account": "a" }),
        InvitationCreate: json!({ "label": "a" }),
        InvitationRevoke: json!({ "invitation": "a" }),
        PairingExpect: json!({ "open": true }),
        PairingRefuse: json!({ "device": "a" }),
        PairingRemove: json!({ "device": "a" }),
        PairingWaiting: json!({}),
        SessionEnd: json!({ "session": SessionId::mint(1, [1; 10]) }),
        SessionList: json!({}),
        SessionLock: json!({ "proof": {} }),
        SessionRevoke: json!({ "session": SessionId::mint(1, [1; 10]) }),
        SessionRevokeOthers: json!({}),
        SessionUnlock: json!({}),
        SessionWhose: json!({}),
        SettingsGet: json!({}),
        SettingsUpdate: json!({ "caps": {}, "revision": 0 }),
        SettingsWays: json!({}),
        ShareAudience: json!({ "share": share, "audience": { "person": person } }),
        ShareCreate: json!({ "subject": entry, "audience": { "person": person } }),
        ShareList: json!({}),
        ShareRevoke: json!({ "share": share }),
        SharedThreadAdd: json!({ "thread": thread, "person": person }),
        SharedThreadCreate: json!({ "title": "a" }),
        SharedThreadEveryone: json!({}),
        SharedThreadList: json!({}),
        SharedThreadPair: json!({ "person": person }),
        SharedThreadPeople: json!({ "thread": thread }),
        SharedThreadRemove: json!({ "thread": thread, "person": person }),
        SharedThreadUpdate: json!({ "thread": thread }),
        SystemAnswers: json!({}),
        SystemBroaden: json!({ "answer": "a" }),
        SystemCard: json!({ "reference": Reference::of("a").to_string() }),
        SystemForget: json!({ "answer": "a" }),
        SystemReenable: json!({ "item": standing }),
        SystemSettle: json!({ "card": card, "revision": 0, "verdict": "deny" }),
        VaultAuthorize: json!({
            "entry": entry, "revision": 1, "name": "a", "provider": "a",
            "destination": destination, "placement": "authorization: Bearer {}",
            "returns": "browser",
        }),
        VaultIntake: json!({}),
        VaultList: json!({}),
        VaultProviders: json!({}),
        VaultPut: a_key("a", "api_key", KEY, 1),
        VaultRevoke: json!({ "entry": entry }),
        VaultUpdate: json!({ "entry": entry, "destination": narrower }),
    }
    made
}

/// Every operation the catalog declares for Sanctum, asked of a home with
/// room and of one without. A depleted home takes a read and what is
/// declared to take authority away, tells a card's answers apart where the
/// card is settled, and refuses every other in one way: also one whose
/// arguments decide, where it names nothing of its caller's to take from.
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
            let gives = matches!(decl.reduces_authority, Reduces::No | Reduces::ByArguments);
            let takes_on = decl.effect != Effect::Read && gives;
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
    let home = home();
    let left = home.at_a_minute();
    let people = |client| home.sanctum.people().at(client);
    let asks = async |client| people(client).challenge(ORIGIN).await.map(drop);
    for _ in 0..CHALLENGES {
        asks(from(1)).await.unwrap();
    }
    // Nobody else is refused with them.
    for _ in 0..3 {
        assert_eq!(asks(from(1)).await, Err(too_often(left)));
    }
    asks(from(2)).await.unwrap();
    asks(Client::Here).await.unwrap();

    home.clock.advance_ms(MINUTE_MS - 1_500);
    assert_eq!(asks(from(1)).await, Err(too_often(2)));
    home.clock.advance_ms(1_500);
    for _ in 0..CHALLENGES {
        asks(from(1)).await.unwrap();
    }
    // A clock that is set back keeps nobody out.
    home.clock.set_back_ms(30 * MINUTE_MS);
    asks(from(1)).await.unwrap();
}

/// Whoever the home does not know tries as often as they like and from
/// wherever they like, and the home's file is as it was: also while it has
/// no room, when what is left is kept for what takes authority away.
#[tokio::test]
async fn whoever_is_not_known_yet_writes_nothing_by_trying() {
    let home = home_in_a_file();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let kept = || {
        let (folder, _) = home.file.as_ref().unwrap();
        let size = |name| std::fs::metadata(folder.0.join(name)).map_or(0, |it| it.len());
        ["home.db", "home.db-wal"].map(size)
    };
    let ticket = Secret::new("A".repeat(43));
    let nobodys = Secret::new("a token".to_owned());
    for depleted in [false, true] {
        if depleted {
            home.depletes();
        }
        let before = kept();
        for nth in 0..50 {
            let client = from(nth);
            let people = home.sanctum.people().at(client);
            let asked = people.challenge(ORIGIN).await.unwrap();
            let signed = home.signed_with(&bob(), &asked.request);
            assert!(people.sign_in(signed).await.is_err());
            let code = Secret::new(format!("guess {nth}"));
            assert!(people.join(handed("nothing"), &code).await.is_err());
            let channels = home.sanctum.channels().at(client);
            assert!(channels.token(&nobodys, Ingress::Proxy).await.is_err());
            let devices = home.sanctum.devices().at(client);
            let redeemed = devices.redeem(&ticket, ORIGIN, Ingress::Loopback).await;
            assert!(redeemed.is_err());
            home.sanctum.delivered_from(client).unwrap();
            let writes = Written {
                user: format!("stranger {nth}"),
                ..written("1")
            };
            assert!(home.redeems_in(&writes, "AAAAAAAAAA").await.is_err());
        }
        assert_eq!(kept(), before, "depleted: {depleted}");
    }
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
        "That didn't sign you in. Try again.",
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
        "This account isn't allowed on this CYFR.",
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

/// A chat's token is presented as often as its holder likes. Whoever
/// presented too many that are none is told the same of one that is.
#[tokio::test]
async fn so_many_tokens_that_are_none_are_presented_from_one_place_in_a_minute() {
    let home = home();
    let me = home.alice().await;
    let (_, token) = home.connects_chat(&me, "WeChat").await;
    let token = token.as_str();
    let left = home.at_a_minute();
    let presents = async |client, token: &str| {
        let channels = home.sanctum.channels().at(client);
        let token = Secret::new(token.to_owned());
        channels.token(&token, Ingress::Proxy).await.map(drop)
    };
    for _ in 0..2 * TOKENS {
        presents(from(1), token).await.unwrap();
    }
    let nobody = not_so(Class::Unauthenticated, "not_signed_in", "Sign in first.");
    for nth in 0..TOKENS {
        let refused = presents(from(1), &format!("token {nth}")).await;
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
        "This chat isn't connected to anyone on this CYFR.",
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
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let chat = testing::chat_of(&home.sanctum, person).await;
    let other = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    let again = home.alice().await;
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(&me, raw(json!({}))).await);
    }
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
    drop(gate.admit::<Start>(&me, raw(json!({}))).await.unwrap());
    answer(home.probe(&other, raw(json!({}))).await);
    let nowhere = CardId::mint(1, [3; 10]);
    let settle = json!({ "card": nowhere, "revision": 0, "verdict": "deny" });
    let holder = testing::channel(chat, person);
    let said = home.settle(&holder, raw(settle)).await;
    assert_eq!(refusal(said).class, Class::NotFound);
    // What only takes authority away is asked for as often as anyone likes.
    for _ in 0..CALLS + 1 {
        asked(done::<Remove>(gate, &me, raw(json!({}))).await);
    }
    // So is a read that is not written down.
    for _ in 0..CALLS + 1 {
        drop(gate.admit::<VaultList>(&me, raw(json!({}))).await.unwrap());
    }

    home.clock.advance_ms(MINUTE_MS);
    answer(home.probe(&me, raw(json!({}))).await);
}

/// What is done and not recorded, as typing into a program, is none of its
/// caller's calls: it is let in as often as it comes, uses up none of them, and
/// leaves no row, under a key or without. One that its owner refuses is written
/// down.
#[tokio::test]
async fn what_is_typed_is_neither_counted_nor_written_down() {
    let home = home();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    home.at_a_minute();
    let written = async || testing::decided(&home.sanctum).await.len();
    let before = written().await;
    let keyed = || RawCall {
        idem: Some("one".to_owned()),
        ..raw(json!({}))
    };
    for _ in 0..CALLS {
        answer(done::<Typing>(gate, &me, raw(json!({}))).await);
        answer(done::<Typing>(gate, &me, keyed()).await);
    }
    assert_eq!(written().await, before);
    // All of what its effect may be done is left.
    for _ in 0..CALLS {
        drop(gate.admit::<Start>(&me, raw(json!({}))).await.unwrap());
    }
    let started = gate.admit::<Start>(&me, raw(json!({}))).await;
    assert_eq!(started.err().unwrap().class(), Class::RateLimited);
    answer(done::<Typing>(gate, &me, raw(json!({}))).await);

    let before = written().await;
    let why = not_so(Class::Conflict, "session_ended", "It has ended.");
    let refuses = |_| -> BoxFuture<'static, Result<(), Refusal>> { Box::pin(async { Err(why) }) };
    let refused = gate.answer::<Typing>(&me, raw(json!({})), refuses, sanctum::unrepeatable);
    assert_eq!(refused.await.unwrap_err().class(), Class::Conflict);
    let last = testing::decided(&home.sanctum).await.pop().unwrap();
    assert_eq!(
        (last.named.as_str(), last.ended),
        ("test.typing", Some(Err(Class::Conflict)))
    );
    assert_eq!(written().await, before + 1);
}

/// A call that waits for a card has had the home raise it, and is counted.
/// One that is refused before the home was asked for room is not.
#[tokio::test]
async fn a_call_that_waits_for_its_card_is_counted_and_a_refused_one_is_not() {
    let home = home();
    let me = home.alice().await;
    let left = home.at_a_minute();
    let put = || home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1)));
    for _ in 0..3 {
        let refused = home.put(&me, raw(json!({}))).await;
        assert_eq!(refusal(refused).stage, Stage::Shaped);
    }
    // As many still wait for their card as if nothing had been refused.
    for _ in 0..CALLS {
        asked(put().await);
    }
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
    let let_in = home.lets_device_in(&alice).await;
    let device = sessions::device_of(&let_in);
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(&device, raw(json!({}))).await);
    }
    let refused = home.probe(&device, raw(json!({}))).await;
    assert_eq!(refusal(refused), too_often(left));

    answer(home.probe(&me, raw(json!({}))).await);
    home.removes_device(&me, &alice).await;
    let gone = home.probe(&device, raw(json!({}))).await;
    assert_eq!(refusal(gone).class, Class::Unauthenticated);
}

/// What a home with no room left refuses is counted against nobody,
/// whatever the call's arguments say, and a call that only takes authority
/// away never is: a person who was refused more often than they may call
/// still pauses their chat at once.
#[tokio::test]
async fn a_call_refused_for_want_of_room_is_not_counted_and_a_pause_never_is() {
    let home = home_in_a_file();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let left = home.at_a_minute();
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
    let pauses = json!({ "channel": channel, "paused": true });
    let paused = json!({ "updated": { "channel": channel, "allow_once": false, "paused": true } });
    assert_eq!(answer(update(pauses).await), paused);
    // None of it was one of the minute's calls.
    home.has_room(true);
    for _ in 0..CALLS {
        answer(home.probe(&me, raw(json!({}))).await);
    }
    assert_eq!(
        refusal(home.probe(&me, raw(json!({}))).await),
        too_often(left)
    );
}

/// Alice and Bob in one home, each with a chat that may allow once, a device
/// that waits and a credential: Alice's chat is paired.
struct Both {
    home: Home,
    me: Caller,
    chats: [StandingId; 2],
    devices: [String; 2],
}

const HIS_KEY: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";

async fn both() -> Both {
    let home = sessions::home_of_both();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (mine, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let him = home.bob_comes(&me).await;
    let (bot, kind) = (EntryId::parse(KEY).unwrap(), CredentialKind::Chat);
    testing::stores(&home.sanctum, person_of(&him), bot, kind, true).await;
    let pairing = json!({ "platform": "telegram", "bot": KEY });
    let card = asked(home.pair(&him, raw(pairing.clone())).await);
    answer(home.signs(&him, &bob(), card).await);
    let his = answer(home.pair(&him, with(card, pairing)).await)["unpaired"]["channel"].take();
    let his: StandingId = serde_json::from_value(his).unwrap();
    for (caller, channel) in [(&me, mine), (&him, his)] {
        let allows = raw(json!({ "channel": channel, "allow_once": true }));
        answer(call!(
            home,
            caller,
            ChannelUpdate,
            ChannelHandlers::update,
            allows
        ));
    }
    let key = shares::lendable("His", HIS_KEY, 1);
    testing::store(&home.sanctum, person_of(&him), CredentialKind::ApiKey, key).await;
    let (alice, bob) = (alice(), sessions::bob_and_device());
    drop(home.waits(&alice).await);
    drop(home.waits(&bob).await);
    Both {
        home,
        me,
        chats: [mine, his],
        devices: [alice.device_kid(), bob.device_kid()].map(|kid| kid.to_string()),
    }
}

impl Both {
    async fn updates(&self, args: Value) -> Outcome {
        let home = &self.home;
        call!(
            home,
            &self.me,
            ChannelUpdate,
            ChannelHandlers::update,
            raw(args)
        )
    }

    async fn refuses(&self, device: &str) -> Outcome {
        let (first, again) = (self.home.sanctum.clone(), self.home.sanctum.clone());
        let args = json!({ "device": device });
        let gate = self.home.sanctum.gate();
        gate.answer::<PairingRefuse>(
            &self.me,
            raw(args),
            move |call| Box::pin(async move { PairingHandlers::refuse(&*first, call).await }),
            move |call| {
                Box::pin(async move { PairingHandlers::refuse_repeat(&*again, call).await })
            },
        )
        .await
    }

    /// What Alice is refused with as she asks to take away from what
    /// `chat` and `entry` name: each of the calls whose arguments decide.
    async fn taking_from(&self, chat: StandingId, entry: &str) -> Vec<Refusal> {
        let mut narrower = a_key("a", "api_key", KEY, 1)["destination"].take();
        narrower["paths"] = json!(["/v1/chat"]);
        vec![
            refusal(
                self.updates(json!({ "channel": chat, "paused": true }))
                    .await,
            ),
            refusal(
                self.updates(json!({ "channel": chat, "allow_once": false }))
                    .await,
            ),
            refusal(
                self.home
                    .update(&self.me, json!({ "entry": entry, "destination": narrower }))
                    .await,
            ),
        ]
    }
}

/// A call that takes nothing away is counted, whatever it says: one that
/// names another's chat or none there is, and one that would leave its
/// caller's own as it is. Whoever called as often as they may is
/// refused each of those, and still pauses a chat of theirs that acts,
/// takes back that it may allow once, and refuses a device of theirs that
/// waits.
#[tokio::test]
async fn a_call_that_takes_nothing_away_is_counted_whatever_it_says() {
    let both = both().await;
    let (home, me) = (&both.home, &both.me);
    let ([mine, his], [my_device, _]) = (both.chats, both.devices.clone());
    let nobodys = StandingId::mint(1, [9; 10]);
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(me, raw(json!({}))).await);
    }
    let late = too_often(left);
    for chat in [nobodys, his] {
        for takes in [
            json!({ "channel": chat, "paused": true }),
            json!({ "channel": chat, "allow_once": false }),
            json!({ "channel": chat, "allow_once": false, "paused": true }),
        ] {
            assert_eq!(refusal(both.updates(takes.clone()).await), late, "{takes}");
        }
    }

    // What is hers to take from is taken from at once.
    let updated = |allow_once: bool, paused: bool| json!({ "updated": { "channel": mine, "allow_once": allow_once, "paused": paused } });
    let takes_back = json!({ "channel": mine, "allow_once": false });
    let pauses = json!({ "channel": mine, "paused": true });
    assert_eq!(
        answer(both.updates(takes_back.clone()).await),
        updated(false, false)
    );
    assert_eq!(
        answer(both.updates(pauses.clone()).await),
        updated(false, true)
    );
    let refused = json!({ "refused": { "device": my_device } });
    assert_eq!(answer(both.refuses(&my_device).await), refused);

    // Asked again, each would leave it as it is, and is one call too many.
    let neither = json!({ "channel": mine, "allow_once": false, "paused": true });
    for again in [takes_back, pauses, neither] {
        assert_eq!(refusal(both.updates(again.clone()).await), late, "{again}");
    }
}

/// A chat that is paused already and may allow once has that taken back by a
/// call that pauses it too: on a home with no room, by a caller who called
/// as often as they may. Made again, the call would leave the chat as it
/// is, and is held to the home's room and counted.
#[tokio::test]
async fn a_paused_chat_has_what_it_may_allow_taken_back_by_a_call_that_pauses_it_too() {
    let both = both().await;
    let (home, me, [mine, _]) = (&both.home, &both.me, both.chats);
    let updated = |allow_once: bool| json!({ "updated": { "channel": mine, "allow_once": allow_once, "paused": true } });
    let pauses = json!({ "channel": mine, "paused": true });
    assert_eq!(answer(both.updates(pauses).await), updated(true));
    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(me, raw(json!({}))).await);
    }
    home.has_room(false);
    let takes = json!({ "channel": mine, "allow_once": false, "paused": true });
    assert_eq!(answer(both.updates(takes.clone()).await), updated(false));
    let no_room = Refusal::from(arca::StoreError::Depleted).at(Stage::Room);
    assert_eq!(refusal(both.updates(takes.clone()).await), no_room);
    home.has_room(true);
    assert_eq!(refusal(both.updates(takes).await), too_often(left));
}

/// A chat that a restore suspended is not paused by its person, so a call
/// that asks for that beside taking back what the chat may allow is refused
/// whole: it takes nothing away, and is counted. The pause leaves the chat
/// suspended for what it was. Taking back alone is done, however often its
/// person called.
#[tokio::test]
async fn a_call_that_would_pause_a_chat_a_restore_suspended_takes_nothing_away() {
    let both = both().await;
    let (home, me, [mine, _]) = (&both.home, &both.me, both.chats);
    testing::suspend_all(&home.sanctum, person_of(me), "restore").await;
    let stands = async || {
        let listed = answer(home.chats(me).await)["channels"]["channels"][0].take();
        [&listed["state"], &listed["reason"], &listed["allow_once"]].map(Value::clone)
    };
    let suspended = |allow_once: bool| [json!("suspended"), json!("restore"), json!(allow_once)];
    assert_eq!(stands().await, suspended(true));
    let both_said = json!({ "channel": mine, "allow_once": false, "paused": true });
    let refused = refusal(both.updates(both_said.clone()).await);
    assert_eq!(
        (refused.class, refused.reason.as_str(), refused.stage),
        (Class::Conflict, "standing_not_moved", Stage::Handler)
    );
    assert_eq!(stands().await, suspended(true));

    let left = home.at_a_minute();
    for _ in 0..CALLS {
        answer(home.probe(me, raw(json!({}))).await);
    }
    assert_eq!(refusal(both.updates(both_said).await), too_often(left));
    let takes_back = json!({ "channel": mine, "allow_once": false });
    let updated = json!({ "updated": { "channel": mine, "allow_once": false, "paused": false } });
    assert_eq!(answer(both.updates(takes_back).await), updated);
    assert_eq!(stands().await, suspended(false));
}

/// What is another's is refused as what never was, however the home stands:
/// with room, with none, and while the caller's account cannot be read.
/// Nobody learns from a call that takes away whether there is such a chat,
/// device or credential of someone else's.
#[tokio::test]
async fn what_is_anothers_to_take_from_is_refused_as_what_never_was_however_the_home_stands() {
    let both = both().await;
    let home = &both.home;
    let ([_, his], [_, his_device]) = (both.chats, both.devices.clone());
    let nobodys = StandingId::mint(1, [9; 10]);
    let no_device = prima::digest::Digest::of(b"no device").to_string();
    let no_entry = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let asked = async || {
        let never_was = both.taking_from(nobodys, no_entry).await;
        let anothers = both.taking_from(his, HIS_KEY).await;
        assert_eq!(never_was, anothers);
        let no_device = refusal(both.refuses(&no_device).await);
        assert_eq!(no_device, refusal(both.refuses(&his_device).await));
        never_was
    };

    let with_room = asked().await;
    let said = |why: &Refusal| (why.class, why.stage);
    let not_found = vec![(Class::NotFound, Stage::Handler); 3];
    assert_eq!(with_room.iter().map(said).collect::<Vec<_>>(), not_found);

    home.has_room(false);
    let no_room = Refusal::from(arca::StoreError::Depleted).at(Stage::Room);
    assert_eq!(asked().await, vec![no_room; 3]);
    home.has_room(true);

    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS);
    testing::follow_all(&home.sanctum).await;
    let unread = asked().await;
    let reasons: Vec<_> = unread.iter().map(|why| why.reason.as_str()).collect();
    assert_eq!(reasons, ["directory_unread"; 3]);
}

/// A device's tries are counted by where it is, before its account is
/// looked up, and each place by itself: an address, an installation that
/// comes through the link, and this machine.
#[tokio::test]
async fn so_often_a_device_tries_to_be_let_in_from_one_place_in_a_minute() {
    let home = sessions::home_of_both();
    home.alice().await;
    let let_in = home.lets_device_in(&alice()).await;
    let (client, certificate) = (let_in.standing.client_id.clone(), let_in.certificate);
    let certificate = *certificate.expect("it was issued one");
    let left = home.at_a_minute();
    let devices = |from: Client| home.sanctum.devices().at(from);
    // A hello that names Alice, answered by a key that is not hers.
    let forged = async |from: Client| {
        let devices = devices(from);
        let hello = alice().device_hello("Laptop", None);
        let asking = devices.hello(ORIGIN, Ingress::Loopback, hello).unwrap();
        let answer = sessions::bob_and_device().device_answers(asking.request(), None);
        devices.answer(asking, &answer).await.map(drop)
    };
    let renews = async |from: Client| {
        let devices = devices(from);
        let asked = devices
            .renew(ORIGIN, Ingress::Loopback, (&client, READS))
            .await;
        asked.map(drop)
    };
    for place in [from(1), through(1)] {
        for _ in 0..DEVICE_TRIES {
            let refused = forged(place).await.unwrap_err();
            assert_eq!(refused.reason.as_str(), "device_not_let_in");
        }
        // One more is refused before anyone's account is asked for, and so
        // is a connection or a renewal from there.
        assert!(!home.directory.asked().is_empty());
        assert_eq!(forged(place).await, Err(too_often(left)));
        assert_eq!(renews(place).await, Err(too_often(left)));
        let connects = devices(place);
        let connects = connects.connect(
            ORIGIN,
            Ingress::Loopback,
            (&client, READS),
            certificate.clone(),
        );
        assert_eq!(connects.await.map(drop), Err(too_often(left)));
        assert_eq!(home.directory.asked(), [] as [String; 0]);
    }
    // Nobody elsewhere is counted with them.
    for place in [from(2), through(2), Client::Here] {
        assert_eq!(renews(place).await, Ok(()));
    }
    // A device that is let in on its channel proves its key again by tries
    // of its own: whoever is where it is spent none of them.
    let again = async || {
        let devices = devices(from(1));
        devices.again(&let_in.caller, None, READS).await.map(drop)
    };
    for _ in 0..DEVICE_TRIES {
        assert_eq!(again().await, Ok(()));
    }
    assert_eq!(again().await, Err(too_often(left)));
    assert_eq!(renews(from(2)).await, Ok(()));
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(renews(from(1)).await, Ok(()));
    assert_eq!(renews(through(1)).await, Ok(()));
}

#[tokio::test]
async fn so_many_tickets_and_deliveries_come_from_one_place_in_a_minute() {
    let home = home();
    home.alice().await;
    let left = home.at_a_minute();
    // A ticket nobody was issued, spelled as one is.
    let ticket = Secret::new("A".repeat(43));
    let redeems = async |from: Client| {
        let devices = home.sanctum.devices().at(from);
        let opened = devices.redeem(&ticket, ORIGIN, Ingress::Loopback).await;
        opened.map(drop)
    };
    for _ in 0..TICKETS {
        let refused = redeems(from(1)).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "ticket_refused");
    }
    assert_eq!(redeems(from(1)).await, Err(too_often(left)));
    assert_eq!(
        redeems(from(2)).await.unwrap_err().reason.as_str(),
        "ticket_refused"
    );
    // What is spelled as none is no try, and is counted as none.
    let garbled = Secret::new("no ticket".to_owned());
    let devices = home.sanctum.devices().at(from(3));
    for _ in 0..=TICKETS {
        let refused = devices.redeem(&garbled, ORIGIN, Ingress::Loopback).await;
        assert_eq!(
            refused.map(drop).unwrap_err().reason.as_str(),
            "ticket_refused"
        );
    }

    for _ in 0..DELIVERIES {
        home.sanctum.delivered_from(through(1)).unwrap();
    }
    let often = home.sanctum.delivered_from(through(1));
    assert_eq!(often, Err(too_often(left)));
    for place in [through(2), from(1), Client::Here] {
        home.sanctum.delivered_from(place).unwrap();
    }
    home.clock.advance_ms(MINUTE_MS);
    home.sanctum.delivered_from(through(1)).unwrap();
}
