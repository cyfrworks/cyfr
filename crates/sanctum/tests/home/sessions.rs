// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sessions and devices in a home: how a device is let in, what it unlocks
//! and locks, and what ends with it.

use prima::SessionId;
use prima::device::Id;
use prima::device::came::READS;
use prima::device::cert::Certificate;
use prima::device::proof::{Binding, Challenge, Proof};
use prima::device::unlock::{SESSION_LIFETIME_MS, TICKET_LIFETIME_MS};
use prima::device::wire::{Admission, FromDevice, Hello};
use prima::identity::Identifier;
use prima::identity::sign_in::Purpose;
use prima::json as wire;
use prima::op::Projected;
use sanctum::ops::{
    AthanorGet, AthanorHandlers, DoorDeny, DoorHandlers, DoorPromote, InvitationCreate,
    InvitationHandlers, PairingHandlers, PairingRemove, SessionChanges, SessionEnd,
    SessionHandlers, SessionList, SessionLock, SessionRevoke, SessionRevokeOthers, SessionUnlock,
    SharedThreadCreate, SharedThreadHandlers,
};
use sanctum::{Greeted, LetIn, NewSession, PersonCaller, Waits};

use super::*;

const HOUR_MS: u64 = 60 * MINUTE_MS;
/// Another address the test's home is reached at.
const ELSEWHERE: &str = "http://127.0.0.1:4000";
const LAPTOP: &str = "laptop";
/// What a device that is not let in shows whoever is at it.
pub(super) const NEW_HERE: &str =
    "This device is new here. Confirm with your passkey, on this device, to let it in.";
pub(super) const NO_LONGER: &str = "This device is no longer let in here. Confirm with your \
                                    passkey, on this device, to let it back in.";
pub(super) const RESTORED: &str = "This CYFR was restored. Confirm with your passkey, on this \
                                   device, to let it back in.";
/// What a device's app draws as its person is asked to let it in.
pub(super) const ATTEMPT: [u8; 32] = [7; 32];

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

/// The whole of what a call was refused with.
fn whole(answered: Outcome) -> Refusal {
    let refused = answered.map(drop).unwrap_err();
    assert_eq!(refused.card(), None);
    refused.refusal().clone()
}

fn why_not<T>(refused: Result<T, Refusal>) -> Refusal {
    refused.map(drop).unwrap_err()
}

fn not_let_in(why: &Refusal) {
    let said = (why.class, why.reason.as_str());
    assert_eq!(said, (Class::Unauthenticated, "device_not_let_in"));
}

/// What a device's own document is as JSON.
fn plain(document: &wire::Value) -> Value {
    serde_json::from_str(&wire::write(document)).unwrap()
}

fn document(value: &Value) -> wire::Value {
    wire::read(value.to_string().as_bytes()).unwrap()
}

pub(super) fn proof_args(proof: &Proof) -> Value {
    json!({ "proof": plain(&proof.to_json()) })
}

/// A home whose directory has Alice and Bob.
pub(super) fn home_of_both() -> Home {
    let directory = Directory::holding(&[&alice(), &bob()]);
    home_with(None, directory, &[])
}

/// A session a device unlocked: whoever it is of, its token, and the lock
/// the device signed as it unlocked it.
pub(super) struct Unlocked {
    pub(super) caller: Caller,
    token: SessionToken,
    pub(super) lock: Proof,
}

impl Unlocked {
    fn session(&self) -> &Session {
        self.caller.session().unwrap()
    }
}

impl Home {
    /// `account`'s device says hello at `origin`, and proves its key.
    pub(super) async fn says_hello(
        &self,
        account: &Account,
        origin: &str,
        admission: Option<Admission>,
    ) -> Result<Greeted, Refusal> {
        let hello = account.device_hello(LAPTOP, admission);
        self.greets(account, origin, hello).await
    }

    /// The same, by the name `name`.
    pub(super) async fn says_hello_as(
        &self,
        account: &Account,
        name: &str,
    ) -> Result<Greeted, Refusal> {
        let hello = account.device_hello(name, None);
        self.greets(account, ORIGIN, hello).await
    }

    async fn greets(
        &self,
        account: &Account,
        origin: &str,
        hello: Hello,
    ) -> Result<Greeted, Refusal> {
        let devices = self.sanctum.devices();
        let asking = devices.hello(origin, Ingress::Loopback, hello)?;
        let answer = account.device_answers(asking.request(), None);
        devices.answer(asking, &answer).await
    }

    pub(super) async fn waits(&self, account: &Account) -> Waits {
        match self.says_hello(account, ORIGIN, None).await.unwrap() {
            Greeted::Waits(waits) => *waits,
            Greeted::LetIn(_) => panic!("nobody was asked"),
        }
    }

    /// `account`'s passkey signs, at the device that `waits`, that it is let in.
    pub(super) async fn confirms(
        &self,
        waits: &Waits,
        account: &Account,
    ) -> Result<LetIn, Refusal> {
        let devices = self.sanctum.devices();
        let asked = devices.asked(waits, ATTEMPT).await?;
        let signed = account.passkey_answers(&asked);
        devices.confirmed(waits, &signed).await
    }

    /// `account`'s device comes to `origin` with what it brings, and is let in by their
    /// passkey, there.
    pub(super) async fn brings(
        &self,
        account: &Account,
        origin: &str,
        admission: Option<Admission>,
    ) -> Result<LetIn, Refusal> {
        match self.says_hello(account, origin, admission).await? {
            Greeted::Waits(waits) => self.confirms(&waits, account).await,
            Greeted::LetIn(let_in) => Ok(*let_in),
        }
    }

    /// `account`'s device, let in by its person there: also one that was removed.
    pub(super) async fn lets_device_in(&self, account: &Account) -> LetIn {
        let waits = self.waits(account).await;
        self.confirms(&waits, account).await.unwrap()
    }

    /// `account`'s device connects at `origin` under `certificate`.
    async fn connects(
        &self,
        account: &Account,
        origin: &str,
        certificate: &Certificate,
    ) -> Result<LetIn, Refusal> {
        let devices = self.sanctum.devices();
        let client = certificate.terms().client_id.clone();
        let asked = devices.connect(
            origin,
            Ingress::Loopback,
            (&client, READS),
            certificate.clone(),
        );
        let proving = asked.await?;
        let proof = account.device_proves(proving.challenge());
        devices.proven(proving, &proof).await
    }

    async fn renews(&self, account: &Account, origin: &str, client: &Id) -> Result<LetIn, Refusal> {
        let devices = self.sanctum.devices();
        let proving = devices
            .renew(origin, Ingress::Loopback, (client, READS))
            .await?;
        let proof = account.device_proves(proving.challenge());
        devices.proven(proving, &proof).await
    }

    async fn unlock(&self, device: &Caller, args: Value) -> Outcome {
        call!(
            self,
            device,
            SessionUnlock,
            SessionHandlers::unlock,
            raw(args)
        )
    }

    pub(super) async fn lock(&self, caller: &Caller, proof: &Proof) -> Outcome {
        let args = raw(proof_args(proof));
        call!(self, caller, SessionLock, SessionHandlers::lock, args)
    }

    /// The challenge an unlock begins with.
    pub(super) async fn begins(&self, device: &Caller) -> Challenge {
        let begun = answer(self.unlock(device, json!({})).await);
        assert_eq!(begun.as_object().unwrap().len(), 1);
        Challenge::read(&document(&begun["challenge"])).unwrap()
    }

    /// The ticket for a session of its own that `account`'s `device` asks
    /// for, and the lock it signs meanwhile.
    async fn ticket(&self, device: &Caller, account: &Account) -> (Secret<String>, Proof) {
        let challenge = self.begins(device).await;
        let session = challenge.session().unwrap().to_string();
        let lock = account.device_locks(challenge.binding(), &session);
        let proof = proof_args(&account.device_proves(&challenge));
        let said = answer(self.unlock(device, proof).await);
        let now = self.clock.now().0;
        assert_eq!(said["ticketed"].as_object().unwrap().len(), 3);
        assert_eq!(said["ticketed"]["session_id"], json!(session));
        assert_eq!(said["ticketed"]["expires_at"], now + TICKET_LIFETIME_MS);
        let ticket = said["ticketed"]["ticket"].as_str().unwrap().to_owned();
        (Secret::new(ticket), lock)
    }

    async fn redeems_ticket(
        &self,
        ticket: &Secret<String>,
        origin: &str,
    ) -> Result<NewSession, Refusal> {
        let devices = self.sanctum.devices();
        devices.redeem(ticket, origin, Ingress::Loopback).await
    }

    pub(super) async fn unlocks(&self, device: &Caller, account: &Account) -> Unlocked {
        let (ticket, lock) = self.ticket(device, account).await;
        let opened = self.redeems_ticket(&ticket, ORIGIN).await.unwrap();
        Unlocked {
            caller: self.finds(&opened.token).await.unwrap(),
            token: opened.token,
            lock,
        }
    }

    async fn finds(&self, token: &SessionToken) -> Result<Caller, Refusal> {
        let people = self.sanctum.people();
        let found = people.session(token, ORIGIN, Ingress::Loopback).await;
        found.map(Caller::from)
    }

    /// A session of Alice's on a computer that she says isn't hers.
    async fn borrows(&self) -> (Session, SessionToken) {
        let people = self.sanctum.people().borrowing(true);
        let asked = people.challenge(ORIGIN).await.unwrap();
        let signed = SignInAnswer {
            signed: alice().passkey_signs(&asked.request),
            origin: ORIGIN.to_owned(),
            ingress: Ingress::Loopback,
        };
        let token = people.sign_in(signed).await.unwrap().token;
        let caller = self.finds(&token).await.unwrap();
        (caller.session().unwrap().clone(), token)
    }

    /// Whether `caller` may do anything.
    pub(super) async fn acts(&self, caller: &Caller) -> bool {
        self.probe(caller, raw(json!({}))).await.is_ok()
    }

