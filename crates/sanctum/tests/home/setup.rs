// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home is set up, and who reaches it through the link: the one token
//! that makes its first person and an administrator of whoever opens it, and
//! the installations the link lets through.

use std::time::Duration;

use prima::link::{JoinCode, Path as Taken, PeerKey};
use sanctum::device::wire::Admission;
use sanctum::ops::DoorHandlers;
use sanctum::testing::carol;
use sanctum::{Greeted, LinkChannel, Reach, Resolved, Tracked};
use tokio::time::timeout;

use super::door::{caller_of, door, invites, keeps_out, refused, signed, takes_back};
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

/// The installation whose tunnel key is `byte` all over.
fn peer(byte: u8) -> PeerKey {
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

    async fn reach(&self, peer: &PeerKey) -> Reach {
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
    let allowed = json!([{ "account": alice().identifier, "rule": "allow" }]);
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
    // A home that was given none takes the first account it meets.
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
    for account in [bob(), carol()] {
        assert_eq!(
            refused(home.sets_up(&account, &token).await),
            not_admitted()
        );
    }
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
            let asking = devices.hello(ORIGIN, Ingress::Tunnel, hello)?;
            let answer = alice().device_answers(asking.request());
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
    // Nobody is set up: any peer may come to set the home up.
    assert_eq!(home.reach(&peer(1)).await, Reach::Provisional);
    assert_eq!(link.admit(peer(1)).await, Some(true));

    let token = home.sanctum.mint_setup_token().await.unwrap();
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
async fn a_key_that_was_refused_is_kept_for_its_person_to_let_in_by_its_code() {
    let home = home();
    let link = home.sanctum.link();
    home.alice().await;
    let shown = JoinCode::of(&peer(1));
    assert_eq!(link.resolve(&shown.code), Resolved::None);
    assert_eq!(link.admit(peer(1)).await, Some(false));
    assert_eq!(link.resolve(&shown.code), Resolved::One(peer(1)));
    let spaced = format!(" {}-{} ", &shown.code[..8].to_uppercase(), &shown.code[8..]);
    assert_eq!(link.resolve(&spaced), Resolved::One(peer(1)));
    for none in ["", "0000000000000000", &shown.check, &shown.code[1..]] {
        assert_eq!(link.resolve(none), Resolved::None, "{none}");
    }

    // It is kept two minutes from when it last asked.
    home.clock.advance_ms(2 * MINUTE_MS);
    assert_eq!(link.resolve(&shown.code), Resolved::One(peer(1)));
    assert_eq!(link.admit(peer(1)).await, Some(false));
    home.clock.advance_ms(2 * MINUTE_MS);
    assert_eq!(link.resolve(&shown.code), Resolved::One(peer(1)));
    home.clock.advance_ms(1);
    assert_eq!(link.resolve(&shown.code), Resolved::None);

    // And 32 are, the one that asked longest ago the first to go.
    for byte in 1..=33 {
        assert_eq!(link.admit(peer(byte)).await, Some(false));
    }
    assert_eq!(link.resolve(&shown.code), Resolved::None);
    for byte in 2..=33 {
        let code = JoinCode::of(&peer(byte)).code;
        assert_eq!(link.resolve(&code), Resolved::One(peer(byte)), "{byte}");
    }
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
    // One that is joining keeps the stay it began.
    home.clock.advance_ms(MINUTE_MS);
    assert_eq!(link.admit(peer(1)).await, Some(true));
    assert_eq!(link.admit(peer(17)).await, Some(false));

    // The link service's report ends the stay of each that it names past
    // two minutes, and tells the service so.
    let mut channel = link.channel_open("cyfr://link/1".to_owned());
    home.clock.advance_ms(MINUTE_MS);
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
    let first = link.channel_open("cyfr://link/1/first".to_owned());
    assert_eq!(link.link().as_deref(), Some("cyfr://link/1/first"));
    let second = link.channel_open("cyfr://link/1/second".to_owned());
    assert_eq!(link.link().as_deref(), Some("cyfr://link/1/second"));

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
    assert_eq!(link.link().as_deref(), Some("cyfr://link/1/first"));
    assert_eq!(link.path(&peer(1)), Some(Taken::Direct));
    drop(first);
    assert_eq!((link.link(), link.path(&peer(1))), (None, None));
}

#[tokio::test]
async fn a_reported_peer_the_home_does_not_list_is_dropped() {
    let home = home();
    let link = home.sanctum.link();
    home.alice().await;
    let mut channel = link.channel_open("cyfr://link/1".to_owned());
    let mut other = link.channel_open("cyfr://link/1".to_owned());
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
    let mut channel = link.channel_open("cyfr://link/1".to_owned());
    let (mut hers, mut others) = (
        link.track(peer(1), false).unwrap(),
        link.track(peer(2), false).unwrap(),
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
    let mut late = link.track(peer(2), false).unwrap();
    late.ended().await;
}

#[tokio::test]
async fn a_peer_stands_for_as_long_as_its_person_and_its_device_are_let_in() {
    let home = home_of_both();
    let link = home.sanctum.link();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let devices = home.sanctum.devices().through(peer(1));
    let hello = alice().device_hello("Laptop", Some(Admission::Setup(token)));
    let asking = devices.hello(ORIGIN, Ingress::Tunnel, hello).unwrap();
    let answer = alice().device_answers(asking.request());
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
    let asking = devices.hello(ORIGIN, Ingress::Tunnel, hello).unwrap();
    let answer = bob_and_device().device_answers(asking.request());
    let Ok(Greeted::LetIn(his)) = devices.answer(asking, &answer).await else {
        panic!("his device is let in with him")
    };
    let him = his.caller.person();
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(her));
    assert_eq!(home.reach(&peer(2)).await, Reach::Standing(him));

    let mut channel = link.channel_open("cyfr://link/1".to_owned());
    let (mut hers, mut his) = (
        link.track(peer(1), false).unwrap(),
        link.track(peer(2), false).unwrap(),
    );
    assert!(goes_on(&mut his).await);
    // Removing him ends what his installation holds, and nobody else's.
    keeps_out(&home, &admin, &bob()).await;
    his.ended().await;
    assert_eq!(channel.dropped().await, peer(2));
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert!(goes_on(&mut hers).await);

    // And removing her device ends what came through with it.
    home.removes_device(&admin, &alice()).await;
    hers.ended().await;
    assert_eq!(channel.dropped().await, peer(1));
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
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
        held.push(link.track(peer(byte), true).unwrap());
        held.push(link.track(peer(byte), true).unwrap());
        let third = why(link.track(peer(byte), true));
        assert_eq!(third, (Class::RateLimited, "asking_too_often".to_owned()));
    }
    let ninth = why(link.track(peer(5), true));
    assert_eq!(ninth, (Class::RateLimited, "joining_full".to_owned()));
    // One whose device was let in holds a joining peer's socket no more,
    // and a seat is given back with its socket.
    held[0].let_in();
    let mut ninth = link.track(peer(5), true).unwrap();
    assert_eq!(why(link.track(peer(6), true)).1, "joining_full");
    drop(held.pop());
    let tenth = link.track(peer(6), true).unwrap();

    // What a joining peer holds beside its joining sockets ends as soon as
    // it is read, and all of it once the home is open to nobody new.
    let mut plain = link.track(peer(5), false).unwrap();
    plain.ended().await;
    assert!(goes_on(&mut ninth).await);
    takes_back(&home, &admin, &invitation).await;
    drop(tenth);
    let mut late = link.track(peer(5), true).unwrap();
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

#[tokio::test]
async fn a_peer_a_restore_suspended_is_a_way_back_for_its_person_alone() {
    let home = home_in_a_file();
    let token = home.sanctum.mint_setup_token().await.unwrap();
    let people = home.sanctum.people().through(peer(1));
    let opened = people.setup(signed(&home, &alice()).await, &token).await;
    let admin = caller_of(&home, opened.unwrap()).await;
    assert_eq!(
        home.reach(&peer(1)).await,
        Reach::Standing(person_of(&admin))
    );

    let (folder, _) = home.file.as_ref().unwrap();
    let suspend = "UPDATE sanctum_link_peers SET state = 'suspended'";
    arca::testkit::by_hand(&folder.0, suspend);
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    // Its person comes through it again, and it is theirs as it was.
    let people = home.sanctum.people().through(peer(1));
    let again = home.sanctum.mint_setup_token().await.unwrap();
    people
        .setup(signed(&home, &alice()).await, &again)
        .await
        .unwrap();
    assert_eq!(
        home.reach(&peer(1)).await,
        Reach::Standing(person_of(&admin))
    );
}
