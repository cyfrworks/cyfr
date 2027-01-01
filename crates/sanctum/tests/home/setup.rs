// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home is set up, and who reaches it through the link: the one token
//! that makes its first person and an administrator of whoever opens it, and
//! the installations the link lets through.

use std::num::NonZeroU16;
use std::time::Duration;

use prima::device::MAX_SAID_CHARS;
use prima::device::came::READS;
use prima::device::wire::{Admission, Hello};
use prima::link::{Path as Taken, PeerKey, PlainLink};
use sanctum::ops::DoorHandlers;
use sanctum::testing::{carol, linked};
use sanctum::{Greeted, Link, LinkChannel, Reach, Settled, Tracked, Waits};
use tokio::time::timeout;

use super::door::{
    asks, caller_of, comes_at, demotes, door, invites, keeps_out, lets_back, refused, signed,
    takes_back,
};
use super::sessions::{bob_and_device, home_of_both};
use super::*;

/// How long nothing has to come for it to be taken that nothing does.
const QUIET: Duration = Duration::from_millis(100);

/// Whether the socket `tracked` is of goes on, read again as it is.
async fn goes_on(tracked: &mut Tracked) -> bool {
    timeout(QUIET, tracked.ended()).await.is_err()
}

/// Whether the link service is told to drop nobody over `channel`.
async fn drops_nobody(channel: &mut LinkChannel) -> bool {
    timeout(QUIET, channel.dropped()).await.is_err()
}

/// The link of a test's home whose tunnel is at `address`.
pub(super) fn led(address: &str) -> PlainLink {
    let port = NonZeroU16::new(4000).unwrap();
    PlainLink::of(port, address, testing::home_key()).unwrap()
}

/// A control channel whose service says that the tunnel is at `address`.
pub(super) async fn opens(link: &Link, address: &str) -> LinkChannel {
    let port = NonZeroU16::new(4000).unwrap();
    let opened = link.channel_open(port, address).await;
    opened.unwrap().expect("a link leads there")
}

/// The installation whose tunnel key is `byte` all over.
pub(super) fn peer(byte: u8) -> PeerKey {
    PeerKey::parse(&format!("{byte:02x}").repeat(32)).unwrap()
}

fn closed() -> (Class, String) {
    (Class::Forbidden, "setup_closed".to_owned())
}

fn not_admitted() -> (Class, String) {
    (Class::Forbidden, "not_admitted".to_owned())
}

/// A home that knows Carol's account too.
fn home_of_three() -> Home {
    let directory = Directory::holding(&[&alice(), &bob(), &carol()]);
    home_with(None, directory, &[])
}

/// How long something may take that is to happen at once.
const WITHIN: Duration = Duration::from_secs(20);

/// What `work` comes to if it is ready at once, and it is given up if not.
fn at_once<T>(work: impl Future<Output = T>) -> Option<T> {
    let mut work = std::pin::pin!(work);
    let mut context = std::task::Context::from_waker(std::task::Waker::noop());
    match work.as_mut().poll(&mut context) {
        std::task::Poll::Ready(came) => Some(came),
        std::task::Poll::Pending => None,
    }
}

/// The home's own computer, which nobody else is at.
const LOCAL: &str = "http://127.0.0.1:4000";

/// Why whoever came was not let in.
fn why<T>(came: Result<T, Refusal>) -> (Class, String) {
    let why = came.map(drop).unwrap_err();
    (why.class, why.reason.as_str().to_owned())
}

/// Why a device is out whose key, or the passkey that had let it in, went.
const KEY_GONE: &str =
    "This device's key, or the passkey that let it in, was removed from your account.";

/// The device that came is out: its key is listed, so it waits where it is for
/// its person to let it back in, and is told `why` it is out.
fn is_out(came: Result<Greeted, Refusal>, why: &str) {
    let Ok(Greeted::Waits(waits)) = came else {
        panic!("it waits, and is not let in")
    };
    let back = "Confirm with your passkey, on this device, to let it back in.";
    assert_eq!(waits.message, format!("{why} {back}"));
}

fn kid_of(account: &Account) -> Value {
    json!(account.device_kid())
}

fn not_let_in() -> (Class, String) {
    (Class::Unauthenticated, "device_not_let_in".to_owned())
}

/// The home `home` was, closed, restored as it declares and opened again.
async fn restored(home: Home) -> Home {
    let folder = restore::closed(home).await;
    restore::declare(&folder.0, restore::declared());
    restore::restores(&folder.0, restore::declared())
        .await
        .unwrap();
    home_with(Some(folder), everyone(), &[])
}

/// Alice, Bob with his device, and Carol with hers.
fn everyone() -> Directory {
    let carol = carol().with_its_device("page-key-00");
    Directory::holding(&[&alice(), &bob_and_device(), &carol])
}

impl Home {
    /// What the hello of `account`'s device comes to, said through the
    /// installation `by` with what it brings.
    pub(super) async fn greets_through(
        &self,
        by: PeerKey,
        account: &Account,
        admission: Option<Admission>,
    ) -> Result<Greeted, Refusal> {
        self.greets_as("Laptop", by, account, admission).await
    }

    /// The same of a device that calls itself `name`.
    async fn greets_as(
        &self,
        name: &str,
        by: PeerKey,
        account: &Account,
        admission: Option<Admission>,
    ) -> Result<Greeted, Refusal> {
        let hello = account.device_hello(name, admission);
        let devices = self.sanctum.devices().through(by);
        greets(&devices, by, account, hello).await
    }

    /// How `account`'s device waits for its person, that says hello through the
    /// installation `by`.
    async fn waits_by(&self, by: PeerKey, account: &Account) -> Waits {
        let Ok(Greeted::Waits(waits)) = self.greets_through(by, account, None).await else {
            panic!("it waits for its person")
        };
        waits
    }

    /// Alice's device says hello with `admission` through the installation a
    /// restore suspended, and waits there for her: it is told where she lets
    /// it back in, and nothing else.
    async fn waits_to_be_let_back_in(&self, admission: Option<Admission>) -> Waits {
        let come = self.greets_through(peer(1), &alice(), admission).await;
        let Ok(Greeted::Waits(mut waits)) = come else {
            panic!("her device waits for her")
        };
        let said =
            "This CYFR was restored. Confirm with your passkey, on this device, to let it back in.";
        assert_eq!(waits.message, said);
        assert!(matches!(self.settled(&mut waits).await, Ok(Settled::Waits)));
        assert_eq!(self.reach(&peer(1)).await, Reach::Kept);
        waits
    }

    /// How each device of `me`'s stands, as they are told.
    async fn device_states(&self, me: &Caller) -> Vec<(Value, Value)> {
        let listed = self.listed(me).await;
        let devices = listed["devices"].as_array().unwrap().iter();
        let states = devices.map(|it| (it["device"].clone(), it["state"].clone()));
        states.collect()
    }

    async fn has_nothing_to_remove(&self, me: &Caller, account: &Account) {
        let args = raw(json!({ "device": account.device_kid() }));
        let gone = self.asks_removal(me, args).await.unwrap_err();
        assert_eq!(gone.refusal().reason.as_str(), "device_not_found");
    }

    /// How the device that waits at her installation stands by now.
    async fn settled(&self, waits: &mut Waits) -> Result<Settled, Refusal> {
        let devices = self.sanctum.devices().through(peer(1));
        devices.settled(waits).await
    }

    /// A stranger's installation `by` with a socket open as far as it
    /// reaches, and the link service's channel beside it.
    async fn holds_open(&self, by: PeerKey) -> (LinkChannel, Tracked) {
        let link = self.sanctum.link();
        let mut channel = opens(&link, "tc1").await;
        let mut held = link.track(by, Reach::Joining).unwrap();
        assert!(goes_on(&mut held).await);
        assert!(drops_nobody(&mut channel).await);
        (channel, held)
    }
}

/// What `hello`, said by `account`'s device through the installation `by`, comes to.
async fn greets(
    devices: &sanctum::Devices,
    by: PeerKey,
    account: &Account,
    hello: Hello,
) -> Result<Greeted, Refusal> {
    let asking = devices.hello(&linked(), Ingress::Tunnel, hello)?;
    let answer = account.device_answers(asking.request(), Some(by));
    devices.answer(asking, &answer).await
}

/// Holds what a stranger's installation `by` held to be over, at once: its
/// socket ended, and the link service told to drop it.
async fn let_go((mut channel, mut held): (LinkChannel, Tracked), by: PeerKey) {
    timeout(WITHIN, held.ended())
        .await
        .expect("its socket ends");
    let dropped = timeout(WITHIN, channel.dropped()).await;
    assert_eq!(dropped.expect("the link service is told"), by);
}

impl Home {
    /// `account` opens the setup token `token` at the test's address.
    async fn sets_up(
        &self,
        account: &Account,
        token: &Secret<String>,
    ) -> Result<sanctum::NewSession, Refusal> {
        let people = self.sanctum.people();
        people.setup(signed(self, account).await, token).await
    }

    /// Whether `caller` administers the home: the door's rules are an
    /// administrator's to read.
    async fn administers(&self, caller: &Caller) -> bool {
        let args = raw(json!({ "show": "rules" }));
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        let listed = gate.answer::<sanctum::ops::DoorList>(
            caller,
            args,
            move |call| Box::pin(async move { DoorHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        listed.await.is_ok()
    }

    pub(super) async fn reach(&self, peer: &PeerKey) -> Reach {
        self.sanctum.link().reach(peer).await.unwrap()
    }
}

#[tokio::test]
async fn a_home_that_was_given_a_setup_token_makes_its_first_person_by_it_alone() {
    let home = home_in_a_file();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let said = token.expose_secret();
    assert_eq!(said.len(), 64);
    assert!(said.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));
    // What the home keeps of it is its digest, which opens nothing.
    assert!(!home.keeps(said));
    assert!(home.keeps(&Digest::of(said.as_bytes()).to_string()));

    // Whoever comes first without it is nobody's administrator.
    let people = home.sanctum.people();
    let plain = people.sign_in(signed(&home, &alice()).await).await;
    assert_eq!(
        refused(plain),
        (Class::SetupRequired, "not_set_up".to_owned())
    );
    // Nor is whoever brings another, or what is spelled as none.
    for other in [
        "0".repeat(64),
        said.to_uppercase(),
        said[1..].to_owned(),
        String::new(),
    ] {
        let other = Secret::new(other);
        assert_eq!(refused(home.sets_up(&alice(), &other).await), closed());
    }

    let opened = home.sets_up(&alice(), &token).await.unwrap();
    let her = caller_of(&home, opened).await;
    assert!(home.administers(&her).await);
    // The door lets her account in from now on.
    let allowed =
        json!([{ "account": alice().identifier, "person": person_of(&her), "rule": "allow" }]);
    assert_eq!(door(&home, &her, "rules").await, allowed);
    assert!(people.sign_in(signed(&home, &alice()).await).await.is_ok());

    // It was good once, whoever brings it again.
    for account in [alice(), bob()] {
        assert_eq!(refused(home.sets_up(&account, &token).await), closed());
    }
    let nobody = people.sign_in(signed(&home, &bob()).await).await;
    assert_eq!(refused(nobody), not_admitted());
}

#[tokio::test]
async fn a_setup_token_makes_whoever_opens_it_an_administrator_and_the_last_given_is_the_one() {
    let home = home_of_three();
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    let people = home.sanctum.people();
    let code = Secret::new(code);
    let joined = people.join(signed(&home, &bob()).await, &code);
    let him = caller_of(&home, joined.await.unwrap()).await;
    assert!(!home.administers(&him).await);

    // Someone the home lets in already is made one by it.
    let first = home.sanctum.mint_setup_token().await.unwrap();
    let second = home.sanctum.mint_setup_token().await.unwrap();
    assert_eq!(refused(home.sets_up(&bob(), &first).await), closed());
    let opened = home.sets_up(&bob(), &second).await.unwrap();
    let him = caller_of(&home, opened).await;
    assert!(home.administers(&him).await);
    let again = people.sign_in(signed(&home, &bob()).await).await.unwrap();
    assert_eq!(person_of(&him), person_of(&caller_of(&home, again).await));

    // And so is someone new, though the home has people.
    let third = home.sanctum.mint_setup_token().await.unwrap();
    let opened = home.sets_up(&carol(), &third).await.unwrap();
    let her = caller_of(&home, opened).await;
    assert!(home.administers(&her).await);
}

#[tokio::test]
async fn nobody_the_home_keeps_out_comes_back_by_a_setup_token() {
    let home = home_of_three();
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    let people = home.sanctum.people();
    let code = Secret::new(code);
    let joined = people.join(signed(&home, &bob()).await, &code);
    joined.await.unwrap();
    for account in [bob(), carol()] {
        keeps_out(&home, &admin, &account).await;
    }

    let token = home.sanctum.mint_setup_token().await.unwrap();
    // Someone who was removed, and an account a rule keeps out unmet.
    // The first is told so, as wherever they come, and the other what any is.
    let removed = (Class::Forbidden, "removed".to_owned());
    for (account, why) in [(bob(), removed), (carol(), not_admitted())] {
        assert_eq!(refused(home.sets_up(&account, &token).await), why);
    }
    // A token that is none says nothing of anybody.
    let none = Secret::new("0".repeat(64));
    assert_eq!(refused(home.sets_up(&bob(), &none).await), closed());
    // Neither spent it.
    assert!(home.sets_up(&alice(), &token).await.is_ok());
}

#[tokio::test]
async fn a_device_sets_a_home_up_by_the_token_its_hello_brings() {
    let home = home();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let brought = |said: &str| Some(Admission::Setup(Secret::new(said.to_owned())));
    let hello = |admission| {
        let devices = home.sanctum.devices().through(peer(1));
        let hello = alice().device_hello("Laptop", admission);
        async move {
            let asking = devices.hello(&linked(), Ingress::Tunnel, hello)?;
            let answer = alice().device_answers(asking.request(), Some(peer(1)));
            devices.answer(asking, &answer).await
        }
    };
    let why = |greeted: Result<Greeted, Refusal>| {
        let why = greeted.map(drop).unwrap_err();
        (why.class, why.reason.as_str().to_owned())
    };
    assert_eq!(why(hello(None).await).1, "not_set_up");
    assert_eq!(why(hello(brought(&"0".repeat(64))).await), closed());
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);

    let Ok(Greeted::LetIn(let_in)) = hello(brought(token.expose_secret())).await else {
        panic!("the device that set the home up is let in with its person")
    };
    let her = Caller::from(let_in.caller);
    assert!(home.administers(&her).await);
    // The installation it came through is hers, and no other is anyone's.
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(person_of(&her)));
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
}

