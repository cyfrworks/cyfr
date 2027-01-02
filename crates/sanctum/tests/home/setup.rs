// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home is set up, and who reaches it through the link: the one token
//! that makes its first person and an administrator of whoever opens it, and
//! the installations the link lets through.

use std::num::NonZeroU16;
use std::time::Duration;

use prima::device::came::READS;
use prima::device::wire::{Admission, Hello};
use prima::link::{Path as Taken, PeerKey, PlainLink};
use sanctum::ops::DoorHandlers;
use sanctum::testing::{carol, linked};
use sanctum::{Greeted, LetIn, Link, LinkChannel, Reach, Tracked, Waits};
use tokio::time::timeout;

use super::door::{
    asks, caller_of, comes_at, demotes, door, invites, keeps_out, lets_back, refused, signed,
    takes_back,
};
use super::sessions::{ATTEMPT, NO_LONGER, RESTORED, device_of, home_of_both};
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

fn everyone() -> Directory {
    Directory::holding(&[&alice(), &bob(), &carol()])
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

    /// `account`'s device comes through the installation `by` with what it brings, and is
    /// let in by their passkey, there.
    pub(super) async fn comes_through(
        &self,
        by: PeerKey,
        account: &Account,
        admission: Option<Admission>,
    ) -> Result<LetIn, Refusal> {
        match self.greets_through(by, account, admission).await? {
            Greeted::Waits(waits) => self.confirms(&waits, account).await,
            Greeted::LetIn(let_in) => Ok(*let_in),
        }
    }

    /// How `account`'s device waits for its person, that says hello through the
    /// installation `by`.
    async fn waits_by(&self, by: PeerKey, account: &Account) -> Waits {
        let Ok(Greeted::Waits(waits)) = self.greets_through(by, account, None).await else {
            panic!("it waits for its person")
        };
        *waits
    }

    /// Alice's device says hello through the installation a restore suspended, and waits
    /// there for her.
    async fn waits_to_be_let_back_in(&self) -> Waits {
        let waits = self.waits_by(peer(1), &alice()).await;
        assert_eq!(waits.message, RESTORED);
        assert_eq!(self.reach(&peer(1)).await, Reach::Kept);
        waits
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
    // It is told so before its person is asked for anything.
    let hello = home.greets_through(peer(1), &alice(), None).await;
    assert_eq!(why(hello).1, "not_set_up");
    let none = brought(&"0".repeat(64));
    let none = home.comes_through(peer(1), &alice(), none).await;
    assert_eq!(why(none), closed());
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);

    let set_up = brought(token.expose_secret());
    let hello = home.greets_through(peer(1), &alice(), set_up).await;
    let Ok(Greeted::Waits(waits)) = hello else {
        panic!("nobody begins on a key's word")
    };
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);
    let let_in = home.confirms(&waits, &alice()).await.unwrap();
    let her = device_of(&let_in);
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
    let set_up = Some(Admission::Setup(token));
    let let_in = home.comes_through(peer(1), &alice(), set_up).await.unwrap();
    let (admin, her) = (home.alice().await, let_in.caller.person());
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

    // Nobody else is let in through one that is somebody's.
    let (_, code) = invites(&home, &admin).await;
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let his = home.comes_through(peer(1), &bob(), invited).await;
    assert_eq!(why(his).1, "installation_anothers");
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

    let set_up = Some(Admission::Setup(token));
    drop(home.comes_through(peer(1), &alice(), set_up).await.unwrap());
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
    let set_up = Some(Admission::Setup(token));
    drop(home.comes_through(peer(1), &alice(), set_up).await.unwrap());
    let admin = home.alice().await;
    let her = person_of(&admin);

    // Bob comes by an invitation, and his device through another peer.
    let (_, code) = invites(&home, &admin).await;
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let his = home.comes_through(peer(2), &bob(), invited).await.unwrap();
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