    pub(super) async fn listed(&self, caller: &Caller) -> Value {
        self.listed_from(caller, json!({})).await
    }

    /// One page of it.
    pub(super) async fn listed_from(&self, caller: &Caller, args: Value) -> Value {
        let args = raw(args);
        let listed = call!(self, caller, SessionList, SessionHandlers::list, args);
        answer(listed)["listed"].clone()
    }

    pub(super) async fn asks_removal(&self, me: &Caller, args: RawCall) -> Outcome {
        call!(
            self,
            me,
            PairingRemove,
            PairingHandlers::remove / remove_repeat,
            args
        )
    }

    /// `caller` ends the session `session`.
    pub(super) async fn ends_session(&self, caller: &Caller, session: SessionId) -> Outcome {
        let args = raw(json!({ "session": session }));
        call!(self, caller, SessionEnd, SessionHandlers::end, args)
    }

    /// `me` asks that another place of theirs be signed out.
    pub(super) async fn asks_sign_out(&self, me: &Caller, args: RawCall) -> Outcome {
        call!(
            self,
            me,
            SessionRevoke,
            SessionHandlers::revoke / revoke_repeat,
            args
        )
    }

    /// The same of every place but the one they are at.
    pub(super) async fn asks_sign_out_elsewhere(&self, me: &Caller, args: RawCall) -> Outcome {
        call!(
            self,
            me,
            SessionRevokeOthers,
            SessionHandlers::revoke_others / revoke_others_repeat,
            args
        )
    }

    /// Signs `other`, a session of `me`'s, out, which `account`'s passkey signs for.
    pub(super) async fn signs_out_of(&self, me: &Caller, account: &Account, other: &Caller) {
        let args = json!({ "session": other.session().unwrap().id() });
        let card = asked(self.asks_sign_out(me, raw(args.clone())).await);
        answer(self.signs(me, account, card).await);
        let revoked = answer(self.asks_sign_out(me, with(card, args.clone())).await);
        assert_eq!(revoked, json!({ "revoked": args }));
    }

    /// Removes `account`'s device, which `me` signs for.
    pub(super) async fn removes_device(&self, me: &Caller, account: &Account) {
        let args = json!({ "device": account.device_kid() });
        let card = asked(self.asks_removal(me, raw(args.clone())).await);
        answer(self.signs(me, account, card).await);
        let removed = answer(self.asks_removal(me, with(card, args.clone())).await);
        assert_eq!(removed, json!({ "removed": args }));
    }

    /// Bob, whom `admin` invited, signed in.
    pub(super) async fn bob_comes(&self, admin: &Caller) -> Caller {
        let code = self.invites_bob(admin).await;
        let people = self.sanctum.people();
        let asked = people.challenge(ORIGIN).await.unwrap();
        let signed = SignInAnswer {
            signed: bob().passkey_signs(&asked.request),
            origin: ORIGIN.to_owned(),
            ingress: Ingress::Loopback,
        };
        let opened = people.join(signed, &Secret::new(code)).await.unwrap();
        self.finds(&opened.token).await.unwrap()
    }

    pub(super) async fn invites_bob(&self, admin: &Caller) -> String {
        let args = raw(json!({ "label": "Bob" }));
        let invited = call!(
            self,
            admin,
            InvitationCreate,
            InvitationHandlers::create,
            args
        );
        let code = &answer(invited)["invited"]["code"];
        code.as_str().unwrap().to_owned()
    }
}

pub(super) fn device_of(let_in: &LetIn) -> Caller {
    let_in.caller.clone().into()
}

fn certificate_of(let_in: &LetIn) -> Certificate {
    (**let_in.certificate.as_ref().expect("it was issued one")).clone()
}

#[tokio::test]
async fn a_device_is_let_in_by_a_passkey_there_with_a_certificate() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let waits = home.waits(&alice).await;
    let kid = alice.device_kid();
    assert_eq!(home.listed(&me).await["devices"], json!([]));

    home.clock.advance_ms(MINUTE_MS);
    let let_in = home.confirms(&waits, &alice).await.unwrap();
    let now = home.clock.now().0;

    // The certificate is the home's word of this device, here, for an hour.
    let certificate = certificate_of(&let_in);
    let terms = certificate.terms();
    let mine = answer(call!(
        home,
        &me,
        AthanorGet,
        AthanorHandlers::get,
        raw(json!({}))
    ));
    let athanor = mine["athanor"]["athanor"].as_str().unwrap();
    assert_eq!(terms.kid, kid);
    assert_eq!(terms.client_id.as_str(), format!("pcl_{}", kid.hex()));
    assert_eq!(
        terms.identifier,
        Identifier::parse(&alice.identifier).unwrap()
    );
    assert_eq!(terms.athanor.as_str(), athanor);
    assert_eq!(terms.audience.as_str(), ORIGIN);
    assert_eq!((terms.not_before, terms.expires_at), (now, now + HOUR_MS));
    assert_eq!(let_in.standing.client_id, terms.client_id);
    assert_eq!(let_in.standing.athanor, terms.athanor);
    assert_eq!(let_in.standing.expires_at, terms.expires_at);

    // It acts as its person, in no session, and is among their devices.
    let device = device_of(&let_in);
    assert_eq!(person_of(&device), person_of(&me));
    assert!(device.session().is_none() && home.acts(&device).await);
    let mine = json!([{
        "at": now, "device": kid, "here_at": now, "name": LAPTOP, "state": "admitted",
    }]);
    assert_eq!(home.listed(&me).await["devices"], mine);

    // It connects again under that certificate, and no longer than it lasts.
    let again = home.connects(&alice, ORIGIN, &certificate).await.unwrap();
    assert!(again.certificate.is_none());
    assert_eq!(again.standing, let_in.standing);
    home.clock.advance_ms(HOUR_MS);
    assert!(!home.acts(&device).await && !home.acts(&device_of(&again)).await);
    let late = why_not(home.connects(&alice, ORIGIN, &certificate).await);
    assert_eq!(late.class, Class::Stale);
}

#[tokio::test]
async fn a_device_connects_under_the_last_certificate_it_was_issued_and_renews_by_its_key() {
    let home = home();
    home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&alice).await;
    let first = certificate_of(&let_in);
    let client = first.terms().client_id.clone();

    // At another address it is given one of that address, and the one
    // before it is good no more.
    let elsewhere = why_not(home.connects(&alice, ELSEWHERE, &first).await);
    assert_eq!(elsewhere.class, Class::Stale);
    let moved = home.renews(&alice, ELSEWHERE, &client).await.unwrap();
    let second = certificate_of(&moved);
    assert_eq!(second.terms().audience.as_str(), ELSEWHERE);
    assert!(home.connects(&alice, ELSEWHERE, &second).await.is_ok());
    let stale = why_not(home.connects(&alice, ORIGIN, &first).await);
    assert_eq!(stale, elsewhere);

    // Another opening of the home signs with a key of its own.
    let other = self::home();
    other.alice().await;
    let foreign = certificate_of(&other.lets_device_in(&alice).await);
    home.renews(&alice, ORIGIN, &client).await.unwrap();
    let foreign = why_not(home.connects(&alice, ORIGIN, &foreign).await);
    assert_eq!(foreign, stale);

    // A certificate is no proof: its device's key is, over the challenge of
    // this very connection.
    let devices = home.sanctum.devices();
    let asks = || devices.renew(ORIGIN, Ingress::Loopback, (&client, READS));
    let (one, two) = (asks().await.unwrap(), asks().await.unwrap());
    let of_two = alice.device_proves(two.challenge());
    not_let_in(&why_not(devices.proven(one, &of_two).await));
    let forged = bob().device_proves(two.challenge());
    not_let_in(&why_not(devices.proven(two, &forged).await));
    let late = asks().await.unwrap();
    let proof = alice.device_proves(late.challenge());
    home.clock.advance_ms(MINUTE_MS);
    not_let_in(&why_not(devices.proven(late, &proof).await));
    // A proof to renew is none to connect.
    let current = certificate_of(&home.renews(&alice, ORIGIN, &client).await.unwrap());
    let renewing = asks().await.unwrap();
    let connecting = devices.connect(ORIGIN, Ingress::Loopback, (&client, READS), current);
    let proof = alice.device_proves(renewing.challenge());
    not_let_in(&why_not(
        devices.proven(connecting.await.unwrap(), &proof).await,
    ));
}