#[tokio::test]
async fn a_peer_reaches_as_far_as_the_homes_rows_say_now() {
    let home = home();
    let link = home.sanctum.link();
    // Nobody is set up, and there is nothing to set the home up by: no
    // peer reaches it.
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    assert_eq!(link.admit(peer(1)).await, Some(false));
    // Once it has a token, any peer may come to set it up.
    let token = home.sanctum.mint_setup_token().await.unwrap();
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);
    assert_eq!(link.admit(peer(1)).await, Some(true));
    let people = home.sanctum.people().through(peer(1));
    let opened = people.setup(signed(&home, &alice()).await, &token).await;
    let admin = caller_of(&home, opened.unwrap()).await;
    let her = person_of(&admin);
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    assert_eq!(link.admit(peer(1)).await, Some(true));
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert_eq!(link.admit(peer(2)).await, Some(false));

    // While an invitation would let someone in, a stranger may come as far
    // as saying who they are.
    let (invitation, _) = invites(&home, &admin).await;
    assert_eq!(home.reach(&peer(2)).await, Reach::Joining);
    assert_eq!(link.admit(peer(2)).await, Some(true));
    takes_back(&home, &admin, &invitation).await;
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);

    // One that came through a peer that stands is not whose the peer is.
    let (_, code) = invites(&home, &admin).await;
    let joined = home.sanctum.people().through(peer(1));
    let code = Secret::new(code);
    let joined = joined.join(signed(&home, &bob()).await, &code);
    joined.await.unwrap();
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
}

#[tokio::test]
async fn so_many_keys_join_at_once_and_each_for_so_long() {
    let home = home();
    let link = home.sanctum.link();
    let admin = home.alice().await;
    invites(&home, &admin).await;
    for byte in 1..=16 {
        assert_eq!(link.admit(peer(byte)).await, Some(true), "{byte}");
    }
    assert_eq!(link.admit(peer(17)).await, Some(false));
    // One that is joining keeps the stay it began, and a report before that is
    // over ends nobody's.
    let mut channel = opens(&link, "tc1").await;
    home.clock.advance_ms(MINUTE_MS / 2 - 1);
    assert_eq!(link.admit(peer(1)).await, Some(true));
    assert_eq!(link.admit(peer(17)).await, Some(false));
    channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
    assert!(drops_nobody(&mut channel).await);

    // The link service's report ends the stay of each that it names past
    // half a minute, and tells the service so.
    home.clock.advance_ms(1);
    let reported = |bytes: std::ops::RangeInclusive<u8>| {
        bytes.map(|byte| (peer(byte), Taken::Relay)).collect()
    };
    channel.reconcile(reported(1..=2)).await;
    let mut dropped = [channel.dropped().await, channel.dropped().await];
    dropped.sort_unstable();
    assert_eq!(dropped, [peer(1), peer(2)]);
    assert!(drops_nobody(&mut channel).await);
    // Their places are free, and the others' stays are over too.
    assert_eq!(link.admit(peer(17)).await, Some(true));
    assert_eq!(link.admit(peer(18)).await, Some(true));
}

#[tokio::test]
async fn the_newest_open_channel_says_the_link_and_where_each_peer_is() {
    let home = home();
    let link = home.sanctum.link();
    let admin = home.alice().await;
    assert_eq!(link.link(), None);
    let first = opens(&link, "tcfirst").await;
    assert_eq!(link.link(), Some(led("tcfirst")));
    let second = opens(&link, "tcsecond").await;
    assert_eq!(link.link(), Some(led("tcsecond")));

    // Before a channel's first report nobody is connected.
    invites(&home, &admin).await;
    first.reconcile(vec![(peer(1), Taken::Direct)]).await;
    assert_eq!(link.path(&peer(1)), None);
    let report = vec![
        (peer(1), Taken::Direct),
        (peer(2), Taken::Relay),
        (peer(3), Taken::Away),
    ];
    second.reconcile(report).await;
    assert_eq!(link.path(&peer(1)), Some(Taken::Direct));
    assert_eq!(link.path(&peer(2)), Some(Taken::Relay));
    assert_eq!(link.path(&peer(3)), None);
    assert_eq!(link.path(&peer(4)), None);
    second.reconcile(Vec::new()).await;
    assert_eq!(link.path(&peer(1)), None);

    // A channel's link and report end with it.
    drop(second);
    assert_eq!(link.link(), Some(led("tcfirst")));
    assert_eq!(link.path(&peer(1)), Some(Taken::Direct));
    drop(first);
    assert_eq!((link.link(), link.path(&peer(1))), (None, None));
}

#[tokio::test]
async fn a_reported_peer_the_home_does_not_list_is_dropped() {
    let home = home();
    let link = home.sanctum.link();
    home.alice().await;
    let mut channel = opens(&link, "tc1").await;
    let mut other = opens(&link, "tc1").await;
    channel.reconcile(vec![(peer(1), Taken::Direct)]).await;
    // Every open channel is told.
    assert_eq!(channel.dropped().await, peer(1));
    assert_eq!(other.dropped().await, peer(1));
    assert!(drops_nobody(&mut channel).await);
    // It is connected no more, until the service reports it again.
    assert_eq!(link.path(&peer(1)), None);
}

#[tokio::test]
async fn setting_the_home_up_ends_every_socket_of_a_peer_that_was_provisional() {
    let home = home();
    let link = home.sanctum.link();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let mut channel = opens(&link, "tc1").await;
    let (mut hers, mut others) = (
        link.track(peer(1), Reach::Provisional).unwrap(),
        link.track(peer(2), Reach::Provisional).unwrap(),
    );
    assert!(goes_on(&mut hers).await);
    assert!(goes_on(&mut others).await);

    let people = home.sanctum.people().through(peer(1));
    people
        .setup(signed(&home, &alice()).await, &token)
        .await
        .unwrap();
    others.ended().await;
    assert_eq!(channel.dropped().await, peer(2));
    assert!(goes_on(&mut hers).await);
    assert!(drops_nobody(&mut channel).await);
    // What a refused peer opens afterwards is ended as soon as it is read.
    let mut late = link.track(peer(2), Reach::Provisional).unwrap();
    late.ended().await;
}

#[tokio::test]
async fn a_peer_stands_for_as_long_as_its_person_and_its_device_are_let_in() {
    let home = home_of_both();
    let link = home.sanctum.link();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let devices = home.sanctum.devices().through(peer(1));
    let hello = alice().device_hello("Laptop", Some(Admission::Setup(token)));
    let asking = devices.hello(&linked(), Ingress::Tunnel, hello).unwrap();
    let answer = alice().device_answers(asking.request(), Some(peer(1)));
    let Ok(Greeted::LetIn(_)) = devices.answer(asking, &answer).await else {
        panic!("the device is let in")
    };
    let admin = home.alice().await;
    let her = person_of(&admin);

    // Bob comes by an invitation, and his device through another peer.
    let (_, code) = invites(&home, &admin).await;
    let devices = home.sanctum.devices().through(peer(2));
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let hello = bob_and_device().device_hello("Phone", invited);
    let asking = devices.hello(&linked(), Ingress::Tunnel, hello).unwrap();
    let answer = bob_and_device().device_answers(asking.request(), Some(peer(2)));
    let Ok(Greeted::LetIn(his)) = devices.answer(asking, &answer).await else {
        panic!("his device is let in with him")
    };
    let him = his.caller.person();
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(him));

    let mut channel = opens(&link, "tc1").await;
    let (mut hers, mut his) = (
        link.track(peer(1), Reach::Standing(her)).unwrap(),
        link.track(peer(2), Reach::Standing(him)).unwrap(),
    );
    assert!(goes_on(&mut his).await);
    // Removing him ends what his installation holds, and nobody else's.
    keeps_out(&home, &admin, &bob()).await;
    his.ended().await;
    assert_eq!(channel.dropped().await, peer(2));
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert!(goes_on(&mut hers).await);

    // And removing her device ends what came through with it. It may come as far
    // as to hear of that, for as long as a stranger may stay.
    home.removes_device(&admin, &alice()).await;
    hers.ended().await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
    assert!(drops_nobody(&mut channel).await);
    home.clock.advance_ms(MINUTE_MS / 2);
    channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
    assert_eq!(channel.dropped().await, peer(1));
}

#[tokio::test]
async fn joining_peers_hold_so_many_sockets_and_keep_them_while_they_join() {
    let home = home();
    let link = home.sanctum.link();
    let admin = home.alice().await;
    let (invitation, _) = invites(&home, &admin).await;
    let why = |tracked: Result<sanctum::Tracked, Refusal>| {
        let why = tracked.map(drop).unwrap_err();
        (why.class, why.reason.as_str().to_owned())
    };
    let mut held = Vec::new();
    for byte in 1..=4 {
        held.push(link.track(peer(byte), Reach::Joining).unwrap());
        held.push(link.track(peer(byte), Reach::Joining).unwrap());
        let third = why(link.track(peer(byte), Reach::Joining));
        assert_eq!(third, (Class::RateLimited, "asking_too_often".to_owned()));
    }
    let ninth = why(link.track(peer(5), Reach::Joining));
    assert_eq!(ninth, (Class::RateLimited, "joining_full".to_owned()));
    // One whose device was let in holds a joining peer's socket no more,
    // and a seat is given back with its socket.
    held[0].let_in();
    let mut ninth = link.track(peer(5), Reach::Joining).unwrap();
    assert_eq!(why(link.track(peer(6), Reach::Joining)).1, "joining_full");
    drop(held.pop());
    let tenth = link.track(peer(6), Reach::Joining).unwrap();

    // What a joining peer holds beside its joining sockets ends as soon as
    // it is read, and all of it once the home is open to nobody new.
    let mut plain = link.track(peer(5), Reach::Provisional).unwrap();
    plain.ended().await;
    assert!(goes_on(&mut ninth).await);
    takes_back(&home, &admin, &invitation).await;
    drop(tenth);
    let mut late = link.track(peer(5), Reach::Joining).unwrap();
    late.ended().await;

    // A joining peer asks only so often in a minute.
    for _ in 0..30 {
        link.asks(&peer(9)).unwrap();
    }
    let often = link.asks(&peer(9)).unwrap_err();
    assert_eq!(often.reason.as_str(), "asking_too_often");
    link.asks(&peer(8)).unwrap();
    home.clock.advance_ms(MINUTE_MS);
    link.asks(&peer(9)).unwrap();
}

/// Whoever has the setup link administers the home, and through the link that is
/// from anywhere: there it opens the home for an hour, and another is made then.
#[tokio::test]
async fn a_home_is_set_up_through_the_link_for_an_hour() {
    let home = home();
    let link = home.sanctum.link();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    home.clock.advance_ms(60 * MINUTE_MS - 1);
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);
    let mut held = link.track(peer(1), Reach::Provisional).unwrap();
    assert!(goes_on(&mut held).await);
    let mut channel = opens(&link, "tc1").await;
    home.clock.advance_ms(1);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    assert_eq!(link.admit(peer(2)).await, Some(false));
    // The service's next report ends what was opened before.
    channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
    assert_eq!(channel.dropped().await, peer(1));
    held.ended().await;

    home.sanctum.mint_setup_token().await.unwrap();
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);
    // At the home's own address a link is as good as it was.
    let home = super::home();
    let late = home.sanctum.mint_setup_token().await.unwrap();
    home.clock.advance_ms(60 * MINUTE_MS);
    home.sets_up(&alice(), &late).await.unwrap();
    drop(token);
}