/// A setup link is the way back in where no administrator is left: by the private
/// link too, for an hour, though people are there. It opens the door as an invitation
/// does, and what makes an administrator is the token alone.
#[tokio::test]
async fn a_setup_link_opens_the_link_where_people_are_there_already() {
    let home = home_of_three();
    home.alice().await;
    let link = home.sanctum.link();
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let brings = |token: &str| Some(Admission::Setup(Secret::new(token.to_owned())));
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    for byte in 1..=16 {
        assert_eq!(link.admit(peer(byte)).await, Some(true), "{byte}");
    }
    assert_eq!(link.admit(peer(17)).await, Some(false));

    // Nobody comes in by that without it: not somebody new, and no new computer of
    // somebody's who is here.
    let nobody = home.comes_through(peer(1), &bob(), None).await;
    assert_eq!(why(nobody), not_admitted());
    let other = home.comes_through(peer(1), &alice(), None).await;
    assert_eq!(why(other).1, "device_not_expected");
    let another = brings(&"0".repeat(64));
    let none = home.comes_through(peer(1), &bob(), another).await;
    assert_eq!(why(none), closed());

    let brought = brings(token.expose_secret());
    let his = home.comes_through(peer(1), &bob(), brought).await.unwrap();
    let him = device_of(&his);
    assert!(home.administers(&him).await);
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(person_of(&him)));
    // It is spent, and the door closed with it.
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);

    drop(home.sanctum.mint_setup_token().await.unwrap());
    home.clock.advance_ms(60 * MINUTE_MS - 1);
    assert_eq!(home.reach(&peer(2)).await, Reach::Joining);
    home.clock.advance_ms(1);
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
}

/// Her computer keeps its place in the list of those the link lets through. Until
/// she lets it back in it hears there that it is out and how it comes back, and
/// nothing else: no invitation that is open and no restore gets it further. Then it
/// stands by the same installation. For none of that anything has to be open.
#[tokio::test]
async fn a_removed_device_hears_so_and_comes_back_once_it_is_let_back_in() {
    for restores in [false, true] {
        let home = home_with_a_device().await;
        let me = home.alice().await;
        let standing = Reach::Standing(person_of(&me));
        home.removes_device(&me, &alice()).await;
        let hears = async |home: &Home| {
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
            assert_eq!(home.sanctum.link().admit(peer(1)).await, Some(true));
            let waits = home.waits_by(peer(1), &alice()).await;
            assert_eq!(waits.message, NO_LONGER);
            waits
        };
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
        drop(hears(&home).await);
        // Nobody else comes in by it meanwhile, and what they brought is good
        // at another. No directory is asked of them.
        let (_, code) = invites(&home, &me).await;
        let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
        home.directory.asked();
        let by_hers = home.comes_through(peer(1), &bob(), invited()).await;
        assert_eq!(why(by_hers).1, "installation_anothers");
        assert!(home.directory.asked().is_empty(), "his directory is asked");
        let by_his = home.comes_through(peer(2), &bob(), invited()).await;
        assert!(by_his.is_ok());

        let home = if restores { restored(home).await } else { home };
        let waits = hears(&home).await;
        drop(home.confirms(&waits, &alice()).await.unwrap());
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
        let back = home.greets_through(peer(1), &alice(), None).await;
        assert!(matches!(back, Ok(Greeted::LetIn(_))), "{restores}");
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
    }
}

/// Whoever took her passkey off, or replaced everything, comes back by the place that
/// their computer has, with nobody's help and nothing open, by the passkey that the
/// account has then.
#[tokio::test]
async fn somebody_who_replaced_everything_comes_back_by_the_place_of_their_computer() {
    for (log, restores) in [
        (alice().recovered(), false),
        (alice().recovered(), true),
        (alice().with_its_passkey_again(), false),
    ] {
        let home = home_with_a_device().await;
        let home = if restores { restored(home).await } else { home };
        home.directory.serve(&alice().identifier, log);
        // Her browser has the home read it, by what she was asked before.
        let first = home.signs_in(&alice()).await;
        assert_eq!(why(first).1, "let_in_over");
        assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        let waits = home.waits_by(peer(1), &alice()).await;
        assert_eq!(waits.message, NO_LONGER);
        let let_in = home.confirms(&waits, &alice()).await.unwrap();
        let standing = Reach::Standing(let_in.caller.person());
        assert_eq!(home.reach(&peer(1)).await, standing, "{restores}");
    }
}