/// A device nobody knows, one that said hello, one that was removed and one of
/// somebody else's are refused by one and the same refusal, over a channel
/// and to a person who names one. Only one that was removed is told so itself,
/// as it says hello and proves its key.
#[tokio::test]
async fn nobody_learns_why_a_device_is_none_of_theirs() {
    let home = home_of_both();
    let me = home.alice().await;
    let bob_here = home.bob_comes(&me).await;
    let (alice, bob) = (alice(), bob());
    let devices = home.sanctum.devices();
    let client = |account: &Account| {
        let name = format!("pcl_{}", account.device_kid().hex());
        Id::parse(&name).unwrap()
    };
    let renews = |client: Id| {
        let devices = home.sanctum.devices();
        async move {
            why_not(
                devices
                    .renew(ORIGIN, Ingress::Loopback, (&client, READS))
                    .await,
            )
        }
    };
    // Named by a person: what `caller` is told of `device`.
    let told = |caller: &Caller, device: Value| {
        let (home, caller) = (&home, caller.clone());
        async move {
            // Nobody is asked to sign for what is not there.
            let named = json!({ "device": device });
            whole(home.asks_removal(&caller, raw(named)).await)
        }
    };

    // Unknown.
    let unknown = renews(client(&alice)).await;
    not_let_in(&unknown);
    assert_eq!(renews(Id::parse("pcl_anything").unwrap()).await, unknown);
    let kid = json!(alice.device_kid());
    let nothing = told(&me, kid.clone()).await;
    let said = (nothing.class, nothing.reason.as_str());
    assert_eq!(said, (Class::NotFound, "device_not_found"));
    assert_eq!(told(&me, json!("no key's id")).await, nothing);

    // It said hello. Nobody has shown whose it is, hers as little as anybody's.
    let waits = home.waits(&alice).await;
    assert_eq!(renews(client(&alice)).await, unknown);
    assert_eq!(told(&me, kid.clone()).await, nothing);

    // Let in: to anyone else it is there no more than it was.
    let let_in = home.confirms(&waits, &alice).await.unwrap();
    assert_eq!(told(&bob_here, kid.clone()).await, nothing);
    // Bob's device with Alice's certificate, and one that names hers.
    let hers = certificate_of(&let_in);
    let as_bobs = devices
        .connect(
            ORIGIN,
            Ingress::Loopback,
            (&client(&bob), READS),
            hers.clone(),
        )
        .await;
    assert_eq!(why_not(as_bobs), unknown);
    assert_eq!(
        why_not(home.connects(&bob, ORIGIN, &hers).await),
        unknown,
        "her certificate is no proof of his key"
    );

    // Removed.
    home.removes_device(&me, &alice).await;
    assert_eq!(renews(client(&alice)).await, unknown);
    assert_eq!(why_not(home.connects(&bob, ORIGIN, &hers).await), unknown);
    assert_eq!(why_not(home.connects(&alice, ORIGIN, &hers).await), unknown);
    assert_eq!(home.waits(&alice).await.message, NO_LONGER);
    assert_eq!(told(&bob_here, kid).await, nothing);
}

/// Every row that the home keeps in its file, by table.
fn kept(home: &Home) -> Vec<Vec<(String, String)>> {
    let (folder, _) = home.file.as_ref().unwrap();
    let asks = |sql: &str| arca::testkit::read_by_hand(&folder.0, sql);
    let tables = asks("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name");
    let rows = tables.iter().flat_map(|table| {
        let (_, name) = &table[0];
        asks(&format!(
            "SELECT '{name}' AS kept_in, * FROM {name} ORDER BY 2"
        ))
    });
    rows.collect()
}

/// A hello proves a key. It says nothing of whose that is: nothing is written for it,
/// no account is read, nobody is told, and what it brought is unspent. Whatever it
/// brought and whoever's it is, it hears the same, but for a device that was let in
/// here before.
#[tokio::test]
async fn a_hello_proves_a_key_and_leaves_everything_as_it_was() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let code = home.invites_bob(&me).await;
    let (removed, suspended) = (alice().at_device(2), alice().at_device(3));
    for known in [&removed, &suspended] {
        drop(home.lets_device_in(known).await);
    }
    home.removes_device(&me, &removed).await;
    let (folder, _) = home.file.as_ref().unwrap();
    let out = format!(
        "UPDATE sanctum_devices SET state = 'suspended' WHERE device_kid = '{}'",
        suspended.device_kid()
    );
    arca::testkit::by_hand(&folder.0, &out);

    let held = kept(&home);
    home.directory.asked();
    let invitation = || Some(Admission::Invitation(Secret::new(code.clone())));
    let setup = || Some(Admission::Setup(Secret::new("0".repeat(64))));
    for (account, brought, told) in [
        (alice(), None, NEW_HERE),
        (bob(), None, NEW_HERE),
        (bob(), invitation(), NEW_HERE),
        (bob(), setup(), NEW_HERE),
        (removed, None, NO_LONGER),
        (suspended, None, RESTORED),
    ] {
        let Ok(Greeted::Waits(waits)) = home.says_hello(&account, ORIGIN, brought).await else {
            panic!("{told}")
        };
        assert_eq!(waits.message, told);
        assert!(waits.message.chars().count() <= prima::device::MAX_SAID_CHARS);
        // Nor does what it asks its person to sign.
        let asked = home.sanctum.devices().asked(&waits, ATTEMPT).await.unwrap();
        let out = matches!(asked.purpose, Purpose::LetIn { removed: true, .. });
        assert_eq!(out, told == NO_LONGER);
    }
    assert_eq!(kept(&home), held);
    assert!(home.directory.asked().is_empty(), "no account was read");

    // A key that is not proved hears nothing at all.
    let devices = home.sanctum.devices();
    let hello = alice().device_hello(LAPTOP, None);
    let asking = devices.hello(ORIGIN, Ingress::Loopback, hello).unwrap();
    let forged = bob().device_answers(asking.request(), None);
    not_let_in(&why_not(devices.answer(asking, &forged).await));
}

/// Names a card could not show its person, by which nothing would be signed
/// for: one that is read in another order than it is written, one with a
/// control character, one of nothing and one too long.
fn unshowable() -> [String; 4] {
    let hidden = |c| format!("lap{c}top");
    [
        hidden('\u{202e}'),
        hidden('\u{85}'),
        String::new(),
        "a".repeat(65),
    ]
}

/// A device is held to a name its person can be shown wherever it says one:
/// as it is new here, while it waits to be let in,
/// once it is let in, once it was removed and once it is let back in. It is
/// told one and the same thing, and nothing of it changes.
#[tokio::test]
async fn a_device_calls_itself_nothing_that_cannot_be_shown() {
    let home = home();
    let alice = alice();
    let refuses = async |when: &str| {
        for name in unshowable() {
            let why = why_not(home.says_hello_as(&alice, &name).await);
            let said = (why.class, why.reason.as_str(), why.stage);
            let named = (
                Class::InvalidArgument,
                "device_name_not_shown",
                Stage::Handler,
            );
            assert_eq!(said, named, "{when}: {name:?}");
        }
    };
    refuses("nobody is here").await;
    // So nobody began here: whoever comes next is the first.
    let me = home.alice().await;
    refuses("nobody knows it").await;

    let waits = home.waits(&alice).await;
    refuses("it waits").await;

    let device = device_of(&home.confirms(&waits, &alice).await.unwrap());
    let listed = home.listed(&me).await;
    refuses("it is let in").await;
    assert_eq!(home.listed(&me).await, listed);
    assert!(home.acts(&device).await);

    home.removes_device(&me, &alice).await;
    refuses("it was removed").await;
    drop(home.lets_device_in(&alice).await);
    let listed = home.listed(&me).await;
    refuses("it is let back in").await;
    assert_eq!(home.listed(&me).await, listed);

    // Nor does its first message read, before anyone looks at whose it is.
    for name in unshowable() {
        let hello = FromDevice::Hello(Box::new(alice.device_hello(&name, None)));
        let sent = hello.to_json(&|_| panic!("it brings nothing"));
        let why = FromDevice::read(&sent).map(drop).unwrap_err();
        let named = prima::identity::grammar::Invalid::InvalidField("display_name".into());
        assert_eq!(why, named.into(), "{name:?}");
    }
    // One in another script is a name as any is.
    let greeted = home.says_hello_as(&alice, "المحمول").await;
    assert!(matches!(greeted, Ok(Greeted::LetIn(_))));
    // Its person knows it by the one they let it in by, and is told both.
    let device = home.listed(&me).await["devices"][0].clone();
    assert_eq!(
        (&device["name"], &device["calls_itself"]),
        (&json!(LAPTOP), &json!("المحمول"))
    );
}

/// Whoever has a person's device cannot keep them from removing it, by the
/// name it says to a home that let it in.
#[tokio::test]
async fn no_name_a_device_says_keeps_it_from_being_removed() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    let listed = home.listed(&me).await;
    for name in unshowable().iter().rev() {
        drop(home.says_hello_as(&alice, name).await);
    }
    // Nor by a new name while its person is about to sign.
    let named = json!({ "device": alice.device_kid() });
    let card = asked(home.asks_removal(&me, raw(named.clone())).await);
    drop(home.says_hello_as(&alice, &unshowable()[0]).await);
    assert_eq!(home.listed(&me).await, listed);
    let shown = home.card(&me, card).await;
    let facts: Vec<_> = shown.facts.iter().map(|fact| fact.value.as_str()).collect();
    assert!(facts.contains(&LAPTOP), "{facts:?}");
    drop(home.says_hello_as(&alice, "another").await.unwrap());
    answer(home.signs(&me, &alice, card).await);
    let removed = answer(home.asks_removal(&me, with(card, named.clone())).await);
    assert_eq!(removed, json!({ "removed": named }));
    assert!(!home.acts(&device).await);
    assert_eq!(home.waits(&alice).await.message, NO_LONGER);
}

/// A device's own name is no part of what decides whether it goes: where the
/// row has one that cannot be shown, its person signs by its key.
#[tokio::test]
async fn a_device_of_a_name_that_cannot_be_shown_is_removed_by_its_key() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    let (folder, _) = home.file.as_ref().unwrap();
    let sql = "UPDATE sanctum_devices SET name = 'lap' || char(8238) || 'top'";
    arca::testkit::by_hand(&folder.0, sql);
    let kid = alice.device_kid();
    let card = asked(home.asks_removal(&me, raw(json!({ "device": kid }))).await);
    let shown = home.card(&me, card).await;
    let facts: Vec<_> = shown.facts.iter().map(|fact| fact.value.clone()).collect();
    assert_eq!(facts, [prima::device::shown_code(&kid), kid.to_string()]);
    home.removes_device(&me, &alice).await;
    assert!(!home.acts(&device).await);
}

