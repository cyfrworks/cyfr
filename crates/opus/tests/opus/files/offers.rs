// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Offering files, and taking them. What each test holds is said in quotes
//! above it.

use arca::Lane;
use arca::testkit;
use sanctum::testing::athanor_of;

use super::*;

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// "copies each file into the sender's snapshot, under the sender's cap,
/// until it ends", "an offer's files land together in one folder the offer
/// names".
#[tokio::test]
async fn a_file_reaches_another_by_an_offer_they_accept_and_as_it_was_offered() {
    let home = Home::new().await;
    let (me, them) = (home.sender, home.recipient);
    home.writes(me, "data/docs/a.txt", "alpha").await;
    home.writes(me, "data/b.txt", "beta").await;
    let offer = home.offers(&["data/docs/a.txt", "data/b.txt"]).await;
    assert_eq!((home.used(me).await, home.used(them).await), (18, 0));
    assert!(home.copied(b"alpha").await && home.copied(b"beta").await);

    // Its two people see it, and nobody else who sits there does.
    let now = home.clock.now().0;
    let expected = json!({
        "offer": offer, "from": me, "to": them, "state": "offered", "offered_at": now,
        "expires_at": now + 7 * DAY_MS,
        "files": [{ "name": "a.txt", "size": 5 }, { "name": "b.txt", "size": 4 }],
    });
    for who in [me, them] {
        assert_eq!(home.sees(who).await, std::slice::from_ref(&expected));
    }
    // Whoever opens the home next is to end it by then.
    let wakes = home.opus.next_wake().await.unwrap();
    assert_eq!(wakes.map(|wakes| wakes.0), Some(now + 7 * DAY_MS));
    assert_eq!(home.opus.is_busy().await, Ok(false));
    assert!(home.sees(home.other).await.is_empty());
    let listing = json!({ "thread": home.thread });
    let refused = home.refused(home.outsider, "offers", listing).await;
    assert_eq!(refused, "not_found");
    assert!(home.everything(them).await.is_empty());

    // What becomes of the files changes nothing of it.
    home.writes(me, "data/docs/a.txt", "another").await;
    home.ask(me, "delete", json!({ "path": "data/b.txt" }))
        .await;
    let accepted = home
        .ask(them, "accept", home.takes(&offer, "data/inbox/"))
        .await;
    let at = |name: &str| format!("data/inbox/{offer}/{name}");
    let expected = json!({ "accepted": { "offer": offer, "files": [
        { "name": "a.txt", "path": at("a.txt") }, { "name": "b.txt", "path": at("b.txt") },
    ] } });
    assert_eq!(accepted, expected);
    let landed = [(at("a.txt"), "alpha"), (at("b.txt"), "beta")];
    let landed = landed.map(|(at, text)| (at, text.to_owned())).into();
    assert_eq!(home.everything(them).await, landed);
    for who in [me, them] {
        assert_eq!(home.stands(who).await, ["accepted"]);
    }
    // The copies are gone, and each pays for what they have.
    assert!(!home.copied(b"alpha").await && !home.copied(b"beta").await);
    assert_eq!((home.used(me).await, home.used(them).await), (7, 9));

    // Asked again, wherever to, it is where it is.
    let again = home
        .ask(them, "accept", home.takes(&offer, "data/else/"))
        .await;
    assert_eq!(again, expected);
    assert_eq!(home.everything(them).await, landed);
    assert_eq!(home.opus.next_wake().await, Ok(None));
}