/// Her computer keeps its place in the list of those the link lets through. Until
/// she lets it back in it hears there that it was removed, where, and how it comes
/// back, and nothing else: no invitation that is open and no restore gets it
/// further. Then it stands by the same installation. For none of that anything
/// has to be open.
#[tokio::test]
async fn a_removed_device_hears_so_and_comes_back_once_it_is_let_back_in() {
    for restores in [false, true] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let token = home.sanctum.mint_setup_token().await.unwrap();
        let set_up = Some(Admission::Setup(token));
        let first = home.greets_through(peer(1), &alice(), set_up).await;
        let Ok(Greeted::LetIn(first)) = first else {
            panic!("the device that set the home up is let in")
        };
        let standing = Reach::Standing(first.caller.person());
        drop(first);
        let me = home.alice().await;
        home.removes_device(&me, &alice()).await;
        let hears = async |home: &Home| {
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            assert_eq!(home.sanctum.link().admit(peer(1)).await, Some(true));
            let greeted = home.greets_through(peer(1), &alice(), None).await;
            let Ok(Greeted::Waits(waits)) = greeted else {
                panic!("it stays out")
            };
            assert!(waits.message.starts_with("This device was removed here"));
            assert!(waits.message.ends_with("to let it back in."));
        };
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
        hears(&home).await;
        // Nobody else comes in by it meanwhile, and what they brought is good
        // at another.
        let (_, code) = invites(&home, &me).await;
        let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
        let his = bob_and_device();
        let by_hers = home.greets_through(peer(1), &his, invited()).await;
        assert_eq!(why(by_hers).1, "installation_anothers");
        let by_his = home.greets_through(peer(2), &his, invited()).await;
        assert!(matches!(by_his, Ok(Greeted::LetIn(_))));
        hears(&home).await;

        let home = if restores { restored(home).await } else { home };
        hears(&home).await;
        home.alice().await;
        drop(home.lets_device_in(&alice()).await);
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
        let back = home.greets_through(peer(1), &alice(), None).await;
        assert!(matches!(back, Ok(Greeted::LetIn(_))), "{restores}");
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
    }
}

/// *Replace everything* takes every key of an account, and says nothing of which
/// computer is the bad one: each that was let in keeps its place at the link. What
/// its person said of that very computer holds, here or by taking its key off alone,
/// though the key is listed again since.
#[tokio::test]
async fn a_replaced_account_leaves_its_place_to_each_computer_that_was_let_in() {
    let restored_since = "a restore put it out";
    let no_passkey = "the passkey that had let it in was taken off";
    let (no_key, key_again) = (
        "its key was taken off",
        "its key was taken off for a moment",
    );
    let was_closed = "her account was closed for a while";
    for (what, is_back, reach) in [
        ("it stands", false, Reach::Kept),
        ("it stands", true, Reach::Kept),
        (restored_since, false, Reach::Kept),
        (no_passkey, false, Reach::Kept),
        (was_closed, false, Reach::Kept),
        ("removed", false, Reach::Refused),
        ("removed", true, Reach::Refused),
        (no_key, false, Reach::Refused),
        (no_key, true, Reach::Refused),
        (key_again, false, Reach::Refused),
    ] {
        for is_read_between in [false, true] {
            let case = format!("{what}, back: {is_back}, read: {is_read_between}");
            let home = home_with_a_device(true).await;
            let home = match what == restored_since {
                true => restored(home).await,
                false => home,
            };
            if what == "removed" {
                let me = home.alice().await;
                home.removes_device(&me, &alice()).await;
            }
            if what == was_closed {
                home.directory.close(&alice().identifier);
                testing::follow_all(&home.sanctum).await;
                assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
            }
            let mut hers = alice();
            if what == no_passkey {
                hers.log = hers.without_its_passkey();
            } else if what == no_key {
                hers.log = hers.without_its_device("alice-recovery");
            } else if what == key_again {
                hers.log = hers.with_its_device_again();
            }
            home.directory.serve(&hers.identifier, hers.log.clone());
            if is_read_between && what == was_closed {
                home.alice().await;
                assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            } else if is_read_between {
                testing::follow_all(&home.sanctum).await;
            }
            home.directory
                .serve(&hers.identifier, hers.replaced(is_back));
            // However often it is read.
            for _ in 0..2 {
                let me = home.alice().await;
                assert_eq!(home.reach(&peer(1)).await, reach, "{case}");
                // She sees it where it has its place, and can end that.
                let state = &home.device_states(&me).await[0].1;
                if !is_back {
                    let has_one = reach == Reach::Kept;
                    assert_eq!(*state == "key_gone", has_one, "{case}: {state}");
                }
            }
        }
    }
}

/// One that only ever waited, or that she refused, was never let in.
#[tokio::test]
async fn a_replaced_account_leaves_no_place_to_a_computer_that_only_waited() {
    for refused in [false, true] {
        let home = home_with_a_device(true).await;
        let me = home.alice().await;
        let (invitation, _) = invites(&home, &me).await;
        let other = home.adds_device(alice(), "alice-recovery");
        let waits = home.greets_through(peer(2), &other, None).await;
        assert!(matches!(waits, Ok(Greeted::Waits(_))));
        takes_back(&home, &me, &invitation).await;
        if refused {
            answer(home.refuses_device(&me, &other).await);
        }
        assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
        home.directory
            .serve(&other.identifier, other.replaced(false));
        home.alice().await;
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused, "{refused}");
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    }
}

/// Nor was one that waited as everything was replaced, whatever it ended by then,
/// and that waits again since.
#[tokio::test]
async fn a_computer_that_waited_twice_was_let_in_by_neither() {
    let home = home_with_a_device(true).await;
    let mut other = home.adds_device(alice(), "alice-recovery");
    for _ in 0..2 {
        let me = home.alice().await;
        let (invitation, _) = invites(&home, &me).await;
        let waits = home.greets_through(peer(2), &other, None).await;
        assert!(matches!(waits, Ok(Greeted::Waits(_))));
        takes_back(&home, &me, &invitation).await;
        assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
        other.log = other.replaced(true);
        home.directory.serve(&other.identifier, other.log.clone());
        home.alice().await;
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    }
}

/// What she says of a computer that came by its place under a new key is said of
/// that computer: she refuses it, or takes that key off by itself. That everything
/// is replaced once more says nothing of it, and it comes again by the next key.
#[tokio::test]
async fn a_place_goes_by_the_key_that_its_computer_has_since() {
    for (what, reach) in [
        ("refused", Reach::Refused),
        ("its new key was taken off", Reach::Refused),
        ("everything was replaced again", Reach::Kept),
    ] {
        let home = home_with_a_device(true).await;
        home.directory
            .serve(&alice().identifier, alice().replaced(false));
        let me = home.alice().await;
        let anew = home.adds_device(alice(), "alice-recovery");
        for _ in 0..2 {
            let come = home.greets_through(peer(1), &anew, None).await;
            let Ok(Greeted::Waits(waits)) = come else {
                panic!("it waits for her")
            };
            assert!(waits.message.starts_with("This computer has a new key."));
        }
        // What is left of the key before is nothing that she could remove.
        let before = vec![(kid_of(&alice()), json!("removed"))];
        assert_eq!(home.device_states(&me).await, before);
        home.has_nothing_to_remove(&me, &alice()).await;

        if what == "refused" {
            answer(home.refuses_device(&me, &anew).await);
        } else {
            let log = match reach {
                Reach::Refused => anew.without_its_device("alice-recovery"),
                _ => anew.replaced(false),
            };
            home.directory.serve(&anew.identifier, log);
        }
        let me = home.alice().await;
        assert_eq!(home.reach(&peer(1)).await, reach, "{what}");
        let next = home.adds_device(anew.clone(), "alice-recovery");
        let come = home.greets_through(peer(1), &next, None).await;
        if reach == Reach::Refused {
            assert_eq!(why(come), not_let_in(), "{what}");
            continue;
        }
        assert!(matches!(come, Ok(Greeted::Waits(_))), "{what}");
        answer(home.refuses_device(&me, &next).await);
        assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    }
}

/// That a computer was let in is said of its place, and not of a key: once she said of
/// it what ends that, no key that it had before brings it back. It may come by that one
/// while the home is open to somebody, as a new one may, and has no place that outlasts
/// the next time that everything is replaced.
#[tokio::test]
async fn no_key_that_a_computer_had_before_brings_back_its_place() {
    for (is_let_in, is_taken_off) in [(false, false), (false, true), (true, false), (true, true)] {
        let case =
            format!("let in by its new key: {is_let_in}, which was taken off: {is_taken_off}");
        let home = home_with_a_device(true).await;
        home.directory
            .serve(&alice().identifier, alice().replaced(false));
        let me = home.alice().await;
        let anew = home.adds_device(alice(), "alice-recovery");
        if is_let_in {
            // At an address, and comes by its place after that.
            drop(home.lets_device_in(&anew).await);
        }
        let came = home.greets_through(peer(1), &anew, None).await;
        assert_eq!(matches!(came, Ok(Greeted::LetIn(_))), is_let_in);
        if is_taken_off {
            let log = anew.without_its_device("alice-recovery");
            home.directory.serve(&anew.identifier, log);
        } else if is_let_in {
            home.removes_device(&me, &anew).await;
        } else {
            answer(home.refuses_device(&me, &anew).await);
        }

        // Everything is replaced, and the key that it had at first is listed again.
        let mut before = alice();
        for is_listed in [true, false] {
            before.log = home.directory.log_of(&before.identifier);
            home.directory
                .serve(&before.identifier, before.replaced(is_listed));
            let me = home.alice().await;
            assert_eq!(home.reach(&peer(1)).await, Reach::Refused, "{case}");
            if is_listed {
                let (invitation, _) = invites(&home, &me).await;
                is_out(home.greets_through(peer(1), &before, None).await, KEY_GONE);
                takes_back(&home, &me, &invitation).await;
                assert_eq!(home.reach(&peer(1)).await, Reach::Kept, "{case}");
            }
        }
    }
}

/// A second key of a computer may be let in while the first one still is. The place is
/// the newer one's then, and goes by what she says of that: of the older she says that
/// it is to go, and the computer is let in all the same.
#[tokio::test]
async fn a_computer_keeps_its_place_as_an_older_key_of_it_is_removed() {
    for (removed, reach) in [
        (None, Reach::Kept),
        (Some("the older"), Reach::Kept),
        (Some("the newer"), Reach::Refused),
        (Some("the older, off its account"), Reach::Kept),
        (Some("the newer, off its account"), Reach::Refused),
    ] {
        let home = home_with_a_device(true).await;
        let me = home.alice().await;
        let newer = home.adds_device(alice(), "alice-recovery");
        let mut older = alice();
        older.log = newer.log.clone();
        let come = home.greets_through(peer(1), &newer, None).await;
        let Ok(Greeted::Waits(mut waits)) = come else {
            panic!("it waits for her")
        };
        home.confirms(&waits, &newer).await.unwrap();
        let settled = home.settled(&mut waits).await;
        assert!(matches!(settled, Ok(Settled::LetIn(_))));
        let states = home.device_states(&me).await;
        assert!(states.iter().all(|(_, state)| state == "admitted") && states.len() == 2);

        let mut last = newer.clone();
        match removed {
            None => {}
            Some("the older") => home.removes_device(&me, &older).await,
            Some("the newer") => home.removes_device(&me, &newer).await,
            Some(which) => {
                let its = if which.starts_with("the older") {
                    &older
                } else {
                    &newer
                };
                last.log = its.without_its_device("alice-recovery");
                home.directory.serve(&last.identifier, last.log.clone());
                home.alice().await;
            }
        }
        if reach == Reach::Kept {
            let stands = Reach::Standing(person_of(&me));
            assert_eq!(home.reach(&peer(1)).await, stands, "{removed:?}");
        }
        home.directory.serve(&last.identifier, last.replaced(false));
        home.alice().await;
        assert_eq!(home.reach(&peer(1)).await, reach, "{removed:?}");
    }
}

/// Nor does it lose its place without a word of hers. A second key waited there while
/// the first was let in still, and everything is replaced but for that one: it has
/// the place as it comes, and with it that the computer was let in.
#[tokio::test]
async fn a_key_that_waited_beside_another_has_the_place_of_both() {
    let home = home_with_a_device(true).await;
    let newer = home.adds_device(alice(), "alice-recovery");
    let come = home.greets_through(peer(1), &newer, None).await;
    assert!(matches!(come, Ok(Greeted::Waits(_))));
    let mut last = newer.clone();
    for is_listed in [true, false] {
        last.log = last.replaced(is_listed);
        home.directory.serve(&last.identifier, last.log.clone());
        let me = home.alice().await;
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept, "{is_listed}");
        if is_listed {
            is_out(home.greets_through(peer(1), &last, None).await, KEY_GONE);
        }
        let states = home.device_states(&me).await;
        assert!(states.contains(&(kid_of(&newer), json!("key_gone"))));
        assert!(states.contains(&(kid_of(&alice()), json!("removed"))));
    }
}

/// It is the computer's whichever key comes by it: also one from before, which is out
/// and is listed again. She sees it under that one then, and ends it there.
#[tokio::test]
async fn a_place_goes_back_to_a_key_from_before_with_all_that_is_known_of_it() {
    for is_removed in [false, true] {
        let home = home_with_a_device(true).await;
        home.directory
            .serve(&alice().identifier, alice().replaced(true));
        home.alice().await;
        let anew = home.adds_device(alice(), "alice-recovery");
        let come = home.greets_through(peer(1), &anew, None).await;
        assert!(matches!(come, Ok(Greeted::Waits(_))));
        is_out(home.greets_through(peer(1), &alice(), None).await, KEY_GONE);
        let me = home.alice().await;
        let its = vec![(kid_of(&alice()), json!("key_gone"))];
        assert_eq!(home.device_states(&me).await, its);
        if is_removed {
            home.removes_device(&me, &alice()).await;
        }
        home.directory.serve(&anew.identifier, anew.replaced(false));
        let me = home.alice().await;
        let (reach, state) = match is_removed {
            true => (Reach::Refused, "removed"),
            false => (Reach::Kept, "key_gone"),
        };
        assert_eq!(home.reach(&peer(1)).await, reach);
        let states = home.device_states(&me).await;
        assert!(
            states.contains(&(kid_of(&alice()), json!(state))),
            "{states:?}"
        );
    }
}