#[tokio::test]
async fn removing_a_device_ends_all_it_had_and_letting_it_back_in_gives_none_of_it_back() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&alice).await;
    let (device, certificate) = (device_of(&let_in), certificate_of(&let_in));
    let unlocked = home.unlocks(&device, &alice).await;
    let gate = home.sanctum.gate();
    let subject = || RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let stream = gate.open::<SystemCards>(&device, subject()).await.unwrap();
    assert_eq!(
        stream.ends().at,
        Some(let_in.caller.device().unwrap().expires_at())
    );
    let admitted = gate.admit::<Probe>(&device, raw(json!({}))).await.unwrap();
    let admitted = Arc::new(admitted);
    assert_eq!(enters(&home, &admitted).await, Ok(()));
    let (ticket, _) = home.ticket(&device, &alice).await;

    home.removes_device(&me, &alice).await;
    let connection = let_in.caller.device().unwrap();
    assert!(connection.revoked().is_cancelled() && stream.revoked().is_cancelled());
    assert!(unlocked.session().revoked().is_cancelled());
    assert_eq!(
        enters(&home, &admitted).await,
        Err("right_ended".to_owned())
    );
    assert!(!home.acts(&device).await && !home.acts(&unlocked.caller).await);
    assert!(home.finds(&unlocked.token).await.is_err());
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());
    not_let_in(&why_not(
        home.sanctum.devices().refresh(&let_in.caller).await,
    ));
    not_let_in(&why_not(home.connects(&alice, ORIGIN, &certificate).await));
    // The session its person signed in by goes on.
    assert!(home.acts(&me).await);

    home.clock.advance_ms(1);
    drop(home.lets_device_in(&alice).await);
    assert!(!home.acts(&device).await && !home.acts(&unlocked.caller).await);
    assert_eq!(
        enters(&home, &admitted).await,
        Err("right_ended".to_owned())
    );
    let old = why_not(home.connects(&alice, ORIGIN, &certificate).await);
    assert_eq!(old.class, Class::Stale);
    let client = certificate.terms().client_id.clone();
    let renewed = home.renews(&alice, ORIGIN, &client).await.unwrap();
    assert!(home.acts(&device_of(&renewed)).await);
}

#[tokio::test]
async fn a_device_whose_row_says_it_is_out_does_nothing_though_nobody_was_told() {
    let home = home_in_a_file();
    home.alice().await;
    let let_in = home.lets_device_in(&alice()).await;
    let device = device_of(&let_in);
    assert!(home.acts(&device).await);
    let (folder, _) = home.file.as_ref().unwrap();
    let sql = "UPDATE sanctum_devices SET state = 'removed'";
    arca::testkit::by_hand(&folder.0, sql);
    assert!(!let_in.caller.device().unwrap().revoked().is_cancelled());
    assert!(!home.acts(&device).await);
    not_let_in(&why_not(
        home.sanctum.devices().refresh(&let_in.caller).await,
    ));
}

/// A row that cannot be read says nothing of whose right has ended.
#[tokio::test]
async fn a_right_that_cannot_be_read_is_not_told_as_one_that_ended() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let admitted = Arc::new(gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap());
    assert_eq!(enters(&home, &admitted).await, Ok(()));
    let (folder, _) = home.file.as_ref().unwrap();
    let sql = "PRAGMA ignore_check_constraints = 1; UPDATE sanctum_people SET paused = 9";
    arca::testkit::by_hand(&folder.0, sql);
    let why = enters(&home, &admitted).await.unwrap_err();
    assert_eq!(why, "store_corrupt");
}

#[tokio::test]
async fn a_change_of_a_device_is_signed_for_and_told_again_under_its_key() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let device = alice.device_kid();
    let named = || json!({ "device": device });
    drop(home.lets_device_in(&alice).await);

    let signed = async |card: CardId| answer(home.signs(&me, &alice, card).await);
    let again = |key: &str, card: Option<CardId>| RawCall {
        confirmation: card,
        ..keyed(key, named())
    };
    let card = asked(home.asks_removal(&me, again("r", None)).await);
    let to_remove = card;
    // Nothing is taken away before it is signed for.
    assert_eq!(home.listed(&me).await["devices"][0]["state"], "admitted");
    signed(card).await;
    for _ in 0..2 {
        let removed = answer(home.asks_removal(&me, again("r", Some(card))).await);
        assert_eq!(removed, json!({ "removed": named() }));
    }
    drop(home.lets_device_in(&alice).await);
    let gone = home.asks_removal(&me, again("r", Some(to_remove))).await;
    assert_eq!(why(gone).0, Class::Uncertain);
    assert_eq!(home.listed(&me).await["devices"][0]["state"], "admitted");
}

/// Alice's passkey let her device in. Once her account lists that passkey no
/// more, the device is let in no more either, by the home's next reading.
#[tokio::test]
async fn a_device_ends_with_the_passkey_that_let_it_in() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&alice).await;
    let (device, certificate) = (device_of(&let_in), certificate_of(&let_in));
    let unlocked = home.unlocks(&device, &alice).await;
    home.directory
        .serve(&alice.identifier, alice.without_its_passkey());
    // Nobody has read it yet.
    assert!(home.acts(&device).await && home.acts(&unlocked.caller).await);

    // The device's own connection is what has the home read it.
    not_let_in(&why_not(home.connects(&alice, ORIGIN, &certificate).await));
    assert!(!home.acts(&device).await && !home.acts(&unlocked.caller).await);
    assert!(let_in.caller.device().unwrap().revoked().is_cancelled());
    let client = &certificate.terms().client_id;
    not_let_in(&why_not(home.renews(&alice, ORIGIN, client).await));
    // So does the session that her passkey opened at a browser.
    assert!(!home.acts(&me).await);
    // It says hello as any that is let in no more, and a passkey that is gone from
    // her account lets nothing in.
    let waits = home.waits(&alice).await;
    assert_eq!(waits.message, NO_LONGER);
    let refused = why_not(home.confirms(&waits, &alice).await);
    assert_eq!(refused.reason.as_str(), "signature_refused");
}

/// While the directory cannot be read, what was read lately stands, however
/// often anyone comes meanwhile.
#[tokio::test]
async fn an_account_nobody_can_read_is_believed_only_so_long() {
    let home = home();
    home.alice().await;
    let alice = alice();
    let first = home.lets_device_in(&alice).await;
    let client = certificate_of(&first).terms().client_id.clone();
    home.directory.reachable(false);
    for _ in 0..3 {
        home.clock.advance_ms(7 * HOUR_MS);
        assert!(home.renews(&alice, ORIGIN, &client).await.is_ok());
        assert!(home.signs_in(&alice).await.is_ok());
    }
    home.clock.advance_ms(7 * HOUR_MS);
    let unread = why_not(home.renews(&alice, ORIGIN, &client).await);
    assert_eq!(unread.class, Class::Unavailable);
    assert_eq!(why_not(home.signs_in(&alice).await), unread);
    // Read again, it stands again.
    home.directory.reachable(true);
    assert!(home.renews(&alice, ORIGIN, &client).await.is_ok());
    home.directory.reachable(false);
    home.clock.advance_ms(23 * HOUR_MS);
    assert!(home.renews(&alice, ORIGIN, &client).await.is_ok());
}

#[tokio::test]
async fn a_device_opens_one_session_with_one_ticket() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    let now = home.clock.now().0;

    let challenge = home.begins(&device).await;
    let binding = challenge.binding().clone();
    assert_eq!(binding.home.as_str(), ORIGIN);
    assert_eq!(challenge.expires_at(), Some(now + MINUTE_MS));
    let proof = proof_args(&alice.device_proves(&challenge));
    let refused = at(Class::Unauthenticated, "proof_refused", Stage::Handler);
    let said = answer(home.unlock(&device, proof.clone()).await);
    let ticket = said["ticketed"]["ticket"].as_str().unwrap();
    // Neither the proof nor the ticket does anything twice.
    assert_eq!(why(home.unlock(&device, proof.clone()).await), refused);
    let ticket = Secret::new(ticket.to_owned());
    let opened = home.redeems_ticket(&ticket, ORIGIN).await.unwrap();
    assert_eq!(opened.expires_at.0, now + SESSION_LIFETIME_MS);
    let used = why_not(home.redeems_ticket(&ticket, ORIGIN).await);
    assert_eq!(
        (used.class, used.reason.as_str()),
        (Class::Unauthenticated, "ticket_refused")
    );
    // The browser has the session the device was told of, and its lock is of.
    let caller = home.finds(&opened.token).await.unwrap();
    assert_eq!(
        json!(caller.session().unwrap().id()),
        said["ticketed"]["session_id"]
    );
    assert_eq!(person_of(&caller), person_of(&me));
    assert!(home.acts(&caller).await);

    // A ticket at another address, after its time, or that is none, is
    // refused alike.
    let (ticket, _) = home.ticket(&device, &alice).await;
    assert_eq!(why_not(home.redeems_ticket(&ticket, ELSEWHERE).await), used);
    assert_eq!(why_not(home.redeems_ticket(&ticket, ORIGIN).await), used);
    let (ticket, _) = home.ticket(&device, &alice).await;
    home.clock.advance_ms(TICKET_LIFETIME_MS);
    assert_eq!(why_not(home.redeems_ticket(&ticket, ORIGIN).await), used);
    for none in ["", "no ticket", &"A".repeat(43)] {
        let none = Secret::new(none.to_owned());
        assert_eq!(why_not(home.redeems_ticket(&none, ORIGIN).await), used);
    }

    // A challenge is good for one try, the last one alone, and its time.
    let challenge = home.begins(&device).await;
    let forged = proof_args(&bob().device_proves(&challenge));
    assert_eq!(why(home.unlock(&device, forged).await), refused);
    let true_one = proof_args(&alice.device_proves(&challenge));
    assert_eq!(why(home.unlock(&device, true_one).await), refused);
    let earlier = home.begins(&device).await;
    drop(home.begins(&device).await);
    let earlier = proof_args(&alice.device_proves(&earlier));
    assert_eq!(why(home.unlock(&device, earlier).await), refused);
    let late = home.begins(&device).await;
    home.clock.advance_ms(MINUTE_MS);
    let late = proof_args(&alice.device_proves(&late));
    assert_eq!(why(home.unlock(&device, late).await), refused);

    // What is no proof does not read, and a session unlocks nothing.
    let no_proof = json!({ "proof": { "protocol": "cyfr-device-proof/v1" } });
    let unread = why(home.unlock(&device, no_proof).await);
    assert_eq!(unread.0, Class::InvalidArgument);
    let by_session = why(home.unlock(&me, json!({})).await);
    assert_eq!(
        by_session,
        at(Class::Forbidden, "not_a_device", Stage::Handler)
    );
}