/// "an offer to a person the sender shares no athanor with is refused",
/// "an offer to an id no person of this CYFR holds", "an offer to a person
/// the sender shares only an active shared thread with", "an offer from an
/// athanor archived since" and "a path outside data/, a file over max_write
/// and two files of one name are refused".
#[tokio::test]
async fn what_may_not_be_offered_is_refused_and_nothing_of_it_stands() {
    let home = Home::new().await;
    let me = home.sender;
    for path in ["data/a", "data/other/a", "data/b"] {
        home.writes(me, path, "x").await;
    }
    home.writes(home.other, "data/theirs", "x").await;
    let offers = |to: PersonId, files: &[&str]| {
        let args = json!({ "thread": home.thread, "to": to, "files": files });
        home.refused(me, "offer", args)
    };
    let nobody = PersonId::mint(1, numbered(99));
    for (to, files, why) in [
        (home.outsider, &["data/a"][..], "recipient_not_seated"),
        (nobody, &["data/a"], "recipient_not_seated"),
        (me, &["data/a"], "offer_to_yourself"),
        (
            home.recipient,
            &["data/a", "data/other/a"],
            "offer_names_alike",
        ),
        (home.recipient, &["data/a", "data/a"], "offer_names_alike"),
        (home.recipient, &["data/a", "data/none"], "file_not_found"),
        (home.recipient, &["data/theirs"], "file_not_found"),
        (home.recipient, &["data/other/"], "file_path_invalid"),
        (home.recipient, &["notes/a"], "file_path_invalid"),
        (home.recipient, &["data/../data/a"], "file_path_invalid"),
        (home.recipient, &[], "argument_out_of_bounds"),
    ] {
        assert_eq!(offers(to, files).await, why, "{files:?}");
    }
    let sits = async |seated: &[PersonId]| {
        sanctum::testing::sits(&home.sanctum, home.thread, seated).await;
    };
    sits(&[me, home.other]).await;
    assert_eq!(
        offers(home.recipient, &["data/a"]).await,
        "recipient_not_seated"
    );
    sits(&[home.recipient, home.other]).await;
    assert_eq!(offers(home.recipient, &["data/a"]).await, "not_found");
    sits(&[me, home.recipient]).await;
    sanctum::testing::deny(&home.sanctum, me).await;
    let left = offers(home.recipient, &["data/a"]).await;
    assert_eq!(left, "not_signed_in");
    assert!(home.sees(home.recipient).await.is_empty());
    assert_eq!(home.used(me).await, 3);
    assert!(!home.copied(b"x").await);
}

/// The same bytes in two offers are two copies, each its own sender's to pay
/// for.
#[tokio::test]
async fn two_who_offer_the_same_bytes_each_pay_and_one_who_takes_them_back_is_paid_back() {
    let home = Home::new().await;
    let (one, other) = (home.sender, home.other);
    let mut offers = Vec::new();
    for who in [one, other] {
        home.writes(who, "data/same", "the very same").await;
        let to = json!({ "thread": home.thread, "to": home.recipient, "files": ["data/same"] });
        let offered = home.ask(who, "offer", to).await;
        offers.push(offered["offered"]["offer"].as_str().unwrap().to_owned());
    }
    assert_eq!((home.used(one).await, home.used(other).await), (26, 26));
    home.ask(one, "withdraw", home.names(&offers[0])).await;
    assert_eq!((home.used(one).await, home.used(other).await), (13, 26));
    // The bytes are the other's still, and are what is taken.
    assert!(home.copied(b"the very same").await);
    let taken = home.takes(&offers[1], "data/");
    home.ask(home.recipient, "accept", taken).await;
    assert_eq!((home.used(one).await, home.used(other).await), (13, 13));
    assert!(!home.copied(b"the very same").await);
    let landed = home.everything(home.recipient).await;
    let expected = (
        format!("data/{}/same", offers[1]),
        "the very same".to_owned(),
    );
    assert_eq!(landed, BTreeMap::from([expected]));
}

/// "usage at 60 of 100 and a 20-byte file: custody to 80, publication to
/// 100, release to 80" and "usage at 70 of 100 and a 20-byte file is refused
/// at acceptance; nothing is copied". The copy and the file are there at
/// once for a while, and both are asked for before the first.
#[tokio::test]
async fn there_has_to_be_room_for_a_file_twice_before_it_is_accepted() {
    let home = Home::new().await;
    let them = home.recipient;
    let twenty = "x".repeat(20);
    home.writes(home.sender, "data/file", &twenty).await;
    let offer = home.offers(&["data/file"]).await;
    home.rooms.at(them, 100);
    let full = async |held: usize| {
        home.ask(them, "delete", json!({ "path": "data/full" }))
            .await;
        home.writes(them, "data/full", &"f".repeat(held)).await;
    };
    for held in [70, 61] {
        full(held).await;
        let refused = home.refused(them, "accept", home.takes(&offer, "data/inbox/"));
        assert_eq!(refused.await, "storage_quota_reached", "{held}");
        assert_eq!(home.used(them).await, held as u64);
        assert_eq!(home.stands(them).await, ["offered"]);
    }
    full(60).await;
    home.ask(them, "accept", home.takes(&offer, "data/inbox/"))
        .await;
    assert_eq!(home.used(them).await, 80);
    let at = format!("data/inbox/{offer}/file");
    assert_eq!(home.text(them, &at).await, Some(twenty));

    // Whoever offers has to have room for the copies too.
    home.rooms.at(home.sender, 39);
    let args = json!({ "thread": home.thread, "to": them, "files": ["data/file"] });
    let refused = home.refused(home.sender, "offer", args).await;
    assert_eq!(refused, "storage_quota_reached");
    assert_eq!(home.used(home.sender).await, 20);
}