/// Her only computer has a new key, and comes by its place with nobody's help. It
/// stands once she confirmed by the passkey that her account has by then. The key
/// that it had gets nobody further, and nobody is asked about there but her.
#[tokio::test]
async fn somebody_who_replaced_everything_comes_back_by_the_place_of_their_computer() {
    for restores in [false, true] {
        let home = home_with_a_device(true).await;
        let home = if restores { restored(home).await } else { home };
        home.directory
            .serve(&alice().identifier, alice().replaced(false));
        let me = home.alice().await;
        let link = home.sanctum.link();
        for _ in 0..2 {
            assert_eq!(link.admit(peer(1)).await, Some(true));
            let old = home.greets_through(peer(1), &alice(), None).await;
            assert_eq!(why(old), not_let_in(), "{restores}");
        }
        home.directory.asked();
        let his = home.greets_through(peer(1), &bob_and_device(), None).await;
        assert_eq!(why(his), not_let_in());
        let code = Some(Admission::Invitation(Secret::new("A".repeat(43))));
        let his = home.greets_through(peer(1), &bob_and_device(), code).await;
        assert_eq!(why(his).1, "installation_anothers");
        assert!(home.directory.asked().is_empty(), "his directory is asked");

        let anew = home.adds_device(alice(), "alice-recovery");
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
        let Ok(Greeted::Waits(mut waits)) = home.greets_through(peer(1), &anew, None).await else {
            panic!("it waits for her")
        };
        let says =
            "This computer has a new key. Confirm with your passkey, on this device, to let it in.";
        assert_eq!(waits.message, says);
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        home.confirms(&waits, &anew).await.unwrap();
        let settled = home.settled(&mut waits).await;
        assert!(matches!(settled, Ok(Settled::LetIn(_))));
        let standing = Reach::Standing(person_of(&me));
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
        // The place is the new key's, so nothing may come back by the old one.
        let stands = [(anew, "admitted"), (alice(), "removed")];
        assert_eq!(
            home.device_states(&me).await,
            stands.map(|(of, is)| (kid_of(&of), json!(is)))
        );
    }
}

/// She is back, and has the lost one ring no more. One whose key her account lists
/// still has its way back, as any that is removed. One that could not come back by
/// anything is said to be removed, and there is nothing to remove of it.
#[tokio::test]
async fn a_computer_that_is_out_by_its_key_is_removed_like_any_other() {
    for (log, reach) in [
        (alice().replaced(false), Reach::Refused),
        (alice().with_its_passkey_again(), Reach::Kept),
    ] {
        let home = home_with_a_device(true).await;
        home.directory.serve(&alice().identifier, log);
        let me = home.alice().await;
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        let is = |state: &str| vec![(kid_of(&alice()), json!(state))];
        assert_eq!(home.device_states(&me).await, is("key_gone"));
        home.removes_device(&me, &alice()).await;
        assert_eq!(home.device_states(&me).await, is("removed"));
        assert_eq!(home.reach(&peer(1)).await, reach);
        home.has_nothing_to_remove(&me, &alice()).await;
    }

    // Its key was taken off by itself, or it had come by no link.
    for by_the_link in [true, false] {
        let home = if by_the_link {
            home_with_a_device(true).await
        } else {
            let home = home_with(None, everyone(), &[]);
            home.alice().await;
            drop(home.lets_device_in(&alice()).await);
            home
        };
        let log = match by_the_link {
            true => alice().without_its_device("alice-recovery"),
            false => alice().replaced(false),
        };
        home.directory.serve(&alice().identifier, log);
        let me = home.alice().await;
        let removed = vec![(kid_of(&alice()), json!("removed"))];
        assert_eq!(home.device_states(&me).await, removed, "{by_the_link}");
        home.has_nothing_to_remove(&me, &alice()).await;
    }
}

/// However a computer got its installation it keeps it as everything is replaced: it was
/// let in at an address and told of it there, its person had come by it in a browser
/// before, or it came by another since it was out.
#[tokio::test]
async fn a_computer_keeps_its_place_however_it_came_by_that() {
    for how in ["told at an address", "a browser first", "another since"] {
        let home = match how {
            "another since" => home_with_a_device(true).await,
            _ => home_with(None, everyone(), &[]),
        };
        let (mut account, mut by) = (alice(), peer(1));
        match how {
            "told at an address" => {
                home.alice().await;
                let let_in = home.lets_device_in(&alice()).await;
                let listed = home.sanctum.devices().tunnel(&let_in.caller, by).await;
                assert_eq!(listed, Ok(true));
            }
            "a browser first" => {
                let token = home.sanctum.mint_setup_token().await.unwrap();
                let people = home.sanctum.people().through(by);
                let opened = people.setup(signed(&home, &alice()).await, &token).await;
                opened.unwrap();
                let come = home.greets_through(by, &alice(), None).await;
                let Ok(Greeted::Waits(mut waits)) = come else {
                    panic!("it waits for her")
                };
                home.confirms(&waits, &alice()).await.unwrap();
                let settled = home.settled(&mut waits).await;
                assert!(matches!(settled, Ok(Settled::LetIn(_))));
            }
            _ => {
                account.log = account.replaced(true);
                home.directory
                    .serve(&account.identifier, account.log.clone());
                let me = home.alice().await;
                by = peer(2);
                let (invitation, _) = invites(&home, &me).await;
                is_out(home.greets_through(by, &account, None).await, KEY_GONE);
                takes_back(&home, &me, &invitation).await;
                assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
            }
        }
        home.directory
            .serve(&account.identifier, account.replaced(false));
        home.alice().await;
        assert_eq!(home.reach(&by).await, Reach::Kept, "{how}");
    }
}

/// A new key that waits at the place of one that is let in takes nothing from that one.
#[tokio::test]
async fn a_key_that_waits_takes_no_place_from_one_that_is_let_in() {
    let home = home_with_a_device(true).await;
    let me = home.alice().await;
    let newer = home.adds_device(alice(), "alice-recovery");
    let come = home.greets_through(peer(1), &newer, None).await;
    assert!(matches!(come, Ok(Greeted::Waits(_))));
    let standing = Reach::Standing(person_of(&me));
    assert_eq!(home.reach(&peer(1)).await, standing);
}

/// One that has no place at the link may ask to come back too, for as long as its own
/// key is listed: only the passkey that had let it in was taken off.
#[tokio::test]
async fn a_computer_without_a_place_may_ask_to_come_back_by_its_key() {
    let home = home_with(None, everyone(), &[]);
    home.alice().await;
    drop(home.lets_device_in(&alice()).await);
    home.directory
        .serve(&alice().identifier, alice().with_its_passkey_again());
    let me = home.alice().await;
    for state in ["key_gone", "removed"] {
        let its = vec![(kid_of(&alice()), json!(state))];
        assert_eq!(home.device_states(&me).await, its);
        if state == "key_gone" {
            home.removes_device(&me, &alice()).await;
        }
    }
}