#[tokio::test]
async fn an_unlocked_session_goes_on_only_while_its_device_is_there() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let devices = home.sanctum.devices();
    let let_in = home.lets_device_in(&alice).await;
    let device = device_of(&let_in);
    let unlocked = home.unlocks(&device, &alice).await;
    let start = home.clock.now().0;

    // It moves each time the device is seen to stand, for whoever holds it.
    for _ in 0..4 {
        home.clock.advance_ms(SESSION_LIFETIME_MS / 2);
        devices.refresh(&let_in.caller).await.unwrap();
        let until = home.clock.now().0 + SESSION_LIFETIME_MS;
        assert_eq!(unlocked.session().expires_at().0, until);
        assert!(home.acts(&unlocked.caller).await);
    }
    // Its person's other session does not.
    assert!(me.session().unwrap().expires_at().0 > start + 24 * HOUR_MS);

    // Once its time has come it is over, and nothing has it go on again.
    home.clock.advance_ms(SESSION_LIFETIME_MS);
    devices.refresh(&let_in.caller).await.unwrap();
    assert!(!home.acts(&unlocked.caller).await);
    assert!(home.finds(&unlocked.token).await.is_err());
    let another = home.unlocks(&device, &alice).await;
    assert!(home.acts(&another.caller).await);

    // No session goes on past the certificate its device stands under.
    let end = let_in.caller.device().unwrap().expires_at().0;
    let left = end - home.clock.now().0;
    home.clock.advance_ms(left - 10_000);
    let last = home.unlocks(&device, &alice).await;
    assert_eq!(last.session().expires_at().0, end);
    devices.refresh(&let_in.caller).await.unwrap();
    assert_eq!(last.session().expires_at().0, end);
    home.clock.advance_ms(10_000);
    not_let_in(&why_not(devices.refresh(&let_in.caller).await));
    assert!(!home.acts(&last.caller).await);

    // A person in a session of their own refreshes nothing.
    let people = home.sanctum.people();
    let (_, token) = home.signs_in(&alice).await.unwrap();
    let person: PersonCaller = people
        .session(&token, ORIGIN, Ingress::Loopback)
        .await
        .unwrap();
    not_let_in(&why_not(devices.refresh(&person).await));
}

/// On a computer that whoever signs in says isn't theirs, a session goes on while a
/// page of it is heard of, for ten minutes after that, and for four hours in all.
/// *Security* says that of it, and of no other.
#[tokio::test]
async fn a_session_on_a_borrowed_computer_ends_with_its_last_page() {
    let home = home();
    let me = home.alice().await;
    let people = || home.sanctum.people();
    let is_open = async |session: &Session| people().is_open(session).await.unwrap();
    let (away, whole) = (10 * MINUTE_MS, 4 * HOUR_MS);

    // Nobody hears of a page of it.
    let (session, token) = home.borrows().await;
    let start = home.clock.now().0;
    assert_eq!(session.expires_at().0, start + away);
    let listed = home.listed(&me).await["sessions"].clone();
    for of in listed.as_array().unwrap() {
        let is_it = of["session"] == json!(session.id());
        let at_latest = is_it.then(|| json!(start + whole));
        assert_eq!(of.get("at_latest"), at_latest.as_ref());
    }
    home.clock.advance_ms(away - 1);
    assert!(home.finds(&token).await.is_ok());
    home.clock.advance_ms(1);
    assert!(home.finds(&token).await.is_err());
    is_open(&session).await;
    assert!(home.finds(&token).await.is_err(), "it is over for good");

    // While one is open it goes on, which is written once a minute at the most.
    let (session, token) = home.borrows().await;
    let start = home.clock.now().0;
    home.clock.advance_ms(MINUTE_MS - 1);
    is_open(&session).await;
    assert_eq!(session.expires_at().0, start + away);
    while home.clock.now().0 < start + whole - 2 * MINUTE_MS {
        home.clock.advance_ms(MINUTE_MS);
        is_open(&session).await;
        assert!(home.finds(&token).await.is_ok());
        let ends = session.expires_at().0 - start;
        assert!(ends <= whole, "{ends}");
    }
    home.clock.advance_ms(2 * MINUTE_MS);
    is_open(&session).await;
    assert!(home.finds(&token).await.is_err());

    // Any other has its own time from the beginning.
    let own = me.session().unwrap();
    let until = own.expires_at();
    is_open(own).await;
    assert_eq!(own.expires_at(), until);
}

/// A session that goes on with a page or a device is over once it was signed out or its
/// time has come, though that still speaks: also once the home was opened again, when its
/// row alone says so.
#[tokio::test]
async fn a_session_that_is_over_is_so_after_the_home_was_opened_again() {
    for how in ["signed out", "borrowed", "unlocked"] {
        let home = home_in_a_file();
        home.alice().await;
        let (people, devices) = (home.sanctum.people(), home.sanctum.devices());
        let token = if how == "unlocked" {
            let let_in = home.lets_device_in(&alice()).await;
            let unlocked = home.unlocks(&device_of(&let_in), &alice()).await;
            home.clock.advance_ms(SESSION_LIFETIME_MS);
            devices.refresh(&let_in.caller).await.unwrap();
            unlocked.token
        } else {
            let (session, token) = home.borrows().await;
            let passed = if how == "borrowed" { 10 } else { 2 };
            home.clock.advance_ms(passed * MINUTE_MS);
            if how == "signed out" {
                people.sign_out(&token, ORIGIN).await.unwrap();
            }
            people.is_open(&session).await.unwrap();
            token
        };
        let at = home.clock.now().0;
        drop((people, devices));
        let home = home_of(Some(restore::closed(home).await));
        home.clock.advance_ms(at - home.clock.now().0);
        assert!(home.finds(&token).await.is_err(), "{how}");
    }
}

/// Where the home's clock is put back, such a session is over for good once it is looked
/// at, whether its page is open or not, since by that clock it would go on for longer than
/// was said: also where the home is opened again before that time comes round. A step of
/// less than a minute is let be.
#[tokio::test]
async fn a_borrowed_session_does_not_last_longer_by_a_clock_that_is_put_back() {
    for speaks in [false, true] {
        let home = home_in_a_file();
        home.alice().await;
        home.clock.advance_ms(3 * HOUR_MS);
        let people = home.sanctum.people();
        let (session, token) = home.borrows().await;
        home.clock.set_back_ms(MINUTE_MS - 1);
        people.is_open(&session).await.unwrap();
        assert!(home.finds(&token).await.is_ok());
        home.clock.set_back_ms(HOUR_MS);
        if speaks {
            people.is_open(&session).await.unwrap();
        } else {
            assert!(home.finds(&token).await.is_err());
        }
        assert!(session.revoked().is_cancelled());
        home.clock.advance_ms(HOUR_MS);
        assert!(home.finds(&token).await.is_err(), "it is over for good");
        let at = home.clock.now().0;
        drop(people);
        let home = home_of(Some(restore::closed(home).await));
        home.clock.advance_ms(at - home.clock.now().0);
        assert!(home.finds(&token).await.is_err(), "its row says so");
    }
}

#[tokio::test]
async fn a_lock_ends_the_one_session_it_was_signed_for() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&alice).await;
    let device = device_of(&let_in);
    let one = home.unlocks(&device, &alice).await;
    let two = home.unlocks(&device, &alice).await;
    let locked = json!({ "locked": {} });

    assert_eq!(answer(home.lock(&device, &one.lock).await), locked);
    assert!(one.session().revoked().is_cancelled());
    assert!(!home.acts(&one.caller).await && home.finds(&one.token).await.is_err());
    assert!(home.acts(&two.caller).await);
    // The same lock again ends nothing else, and is answered the same.
    assert_eq!(answer(home.lock(&device, &one.lock).await), locked);
    assert!(home.acts(&two.caller).await);

    // A session it did not unlock is let be, and it is not told of it. Nor
    // of one that never was.
    let binding = two.lock.challenge().binding().clone();
    let own = me.session().unwrap().id().to_string();
    for session in [
        own.as_str(),
        "ses_01a09fee-045b-770b-b745-a62792bb8798",
        "ses_1",
    ] {
        let lock = alice.device_locks(&binding, session);
        assert_eq!(answer(home.lock(&device, &lock).await), locked);
    }
    assert!(home.acts(&me).await && home.acts(&two.caller).await);

    // A lock another key signed, one for another home, an unlock's proof and
    // a call that is no device's lock nothing.
    let refused = at(Class::Unauthenticated, "proof_refused", Stage::Handler);
    let session = two.session().id().to_string();
    let forged = bob().device_locks(&binding, &session);
    assert_eq!(why(home.lock(&device, &forged).await), refused);
    let elsewhere = Binding {
        home: prima::identity::grammar::Home::parse(ELSEWHERE).unwrap(),
        ..binding
    };
    let elsewhere = alice.device_locks(&elsewhere, &session);
    assert_eq!(why(home.lock(&device, &elsewhere).await), refused);
    let unlocking = alice.device_proves(&home.begins(&device).await);
    assert_eq!(why(home.lock(&device, &unlocking).await), refused);
    let by_session = at(Class::Forbidden, "not_a_device", Stage::Handler);
    assert_eq!(why(home.lock(&me, &two.lock).await), by_session);
    assert!(home.acts(&two.caller).await);

    // One signed before the browser came retires what waits for it: the
    // challenge, and the ticket.
    let challenge = home.begins(&device).await;
    let session = challenge.session().unwrap().to_string();
    let lock = alice.device_locks(challenge.binding(), &session);
    assert_eq!(answer(home.lock(&device, &lock).await), locked);
    let proof = proof_args(&alice.device_proves(&challenge));
    assert_eq!(why(home.unlock(&device, proof).await), refused);
    let (ticket, lock) = home.ticket(&device, &alice).await;
    assert_eq!(answer(home.lock(&device, &lock).await), locked);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());

    // Whoever holds the device locks it over another connection as well.
    let again = home
        .connects(&alice, ORIGIN, &certificate_of(&let_in))
        .await
        .unwrap();
    assert_eq!(
        answer(home.lock(&device_of(&again), &two.lock).await),
        locked
    );
    assert!(!home.acts(&two.caller).await);
}