/// "another person, an ended offer and a folder outside data/ are
/// refused, nothing staged", "a withdrawal after acceptance is refused and
/// the copy stands" and "only the sender withdraws and only the recipient
/// declines".
#[tokio::test]
async fn an_offer_is_ended_by_whoever_may_and_once() {
    let home = Home::new().await;
    let (me, them) = (home.sender, home.recipient);
    home.writes(me, "data/a", "x").await;
    let offer = home.offers(&["data/a"]).await;
    let of = || home.names(&offer);
    for (who, named) in [
        (me, "decline"),
        (them, "withdraw"),
        (home.other, "decline"),
        (home.other, "withdraw"),
    ] {
        assert_eq!(home.refused(who, named, of()).await, "offer_not_found");
    }
    let refused = home.refused(home.outsider, "decline", of()).await;
    assert_eq!(refused, "not_found");
    for who in [me, home.other] {
        let taken = home.takes(&offer, "data/inbox/");
        assert_eq!(home.refused(who, "accept", taken).await, "offer_not_found");
    }
    home.writes(them, "data/file", "x").await;
    for (folder, why) in [
        ("notes/in/", "file_path_invalid"),
        ("data/../", "file_path_invalid"),
        ("data/inbox", "file_path_invalid"),
        ("data/file/", "file_path_taken"),
        ("data/file/in/", "file_path_taken"),
    ] {
        let taken = home.takes(&offer, folder);
        assert_eq!(home.refused(them, "accept", taken).await, why, "{folder}");
    }
    assert_eq!(home.stands(them).await, ["offered"]);
    assert_eq!(home.used(them).await, 1);

    // Each is as it was, asked again, and every other way is closed.
    let ended = |named: &str, offer: &str| json!({ named: { "offer": offer } });
    for _ in 0..2 {
        let declined = home.ask(them, "decline", of()).await;
        assert_eq!(declined, ended("declined", &offer));
    }
    assert_eq!(home.used(me).await, 1);
    let taken = home.takes(&offer, "data/inbox/");
    assert_eq!(home.refused(them, "accept", taken).await, "offer_declined");
    assert_eq!(home.refused(me, "withdraw", of()).await, "offer_declined");

    let second = home.offers(&["data/a"]).await;
    for _ in 0..2 {
        let withdrawn = home.ask(me, "withdraw", home.names(&second)).await;
        assert_eq!(withdrawn, ended("withdrawn", &second));
    }
    let taken = home.takes(&second, "data/inbox/");
    assert_eq!(home.refused(them, "accept", taken).await, "offer_withdrawn");
    assert_eq!(
        home.refused(them, "decline", home.names(&second)).await,
        "offer_withdrawn"
    );

    let third = home.offers(&["data/a"]).await;
    home.ask(them, "accept", home.takes(&third, "data/inbox/"))
        .await;
    for (who, named) in [(me, "withdraw"), (them, "decline")] {
        let refused = home.refused(who, named, home.names(&third)).await;
        assert_eq!(refused, "offer_accepted");
    }
    let at = format!("data/inbox/{third}/a");
    assert_eq!(home.text(them, &at).await.as_deref(), Some("x"));
    // The last one made is the first one listed.
    assert_eq!(home.stands(me).await, ["accepted", "withdrawn", "declined"]);
    let nothing = home.names(&prima::OfferId::mint(1, [9; 10]).to_string());
    assert_eq!(
        home.refused(them, "decline", nothing).await,
        "offer_not_found"
    );
}