/// Nobody of hers stands here any more, so the home hears that her account is closed
/// as the next says hello there.
#[tokio::test]
async fn a_place_of_a_closed_account_is_good_for_nothing() {
    let home = home_with_a_device(true).await;
    home.directory
        .serve(&alice().identifier, alice().replaced(false));
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    let anew = home.adds_device(alice(), "alice-recovery");
    home.directory.close(&alice().identifier);
    assert!(home.greets_through(peer(1), &anew, None).await.is_err());
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// Whoever is listed comes by connections of their own: strangers who fill theirs
/// keep no one out who was here, and one who was takes none of a stranger's.
#[tokio::test]
async fn an_installation_that_is_kept_takes_no_strangers_place() {
    let home = home_with_a_device(true).await;
    let link = home.sanctum.link();
    let me = home.alice().await;
    home.removes_device(&me, &alice()).await;
    invites(&home, &me).await;
    let mut channel = opens(&link, "tc1").await;
    for byte in 2..=17 {
        assert_eq!(link.admit(peer(byte)).await, Some(true), "{byte}");
    }
    assert_eq!(link.admit(peer(18)).await, Some(false));
    assert_eq!(link.admit(peer(1)).await, Some(true));
    let hers = || link.track(peer(1), Reach::Kept);
    let (first, second) = (hers().unwrap(), hers().unwrap());
    assert!(hers().is_err(), "it has as many as any one stranger");
    let held: Vec<_> = (2..=9)
        .map(|byte| link.track(peer(byte), Reach::Joining).unwrap())
        .collect();
    assert!(link.track(peer(10), Reach::Joining).is_err());
    drop(first);
    let again = hers().unwrap();
    // It stays no longer than they do, where it does not say whose it is.
    let report = || vec![(peer(1), Taken::Relay)];
    channel.reconcile(report()).await;
    assert!(drops_nobody(&mut channel).await);
    home.clock.advance_ms(MINUTE_MS / 2);
    channel.reconcile(report()).await;
    assert_eq!(channel.dropped().await, peer(1));
    assert_eq!(link.admit(peer(1)).await, Some(true));
    drop((second, again, held));
}

/// A computer that was given another installation, as by a new link, is listed by
/// that alone.
#[tokio::test]
async fn a_device_has_one_installation_the_last_it_came_through() {
    let home = home_with(None, everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let first = home.greets_through(peer(1), &alice(), set_up).await;
    let Ok(Greeted::LetIn(first)) = first else {
        panic!("the device that set the home up is let in")
    };
    let standing = Reach::Standing(first.caller.person());
    // One she came through by a browser is no device's.
    let again = home.sanctum.mint_setup_token().await.unwrap();
    let people = home.sanctum.people().through(peer(3));
    let by_browser = people.setup(signed(&home, &alice()).await, &again);
    by_browser.await.unwrap();
    let mut held = home.sanctum.link().track(peer(1), standing).unwrap();
    assert!(goes_on(&mut held).await);

    let second = home.greets_through(peer(2), &alice(), None).await;
    assert!(matches!(second, Ok(Greeted::LetIn(_))));
    assert_eq!(home.reach(&peer(2)).await, standing);
    assert_eq!(home.reach(&peer(3)).await, standing);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let ended = timeout(WITHIN, held.ended()).await;
    ended.expect("what the first held ends");
}

/// A device that waits has shown whose it is. It takes no place of those who have
/// not, it waits on once the home is open to nobody new, and no report ends its
/// stay.
#[tokio::test]
async fn a_device_that_waits_takes_no_strangers_place_and_stays_until_it_is_answered() {
    for is_let_in in [true, false] {
        let home = home_with(None, everyone(), &[]);
        let link = home.sanctum.link();
        let me = home.alice().await;
        let (invitation, _) = invites(&home, &me).await;
        let mut channel = opens(&link, "tc1").await;
        let mut held: Vec<_> = (1..=8)
            .map(|byte| link.track(peer(byte), Reach::Joining).unwrap())
            .collect();
        for byte in 1..=2 {
            assert_eq!(link.admit(peer(byte)).await, Some(true));
        }
        assert!(link.track(peer(9), Reach::Joining).is_err());
        let mut waits = home.waits_by(peer(1), &alice()).await;
        held[0].waits(&waits).unwrap();
        held.push(link.track(peer(9), Reach::Joining).unwrap());

        // Nine minutes on, and the home closed to whoever is new, a stranger is
        // gone and her device is not.
        home.clock.advance_ms(9 * MINUTE_MS);
        let report = vec![(peer(1), Taken::Relay), (peer(2), Taken::Relay)];
        channel.reconcile(report).await;
        assert_eq!(channel.dropped().await, peer(2));
        takes_back(&home, &me, &invitation).await;
        held[2].ended().await;
        assert!(goes_on(&mut held[0]).await);
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        assert_eq!(link.admit(peer(1)).await, Some(true));

        if is_let_in {
            home.confirms(&waits, &alice()).await.unwrap();
            let settled = home.settled(&mut waits).await;
            assert!(matches!(settled, Ok(Settled::LetIn(_))));
            held[0].let_in();
            assert_eq!(home.reach(&peer(1)).await, Reach::Standing(person_of(&me)));
        } else {
            // It may come again, to hear that she refused it, and waits on there.
            answer(home.refuses_device(&me, &alice()).await);
            let settled = home.settled(&mut waits).await;
            assert!(matches!(settled, Ok(Settled::Refused)));
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            let told = home.greets_through(peer(1), &alice(), None).await;
            let Ok(Greeted::Waits(again)) = told else {
                panic!("it waits on")
            };
            assert_eq!(again.message, waits.message);
        }
        assert!(goes_on(&mut held[0]).await);
    }
}

/// An invitation is for somebody new. Who is here already and brings one with
/// another computer is told that it did nothing, and it is good for another.
#[tokio::test]
async fn a_device_of_somebody_who_is_here_is_told_that_its_invitation_was_not_used() {
    let home = home_with(None, everyone(), &[]);
    let me = home.alice().await;
    let (_, code) = invites(&home, &me).await;
    let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
    for brought in [true, false] {
        let admission = invited().filter(|_| brought);
        let hers = home.greets_through(peer(1), &alice(), admission).await;
        let Ok(Greeted::Waits(waits)) = hers else {
            panic!("her device waits for her")
        };
        let unused = "You are already a member of this CYFR, so your invitation wasn't used.";
        assert_eq!(waits.message.starts_with(unused), brought);
        let lets_in = "Confirm with your passkey, on this device, to let it in.";
        assert!(waits.message.ends_with(lets_in), "{}", waits.message);
        // Its app shows all of it.
        assert!(waits.message.chars().count() <= MAX_SAID_CHARS);
    }
    let his = bob_and_device();
    let his = home.greets_through(peer(2), &his, invited()).await;
    assert!(matches!(his, Ok(Greeted::LetIn(_))));
}

/// Devices that are out keep nobody waiting outside, however many there are and
/// in whose hands: no new one, and none that is out as well, which is always told
/// why. That is so of those that their person removed, and of one that they refuse
/// while it waits.
#[tokio::test]
async fn devices_that_are_out_keep_no_other_one_outside() {
    let home = home_with(None, everyone(), &[]);
    let link = home.sanctum.link();
    let me = home.alice().await;
    invites(&home, &me).await;
    let waits_at = async |byte: u8, device: &Account| {
        let tracked = link.track(peer(byte), Reach::Joining).unwrap();
        let waits = home.waits_by(peer(byte), device).await;
        let seated = tracked.waits(&waits);
        (tracked, waits, seated)
    };
    let mut held = Vec::new();
    for byte in 1..=6 {
        let out = home.adds_device(alice(), "alice-recovery");
        let (tracked, _, seated) = waits_at(byte, &out).await;
        seated.unwrap();
        drop(tracked);
        answer(home.refuses_device(&me, &out).await);
        let (tracked, waits, seated) = waits_at(byte, &out).await;
        seated.unwrap();
        assert!(waits.message.starts_with("This device was removed here"));
        held.push(tracked);
    }
    // Four new ones wait beside them, and there is no place for a fifth.
    let mut new = Vec::new();
    for byte in 7..=10 {
        let device = home.adds_device(alice(), "alice-recovery");
        let (tracked, waits, seated) = waits_at(byte, &device).await;
        seated.unwrap();
        new.push((tracked, waits, device));
    }
    let another = home.adds_device(alice(), "alice-recovery");
    let (fifth, waits, seated) = waits_at(11, &another).await;
    let full = (Class::RateLimited, "waiting_full".to_owned());
    assert_eq!(why(seated), full);
    // One that she refuses waits on where it is, and leaves its place to it.
    let (mut tracked, mut its, device) = new.remove(0);
    answer(home.refuses_device(&me, &device).await);
    let settled = home.settled(&mut its).await;
    assert!(matches!(settled, Ok(Settled::Refused)));
    tracked.waits(&its).unwrap();
    fifth.waits(&waits).unwrap();
    assert!(goes_on(&mut tracked).await);
    for tracked in &mut held {
        assert!(goes_on(tracked).await);
    }
}

/// A device waits in one place, by the connection it opened last. So it fills no
/// more than that of the four its person's new ones have, as often as it comes and
/// by whichever installation, and is not kept out by a connection of its own that
/// is gone and has not ended yet.
#[tokio::test]
async fn a_device_waits_by_the_connection_it_opened_last() {
    for is_out in [false, true] {
        let home = home_with(None, everyone(), &[]);
        let link = home.sanctum.link();
        let me = home.alice().await;
        invites(&home, &me).await;
        let waits = async |tracked: Tracked, byte: u8, device: &Account| {
            let waits = home.waits_by(peer(byte), device).await;
            tracked.waits(&waits).unwrap();
            tracked
        };
        let opens = |byte: u8| link.track(peer(byte), Reach::Joining).unwrap();
        let device = home.adds_device(alice(), "alice-recovery");
        let mut last = waits(opens(1), 1, &device).await;
        if is_out {
            answer(home.refuses_device(&me, &device).await);
        }
        for byte in [1, 2, 2, 1, 2] {
            let next = waits(opens(byte), byte, &device).await;
            let mut before = std::mem::replace(&mut last, next);
            let ended = timeout(WITHIN, before.ended()).await;
            ended.expect("where it waited before ends");
        }
        let mut others = Vec::new();
        for byte in 3..=5 {
            let another = home.adds_device(alice(), "alice-recovery");
            others.push(waits(opens(byte), byte, &another).await);
        }
        assert!(goes_on(&mut last).await);
        for other in &mut others {
            assert!(goes_on(other).await);
        }
    }
}

/// Of two hellos of one device the newest is the one over the connection that it
/// opened last, whichever the home answers first, and though that connection has gone
/// by then. The older one is refused and nothing of it is written: neither its
/// installation, which that computer has no more, nor what it was called.
#[tokio::test]
async fn an_older_hello_that_is_answered_late_changes_nothing() {
    for (is_let_in, is_gone) in [(false, false), (false, true), (true, false), (true, true)] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let me = home.alice().await;
        let device = if is_let_in {
            drop(home.lets_device_in(&alice()).await);
            alice()
        } else {
            home.adds_device(alice(), "alice-recovery")
        };
        invites(&home, &me).await;
        let link = home.sanctum.link();
        // One that began after both, and of which nothing comes, holds off neither.
        let [older, last, _] = [(); 3].map(|()| link.begins());
        let says = async |nth: u64, by: PeerKey, name: &str| {
            let devices = home.sanctum.devices().through(by).over(nth);
            greets(&devices, by, &device, device.device_hello(name, None)).await
        };
        let held = link.track(peer(2), Reach::Joining).unwrap();
        let reach = match says(last, peer(2), "Laptop now").await.unwrap() {
            Greeted::Waits(waits) => {
                held.waits(&waits).unwrap();
                Reach::Kept
            }
            Greeted::LetIn(_) => {
                held.let_in();
                Reach::Standing(person_of(&me))
            }
        };
        let held = (!is_gone).then_some(held);
        let late = says(older, peer(1), "Laptop before").await;
        assert_eq!(why(late), (Class::Unavailable, "came_again".to_owned()));
        assert_eq!(home.reach(&peer(2)).await, reach, "{is_let_in}, {is_gone}");
        assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
        assert!(home.keeps("Laptop now") && !home.keeps("Laptop before"));
        if let Some(mut held) = held {
            assert!(goes_on(&mut held).await);
        }
    }
}

/// So it is with one that waits by the link as its person lets it in: it is let in by
/// the installation it said hello through last, and comes again from the one before.
#[tokio::test]
async fn a_device_that_waited_twice_is_let_in_where_it_came_last() {
    let home = home_with(None, everyone(), &[]);
    let me = home.alice().await;
    invites(&home, &me).await;
    let mut waiting = Vec::new();
    for byte in [1, 2] {
        let greeted = home.greets_through(peer(byte), &alice(), None).await;
        let Ok(Greeted::Waits(waits)) = greeted else {
            panic!("it waits for her")
        };
        waiting.push(waits);
    }
    home.confirms(&waiting[1], &alice()).await.unwrap();
    let before = home.settled(&mut waiting[0]).await;
    assert_eq!(why(before).1, "came_again");
    let last = home.settled(&mut waiting[1]).await;
    assert!(matches!(last, Ok(Settled::LetIn(_))));
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(person_of(&me)));
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
}

/// A device that is let in says too by which installation it would come, over any
/// channel of its own. What one says that it has left for another is refused, and not
/// for being somebody else's: the later one has said which is its. The same one told
/// again changes nothing, and a later connection may say another, also one that began
/// by a certificate.
#[tokio::test]
async fn an_older_channel_names_no_other_installation_than_a_later_one_did() {
    let home = home_with(None, everyone(), &[]);
    let me = home.alice().await;
    let devices = home.sanctum.devices();
    let stands = Reach::Standing(person_of(&me));
    let older = home.lets_device_in(&alice()).await;
    assert_eq!(devices.tunnel(&older.caller, peer(1)).await, Ok(true));
    let (invitation, _) = invites(&home, &me).await;
    let come = home.greets_through(peer(2), &alice(), None).await;
    assert!(matches!(come, Ok(Greeted::LetIn(_))));
    takes_back(&home, &me, &invitation).await;
    for (by, told) in [(2, None), (1, Some("came_again"))] {
        let told_late = devices.tunnel(&older.caller, peer(by)).await;
        match told {
            None => assert_eq!(told_late, Ok(true)),
            Some(reason) => assert_eq!(why(told_late), (Class::Unavailable, reason.to_owned())),
        }
        assert_eq!(home.reach(&peer(2)).await, stands);
        assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    }

    let Ok(Greeted::LetIn(later)) = home.says_hello(&alice(), ORIGIN, None).await else {
        panic!("it is let in")
    };
    assert_eq!(devices.tunnel(&later.caller, peer(3)).await, Ok(true));
    let certificate = later.certificate.clone().expect("it was issued one");
    let client = certificate.terms().client_id.clone();
    let asked = devices.connect(ORIGIN, Ingress::Proxy, (&client, READS), *certificate);
    let proving = asked.await.unwrap();
    let proof = alice().device_proves(proving.challenge());
    let last = devices.proven(proving, &proof).await.unwrap();
    assert_eq!(devices.tunnel(&last.caller, peer(4)).await, Ok(true));
    for caller in [&older.caller, &later.caller] {
        assert_eq!(why(devices.tunnel(caller, peer(3)).await).1, "came_again");
    }
    assert_eq!(home.reach(&peer(4)).await, stands);
    assert_eq!(home.reach(&peer(3)).await, Reach::Refused);
}

/// A connection is as old as its beginning. At an address the home reads its rows
/// before it asks for a proof, however long that takes, and one that begins by the link
/// meanwhile is the later one.
#[tokio::test]
async fn a_connection_is_no_later_for_what_the_home_reads_for_it() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let me = home.alice().await;
    let devices = home.sanctum.devices();
    let let_in = home.lets_device_in(&alice()).await;
    devices.closed(&let_in.caller).await.unwrap();
    let certificate = let_in.certificate.expect("it was issued one");
    let client = certificate.terms().client_id.clone();
    invites(&home, &me).await;

    // Whoever reads here waits for these.
    let mut reads = Vec::new();
    for _ in 0..3 {
        let (done, wait) = std::sync::mpsc::channel::<()>();
        let mut read = Box::pin(home.sanctum.store().read(move |_| {
            let _ = wait.recv_timeout(WITHIN);
            Ok::<_, Refusal>(())
        }));
        assert!(at_once(read.as_mut()).is_none());
        reads.push((done, read));
    }
    let connects = devices.connect(ORIGIN, Ingress::Proxy, (&client, READS), *certificate);
    let mut connects = std::pin::pin!(connects);
    assert!(at_once(connects.as_mut()).is_none(), "its rows are read");
    let by_link = home.sanctum.devices().through(peer(2));
    let hello = alice().device_hello("Laptop", None);
    let asking = by_link.hello(&linked(), Ingress::Tunnel, hello).unwrap();
    for (done, read) in reads {
        drop(done);
        read.await.unwrap();
    }

    let proving = connects.await.unwrap();
    let proof = alice().device_proves(proving.challenge());
    let older = devices.proven(proving, &proof).await.unwrap();
    assert_eq!(devices.tunnel(&older.caller, peer(1)).await, Ok(true));
    let answer = alice().device_answers(asking.request(), Some(peer(2)));
    let later = by_link.answer(asking, &answer).await;
    assert!(matches!(later, Ok(Greeted::LetIn(_))));
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(person_of(&me)));
}

/// Nor does one that waited by the link as its person let it in at an address, and said
/// there that it comes by another since. By the same one it is let in at both.
#[tokio::test]
async fn a_wait_that_ends_late_gives_back_no_installation() {
    for is_same in [true, false] {
        let home = home_with(None, everyone(), &[]);
        let me = home.alice().await;
        let (invitation, _) = invites(&home, &me).await;
        let come = home.greets_through(peer(1), &alice(), None).await;
        let Ok(Greeted::Waits(mut waits)) = come else {
            panic!("it waits for her")
        };
        takes_back(&home, &me, &invitation).await;
        let there = home.lets_device_in(&alice()).await;
        let by = peer(if is_same { 1 } else { 2 });
        let listed = home.sanctum.devices().tunnel(&there.caller, by).await;
        assert_eq!(listed, Ok(true));
        let settled = home.settled(&mut waits).await;
        if is_same {
            assert!(matches!(settled, Ok(Settled::LetIn(_))));
        } else {
            assert_eq!(why(settled).1, "came_again");
        }
        assert_eq!(home.reach(&by).await, Reach::Standing(person_of(&me)));
    }
}

/// One that only waited as the home was restored is as new as it was: nobody had
/// let it in, and nobody sent it away.
#[tokio::test]
async fn a_device_that_waited_as_the_home_was_restored_waits_on_as_a_new_one() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let me = home.alice().await;
    invites(&home, &me).await;
    let came = home.greets_through(peer(1), &alice(), None).await;
    assert!(matches!(came, Ok(Greeted::Waits(_))));
    let home = restored(home).await;
    let came = home.greets_through(peer(1), &alice(), None).await;
    let Ok(Greeted::Waits(mut waits)) = came else {
        panic!("it waits for her")
    };
    assert!(waits.message.starts_with("This device is new here."));
    home.confirms(&waits, &alice()).await.unwrap();
    home.came_in(&mut waits).await;
}