/// Nothing in the home's file says what waits to be unlocked. A lock that ends
/// it has a decision of its own all the same, however many calls its device
/// made before. Where that cannot be written what waits is not ended, by a lock
/// or with its device.
#[tokio::test]
async fn what_waits_to_be_unlocked_ends_with_a_decision_or_not_at_all() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    let locked = json!({ "locked": {} });
    let (ticket, lock) = home.ticket(&device, &alice).await;
    let never = alice.device_locks(lock.challenge().binding(), "ses_1");
    for _ in 0..=100 {
        assert_eq!(answer(home.lock(&device, &never).await), locked);
    }
    home.writes_decisions(false);
    assert!(home.lock(&device, &lock).await.is_err());
    home.writes_decisions(true);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_ok());

    let before = home.last().await;
    let (ticket, lock) = home.ticket(&device, &alice).await;
    assert_eq!(answer(home.lock(&device, &lock).await), locked);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());
    let challenge = home.begins(&device).await;
    let session = challenge.session().unwrap().to_string();
    let lock = alice.device_locks(challenge.binding(), &session);
    assert_eq!(answer(home.lock(&device, &lock).await), locked);
    // It is gone, and nothing is taken by asking again.
    assert_eq!(answer(home.lock(&device, &lock).await), locked);
    let locks = testing::decisions(&home.sanctum, before).await;
    let locks = locks.iter().filter(|it| it.named == "session.lock");
    let said: Vec<_> = locks.map(|it| (it.admitted, it.ended, it.more)).collect();
    assert_eq!(said, [(true, true, 0); 2]);

    let (ticket, _) = home.ticket(&device, &alice).await;
    let args = json!({ "device": alice.device_kid() });
    let card = asked(home.asks_removal(&me, raw(args.clone())).await);
    answer(home.signs(&me, &alice, card).await);
    home.writes_decisions(false);
    let refused = home.asks_removal(&me, with(card, args.clone())).await;
    assert!(refused.is_err());
    home.writes_decisions(true);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_ok());
    let (ticket, _) = home.ticket(&device, &alice).await;
    let removed = answer(home.asks_removal(&me, with(card, args.clone())).await);
    assert_eq!(removed, json!({ "removed": args }));
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());
}

/// A lock ends the session and not what its person began in it. A card is of
/// them and of the very call, so that is signed for in the next session and
/// made again in any after, and is done once. The desktop app carries it over
/// on that ground (`apps/prism/host`, `realm/tests/carried.rs`).
#[tokio::test]
async fn a_call_is_signed_for_in_one_session_and_made_again_in_the_next() {
    let home = home();
    home.alice().await;
    let alice = alice();
    let let_in = home.lets_device_in(&alice).await;
    let device = device_of(&let_in);
    let args = a_key("OpenAI", "api_key", KEY, 1);
    let one = home.unlocks(&device, &alice).await;
    let card = asked(home.put(&one.caller, keyed("k", args.clone())).await);
    answer(home.lock(&device, &one.lock).await);

    let two = home.unlocks(&device, &alice).await;
    let shown = home.waiting(&two.caller).await;
    assert_eq!(shown.iter().map(|it| it.card).collect::<Vec<_>>(), [card]);
    let again = asked(home.put(&two.caller, keyed("k", args.clone())).await);
    assert_eq!(again, card, "and no other is raised for it");
    answer(home.signs_by_device(&two.caller, &alice, card).await);
    answer(home.lock(&device, &two.lock).await);

    let signed = || RawCall {
        idem: Some("k".to_owned()),
        ..with(card, args.clone())
    };
    let three = home.unlocks(&device, &alice).await;
    home.seals();
    let stored = answer(home.put(&three.caller, signed()).await);
    answer(home.lock(&device, &three.lock).await);
    let four = home.unlocks(&device, &alice).await;
    assert_eq!(answer(home.put(&four.caller, signed()).await), stored);
}

/// A change that was signed for and done is told the same under its key with
/// no room as with some: nothing is written to say so.
#[tokio::test]
async fn a_signed_call_that_is_made_again_is_answered_with_no_room() {
    let home = home_of_both();
    let me = home.alice().await;
    home.bob_comes(&me).await;
    let args = json!({ "account": bob().identifier });
    let promotes = async |args: RawCall| {
        call!(
            home,
            &me,
            DoorPromote,
            DoorHandlers::promote / promote_repeat,
            args
        )
    };
    let card = asked(promotes(raw(args.clone())).await);
    answer(home.signs(&me, &alice(), card).await);
    let signed = |key: &str| RawCall {
        idem: Some(key.to_owned()),
        ..with(card, args.clone())
    };
    let first = answer(promotes(signed("k")).await);
    home.has_room(false);
    assert_eq!(answer(promotes(signed("k")).await), first);
    // Under another key it is another call, and the home takes on no more.
    assert_eq!(why(promotes(signed("other")).await).1, "storage_depleted");
}

#[tokio::test]
async fn a_device_that_proves_its_key_again_on_its_channel_goes_on_as_it_was() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let devices = home.sanctum.devices();
    let one = home.lets_device_in(&alice).await;
    let device = device_of(&one);
    let unlocked = home.unlocks(&device, &alice).await;
    let (ticket, _) = home.ticket(&device, &alice).await;

    // It asks for another certificate and proves its key: the connection
    // it has goes on, until the end of the one it is issued.
    home.clock.advance_ms(1_000);
    let proving = devices.again(&one.caller, None, READS).await.unwrap();
    let proof = alice.device_proves(proving.challenge());
    let stands = devices.proven_again(&one.caller, proving, &proof).await;
    let stands = stands.unwrap();
    let issued = stands.certificate.expect("it is issued another");
    assert_ne!(*issued, certificate_of(&one));
    assert_eq!(stands.standing.expires_at, one.standing.expires_at + 1_000);
    let connection = one.caller.device().unwrap();
    assert_eq!(connection.expires_at().0, stands.standing.expires_at);
    // What it began before stands: it acts, what it unlocked goes on, and
    // the ticket it was issued before opens its session.
    assert!(home.acts(&device).await);
    assert!(home.acts(&unlocked.caller).await);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_ok());
    // Under the certificate it has now it proves its key as often.
    let proving = devices
        .again(&one.caller, Some(*issued), READS)
        .await
        .unwrap();
    let proof = alice.device_proves(proving.challenge());
    let stands = devices.proven_again(&one.caller, proving, &proof).await;
    assert!(stands.unwrap().certificate.is_none());
    // The one before it is none it stands under.
    let stale = devices.again(&one.caller, Some(certificate_of(&one)), READS);
    let proving = stale.await.unwrap();
    let proof = alice.device_proves(proving.challenge());
    let refused = devices.proven_again(&one.caller, proving, &proof).await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::Stale);

    // Whatever ends the device ends all of it at once, as before.
    let (ticket, _) = home.ticket(&device, &alice).await;
    home.removes_device(&me, &alice).await;
    assert!(!home.acts(&device).await);
    assert!(!home.acts(&unlocked.caller).await);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());
    not_let_in(&why_not(devices.again(&one.caller, None, READS).await));
}

#[tokio::test]
async fn the_last_channel_of_a_device_ends_what_it_unlocked_as_it_closes() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let devices = home.sanctum.devices();
    let one = home.lets_device_in(&alice).await;
    let unlocked = home.unlocks(&device_of(&one), &alice).await;
    let certificate = certificate_of(&one);
    let two = home.connects(&alice, ORIGIN, &certificate).await.unwrap();

    devices.closed(&one.caller).await.unwrap();
    assert!(!home.acts(&device_of(&one)).await);
    assert!(home.acts(&unlocked.caller).await);
    let (ticket, _) = home.ticket(&device_of(&two), &alice).await;
    devices.closed(&two.caller).await.unwrap();
    assert!(!home.acts(&device_of(&two)).await);
    assert!(!home.acts(&unlocked.caller).await);
    assert!(home.redeems_ticket(&ticket, ORIGIN).await.is_err());
    // The device is let in still.
    assert!(home.connects(&alice, ORIGIN, &certificate).await.is_ok());
    assert!(home.acts(&me).await);
}

/// A window that goes to another address of the home's begins there before the
/// channel it had is closed. That ends nothing of what it began: neither the
/// challenge it was given nor the ticket it has for that.
#[tokio::test]
async fn what_is_unlocked_at_one_address_goes_on_as_the_channel_at_another_closes() {
    let (home, alice) = (home(), alice());
    home.alice().await;
    let first = home.lets_device_in(&alice).await;
    let client = certificate_of(&first).terms().client_id.clone();
    let devices = home.sanctum.devices();
    let mut old = first.caller;
    for has_its_ticket in [false, true] {
        let new = home.renews(&alice, ELSEWHERE, &client).await.unwrap();
        let there = device_of(&new);
        let ticket = if has_its_ticket {
            let (ticket, _) = home.ticket(&there, &alice).await;
            devices.closed(&old).await.unwrap();
            ticket
        } else {
            let challenge = home.begins(&there).await;
            devices.closed(&old).await.unwrap();
            let proof = proof_args(&alice.device_proves(&challenge));
            let said = answer(home.unlock(&there, proof).await);
            Secret::new(said["ticketed"]["ticket"].as_str().unwrap().to_owned())
        };
        assert!(home.redeems_ticket(&ticket, ELSEWHERE).await.is_ok());
        devices.closed(&new.caller).await.unwrap();
        old = home.renews(&alice, ORIGIN, &client).await.unwrap().caller;
    }
}