/// "an offer past its expiry is not accepted" and "an expired offer's
/// snapshot is released once", which is its retention's case too.
#[tokio::test]
async fn an_offer_whose_time_came_has_ended_before_anything_ends_it() {
    let home = Home::new().await;
    let (me, them) = (home.sender, home.recipient);
    home.writes(me, "data/a", "ten bytes.").await;
    let offer = home.offers(&["data/a"]).await;
    home.clock.advance_ms(7 * DAY_MS - 1);
    home.sweeps().await;
    assert_eq!(home.stands(them).await, ["offered"]);
    home.clock.advance_ms(1);
    for who in [me, them] {
        assert_eq!(home.stands(who).await, ["ended"]);
    }
    let taken = home.takes(&offer, "data/inbox/");
    assert_eq!(home.refused(them, "accept", taken).await, "offer_ended");
    for (who, named) in [(me, "withdraw"), (them, "decline")] {
        let refused = home.refused(who, named, home.names(&offer)).await;
        assert_eq!(refused, "offer_ended");
    }
    assert_eq!(home.used(me).await, 20);
    assert!(home.copied(b"ten bytes.").await);

    // Nobody is there, and its sender is paid back.
    home.sweeps().await;
    assert_eq!(home.used(me).await, 10);
    assert!(!home.copied(b"ten bytes.").await);
    assert_eq!(home.stands(them).await, ["ended"]);
    home.sweeps().await;
    assert_eq!(home.used(me).await, 10);
}

/// An offer is one however often its call is made, and is never made of what
/// the file has become since.
#[tokio::test]
async fn an_offer_asked_for_twice_under_its_key_is_one() {
    let home = Home::new().await;
    let me = home.sender;
    home.writes(me, "data/a", "one").await;
    let args = || json!({ "thread": home.thread, "to": home.recipient, "files": ["data/a"] });
    let offers = async |who, key| home.asks(who, "offer", Some(key), args()).await;
    let first = answer(offers(me, "k1").await);
    home.writes(me, "data/a", "something else").await;
    assert_eq!(answer(offers(me, "k1").await), first);
    assert_ne!(answer(offers(me, "k2").await), first);
    assert_eq!(home.sees(home.recipient).await.len(), 2);
    // The key is that person's: the same one of another's is another offer.
    home.writes(home.other, "data/a", "theirs").await;
    let theirs = answer(offers(home.other, "k1").await);
    assert_ne!(theirs, first);
    let seen = home.sees(home.other).await;
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0]["offer"], theirs["offered"]["offer"]);
}

/// "a long filename is accepted and published" and "a long filename in a
/// long folder completes at the path it records".
#[tokio::test]
async fn a_long_name_lands_and_one_that_would_be_too_long_is_refused_before_it_is_taken() {
    let home = Home::new().await;
    let them = home.recipient;
    let name = "n".repeat(240);
    home.writes(home.sender, &format!("data/{name}"), "x").await;
    let offer = home.offers(&[&format!("data/{name}")]).await;
    // The folder it goes to counts, and none that it does not.
    let around = "data/".len() + 2 * 241 + 1 + offer.len() + "/".len() + 240;
    let folder = |last: usize| {
        let (one, two) = ("f".repeat(240), "g".repeat(last - 101));
        format!("data/{one}/{one}/{}/{two}/", "h".repeat(100))
    };
    let most = 1_024 - around;
    let refused = home.refused(them, "accept", home.takes(&offer, &folder(most + 1)));
    assert_eq!(refused.await, "file_path_too_long");
    assert_eq!(home.stands(them).await, ["offered"]);
    let folder = folder(most);
    home.ask(them, "accept", home.takes(&offer, &folder)).await;
    let at = format!("{folder}{offer}/{name}");
    assert_eq!(at.len(), 1_024);
    assert_eq!(home.text(them, &at).await.as_deref(), Some("x"));
}