/// Nobody of hers stands here any more, so the home hears that her account is closed
/// as somebody signs for it there.
#[tokio::test]
async fn a_place_of_a_closed_account_is_good_for_nothing() {
    let home = home_with_a_device().await;
    let me = home.alice().await;
    home.removes_device(&me, &alice()).await;
    let waits = home.waits_by(peer(1), &alice()).await;
    home.directory.close(&alice().identifier);
    assert!(home.confirms(&waits, &alice()).await.is_err());
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// Whoever is listed comes by connections of their own: strangers who fill theirs
/// keep no one out who was here, and one who was takes none of a stranger's.
#[tokio::test]
async fn an_installation_that_is_kept_takes_no_strangers_place() {
    let home = home_with_a_device().await;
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
/// that alone. An installation is one person's, and the computer's of theirs that came
/// in by it last.
#[tokio::test]
async fn a_device_has_one_installation_the_last_it_came_through() {
    let home = home_with_a_device().await;
    let me = home.alice().await;
    let standing = Reach::Standing(person_of(&me));
    let mut held = home.sanctum.link().track(peer(1), standing).unwrap();
    assert!(goes_on(&mut held).await);
    let second = home.greets_through(peer(2), &alice(), None).await;
    assert!(matches!(second, Ok(Greeted::LetIn(_))));
    assert_eq!(home.reach(&peer(2)).await, standing);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let ended = timeout(WITHIN, held.ended()).await;
    ended.expect("what the first held ends");

    let other = alice().at_device(2);
    drop(home.comes_through(peer(2), &other, None).await.unwrap());
    home.removes_device(&me, &alice()).await;
    assert_eq!(home.reach(&peer(2)).await, standing);
    home.removes_device(&me, &other).await;
    assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
}

/// An invitation is for somebody new. Who is here already and brings one with
/// another computer comes in as they are, and it is good for another.
#[tokio::test]
async fn a_device_of_somebody_who_is_here_uses_no_invitation() {
    let home = home_with(None, everyone(), &[]);
    let me = home.alice().await;
    let (_, code) = invites(&home, &me).await;
    let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
    let hers = home.comes_through(peer(1), &alice(), invited()).await;
    assert_eq!(hers.unwrap().caller.person(), person_of(&me));
    let his = home.comes_through(peer(2), &bob(), invited()).await;
    assert!(his.is_ok());
}

/// A stranger stays half a minute, which a person may be longer than at their
/// passkey. Their device comes again then, as the same one, and gives the answer to
/// what it was asked before. Nothing waits for it meanwhile, neither a place nor the
/// invitation, and where the door has closed by then it lets nobody in.
#[tokio::test]
async fn whoever_takes_longer_with_their_passkey_comes_again_with_the_answer() {
    for is_open in [true, false] {
        let home = home_with(None, everyone(), &[]);
        let link = home.sanctum.link();
        let me = home.alice().await;
        let (invitation, code) = invites(&home, &me).await;
        let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
        let mut channel = opens(&link, "tc1").await;
        for byte in 1..=16 {
            assert_eq!(link.admit(peer(byte)).await, Some(true), "{byte}");
        }
        let mut held = link.track(peer(1), Reach::Joining).unwrap();
        let hello = home.greets_through(peer(1), &bob(), invited()).await;
        let Ok(Greeted::Waits(waits)) = hello else {
            panic!("he shows who he is first")
        };
        let devices = home.sanctum.devices();
        let asked = devices.asked(&waits, ATTEMPT).await.unwrap();
        assert_eq!(link.admit(peer(17)).await, Some(false));

        home.clock.advance_ms(MINUTE_MS / 2);
        channel.reconcile(vec![(peer(1), Taken::Relay)]).await;
        assert_eq!(channel.dropped().await, peer(1));
        held.ended().await;
        home.clock.advance_ms(MINUTE_MS + MINUTE_MS / 2);
        let signed = bob().passkey_answers(&asked);
        if !is_open {
            takes_back(&home, &me, &invitation).await;
            assert_eq!(link.admit(peer(1)).await, Some(false));
        }
        let hello = home.greets_through(peer(1), &bob(), invited()).await;
        let Ok(Greeted::Waits(waits)) = hello else {
            panic!("it comes again as it did")
        };
        let let_in = devices.confirmed(&waits, &signed).await;
        if is_open {
            assert!(let_in.is_ok());
            assert!(matches!(home.reach(&peer(1)).await, Reach::Standing(_)));
        } else {
            assert_eq!(why(let_in), not_admitted());
        }
    }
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

/// What she signed for a device that a restore put out is good no more once she
/// removes it.
#[tokio::test]
async fn what_was_signed_for_a_suspended_device_goes_as_it_is_removed() {
    let home = restored_with_a_device().await;
    let waits = home.waits_to_be_let_back_in().await;
    let devices = home.sanctum.devices();
    let signed = alice().passkey_answers(&devices.asked(&waits, ATTEMPT).await.unwrap());
    let me = home.alice().await;
    home.removes_device(&me, &alice()).await;
    let over = devices.confirmed(&waits, &signed).await;
    assert_eq!(why(over).1, "let_in_over");
}

#[tokio::test]
async fn a_setup_token_a_snapshot_held_unopened_opens_nothing_once_the_home_is_restored() {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let home = restored(home).await;
    let brought = || Some(Admission::Setup(Secret::new(token.expose_secret().clone())));
    for account in [alice(), bob()] {
        assert_eq!(refused(home.sets_up(&account, &token).await), closed());
        let comes = home.comes_through(peer(1), &alice(), brought()).await;
        assert_eq!(why(comes), closed());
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
    let first = home.comes_through(peer(1), &alice(), set_up).await.unwrap();
    let her = first.caller.person();
    // Bob comes by an invitation, his device through an installation of
    // his own.
    let admin = home.alice().await;
    let (_, code) = invites(&home, &admin).await;
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let his = home.comes_through(peer(2), &bob(), invited).await.unwrap();
    assert_eq!(
        home.reach(&peer(2)).await,
        Reach::Standing(his.caller.person())
    );
    let old = first.certificate.clone().expect("it is issued one");
    drop((first, his));

    // After a restore each installation is a way back, and no more.
    let home = restored(home).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    assert_eq!(home.reach(&peer(2)).await, Reach::Kept);
    assert_eq!(home.reach(&peer(3)).await, Reach::Refused);
    // It is one for its own person alone: nobody else is let in through it, and
    // whether the home knows them is not told.
    for other in [bob(), carol()] {
        let others = home.comes_through(peer(1), &other, None).await;
        assert_eq!(why(others).1, "installation_anothers");
    }
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);

    // What her device was let in by before is good for nothing. It says hello, and
    // once she signs there it is let in, and the installation is hers as it was.
    let (devices, at) = (home.sanctum.devices().through(peer(1)), linked());
    let client = old.terms().client_id.clone();
    let connects = devices.connect(&at, Ingress::Tunnel, (&client, READS), *old);
    assert_eq!(why(connects.await), not_let_in());
    let waits = home.waits_to_be_let_back_in().await;
    let back = home.confirms(&waits, &alice()).await.unwrap();
    assert_eq!(back.caller.person(), her);
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    // It connects under the certificate it was issued now.
    let certificate = back.certificate.clone().expect("it is issued another");
    let client = certificate.terms().client_id.clone();
    let asked = devices.connect(&at, Ingress::Tunnel, (&client, READS), *certificate);
    let proving = asked.await.unwrap();
    let proof = alice().device_proves(proving.challenge());
    assert!(devices.proven(proving, &proof).await.is_ok());

    // Whoever the home lets in no more has no way back.
    let admin = home.alice().await;
    keeps_out(&home, &admin, &bob()).await;
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    let denied = home.comes_through(peer(2), &bob(), None).await;
    assert_eq!(why(denied), (Class::Forbidden, "removed".to_owned()));
}

/// A device a restore put out is told to its person: on their checklist and in
/// the list of their devices. Once they remove it, it is out as any other.
#[tokio::test]
async fn a_device_a_restore_put_out_is_listed_and_can_be_removed() {
    let home = restored_with_a_device().await;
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

    // Its person signs for removing it, as for one that is let in.
    drop(home.waits_to_be_let_back_in().await);
    assert_eq!(stands().await.0, "suspended");
    home.removes_device(&me, &alice()).await;
    assert_eq!(home.waits_by(peer(1), &alice()).await.message, NO_LONGER);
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
            drop(home.lets_device_in(&alice()).await);
            restored(home).await
        } else {
            restored_with_a_device().await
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
/// installation.
async fn restored_with_a_device() -> Home {
    let home = restored(home_with_a_device().await).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    home
}

/// Her device set the home up, by the installation 1.
async fn home_with_a_device() -> Home {
    let home = home_with(Some(Folder::new()), everyone(), &[]);
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let set_up = Some(Admission::Setup(token));
    drop(home.comes_through(peer(1), &alice(), set_up).await.unwrap());
    home
}

/// What ends a device in a home that was never restored ends one that a restore
/// suspended: the passkey that had let it in taken away, though it is listed again, a
/// recovery, though it lists the very same key, and an account that was closed. Its
/// person lets it back in all the same.
#[tokio::test]
async fn what_ends_a_device_ends_one_that_a_restore_suspended() {
    let account = alice().identifier;
    for (what, log) in [
        ("its passkey", alice().with_its_passkey_again()),
        ("a recovery", alice().recovered()),
        ("a closing", alice().log),
    ] {
        let home = restored_with_a_device().await;
        if what == "a closing" {
            home.directory.close(&account);
            testing::follow_all(&home.sanctum).await;
            let waits = home.waits_by(peer(1), &alice()).await;
            assert!(home.confirms(&waits, &alice()).await.is_err(), "{what}");
            assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
        }
        home.directory.serve(&account, log);
        // Her browser has the home read it.
        drop(home.signs_in(&alice()).await);
        assert_eq!(home.reach(&peer(1)).await, Reach::Kept, "{what}");
        let waits = home.waits_by(peer(1), &alice()).await;
        assert_eq!(waits.message, NO_LONGER, "{what}");
        drop(home.confirms(&waits, &alice()).await.unwrap());
        // It ends with the passkey she did that by, as in a home that was never
        // restored.
        let mut since = alice();
        since.log = home.directory.log_of(&account);
        home.directory.serve(&account, since.without_its_passkey());
        testing::follow_all(&home.sanctum).await;
        let waits = home.waits_by(peer(1), &alice()).await;
        assert_eq!(waits.message, NO_LONGER, "{what}");
    }
}

/// What the snapshot had read of an account lets no device in: its passkey may have
/// been taken away since. While the directory does not answer her answer is told so,
/// also where she is signed in at the home's own computer, and it is good once the
/// home has read the account.
#[tokio::test]
async fn no_device_is_let_back_in_before_its_account_was_read_since_the_restore() {
    let unread = (Class::Unavailable, "account_unread_since".to_owned());
    for is_gone in [false, true] {
        let home = restored_with_a_device().await;
        if is_gone {
            let log = alice().without_its_passkey();
            home.directory.serve(&alice().identifier, log);
        }
        home.directory.reachable(false);
        comes_at(&home, &alice(), LOCAL, None).await;
        let devices = home.sanctum.devices();
        let waits = home.waits_to_be_let_back_in().await;
        let signed = alice().passkey_answers(&devices.asked(&waits, ATTEMPT).await.unwrap());
        for _ in 0..2 {
            let refused = devices.confirmed(&waits, &signed).await;
            assert_eq!(why(refused), unread, "{is_gone}");
            assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
        }
        home.directory.reachable(true);
        let let_in = devices.confirmed(&waits, &signed).await;
        if is_gone {
            assert_eq!(why(let_in).1, "signature_refused");
        } else {
            assert!(let_in.is_ok());
        }
    }
    let home = restored_with_a_device().await;
    home.alice().await;
    home.directory.reachable(false);
    let waits = home.waits_to_be_let_back_in().await;
    drop(home.confirms(&waits, &alice()).await.unwrap());

    // Restored once more, it is to be read once more.
    let home = restored(home).await;
    home.directory.reachable(false);
    let comes = async || home.comes_through(peer(1), &alice(), None).await;
    assert_eq!(why(comes().await), unread);
    // Once what the snapshot had read is too old to be gone by at all, it is
    // told what anyone is.
    home.clock.advance_ms(25 * 60 * MINUTE_MS);
    let too_old = (Class::Unavailable, "directory_unread".to_owned());
    assert_eq!(why(comes().await), too_old);
    home.directory.reachable(true);
    assert!(comes().await.is_ok());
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
        drop(home.brings(&alice(), LOCAL, None).await.unwrap());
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
            assert!(matches!(device, Ok(Greeted::Waits(_))));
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
    drop(home.lets_device_in(&alice()).await);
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
    let waits = home.waits(&alice()).await;
    assert_eq!(waits.message, RESTORED);
    assert_eq!(why(home.confirms(&waits, &alice()).await), unread);

    home.directory.reachable(true);
    drop(home.confirms(&waits, &alice()).await.unwrap());
    let back = home.listed(&me).await["devices"][0].clone();
    assert_eq!(back["state"], "admitted");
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
    drop(home.comes_through(peer(1), &alice(), set_up).await.unwrap());
    let home = restored(home).await;
    assert!(home.clock.now() < ahead);
    let waits = home.waits_to_be_let_back_in().await;
    assert!(home.confirms(&waits, &alice()).await.is_ok());
}

/// A suspended installation is kept for the one person it was of. Somebody new who is
/// invited after the restore is not let in through it, and it stays where it was: her
/// device is listed, waits there and is let back in. Their invitation is still good,
/// through an installation of their own.
#[tokio::test]
async fn a_newcomer_takes_over_no_suspended_installation() {
    let home = restored_with_a_device().await;
    let me = home.alice().await;
    let (_, code) = invites(&home, &me).await;
    let invited = || Some(Admission::Invitation(Secret::new(code.clone())));
    let anothers = (Class::Forbidden, "installation_anothers".to_owned());
    let taken = home.comes_through(peer(1), &bob(), invited()).await;
    assert_eq!(why(taken), anothers);
    let device = home.listed(&me).await["devices"][0].clone();
    assert_eq!(device["state"], "suspended");

    let joined = home.comes_through(peer(2), &bob(), invited()).await;
    assert!(joined.is_ok());
    let waits = home.waits_to_be_let_back_in().await;
    drop(home.confirms(&waits, &alice()).await.unwrap());
    let stands = Reach::Standing(person_of(&me));
    assert_eq!(home.reach(&peer(1)).await, stands);
}

/// A suspended device is first in the list, however many were removed since, and
/// every other is on a page after it, each once.
#[tokio::test]
async fn a_suspended_device_is_listed_before_all_that_are_history() {
    let home = restored_with_a_device().await;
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
    let home = restored_with_a_device().await;
    let me = home.alice().await;
    for (says, beside) in [
        ("Kitchen tablet", json!("Kitchen tablet")),
        ("Laptop", Value::Null),
        ("Phone", json!("Phone")),
    ] {
        let back = home.greets_as(says, peer(1), &alice(), None).await;
        let device_says = async || home.listed(&me).await["devices"][0]["calls_itself"].clone();
        let before = device_says().await;
        if let Ok(Greeted::Waits(waits)) = back {
            // No sooner than she let it in.
            assert_eq!(before, Value::Null);
            drop(home.confirms(&waits, &alice()).await.unwrap());
        }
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
    let home = home_with_a_device().await;
    let admin = home.alice().await;
    home.removes_device(&admin, &alice()).await;
    // A restore makes it no way back: the device stays out until she lets
    // it in again.
    let home = restored(home).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    assert_eq!(home.waits_by(peer(1), &alice()).await.message, NO_LONGER);
}

#[tokio::test]
async fn whoever_was_kept_out_and_let_in_again_comes_back_by_no_installation() {
    // Whether they were kept out before the restore or after it.
    for before in [true, false] {
        let home = home_with(Some(Folder::new()), everyone(), &[]);
        let admin = home.alice().await;
        let (_, code) = invites(&home, &admin).await;
        let invited = Some(Admission::Invitation(Secret::new(code)));
        let let_in = home.comes_through(peer(2), &bob(), invited).await.unwrap();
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
        let back = home.comes_through(peer(2), &bob(), None).await;
        assert_eq!(why(back).1, "device_not_expected", "{before}");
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

/// A computer that has a new key of its own has the installation it had: it is its
/// person's, and is the one's that they let in by it last.
#[tokio::test]
async fn a_computer_with_a_new_key_comes_by_the_installation_it_had() {
    for is_restored in [false, true] {
        let home = home_with_a_device().await;
        let me = home.alice().await;
        let again = alice().at_device(2);
        home.removes_device(&me, &alice()).await;
        drop(home.comes_through(peer(1), &again, None).await.unwrap());
        let standing = Reach::Standing(person_of(&me));
        assert_eq!(home.reach(&peer(1)).await, standing);
        let home = match is_restored {
            true => restored(home).await,
            false => home,
        };
        let back = home.greets_through(peer(1), &again, None).await;
        assert_eq!(matches!(back, Ok(Greeted::LetIn(_))), !is_restored);
        let old = home.waits_by(peer(1), &alice()).await;
        assert_eq!(old.message, NO_LONGER);
    }
}