/// What she signed for a device that a restore put out is good no more once she
/// removes it.
#[tokio::test]
async fn what_was_signed_for_a_suspended_device_goes_as_it_is_removed() {
    let home = restored_with_a_device(false).await;
    let waits = home.waits_to_be_let_back_in(None).await;
    let devices = home.sanctum.devices();
    let signed = alice().passkey_answers(&devices.asked(&waits).await.unwrap());
    let me = home.alice().await;
    home.removes_device(&me, &alice()).await;
    let over = devices.confirmed(&waits, signed).await.unwrap_err();
    assert_eq!(over.reason.as_str(), "let_in_over");
}

#[tokio::test]
async fn four_devices_of_one_person_wait_at_once_and_four_of_anothers() {
    let home = home_with(None, everyone(), &[]);
    let link = home.sanctum.link();
    let me = home.alice().await;
    home.bob_comes(&me).await;
    invites(&home, &me).await;
    let (mut held, mut last) = (Vec::new(), None);
    for byte in 1..=5 {
        let another = home.adds_device(alice(), "alice-recovery");
        let tracked = link.track(peer(byte), Reach::Joining).unwrap();
        let waits = home.waits_by(peer(byte), &another).await;
        let seated = tracked.waits(&waits);
        if byte < 5 {
            seated.unwrap();
        } else {
            let full = (Class::RateLimited, "waiting_full".to_owned());
            assert_eq!(why(seated), full);
            last = Some(another);
        }
        held.push(tracked);
    }
    let his = link.track(peer(6), Reach::Joining).unwrap();
    let waits = home.waits_by(peer(6), &bob_and_device()).await;
    his.waits(&waits).unwrap();
    // One that leaves gives its place back, and whoever found none comes again.
    drop(held.remove(0));
    let last = last.expect("the fifth found none");
    let waits = home.waits_by(peer(5), &last).await;
    held[3].waits(&waits).unwrap();
}

/// An installation somebody came through by a browser alone is no device's way
/// back, and a restore keeps nothing of it: it reaches the home no more until
/// somebody is invited, who may then come through it as through any.
#[tokio::test]
async fn a_restore_keeps_no_installation_that_no_device_came_through() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let people = home.sanctum.people().through(peer(1));
    let opened = people.setup(signed(&home, &alice()).await, &token).await;
    let admin = caller_of(&home, opened.unwrap()).await;
    let stands = Reach::Standing(person_of(&admin));
    assert_eq!(home.reach(&peer(1)).await, stands);

    let home = restored(home).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let joined = home
        .greets_through(peer(1), &bob_and_device(), invited)
        .await;
    assert!(matches!(joined, Ok(Greeted::LetIn(_))));
}

#[tokio::test]
async fn a_setup_token_a_snapshot_held_unopened_opens_nothing_once_the_home_is_restored() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let home = restored(home).await;
    let brought = || Some(Admission::Setup(Secret::new(token.expose_secret().clone())));
    for account in [alice(), bob()] {
        assert_eq!(refused(home.sets_up(&account, &token).await), closed());
        let greeted = home.greets_through(peer(1), &alice(), brought()).await;
        assert_eq!(why(greeted), closed());
    }
    // It is a home that was given a token still: nobody is its first person
    // by signing in.
    let people = home.sanctum.people();
    let plain = people.sign_in(signed(&home, &alice()).await).await;
    assert_eq!(
        refused(plain),
        (Class::SetupRequired, "not_set_up".to_owned())
    );
    // The next it is given opens it.
    let again = home.sanctum.mint_setup_token().await.unwrap();
    assert!(home.sets_up(&alice(), &again).await.is_ok());
}

#[tokio::test]
async fn a_device_a_restore_put_out_waits_where_it_came_by_until_its_person_lets_it_back_in() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let Ok(Greeted::LetIn(first)) = home.greets_through(peer(1), &alice(), set_up).await else {
        panic!("the device that set the home up is let in")
    };
    let her = first.caller.person();
    // Bob comes by an invitation, his device through an installation of
    // his own.
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let his = bob_and_device();
    let joined = home.greets_through(peer(2), &his, invited).await;
    let Ok(Greeted::LetIn(his)) = joined else {
        panic!("his device is let in with him")
    };
    let him = his.caller.person();
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(him));
    let old = first.certificate.clone().expect("it is issued one");
    drop((first, his));

    // After a restore each installation is a way back, and no more.
    let home = restored(home).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
    assert_eq!(home.reach(&peer(3)).await, Reach::Refused);
    // It is one for its own person alone: nobody else is let in through it, and
    // whether the home knows them is not told.
    let carol = carol().with_its_device("page-key-00");
    for other in [bob_and_device(), carol] {
        let others = home.greets_through(peer(1), &other, None).await;
        assert_eq!(why(others), not_let_in());
    }
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);

    // Her device says hello with nothing but its key, and waits for her. What
    // it was let in by before is good for nothing, and so is a token of the
    // home's own.
    let (devices, at) = (home.sanctum.devices().through(peer(1)), linked());
    let client = old.terms().client_id.clone();
    let connects = devices.connect(&at, Ingress::Tunnel, (&client, READS), *old);
    assert_eq!(why(connects.await), not_let_in());
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    drop(home.waits_to_be_let_back_in(set_up).await);
    let mut waits = home.waits_to_be_let_back_in(None).await;
    // Once she signs there it is let in, and the installation is hers as it was.
    home.confirms(&waits, &alice()).await.unwrap();
    let Ok(Settled::LetIn(back)) = home.settled(&mut waits).await else {
        panic!("her device is let back in")
    };
    assert_eq!(back.caller.person(), her);
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    // It connects under the certificate it was issued now.
    let certificate = back.certificate.clone().expect("it is issued another");
    let devices = home.sanctum.devices().through(peer(1));
    let client = certificate.terms().client_id.clone();
    let asked = devices.connect(&at, Ingress::Tunnel, (&client, READS), *certificate);
    let proving = asked.await.unwrap();
    let proof = alice().device_proves(proving.challenge());
    assert!(devices.proven(proving, &proof).await.is_ok());

    // Whoever the home lets in no more has no way back.
    let admin = home.alice().await;
    keeps_out(&home, &admin, &bob()).await;
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    let denied = home.greets_through(peer(2), &bob_and_device(), None).await;
    assert_eq!(why(denied), (Class::Forbidden, "removed".to_owned()));
}

/// A device a restore put out is told to its person: on their checklist and in
/// the list of their devices. Once they remove it, it is out as any other.
#[tokio::test]
async fn a_device_a_restore_put_out_is_listed_and_can_be_removed() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let Ok(Greeted::LetIn(first)) = home.greets_through(peer(1), &alice(), set_up).await else {
        panic!("the device that set the home up is let in")
    };
    drop(first);
    let home = restored(home).await;
    let me = home.alice().await;
    let kid = json!(alice().device_kid());
    let stands = async || {
        let device = home.listed(&me).await["devices"][0].clone();
        assert_eq!(device["device"], kid);
        (device["state"].clone(), device["name"].clone())
    };
    let (state, name) = stands().await;
    assert_eq!(state, "suspended");
    let [told] = restore::waiting(&home, &me).await;
    let facts = told.facts.iter();
    let device = facts.filter(|fact| fact.label == "Suspended devices");
    let device: Vec<_> = device.map(|fact| json!(fact.value)).collect();
    assert_eq!(device, [format!("“{}”", name.as_str().unwrap())]);

    // Its person signs for removing it, as for one that is let in, and it is
    // told so where it waits.
    let mut waits = home.waits_to_be_let_back_in(None).await;
    assert_eq!(stands().await.0, "suspended");
    home.removes_device(&me, &alice()).await;
    let settled = home.settled(&mut waits).await;
    assert!(matches!(settled, Ok(Settled::Refused)));
    assert!(waits.message.starts_with("This device was removed here"));
    assert_eq!(stands().await.0, "removed");
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    // Nothing is left of it to remove.
    let again = home.asks_removal(&me, raw(json!({ "device": kid }))).await;
    let not_found = at(Class::NotFound, "device_not_found", Stage::Fresh);
    assert_eq!(super::why(again), not_found);
}

/// A device that a restore put out is let back in by her passkey, where it waits:
/// also where she removed it since, and where it came by no installation. No
/// device's key does.
#[tokio::test]
async fn a_device_a_restore_put_out_is_let_back_in_where_it_waits() {
    for how in ["it waits", "she removed it", "it came by no installation"] {
        let home = if how == "it came by no installation" {
            let home = home_with(Some(Folder::new()), everyone(), &[]);
            home.alice().await;
            home.lets_device_in(&alice()).await;
            restored(home).await
        } else {
            restored_with_a_device(false).await
        };
        let me = home.alice().await;
        if how == "she removed it" {
            home.removes_device(&me, &alice()).await;
        }
        drop(home.lets_device_in(&alice()).await);
        let back = home.greets_through(peer(1), &alice(), None).await;
        assert!(matches!(back, Ok(Greeted::LetIn(_))), "{how}");
    }
}

/// A home that was restored, which Alice's device had come into through its
/// installation: with her, or let in by the session her passkey opened.
async fn restored_with_a_device(by_passkey: bool) -> Home {
    let home = restored(home_with_a_device(by_passkey).await).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    home
}

/// Her device is let in by the installation 1: as it set the home up, or by her
/// passkey.
async fn home_with_a_device(by_passkey: bool) -> Home {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    if by_passkey {
        home.sets_up(&alice(), &token).await.unwrap();
        let me = home.alice().await;
        let (invitation, _) = invites(&home, &me).await;
        let greeted = home.greets_through(peer(1), &alice(), None).await;
        let Ok(Greeted::Waits(mut waits)) = greeted else {
            panic!("her device waits for her")
        };
        takes_back(&home, &me, &invitation).await;
        home.confirms(&waits, &alice()).await.unwrap();
        let settled = home.settled(&mut waits).await;
        assert!(matches!(settled, Ok(Settled::LetIn(_))));
    } else {
        let set_up = Some(Admission::Setup(token));
        let come = home.greets_through(peer(1), &alice(), set_up).await;
        assert!(matches!(come, Ok(Greeted::LetIn(_))));
    }
    home
}

/// What ends a device in a home that was never restored ends one that a restore
/// suspended: its own key taken away, though it is listed again, the key that
/// had let it in taken away, a recovery, though it lists the very same keys, and
/// an account that was closed. The home reads of it as the device comes, and it
/// does not wait as it did. The first is its person's word on that very device,
/// and it has no place there any more.
#[tokio::test]
async fn what_ends_a_device_ends_one_that_a_restore_suspended() {
    let account = alice().identifier;
    let its_log = || alice().log.clone();
    for (what, by_passkey, log) in [
        ("its own key", false, alice().with_its_device_again()),
        (
            "the key that let it in",
            true,
            alice().without_its_passkey(),
        ),
        ("a recovery", false, alice().recovered()),
        ("a closing", false, its_log()),
    ] {
        let home = restored_with_a_device(by_passkey).await;
        if what == "a closing" {
            home.directory.close(&account);
            let closed = home.greets_through(peer(1), &alice(), None).await;
            assert!(closed.is_err(), "{what}");
            assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
        }
        home.directory.serve(&account, log);
        let back = home.greets_through(peer(1), &alice(), None).await;
        if what == "its own key" {
            assert_eq!(why(back), not_let_in());
            assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
            continue;
        }
        let closed = "This device is no longer let in here.";
        is_out(
            back,
            if what == "a closing" {
                closed
            } else {
                KEY_GONE
            },
        );
        // Its own key is listed still, so its person can let it back in, where
        // the account was closed once the home reads that it is open.
        testing::follow_all(&home.sanctum).await;
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept, "{what}");
    }
    // With nothing taken away each of the two waits. Once she lets it back in,
    // it ends with the key she did that by, as in a home that was never
    // restored.
    for by_passkey in [false, true] {
        let home = restored_with_a_device(by_passkey).await;
        let mut waits = home.waits_to_be_let_back_in(None).await;
        home.alice().await;
        drop(home.lets_device_in(&alice()).await);
        let settled = home.settled(&mut waits).await;
        assert!(matches!(settled, Ok(Settled::LetIn(_))));
        home.directory
            .serve(&account, alice().without_its_passkey());
        testing::follow_all(&home.sanctum).await;
        let back = home.greets_through(peer(1), &alice(), None).await;
        is_out(back, KEY_GONE);
    }
}