/// A place whose time has come is over for good, whatever the clock says later.
/// The list has it no more, nobody is asked to sign for its end, and as all the
/// others are signed out it goes with them.
#[tokio::test]
async fn a_place_whose_time_has_come_is_none_any_more_though_the_clock_is_set_back() {
    let alice = alice();
    let opens = |folder| home_with(Some(folder), Directory::holding(&[&alice]), &[]);
    let home = opens(Folder::new());
    let me = home.alice().await;
    let device = device_of(&home.lets_device_in(&alice).await);
    let over = home.unlocks(&device, &alice).await;
    let places = async || home.listed(&me).await["sessions"].as_array().unwrap().len();
    assert_eq!(places().await, 2);
    home.clock.advance_ms(SESSION_LIFETIME_MS);
    assert_eq!(places().await, 1);
    home.clock.set_back_ms(1);
    assert_eq!(places().await, 1);
    let named = json!({ "session": over.session().id() });
    let one = why(home.asks_sign_out(&me, raw(named)).await);
    assert_eq!(one.1, "session_not_found");
    let all = why(home.asks_sign_out_elsewhere(&me, raw(json!({}))).await);
    assert_eq!(all.1, "no_other_session");

    drop(home.alice().await);
    let card = asked(home.asks_sign_out_elsewhere(&me, raw(json!({}))).await);
    answer(home.signs(&me, &alice, card).await);
    let signed = with(card, json!({}));
    answer(home.asks_sign_out_elsewhere(&me, signed).await);
    // The next opening begins at the same time as this one did.
    let home = opens(super::restore::closed(home).await);
    assert!(home.finds(&over.token).await.is_err());
}

/// By when each was last here a person tells two devices of one name apart. One
/// that is connected is here now.
#[tokio::test]
async fn a_device_was_last_here_as_its_last_channel_closed() {
    let alice = alice();
    let opens = |folder| home_with(Some(folder), Directory::holding(&[&alice]), &[]);
    let home = opens(Folder::new());
    let me = home.alice().await;
    let devices = home.sanctum.devices();
    let came = home.clock.now().0;
    let one = home.lets_device_in(&alice).await;
    let certificate = certificate_of(&one);
    let two = home.connects(&alice, ORIGIN, &certificate).await.unwrap();
    let says = async || {
        let listed = home.listed(&me).await;
        let device = &listed["devices"][0];
        [&device["at"], &device["here_at"]].map(|at| at.as_u64().unwrap())
    };
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(says().await, [came, came + MINUTE_MS]);
    devices.closed(&one.caller).await.unwrap();
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(says().await, [came, came + 2 * MINUTE_MS]);
    devices.closed(&two.caller).await.unwrap();
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(says().await, [came, came + 2 * MINUTE_MS]);

    // It connects, and the home goes without hearing that it left.
    drop(home.connects(&alice, ORIGIN, &certificate).await.unwrap());
    home.clock.advance_ms(MINUTE_MS);
    let home = opens(super::restore::closed(home).await);
    let me = home.alice().await;
    let listed = home.listed(&me).await;
    assert_eq!(listed["devices"][0]["here_at"], came + 3 * MINUTE_MS);
}

/// A home that stops without hearing a device leave knows that it was there as it
/// opened its last window, and as it last got a certificate.
#[tokio::test]
async fn a_device_was_last_here_as_it_last_did_something_where_nobody_heard_it_leave() {
    let alice = alice();
    let opens = |folder| home_with(Some(folder), Directory::holding(&[&alice]), &[]);
    for renews in [false, true] {
        let home = opens(Folder::new());
        home.alice().await;
        let let_in = home.lets_device_in(&alice).await;
        home.clock.advance_ms(MINUTE_MS);
        if renews {
            let devices = home.sanctum.devices();
            let asked = devices.again(&let_in.caller, None, READS).await.unwrap();
            let proof = alice.device_proves(asked.challenge());
            let stands = devices.proven_again(&let_in.caller, asked, &proof).await;
            assert!(stands.unwrap().certificate.is_some());
        } else {
            drop(home.unlocks(&device_of(&let_in), &alice).await);
        }
        let last = home.clock.now().0;
        let home = opens(super::restore::closed(home).await);
        let me = home.alice().await;
        let listed = home.listed(&me).await;
        assert_eq!(listed["devices"][0]["here_at"], last, "{renews}");
    }
}