/// The first folder that nothing is at is the one they go to. What is at any
/// after it is nobody's concern, and only where there is none left are they
/// not taken.
#[tokio::test]
async fn files_go_to_the_first_folder_that_is_free_whatever_is_at_the_next() {
    let home = Home::new().await;
    let (me, them) = (home.sender, home.recipient);
    home.writes(me, "data/a", "x").await;
    let mut landed = Vec::new();
    for (taken, goes) in [
        (&["-100"][..], ""),
        (&["-2", "-99"], ""),
        (&["", "-3"], "-2"),
        (&["/mine", "-2/mine", "-100"], "-3"),
    ] {
        let offer = home.offers(&["data/a"]).await;
        for place in taken {
            home.writes(them, &format!("data/inbox/{offer}{place}"), "mine")
                .await;
        }
        let accepted = home.takes(&offer, "data/inbox/");
        let accepted = home.ask(them, "accept", accepted).await;
        let at = format!("data/inbox/{offer}{goes}/a");
        assert_eq!(accepted["accepted"]["files"][0]["path"], at, "{taken:?}");
        landed.push(at);
    }
    for at in landed {
        assert_eq!(home.text(them, &at).await.as_deref(), Some("x"));
    }

    let offer = home.offers(&["data/a"]).await;
    home.writes(them, &format!("data/inbox/{offer}"), "mine")
        .await;
    for place in 2..=100 {
        home.writes(them, &format!("data/inbox/{offer}-{place}"), "mine")
            .await;
    }
    let (before, open) = (home.used(them).await, home.stands(them).await);
    // It is refused before anybody is asked whether there is room for it.
    home.rooms.at(them, 0);
    let taken = home.takes(&offer, "data/inbox/");
    assert_eq!(home.refused(them, "accept", taken).await, "no_place_left");
    assert_eq!(open[0], "offered");
    assert_eq!(home.stands(them).await, open);
    assert_eq!(home.used(them).await, before);
}

#[tokio::test]
async fn offers_are_listed_a_page_at_a_time() {
    let home = Home::new().await;
    home.writes(home.sender, "data/a", "x").await;
    let mut made = Vec::new();
    for _ in 0..17 {
        made.push(home.offers(&["data/a"]).await);
    }
    made.reverse();
    let page = async |before: Option<&str>| {
        let mut args = json!({ "thread": home.thread });
        if let Some(before) = before {
            args["before"] = before.into();
        }
        let page = home.ask(home.recipient, "offers", args).await;
        let page = &page["offers"];
        let offers = page["offers"].as_array().unwrap().iter();
        let offers: Vec<_> = offers
            .map(|it| it["offer"].as_str().unwrap().to_owned())
            .collect();
        (offers, page["next"].as_str().map(str::to_owned))
    };
    let (first, next) = page(None).await;
    assert_eq!(
        (first, next.as_deref()),
        (made[..16].to_vec(), Some(&*made[15]))
    );
    assert_eq!(page(next.as_deref()).await, (made[16..].to_vec(), None));
}

/// As many as one frame holds, where each says as much as an offer may: the rest
/// are on the next page, and none is missing.
#[tokio::test]
async fn offers_of_long_names_are_on_as_many_pages_as_they_need() {
    let home = Home::new().await;
    let (mut made, mut paths) = (Vec::new(), Vec::new());
    for nth in 0..32_u8 {
        let last = char::from(b'A' + nth % 26);
        let path = format!("data/{nth}/{}{last}", "\"".repeat(239));
        home.writes(home.sender, &path, &"x".repeat(100)).await;
        paths.push(path);
    }
    let paths: Vec<&str> = paths.iter().map(String::as_str).collect();
    for _ in 0..16 {
        made.push(home.offers(&paths).await);
    }
    made.reverse();
    let (mut listed, mut pages, mut args) = (Vec::new(), 0, json!({ "thread": home.thread }));
    loop {
        let page = home.ask(home.recipient, "offers", args.clone()).await;
        assert!(prima::answer::bytes(&page) <= prima::answer::TO_A_PERSON + 128);
        pages += 1;
        let offers = page["offers"]["offers"].as_array().unwrap().iter();
        listed.extend(offers.map(|it| it["offer"].as_str().unwrap().to_owned()));
        match page["offers"]["next"].as_str() {
            Some(next) => args["before"] = next.into(),
            None => break,
        }
    }
    assert_eq!((listed, pages), (made, 2));
}

/// Files offered in the thread two people have between them, which closes for
/// both as either is let in no more. What the home does about that by itself
/// has not begun.
async fn between_two() -> (Home, String) {
    let mut home = Home::new().await;
    home.thread = home.pairs().await;
    home.writes(home.sender, "data/a", "ten bytes.").await;
    let offer = home.offers(&["data/a"]).await;
    assert_eq!(home.used(home.sender).await, 20);
    (home, offer)
}