/// What the snapshot had read of an account lets no device back in: its key
/// may have been taken away since. While the directory does not answer the
/// device gets no further than being told so, also where its person is signed in
/// at the home's own computer, and once the home has read the account the device
/// waits or stays out by that. Whoever had it read, as its person signing in, had
/// it read for the device too.
#[tokio::test]
async fn no_device_is_let_back_in_before_its_account_was_read_since_the_restore() {
    let unread = (Class::Unavailable, "account_unread_since".to_owned());
    let account = alice().identifier;
    let comes = async |home: &Home| home.greets_through(peer(1), &alice(), None).await;
    for is_gone in [false, true] {
        let home = restored_with_a_device(false).await;
        if is_gone {
            let log = alice().without_its_device("alice-recovery");
            home.directory.serve(&account, log);
        }
        home.directory.reachable(false);
        comes_at(&home, &alice(), LOCAL, None).await;
        for _ in 0..2 {
            assert_eq!(why(comes(&home).await), unread, "{is_gone}");
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        }
        home.directory.reachable(true);
        if is_gone {
            assert_eq!(why(comes(&home).await), not_let_in());
        } else {
            let mut waits = home.waits_to_be_let_back_in(None).await;
            drop(home.lets_device_in(&alice()).await);
            let settled = home.settled(&mut waits).await;
            assert!(matches!(settled, Ok(Settled::LetIn(_))));
        }
    }
    let home = restored_with_a_device(false).await;
    home.alice().await;
    home.directory.reachable(false);
    drop(home.waits_to_be_let_back_in(None).await);

    // Restored once more, it is to be read once more.
    let home = restored(home).await;
    home.directory.reachable(false);
    assert_eq!(why(comes(&home).await), unread);
    // Once what the snapshot had read is too old to be gone by at all, it is
    // told what anyone is.
    home.clock.advance_ms(25 * 60 * MINUTE_MS);
    let too_old = (Class::Unavailable, "directory_unread".to_owned());
    assert_eq!(why(comes(&home).await), too_old);
    home.directory.reachable(true);
    drop(home.waits_to_be_let_back_in(None).await);
}

/// Every other device of that person's hears the same as it comes: one that only
/// waited, one that they had removed, and one that is new since. None is first
/// sent to a passkey that would do nothing.
#[tokio::test]
async fn every_device_hears_at_once_that_its_account_was_not_read_since_the_restore() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let me = home.alice().await;
    let removed = home.adds_device(alice(), "alice-recovery");
    let waited = home.adds_device(alice(), "alice-recovery");
    let new = home.adds_device(alice(), "alice-recovery");
    drop(home.lets_device_in(&removed).await);
    home.removes_device(&me, &removed).await;
    drop(home.waits(&waited).await);

    let home = restored(home).await;
    home.directory.serve(&new.identifier, new.log.clone());
    home.directory.reachable(false);
    let unread = (Class::Unavailable, "account_unread_since".to_owned());
    for device in [&removed, &waited, &new] {
        let came = home.says_hello(device, ORIGIN, None).await;
        assert_eq!(why(came), unread);
    }
    home.directory.reachable(true);
    for (device, says) in [
        (&removed, "This device was removed here"),
        (&waited, "This device is new here."),
        (&new, "This device is new here."),
    ] {
        let told = home.waits(device).await.message;
        assert!(told.starts_with(says), "{told}");
    }
}

/// Nor does a browser go by what the snapshot had read: whoever administers the
/// home waits from elsewhere as anybody does, and whoever has a passkey that left
/// the account since is not let in by it. At the home's own computer it goes on,
/// for a browser and for a device. What a key opened there that turns out to be
/// gone ends as the account is read.
#[tokio::test]
async fn nobody_signs_in_from_elsewhere_before_their_account_was_read_since_the_restore() {
    let unread = (Class::Unavailable, "account_unread_since".to_owned());
    for is_gone in [false, true] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let admin = home.alice().await;
        assert!(home.administers(&admin).await);
        home.bob_comes(&admin).await;
        let home = restored(home).await;
        if is_gone {
            let without = alice().without_its_passkey();
            home.directory.serve(&alice().identifier, without);
        }
        home.directory.reachable(false);
        for account in [alice(), bob()] {
            assert_eq!(why(home.signs_in(&account).await), unread, "{is_gone}");
        }

        let here = comes_at(&home, &alice(), LOCAL, None).await;
        assert_eq!(asks(&home, &here).await, Ok(()));
        let Ok(Greeted::Waits(mut waits)) = home.says_hello(&alice(), LOCAL, None).await else {
            panic!("her device waits for her there")
        };
        home.confirms(&waits, &alice()).await.unwrap();
        home.came_in(&mut waits).await;
        // That opens nothing elsewhere.
        assert_eq!(why(home.signs_in(&alice()).await), unread);
        let device = home.says_hello(&alice(), ORIGIN, None).await;
        assert_eq!(why(device), unread);

        home.directory.reachable(true);
        testing::follow_all(&home.sanctum).await;
        assert_eq!(asks(&home, &here).await.is_ok(), !is_gone);
        let browser = home.signs_in(&alice()).await;
        let device = home.says_hello(&alice(), ORIGIN, None).await;
        if is_gone {
            assert_eq!(why(browser).1, "signature_refused");
            is_out(device, KEY_GONE);
        } else {
            assert!(browser.is_ok());
            assert!(matches!(device, Ok(Greeted::LetIn(_))));
        }
        assert!(home.signs_in(&bob()).await.is_ok());
    }
}

/// A device that came to the home at its own address, and by no installation, is
/// put out by a restore as any other is: its person is told of it and when that
/// was, it is let in by nothing until their account was read since, and then
/// it waits for them.
#[tokio::test]
async fn a_device_that_came_by_no_installation_waits_after_a_restore_as_any_other() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    home.clock.advance_ms(60 * MINUTE_MS);
    let me = home.alice().await;
    home.lets_device_in(&alice()).await;
    let let_in = home.listed(&me).await["devices"][0]["at"].clone();
    let home = restored(home).await;
    home.directory.reachable(false);
    let me = comes_at(&home, &alice(), LOCAL, None).await;
    let device = home.listed(&me).await["devices"][0].clone();
    assert_eq!(device["state"], "suspended");
    let put_out = arca::testkit::clock().now().0;
    assert_eq!(device["at"], put_out);
    assert_ne!(device["at"], let_in);
    let [told] = restore::waiting(&home, &me).await;
    let mut facts = told.facts.iter();
    let fact = facts.find(|fact| fact.label == "Suspended devices");
    let fact = fact.expect("she is told of it");
    let name = device["name"].as_str().unwrap();
    assert_eq!(fact.value, format!("“{name}”"));

    let unread = (Class::Unavailable, "account_unread_since".to_owned());
    let comes = async || home.says_hello(&alice(), ORIGIN, None).await;
    assert_eq!(why(comes().await), unread);

    home.directory.reachable(true);
    let Ok(Greeted::Waits(mut waits)) = comes().await else {
        panic!("her device waits for her")
    };
    assert!(waits.message.starts_with("This CYFR was restored."));
    home.confirms(&waits, &alice()).await.unwrap();
    home.came_in(&mut waits).await;
    let back = home.listed(&me).await["devices"][0].clone();
    assert_eq!(back["state"], "admitted");
}

/// A device that waits for its person opens nothing with the home's setup token,
/// new here or put out by a restore: they administer nothing by it, and it is as
/// good as it was once the device is let in.
#[tokio::test]
async fn a_device_that_waits_leaves_the_setup_token_as_it_was() {
    for is_suspended in [false, true] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let admin = home.alice().await;
        let (_, code) = invites(&home, &admin).await;
        let his = bob_and_device();
        let home = if is_suspended {
            let invited = Some(Admission::Invitation(Secret::new(code)));
            let come = home.greets_through(peer(2), &his, invited).await;
            assert!(matches!(come, Ok(Greeted::LetIn(_))));
            drop(come);
            restored(home).await
        } else {
            let people = home.sanctum.people();
            let (signed, code) = (signed(&home, &bob()).await, Secret::new(code));
            people.join(signed, &code).await.unwrap();
            home
        };
        let people = home.sanctum.people();
        let signed_in = people.sign_in(signed(&home, &bob()).await).await;
        let him = caller_of(&home, signed_in.unwrap()).await;
        let token = home.sanctum.mint_setup_token().await.unwrap();
        let brings = || Some(Admission::Setup(Secret::new(token.expose_secret().clone())));
        let come = home.says_hello(&his, ORIGIN, brings()).await;
        let Ok(Greeted::Waits(mut waits)) = come else {
            panic!("his device waits for him")
        };
        assert!(!home.administers(&him).await, "{is_suspended}");
        home.confirms(&waits, &his).await.unwrap();
        home.came_in(&mut waits).await;
        assert!(!home.administers(&him).await, "{is_suspended}");
        // Let in, it opens the home with it, once.
        let come = home.says_hello(&his, ORIGIN, brings()).await;
        assert!(matches!(come, Ok(Greeted::LetIn(_))), "{is_suspended}");
        assert!(home.administers(&him).await, "{is_suspended}");
        let spent = home.sets_up(&alice(), &token).await;
        assert_eq!(refused(spent), closed());
    }
}

/// Whether an account was read since the restore is no matter of clocks: the
/// machine a home is restored on may be behind the one its snapshot is of.
#[tokio::test]
async fn a_suspended_device_waits_where_the_clock_is_behind_the_snapshots() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    home.clock.advance_ms(60 * MINUTE_MS);
    let ahead = home.clock.now();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let come = home.greets_through(peer(1), &alice(), set_up).await;
    assert!(matches!(come, Ok(Greeted::LetIn(_))));
    drop(come);
    let home = restored(home).await;
    assert!(home.clock.now() < ahead);
    drop(home.waits_to_be_let_back_in(None).await);
}

/// A suspended installation is kept for the one person and the one device it was
/// of. Somebody new who is invited after the restore is not let in through it,
/// by a device or by a browser, and it stays where it was: her device is
/// listed, waits there and is let back in. Their invitation is still good,
/// through an installation of their own.
#[tokio::test]
async fn a_newcomer_takes_over_no_suspended_installation() {
    let home = restored_with_a_device(false).await;
    let me = home.alice().await;
    let (_, code) = invites(&home, &me).await;
    let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
    let anothers = (Class::Forbidden, "installation_anothers".to_owned());
    let taken = home
        .greets_through(peer(1), &bob_and_device(), invited())
        .await;
    assert_eq!(why(taken), anothers);
    let people = home.sanctum.people().through(peer(1));
    let brought = Secret::new(code.clone());
    let joined = people.join(signed(&home, &bob()).await, &brought).await;
    assert_eq!(refused(joined), anothers);
    let device = home.listed(&me).await["devices"][0].clone();
    assert_eq!(device["state"], "suspended");

    let joined = home
        .greets_through(peer(2), &bob_and_device(), invited())
        .await;
    assert!(matches!(joined, Ok(Greeted::LetIn(_))));
    let mut waits = home.waits_to_be_let_back_in(None).await;
    drop(home.lets_device_in(&alice()).await);
    let settled = home.settled(&mut waits).await;
    assert!(matches!(settled, Ok(Settled::LetIn(_))));
    let stands = Reach::Standing(person_of(&me));
    assert_eq!(home.reach(&peer(1)).await, stands);
}

/// A suspended device is first in the list, however many were removed since, and
/// every other is on a page after it, each once.
#[tokio::test]
async fn a_suspended_device_is_listed_before_all_that_are_history() {
    let home = restored_with_a_device(false).await;
    let me = home.alice().await;
    for number in 1..=70 {
        home.clock.advance_ms(1);
        let device = alice().at_device(number);
        testing::has_device(&home.sanctum, person_of(&me), &device, "removed").await;
    }
    let first = home.listed(&me).await;
    let its = json!(alice().device_kid());
    let front = &first["devices"][0];
    assert_eq!(
        (&front["device"], &front["state"]),
        (&its, &json!("suspended"))
    );
    assert_eq!(first["more"], true);
    let page = |listed: &Value| -> Vec<String> {
        let devices = listed["devices"].as_array().unwrap().iter();
        devices
            .map(|it| it["device"].as_str().unwrap().to_owned())
            .collect()
    };
    let mut all = page(&first);
    assert_eq!(all.len(), 64);
    let rest = home.listed_from(&me, json!({ "after": all[63] })).await;
    assert_eq!(rest["more"], false);
    all.extend(page(&rest));
    assert_eq!(all.len(), 71);
    all.sort();
    all.dedup();
    assert_eq!(all.len(), 71);
}

/// A device's person knows it by the name they let it in by. One that comes
/// back calling itself something else, however often, is listed by that name,
/// with what it calls itself beside it, and the card that removes it says the same
/// two.
#[tokio::test]
async fn a_device_that_comes_back_keeps_the_name_its_person_was_told() {
    let home = restored_with_a_device(false).await;
    let me = home.alice().await;
    for (says, beside) in [
        ("Kitchen tablet", json!("Kitchen tablet")),
        ("Laptop", Value::Null),
        ("Phone", json!("Phone")),
    ] {
        let back = home.greets_as(says, peer(1), &alice(), None).await;
        assert!(matches!(back, Ok(Greeted::Waits(_))), "{says}");
        let device = home.listed(&me).await["devices"][0].clone();
        let named = (&device["name"], &device["calls_itself"]);
        assert_eq!(named, (&json!("Laptop"), &beside), "{says}");
    }
    let asks = raw(json!({ "device": alice().device_kid() }));
    let card = asked(home.asks_removal(&me, asks).await);
    let facts = home.card(&me, card).await.facts.into_iter();
    let facts = facts.filter(|it| it.label != "Device");
    let named: Vec<_> = facts.map(|it| (it.label, it.value)).collect();
    for told in [("Name", "Laptop"), ("Calls itself now", "Phone")] {
        assert!(named.contains(&(told.0.to_owned(), told.1.to_owned())));
    }
}