#[tokio::test]
async fn a_person_sees_their_own_sessions_and_ends_the_one_they_are_in() {
    let home = home_of_both();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let bob_here = home.bob_comes(&me).await;
    let alice = alice();
    home.clock.advance_ms(MINUTE_MS);
    let (other, _) = home.signs_in(&alice).await.unwrap();
    home.clock.advance_ms(MINUTE_MS);
    let let_in = home.lets_device_in(&alice).await;
    let unlocked = home.unlocks(&device_of(&let_in), &alice).await;
    let now = home.clock.now().0;
    let kid = alice.device_kid();

    let said = |caller: &Caller, opened_at: u64, here: bool| {
        let session = caller.session().unwrap();
        json!({
            "address": ORIGIN, "expires_at": session.expires_at(), "here": here,
            "opened_at": opened_at, "session": session.id(),
        })
    };
    let mut by_device = said(&unlocked.caller, now, false);
    by_device["device"] = json!(kid);
    let device = json!({
        "at": now, "device": kid, "here_at": now, "name": LAPTOP, "state": "admitted",
    });
    let listed = json!({
        "devices": [device],
        "more": false,
        "sessions": [
            by_device,
            said(&other, now - MINUTE_MS, false),
            said(&me, now - 2 * MINUTE_MS, true),
        ],
    });
    assert_eq!(home.listed(&me).await, listed);
    // Nothing of it finds a session: neither a token nor what is kept of one.
    let text = listed.to_string();
    let kept = Digest::of(token.expose_secret().as_bytes());
    assert!(!text.contains(token.expose_secret()) && !text.contains(&kept.hex()));
    // Somebody else's are theirs alone, and a device is in none.
    let bobs = home.listed(&bob_here).await;
    assert_eq!(bobs["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(bobs["devices"], json!([]));
    let by_device = home.listed(&device_of(&let_in)).await;
    let here = by_device["sessions"].as_array().unwrap().iter();
    assert!(here.clone().count() == 3 && here.clone().all(|it| it["here"] == false));

    // Signing out ends that session, and no other.
    let own = |caller: &Caller| caller.session().unwrap().id();
    let ends = async |caller: &Caller, session: SessionId| home.ends_session(caller, session).await;
    // It is named, and a session ends none but itself: another of one's own, one
    // of somebody else's and one there is none of are refused alike.
    let not_this = at(Class::Conflict, "not_this_session", Stage::Handler);
    for not_its in [own(&me), own(&other), SessionId::mint(1, [9; 10])] {
        assert_eq!(why(ends(&bob_here, not_its).await), not_this);
    }
    assert_eq!(why(ends(&me, own(&other)).await), not_this);
    assert!(home.acts(&me).await && home.acts(&other).await);
    assert_eq!(answer(ends(&me, own(&me)).await), json!({ "ended": {} }));
    assert!(me.session().unwrap().revoked().is_cancelled());
    assert!(home.finds(&token).await.is_err() && !home.acts(&me).await);
    assert_eq!(why(ends(&me, own(&me)).await).0, Class::Unauthenticated);
    assert!(home.acts(&other).await && home.acts(&unlocked.caller).await);
    let left = home.listed(&other).await;
    assert_eq!(left["sessions"].as_array().unwrap().len(), 2);
    // A device is in no session to end.
    let device = device_of(&let_in);
    let none = at(Class::Conflict, "no_session", Stage::Handler);
    assert_eq!(why(ends(&device, own(&other)).await), none);
    // Whoever is in one signs another of theirs out by their signature.
    let another = home.alice().await;
    home.signs_out_of(&another, &alice, &other).await;
    assert!(home.acts(&another).await && !home.acts(&other).await);
    let other = another;
    // One whose time has come is not listed.
    home.clock.advance_ms(SESSION_LIFETIME_MS);
    let left = home.listed(&other).await;
    assert_eq!(left["sessions"].as_array().unwrap().len(), 1);
}

/// Whoever reads where they are signed in hears of each sign-in and sign-out
/// of theirs, and of nobody else's.
#[tokio::test]
async fn a_reader_hears_where_they_are_signed_in_as_it_changes() {
    let home = home_of_both();
    let me = home.alice().await;
    drop(home.bob_comes(&me).await);
    let id = |caller: &Caller| caller.session().unwrap().id();
    let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate().open::<SessionChanges>(&me, subject);
    let grant = grant.await.unwrap();
    let mut stream = SessionHandlers::changes(&*home.sanctum, grant, None)
        .await
        .unwrap();
    // Whether it says so once more, or is over.
    let mut hears = async || {
        let heard = tokio::time::timeout(std::time::Duration::from_secs(30), async {
            loop {
                if let Projected::Item { data, .. } = stream.next().await?.data {
                    return Some(serde_json::to_value(data).unwrap());
                }
            }
        });
        heard.await.unwrap()
    };
    let other_ones = Some(json!({}));
    assert_eq!(hears().await, other_ones);

    let other = home.alice().await;
    assert_eq!(hears().await, other_ones);

    // One that a device opens is one more.
    let device = device_of(&home.lets_device_in(&alice()).await);
    drop(home.unlocks(&device, &alice()).await);
    assert_eq!(hears().await, other_ones);
    // Somebody else's is no change of theirs, also once a session of their own
    // ran out, which nothing says.
    let soon = std::time::Duration::from_millis(500);
    home.clock.advance_ms(SESSION_LIFETIME_MS);
    let (bobs, _) = home.signs_in(&bob()).await.unwrap();
    assert!(tokio::time::timeout(soon, hears()).await.is_err());
    answer(home.ends_session(&bobs, id(&bobs)).await);
    assert!(tokio::time::timeout(soon, hears()).await.is_err());

    home.removes_device(&me, &alice()).await;
    assert_eq!(hears().await, other_ones);

    home.signs_out_of(&me, &alice(), &other).await;
    assert_eq!(hears().await, other_ones);
    // The end of the session it is read in ends it, and is not told as a change.
    answer(home.ends_session(&me, id(&me)).await);
    assert_eq!(hears().await, None);
}

/// However many sessions there are, the one that asks is among those said.
#[tokio::test]
async fn a_listing_holds_the_last_sessions_and_the_one_that_asks() {
    let home = home();
    let me = home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    home.clock.advance_ms(1);
    let first = home.unlocks(&device, &alice).await;
    home.clock.advance_ms(1);
    for _ in 0..63 {
        // However many it opens, none of them is the minute's too many.
        testing::unhurried(&home.sanctum);
        drop(home.unlocks(&device, &alice).await);
    }
    let sessions = async |caller: &Caller| {
        let listed = home.listed(caller).await;
        let sessions = listed["sessions"].as_array().unwrap().clone();
        let last = sessions.last().unwrap().clone();
        (
            sessions.len(),
            last["session"].clone(),
            last["here"].clone(),
        )
    };
    let id = |caller: &Caller| json!(caller.session().unwrap().id());
    assert_eq!(sessions(&me).await, (64, id(&me), json!(true)));
    let of_first = (64, id(&first.caller), json!(true));
    assert_eq!(sessions(&first.caller).await, of_first);
}

#[tokio::test]
async fn whoever_begins_here_by_a_device_comes_in_by_the_door() {
    // Whoever brings the home's token administers it, by a device as by a
    // browser.
    let home = home_of_both();
    let (alice, bob) = (alice(), bob());
    let token = Admission::Setup(home.sanctum.mint_setup_token().await.unwrap());
    let let_in = home.brings(&alice, ORIGIN, Some(token)).await.unwrap();
    let admin = device_of(&let_in);
    let code = home.invites_bob(&admin).await;

    // After that nobody comes in whom the door does not let in.
    let invited = |code: &str| Some(Admission::Invitation(Secret::new(code.to_owned())));
    let alone = why_not(home.brings(&bob, ORIGIN, None).await);
    assert_eq!(
        (alone.class, alone.reason.as_str()),
        (Class::Forbidden, "not_admitted")
    );
    let guessed = home.brings(&bob, ORIGIN, invited("no such code"));
    assert_eq!(why_not(guessed.await), alone);
    // Nor by a key that is not the one the device named, however it signs.
    let devices = home.sanctum.devices();
    let hello = bob.device_hello(LAPTOP, invited(&code));
    let asking = devices.hello(ORIGIN, Ingress::Loopback, hello).unwrap();
    let forged = alice.device_answers(asking.request(), None);
    not_let_in(&why_not(devices.answer(asking, &forged).await));

    // An invitation lets its device in with whoever it is for, once.
    let let_in = home.brings(&bob, ORIGIN, invited(&code)).await.unwrap();
    let bobs = device_of(&let_in);
    assert_ne!(person_of(&bobs), person_of(&admin));
    let mine = home.listed(&bobs).await;
    assert_eq!(mine["devices"][0]["device"], json!(bob.device_kid()));

    // Whoever is removed from the home has no device here either, and has
    // none back by that somebody lets them in again.
    let named = raw(json!({ "account": bob.identifier }));
    answer(call!(
        home,
        &admin,
        DoorDeny,
        DoorHandlers::deny,
        named.clone()
    ));
    assert!(let_in.caller.device().unwrap().revoked().is_cancelled());
    let certificate = certificate_of(&let_in);
    not_let_in(&why_not(home.connects(&bob, ORIGIN, &certificate).await));
    super::door::lets_back(&home, &admin, &bob).await;
    not_let_in(&why_not(home.connects(&bob, ORIGIN, &certificate).await));
    // He lets it back in himself.
    assert_eq!(home.waits(&bob).await.message, NO_LONGER);
    drop(home.lets_device_in(&bob).await);
}

#[tokio::test]
async fn a_depleted_home_still_ends_a_session_and_a_device() {
    let home = home_of_both();
    let me = home.alice().await;
    let (alice, bob) = (alice(), bob());
    let bob_here = home.bob_comes(&me).await;
    let let_in = home.lets_device_in(&alice).await;
    let device = device_of(&let_in);
    let unlocked = home.unlocks(&device, &alice).await;
    let begun = home.begins(&device).await;
    home.depletes();

    // It lets in a device of somebody it knows, and has one open its session: by that
    // they may come to take away what fills it.
    drop(home.lets_device_in(&bob).await);
    let proof = proof_args(&alice.device_proves(&begun));
    drop(answer(home.unlock(&device, proof).await));
    let anew = home.unlocks(&device, &alice).await;
    let sessions = home.listed(&anew.caller).await["sessions"].clone();
    assert_eq!(sessions.as_array().map(Vec::len), Some(3));
    // A device that is let in is there still, and so is what it unlocked.
    let devices = home.sanctum.devices();
    assert!(devices.refresh(&let_in.caller).await.is_ok());
    let client = certificate_of(&let_in).terms().client_id.clone();
    assert!(home.renews(&alice, ORIGIN, &client).await.is_ok());

    home.removes_device(&bob_here, &bob).await;
    answer(home.lock(&device, &unlocked.lock).await);
    assert!(home.finds(&unlocked.token).await.is_err() && home.finds(&anew.token).await.is_ok());
    home.removes_device(&me, &alice).await;
    assert!(home.finds(&anew.token).await.is_err());
    assert!(let_in.caller.device().unwrap().revoked().is_cancelled());
    let own = me.session().unwrap();
    answer(home.ends_session(&me, own.id()).await);
    assert!(own.revoked().is_cancelled());
}

/// A call that a home with no room left refuses holds no key of its
/// caller's. Made again as it was once there is room, under the same key, it
/// is done.
#[tokio::test]
async fn a_call_refused_for_want_of_room_is_done_by_the_same_call_once_there_is_room() {
    let home = home();
    let me = home.alice().await;
    let since = testing::decided(&home.sanctum).await.len();
    let creates = async || {
        call!(
            home,
            &me,
            SharedThreadCreate,
            SharedThreadHandlers::create / create_repeat,
            keyed("k1", json!({ "title": "Plans" }))
        )
    };
    home.has_room(false);
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    assert_eq!(why(creates().await), no_room);
    // It was never let through. Nothing is written of it until there is room,
    // and nothing of its key is kept then.
    assert_eq!(testing::decided(&home.sanctum).await.len(), since);
    home.has_room(true);
    assert_eq!(testing::tallied(&home.sanctum).await, 1);
    let written = testing::decided(&home.sanctum).await.split_off(since);
    let written: Vec<_> = written.into_iter().map(|it| (it.idem, it.ended)).collect();
    assert_eq!(written, [(None, Some(Err(Class::Unavailable)))]);
    // Now the key is that call's, and it is answered as it was.
    let made = answer(creates().await);
    assert_eq!(answer(creates().await), made);
}

/// What a person signed where the home had no room is good once it has some, for
/// as long as it was: the home took nothing on for it.
#[tokio::test]
async fn somebody_new_refused_for_want_of_room_is_let_in_by_the_same_signature() {
    let home = home_of_both();
    let me = home.alice().await;
    let code = Secret::new(home.invites_bob(&me).await);
    let bob = bob();
    let devices = home.sanctum.devices();
    let brought = Some(Admission::Invitation(code));
    let Ok(Greeted::Waits(waits)) = home.says_hello(&bob, ORIGIN, brought).await else {
        panic!("he is new here")
    };
    let signed = bob.passkey_answers(&devices.asked(&waits, ATTEMPT).await.unwrap());
    home.has_room(false);
    let refused = why_not(devices.confirmed(&waits, &signed).await);
    assert_eq!(refused.reason.as_str(), "storage_depleted");
    home.has_room(true);
    assert!(devices.confirmed(&waits, &signed).await.is_ok());
}

#[tokio::test]
async fn nothing_a_home_keeps_of_a_device_opens_a_session() {
    let home = home_in_a_file();
    home.alice().await;
    let alice = alice();
    let device = device_of(&home.lets_device_in(&alice).await);
    let challenge = home.begins(&device).await;
    let session = challenge.session().unwrap().to_string();
    let lock = alice.device_locks(challenge.binding(), &session);
    let proof = alice.device_proves(&challenge);
    let said = answer(home.unlock(&device, proof_args(&proof)).await);
    let ticket = said["ticketed"]["ticket"].as_str().unwrap().to_owned();
    let opened = home
        .redeems_ticket(&Secret::new(ticket.clone()), ORIGIN)
        .await
        .unwrap();
    answer(home.lock(&device, &lock).await);

    // The home's file says the session and the device, so the words it is
    // searched for would be found.
    assert!(home.keeps(&session) && home.keeps(LAPTOP));
    let signed = |proof: &Proof| plain(&proof.to_json())["sig"].as_str().unwrap().to_owned();
    for (what, secret) in [
        ("the ticket", ticket),
        ("the session's token", opened.token.expose_secret().clone()),
        ("what opened it", signed(&proof)),
        ("what locked it", signed(&lock)),
    ] {
        assert!(!home.keeps(&secret), "{what}");
    }
}