impl Home {
    /// The thread the sender and the recipient have between them.
    async fn pairs(&self) -> SharedThreadId {
        let threads = self.sanctum.shared_threads();
        let (own, other) = (athanor_of(self.sender), self.recipient);
        let paired = self.sanctum.store().write(Lane::Normal, move |tx| {
            threads.pair(tx, &testkit::athanor(tx, own), other)
        });
        paired.await.unwrap()
    }

    /// Has the home hear of every seat that was taken away, until `is_so`.
    async fn hears_who_left(&self, is_so: impl AsyncFn() -> bool) {
        self.opus.start();
        let (cancel, hears) = self.tasks.take("opus.offer").expect("it was started");
        let hears = tokio::spawn(hears);
        let soon = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while !is_so().await {
                tokio::task::yield_now().await;
            }
        });
        let soon = soon.await;
        cancel.cancel();
        hears.await.unwrap();
        soon.expect("it is done as soon as it is heard of");
    }
}

/// Nobody is left to enter a pair by once it closes. Its sender pays for no
/// copy from then on, and whoever opens it again finds the offer ended.
#[tokio::test]
async fn an_offer_ends_as_the_pair_it_was_made_in_closes() {
    let (home, _) = between_two().await;
    sanctum::testing::unseated(&home.sanctum, home.recipient).await;
    home.hears_who_left(async || home.used(home.sender).await == 10)
        .await;
    assert!(!home.copied(b"ten bytes.").await);
    assert_eq!(home.pairs().await, home.thread);
    for who in [home.sender, home.recipient] {
        assert_eq!(home.stands(who).await, ["ended"]);
    }
}

/// The two may be back before anybody saw to what they left, and in the same
/// instant. What was offered before is over at once and is nobody's to take,
/// and what was offered since goes on.
#[tokio::test]
async fn an_offer_of_before_a_pair_closed_is_not_open_as_it_opens_again() {
    let (home, offer) = between_two().await;
    sanctum::testing::unseated(&home.sanctum, home.sender).await;
    assert_eq!(home.pairs().await, home.thread);
    for who in [home.sender, home.recipient] {
        assert_eq!(home.stands(who).await, ["ended"]);
    }
    let taken = home.takes(&offer, "data/inbox/");
    let refused = home.refused(home.recipient, "accept", taken.clone()).await;
    assert_eq!(refused, "offer_ended");
    let since = home.offers(&["data/a"]).await;
    assert_eq!(home.used(home.sender).await, 30);
    home.hears_who_left(async || home.used(home.sender).await == 20)
        .await;
    let stands = home.sees(home.recipient).await.into_iter();
    let said = |it: &Value| it.as_str().unwrap().to_owned();
    let stands: BTreeMap<_, _> = stands
        .map(|it| (said(&it["offer"]), said(&it["state"])))
        .collect();
    let expected = [(since, "offered"), (offer, "ended")];
    let expected = expected.map(|(id, state)| (id, state.to_owned()));
    assert_eq!(stands, expected.into());
    let refused = home.refused(home.recipient, "accept", taken).await;
    assert_eq!(refused, "offer_ended");
}

/// The same of a group both leave before anybody saw to either, whoever else
/// sits there still, has left by then or leaves afterwards.
#[tokio::test]
async fn an_offer_in_a_group_ends_as_its_two_leave_whoever_else_sits_there() {
    for (before, after) in [(false, false), (true, false), (false, true)] {
        let home = Home::new().await;
        home.writes(home.sender, "data/a", "ten bytes.").await;
        home.offers(&["data/a"]).await;
        assert_eq!(home.used(home.sender).await, 20);
        let leaves = async |who| sanctum::testing::unseated(&home.sanctum, who).await;
        if before {
            leaves(home.other).await;
        }
        leaves(home.sender).await;
        leaves(home.recipient).await;
        if after {
            leaves(home.other).await;
        }
        home.hears_who_left(async || home.used(home.sender).await == 10)
            .await;
        assert!(!home.copied(b"ten bytes.").await);
    }
}