#[tokio::test]
async fn a_home_that_closes_to_newcomers_ends_at_once_what_a_stranger_holds() {
    let home = home_with(None, everyone(), &[]);
    let admin = home.alice().await;
    // An invitation is used up in a browser.
    let (_, code) = invites(&home, &admin).await;
    let joining = home.holds_open(peer(2)).await;
    let people = home.sanctum.people();
    let code = Secret::new(code);
    let joined = people.join(signed(&home, &bob()).await, &code);
    joined.await.unwrap();
    let_go(joining, peer(2)).await;

    // One is taken back.
    let (invitation, _) = invites(&home, &admin).await;
    let joining = home.holds_open(peer(3)).await;
    takes_back(&home, &admin, &invitation).await;
    let_go(joining, peer(3)).await;

    // And whoever gave one administers the home no more.
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let opened = home.sets_up(&bob(), &token).await.unwrap();
    let him = caller_of(&home, opened).await;
    invites(&home, &him).await;
    let joining = home.holds_open(peer(4)).await;
    demotes(&home, &admin, &bob()).await;
    let_go(joining, peer(4)).await;

    // Or their account is closed.
    invites(&home, &admin).await;
    let joining = home.holds_open(peer(5)).await;
    home.directory.close(&alice().identifier);
    testing::follow_all(&home.sanctum).await;
    let_go(joining, peer(5)).await;
}

/// Keeps every thread that reads the home's file busy until what this
/// answers is dropped: whatever is read meanwhile waits behind them.
fn readers_busy(home: &Home) -> Vec<std::sync::mpsc::Sender<()>> {
    let store = home.sanctum.store();
    let busy = |_| {
        let (release, held) = std::sync::mpsc::channel::<()>();
        let waits = store.read(move |_| {
            // Until nobody holds the other end.
            let _ = held.recv();
            Ok::<_, Refusal>(())
        });
        // It is asked for, and goes on though nobody waits for it.
        assert!(at_once(waits).is_none());
        release
    };
    // More of them than a home has readers.
    (0..16).map(busy).collect()
}

#[tokio::test]
async fn a_wait_that_was_given_up_loses_nothing_of_what_changed() {
    let home = home_in_a_file();
    let admin = home.alice().await;
    for by in [peer(1), peer(2)] {
        let (invitation, _) = invites(&home, &admin).await;
        let (mut channel, mut held) = home.holds_open(by).await;
        takes_back(&home, &admin, &invitation).await;
        // Whoever waits hears of it, and stops before the rows were read
        // again, over and over: something else came first each time.
        let busy = readers_busy(&home);
        for _ in 0..3 {
            assert!(at_once(held.ended()).is_none());
            assert!(at_once(channel.dropped()).is_none());
        }
        drop(busy);
        // Whoever waits next reads them all the same.
        let_go((channel, held), by).await;
    }
}

#[tokio::test]
async fn a_device_its_person_removed_has_no_way_back_by_a_restore() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let Ok(Greeted::LetIn(first)) = home.greets_through(peer(1), &alice(), set_up).await else {
        panic!("the device that set the home up is let in")
    };
    let her = first.caller.person();
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    let admin = home.alice().await;
    home.removes_device(&admin, &alice()).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    let back = home.greets_through(peer(1), &alice(), None).await;
    is_out(
        back,
        &format!("This device was removed here, in a browser at {ORIGIN}."),
    );
    drop(first);

    // A restore makes it no way back: the device stays out until she lets
    // it in again.
    let home = restored(home).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    let back = home.greets_through(peer(1), &alice(), None).await;
    is_out(
        back,
        &format!("This device was removed here, in a browser at {ORIGIN}."),
    );
}

#[tokio::test]
async fn whoever_was_kept_out_and_let_in_again_comes_back_by_no_installation() {
    // Whether they were kept out before the restore or after it.
    for before in [true, false] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let admin = home.alice().await;
        let (_, code) = invites(&home, &admin).await;
        let invited = Some(Admission::Invitation(Secret::new(code)));
        let his = bob_and_device();
        let joined = home.greets_through(peer(2), &his, invited).await;
        let Ok(Greeted::LetIn(let_in)) = joined else {
            panic!("his device is let in with him")
        };
        let him = let_in.caller.person();
        assert_eq!(home.reach(&peer(2)).await, Reach::Standing(him));
        drop(let_in);
        let home = if before {
            keeps_out(&home, &admin, &bob()).await;
            lets_back(&home, &admin, &bob()).await;
            restored(home).await
        } else {
            let home = restored(home).await;
            assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
            let admin = home.alice().await;
            keeps_out(&home, &admin, &bob()).await;
            lets_back(&home, &admin, &bob()).await;
            home
        };
        // The home lets him in, and his installation is no way back: his
        // device waits for him to let it in, as any does.
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused, "{before}");
        let back = home.greets_through(peer(2), &his, None).await;
        assert_eq!(why(back), not_let_in(), "{before}");
    }
}

#[tokio::test]
async fn an_installation_is_a_way_back_for_the_device_that_came_through_it_alone() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    let Ok(Greeted::LetIn(first)) = home.greets_through(peer(1), &alice(), set_up).await else {
        panic!("the device that set the home up is let in")
    };
    let her = first.caller.person();
    // Another installation is hers by her browser alone.
    let again = home.sanctum.mint_setup_token().await.unwrap();
    let people = home.sanctum.people().through(peer(2));
    let by_browser = people.setup(signed(&home, &alice()).await, &again);
    by_browser.await.unwrap();
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(her));
    drop(first);

    let home = restored(home).await;
    // Another device of hers is not let in through the one her first device
    // came by, though her account lists it. The one no device came by reaches
    // the home no more, whichever of them says hello through it.
    let other = home.adds_device(alice(), "alice-recovery");
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    let another = home.greets_through(peer(1), &other, None).await;
    assert_eq!(why(another), not_let_in());
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    let mut waits = home.waits_to_be_let_back_in(None).await;
    home.alice().await;
    drop(home.lets_device_in(&alice()).await);
    let Ok(Settled::LetIn(back)) = home.settled(&mut waits).await else {
        panic!("she let it in")
    };
    assert_eq!(back.caller.person(), her);
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
}

/// She set the home up in the installation's browser, and her device said
/// hello through it after that. It is the device's from then on, or the one's
/// that her computer came by last.
#[tokio::test]
async fn an_installation_a_browser_came_by_is_the_last_devices_that_came_by_it() {
    for removed in [true, false] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let token = home.sanctum.mint_setup_token().await.unwrap();
        let people = home.sanctum.people().through(peer(1));
        let by_browser = people.setup(signed(&home, &alice()).await, &token).await;
        let her = caller_of(&home, by_browser.unwrap()).await;
        let standing = Reach::Standing(person_of(&her));

        let lets_in = async |account: &Account| {
            let greeted = home.greets_through(peer(1), account, None).await;
            let Ok(Greeted::Waits(mut waits)) = greeted else {
                panic!("her device waits for her")
            };
            home.confirms(&waits, account).await.unwrap();
            home.came_in(&mut waits).await
        };
        let first = lets_in(&alice()).await;
        // It is told of whatever comes after: here nothing changes for it.
        let mut held = home.sanctum.link().track(peer(1), standing).unwrap();
        assert!(goes_on(&mut held).await);
        assert_eq!(home.reach(&peer(1)).await, standing);

        if removed {
            // It is one computer's, which has a new key of its own since.
            let other = home.adds_device(alice(), "alice-recovery");
            lets_in(&other).await;
            home.removes_device(&her, &alice()).await;
            assert!(goes_on(&mut held).await);
            assert_eq!(home.reach(&peer(1)).await, standing);
            home.removes_device(&her, &other).await;
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            let ended = timeout(WITHIN, held.ended()).await;
            ended.expect("its socket ends");
            continue;
        }
        drop((first, held));
        let home = restored(home).await;
        let mut waits = home.waits_to_be_let_back_in(None).await;
        home.alice().await;
        drop(home.lets_device_in(&alice()).await);
        let settled = home.settled(&mut waits).await;
        assert!(matches!(settled, Ok(Settled::LetIn(_))));
        assert_eq!(home.reach(&peer(1)).await, standing);
    }
}

#[tokio::test]
async fn a_home_that_was_given_no_token_is_set_up_by_nobody() {
    let home = home_with(None, everyone(), &[]);
    // No peer reaches it, and nobody is its first person, whichever way they
    // come: by a device, or by a browser.
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let not_set_up = (Class::SetupRequired, "not_set_up".to_owned());
    let by_device = home.greets_through(peer(1), &alice(), None).await;
    assert_eq!(why(by_device), not_set_up);
    for ingress in [
        Ingress::Loopback,
        Ingress::Tunnel,
        Ingress::Proxy,
        Ingress::HomeSocket,
    ] {
        let mut answer = signed(&home, &alice()).await;
        answer.ingress = ingress;
        let people = home.sanctum.people();
        assert_eq!(
            refused(people.sign_in(answer).await),
            not_set_up,
            "{ingress:?}"
        );
        let devices = home.sanctum.devices();
        let hello = alice().device_hello("Laptop", None);
        let asking = devices.hello(ORIGIN, ingress, hello).unwrap();
        let answer = alice().device_answers(asking.request(), None);
        assert_eq!(
            why(devices.answer(asking, &answer).await),
            not_set_up,
            "{ingress:?}"
        );
    }
    // Nor did any of them begin to be.
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let opened = home.sets_up(&alice(), &token).await.unwrap();
    assert!(home.administers(&caller_of(&home, opened).await).await);
}

/// A computer that has a new key of its own has the installation it had. Where
/// its old entry is removed before the new one came it says hello there and waits
/// for its person, with nothing else open. Once the new one is let in, the
/// installation is that one's, whether the old entry goes here or at the account,
/// or the home is restored. One of somebody else's is let in there by nothing.
#[tokio::test]
async fn a_computer_with_a_new_key_comes_by_the_installation_it_had() {
    for goes in ["first", "here", "at the account", "with a restore"] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let token = home.sanctum.mint_setup_token().await.unwrap();
        let brought = Some(Admission::Setup(token));
        let first = home.greets_through(peer(1), &alice(), brought).await;
        assert!(matches!(first, Ok(Greeted::LetIn(_))));
        let me = home.alice().await;
        let again = home.adds_device(alice(), "alice-recovery");
        if goes == "first" {
            home.removes_device(&me, &alice()).await;
        }
        let greeted = home.greets_through(peer(1), &again, None).await;
        let Ok(Greeted::Waits(mut waits)) = greeted else {
            panic!("it waits for her: {goes}")
        };
        home.confirms(&waits, &again).await.unwrap();
        home.came_in(&mut waits).await;
        drop(first);
        match goes {
            "here" => home.removes_device(&me, &alice()).await,
            "at the account" => {
                let mut old = alice();
                old.log = home.directory.log_of(&old.identifier);
                let without = old.without_its_device("alice-recovery");
                home.directory.serve(&old.identifier, without);
                testing::follow_all(&home.sanctum).await;
            }
            _ => {}
        }
        let standing = Reach::Standing(person_of(&me));
        assert_eq!(home.reach(&peer(1)).await, standing, "{goes}");
        if goes == "with a restore" {
            let home = restored(home).await;
            home.directory.serve(&again.identifier, again.log.clone());
            testing::follow_all(&home.sanctum).await;
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            let back = home.greets_through(peer(1), &again, None).await;
            assert!(
                matches!(back, Ok(Greeted::Waits(_))),
                "it may be let back in"
            );
            continue;
        }
        let back = home.greets_through(peer(1), &again, None).await;
        assert!(matches!(back, Ok(Greeted::LetIn(_))), "{goes}");
        assert_eq!(home.reach(&peer(1)).await, standing, "{goes}");

        // Somebody who is invited takes the place of no removed device.
        home.removes_device(&me, &again).await;
        let (_, code) = invites(&home, &me).await;
        let code = Admission::Invitation(Secret::new(code));
        let his = bob_and_device();
        let refused = home.greets_through(peer(1), &his, Some(code)).await.err();
        let refused = refused.expect("her installation is not his");
        assert_eq!(refused.reason.as_str(), "installation_anothers");
    }
}

/// Its place among the keys is somebody else's from then on, it is let in again
/// though those are all taken, and no number of reports ends it.
#[tokio::test]
async fn a_device_that_waits_gives_its_place_back_and_outlasts_every_report() {
    let home = home_with(None, everyone(), &[]);
    let link = home.sanctum.link();
    let me = home.alice().await;
    invites(&home, &me).await;
    let mut channel = opens(&link, "tc1").await;
    for byte in 1..=16 {
        assert_eq!(link.admit(peer(byte)).await, Some(true), "{byte}");
    }
    assert_eq!(link.admit(peer(17)).await, Some(false));
    let mut held = link.track(peer(1), Reach::Joining).unwrap();
    let waits = home.waits_by(peer(1), &alice()).await;
    held.waits(&waits).unwrap();
    assert_eq!(link.admit(peer(17)).await, Some(true), "its place is free");
    assert_eq!(link.admit(peer(1)).await, Some(true), "and it needs none");
    for _ in 0..3 {
        channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
        home.clock.advance_ms(MINUTE_MS);
    }
    assert!(drops_nobody(&mut channel).await);
    assert!(goes_on(&mut held).await);
}
