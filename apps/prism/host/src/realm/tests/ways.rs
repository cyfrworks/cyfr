// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person meets whose home is reached by several ways.

use prima::device::wire::{FromHome, Ways};
use prima::identity::sign_in::{Request, parse_fragment};
use prima::link::PlainLink;

use super::adding::{CAROL, account};
use super::*;
use crate::channel::STEP_MS;
use crate::kept::Client;
use crate::testkit::{Lets, door_of, peer};

const ALICE: &str = "https://alice.example";
const NEW: &str = "https://new.example";

fn at(address: &str) -> Home {
    Home::parse(address).unwrap()
}

impl App {
    /// Both homes are live and kept, and alice's is at `NEW` too.
    fn with_two_ways() -> Self {
        let mut app = Self::live();
        app.homes.kept.account = app.homes.sign_in.account().cloned();
        for name in ["alice", "bob"] {
            let (id, key) = (app.doors[origin(name).as_str()].client(), app.holder.key());
            let client = Client { id, key: key.kid() };
            let mut acts = Vec::new();
            let home = origin(name);
            app.homes
                .keeps_home(&home, |it| it.client = Some(client), &mut acts);
            app.done(acts);
        }
        let too = app.doors[ALICE].also_at(at(NEW));
        app.doors.insert(NEW.to_owned(), too);
        app.gone.clear();
        app.did();
        app
    }

    /// Alice's home says how it is reached, `at` a time of its.
    fn is_told(&mut self, at_ms: u64, addresses: &[&str], link: Option<&PlainLink>) {
        let ways = Ways {
            at: at_ms,
            addresses: addresses.iter().map(|it| at(it)).collect(),
            link: link.cloned(),
        };
        let said = prima::json::write(&FromHome::Ways(ways).to_json());
        let (alice, now) = (origin("alice"), self.now());
        let socket = self.homes.homes[self.homes.at(&alice).unwrap()].socket(Line::Device);
        let acts = self.homes.text(&alice, socket, &said, now);
        self.done(acts);
    }

    /// The channel to alice's home is cut.
    fn is_cut(&mut self) {
        self.cuts(&origin("alice"));
    }

    fn cuts(&mut self, home: &Home) {
        let now = self.now();
        let socket = self.homes.homes[self.homes.at(home).unwrap()].socket(Line::Device);
        let acts = self.homes.closed(home, socket, None, now);
        self.done(acts);
    }

    fn is_locked_and_opened(&mut self) {
        for state in [DeviceState::Locked, DeviceState::Unlocked] {
            self.watch.set(state);
            let now = self.now();
            let acts = self.homes.device(state, now);
            self.done(acts);
        }
    }

    /// Where alice's home was gone to since.
    fn went(&mut self) -> Vec<String> {
        let gone = std::mem::take(&mut self.gone).into_iter();
        let hers = gone.filter(|(name, _)| name == "alice");
        hers.map(|(_, address)| address).collect()
    }

    fn told_ways_of(&self, home: &str) -> Option<Ways> {
        let account = account();
        let mut homes = self.kept.as_ref()?.homes_of(&account);
        homes.find(|it| it.home == at(home))?.places.told.clone()
    }

    fn heard_by(&mut self, name: &str) -> Vec<String> {
        let door = door_of(&mut self.doors, &origin(name)).unwrap();
        std::mem::take(&mut door.heard)
    }
}

/// Another way is gone to once the one in use is lost and does not come back,
/// and no sooner for being told of it. The person sees the same page all the
/// while.
#[test]
fn a_home_that_is_lost_at_one_address_is_found_at_another() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    app.is_told(6, &[NEW, ALICE], None);
    assert!(app.went().is_empty(), "it was told, and nobody is gone to");
    assert_eq!(app.told_ways_of(ALICE).unwrap().at, 6);
    // What is older than that is of a home that was put back.
    app.is_told(4, &[], None);
    assert_eq!(app.told_ways_of(ALICE).unwrap().at, 6);

    app.is_cut();
    app.comes_to_nothing(&origin("alice"), Unmet::Another);
    assert_eq!(app.went(), [ALICE], "the one in use is tried first");
    assert!(
        !app.homes.surface.is_open(),
        "nothing is said of one way while there is another"
    );
    app.pass(STEP_MS);
    assert_eq!(app.went(), [NEW]);
    // That it was gone to is kept, and counted after the next start too.
    let kept = app.kept.as_ref().unwrap();
    let account = account();
    let asked = kept.homes_of(&account).map(|it| it.places.asked.len());
    assert_eq!(asked.collect::<Vec<_>>(), [1, 0]);
    let heard = app.heard_by("alice");
    assert!(heard.contains(&"renew".to_owned()), "{heard:?}");
    assert_eq!(heard.last().unwrap(), "session.unlock");

    // It is the same one here, and its person is where they were.
    app.connects("alice", ACT, 2);
    assert!(app.did().iter().all(|it| !it.contains("destroy")));
    assert_eq!(app.homes.shown(), Some(&origin("alice")));
    app.lists();
    let row = app.row(NEW);
    assert_eq!(
        (&row["home"], &row["state"]),
        (&json!(ALICE), &json!("live"))
    );
    assert_eq!(app.keeps().len(), 2);

    // A computer that was locked begins with what its person gave.
    for (state, went) in [
        (DeviceState::Locked, &[][..]),
        (DeviceState::Unlocked, &[ALICE][..]),
    ] {
        app.watch.set(state);
        let now = app.now();
        let acts = app.homes.device(state, now);
        app.done(acts);
        assert_eq!(app.went(), went);
    }
}

/// What keeps a person from a home is said once every way came to nothing.
#[test]
fn a_home_that_is_found_nowhere_is_told_of_once() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    app.is_cut();
    app.comes_to_nothing(&origin("alice"), Unmet::Another);
    assert!(!app.homes.surface.is_open());
    app.comes_to_nothing(&origin("alice"), Unmet::Another);
    assert!(app.homes.surface.is_open());
    assert!(app.row(ALICE)["note"].get("another").is_some());
    assert_eq!(app.went(), [ALICE, NEW]);
    // That it was asked for is kept, though nobody came in there.
    let kept = app.homes.kept.clone();
    let account = account();
    let alice = kept.homes_of(&account).next().unwrap();
    assert_eq!(alice.places.asked.len(), 1);
}

/// What stands before a home at one address tells it another: nothing is signed
/// there, and the home is gone to another way.
#[test]
fn a_home_that_goes_by_another_address_at_one_way_is_found_by_the_next() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    app.doors.get_mut(ALICE).unwrap().goes_by = at("http://alice.example");
    app.is_cut();
    app.pass(STEP_MS);
    assert_eq!(app.went(), [ALICE]);
    assert!(!app.homes.surface.is_open());
    app.pass(STEP_MS);
    assert_eq!(app.went(), [NEW]);
    assert_eq!(app.heard_by("alice").last().unwrap(), "session.unlock");
}

/// By its word a home counts who has its new link: the app says it has what it
/// took, once that is kept, and nothing of what it passes over.
#[test]
fn a_home_hears_that_its_ways_were_taken_and_nothing_where_they_were_not() {
    let mut app = App::with_two_ways();
    let (_, link) = app.doors[ALICE].also_by_link("tcA");
    let (_, of_bob) = app.doors["https://bob.example"].also_by_link("tcB");
    let now = app.now().wall;
    let has = |app: &mut App, at_ms, link| {
        app.heard_by("alice");
        app.is_told(at_ms, &[ALICE], Some(link));
        let heard = app.heard_by("alice");
        heard.iter().any(|it| it == "has_ways")
    };
    assert!(has(&mut app, now, &link));
    assert_eq!(app.told_ways_of(ALICE).unwrap().at, now);
    // It is told the same as it comes again.
    assert!(has(&mut app, now, &link));
    let day = 24 * 60 * 60 * 1_000;
    for (why, at_ms, link) in [
        ("older", now - 1, &link),
        ("another of the same time", now, &of_bob),
        ("another home's link", now + 1, &of_bob),
        ("from far ahead", now + 2 * day, &link),
    ] {
        assert!(!has(&mut app, at_ms, link), "{why}");
    }
    assert_eq!(app.told_ways_of(ALICE).unwrap().at, now);
}

/// What cannot be written is gone with the program, which starts by the old link
/// then: the home hears nothing of it, and counts this device as one that is off. It
/// hears so once there is room again.
#[test]
fn a_home_hears_nothing_of_ways_that_could_not_be_written() {
    let mut app = App::with_two_ways();
    let (_, link) = app.doors[ALICE].also_by_link("tcA");
    let now = app.now().wall;
    let has = ["has_ways".to_owned(), now.to_string()];
    app.heard_by("alice");
    app.folder.fails(Some(Fails::FULL));
    for _ in 0..2 {
        app.is_told(now, &[ALICE], Some(&link));
        assert!(!app.heard_by("alice").contains(&has[0]));
        assert_ne!(app.told_ways_of(ALICE).map(|it| it.at), Some(now));
    }
    // It is tried again, in vain and then not.
    for is_full in [true, false] {
        app.folder.fails(is_full.then_some(Fails::FULL));
        app.pass(30_000);
        assert_eq!(app.heard_by("alice").starts_with(&has), !is_full);
    }
    assert_eq!(app.told_ways_of(ALICE).unwrap().at, now);
}

/// One that is on its way already was of the ways before.
#[test]
fn a_home_hears_of_its_ways_by_the_write_that_has_them_and_by_none_before() {
    let mut app = App::with_two_ways();
    let (_, link) = app.doors[ALICE].also_by_link("tcA");
    let now = app.now();
    let told = |app: &mut App, at_ms| {
        let ways = Ways {
            at: at_ms,
            addresses: vec![at(ALICE)],
            link: Some(link.clone()),
        };
        let said = prima::json::write(&FromHome::Ways(ways).to_json());
        let alice = origin("alice");
        let socket = app.homes.homes[app.homes.at(&alice).unwrap()].socket(Line::Device);
        app.homes.text(&alice, socket, &said, now)
    };
    let writes = |acts: &[Act]| acts.iter().filter(|it| matches!(it, Act::Keep(_))).count();
    let says = |app: &mut App, acts: Vec<Act>| {
        app.heard_by("alice");
        app.done(acts);
        let heard = app.heard_by("alice").into_iter();
        heard.skip_while(|it| it != "has_ways").nth(1)
    };
    let (first, second) = (now.wall - 1, now.wall);
    let there = [first, second].map(|at_ms| {
        let acts = told(&mut app, at_ms);
        assert_eq!(writes(&acts), 1);
        There::is(app.homes.kept.clone())
    });
    let [there_first, there_second] = there;
    let after_the_first = app.homes.was_kept(there_first, now);
    assert_eq!(says(&mut app, after_the_first), None);
    let after_the_second = app.homes.was_kept(there_second, now);
    let said = says(&mut app, after_the_second);
    assert_eq!(said, Some(second.to_string()));
}

/// Who came by an address says by which key they would come by the link: once a
/// link is told, and each time they come.
#[test]
fn a_home_hears_by_which_key_its_link_would_be_gone_by() {
    let mut app = App::with_two_ways();
    let (linked, link) = app.doors[ALICE].also_by_link("tcA");
    app.doors.insert(linked.home().as_str().to_owned(), linked);
    app.heard_by("alice");
    app.is_told(5, &[ALICE], Some(&link));
    let heard = app.heard_by("alice");
    assert_eq!(heard, ["has_ways", "5"], "nobody knows the key yet");
    let by = app.is_led(Ok(()));
    assert_eq!(app.heard_by("alice"), ["tunnel", &peer().hex()]);
    assert_eq!(app.kept_by(ALICE), Some(by.clone()));
    // Another link of its is gone by with the same key, once the first is lost:
    // that one stays until then.
    let (_, other) = app.doors[ALICE].also_by_link("tcB");
    app.is_told(6, &[ALICE], Some(&other));
    assert!(app.leads.is_none());
    assert_eq!(app.kept_by(ALICE), Some(by.clone()));
    let own = peer().hex();
    assert_eq!(app.heard_by("alice"), ["tunnel", &own, "has_ways", "6"]);
    assert!(app.went().is_empty());
    app.is_cut();
    for _ in 0..2 {
        app.comes_to_nothing(&origin("alice"), Unmet::Unrelayed);
    }
    app.pass(STEP_MS);
    let kept = app.kept_by(ALICE).unwrap();
    assert_eq!((kept.link, kept.key), (other, by.key));
}

/// A key that is another device's is drawn anew, and a home that refuses each is
/// not asked for ever.
#[test]
fn a_tunnel_key_that_another_device_has_is_drawn_anew_once() {
    let mut app = App::with_two_ways();
    let (_, link) = app.doors[ALICE].also_by_link("tcA");
    app.doors.get_mut(ALICE).unwrap().lists = false;
    app.is_told(5, &[ALICE], Some(&link));
    let first = app.is_led(Ok(()));
    assert_eq!(app.kept_by(ALICE), None, "nobody goes there by it");
    let second = app.is_led(Ok(()));
    assert_ne!(first.key, second.key);
    assert!(app.leads.is_none());
    assert_eq!(app.kept_by(ALICE), None);
}

/// Who adds an address of a home that they have sees that one, which has another
/// way from then on.
#[test]
fn an_address_of_a_home_that_is_here_is_another_way_to_it() {
    let mut app = App::with_two_ways();
    app.lists();
    app.adds(NEW);
    assert_eq!(app.homes.shown(), Some(&origin("alice")));
    assert_eq!(app.keeps().len(), 2, "{:?}", app.keeps());
    assert!(!app.homes.surface.is_open());
    assert_eq!(app.left, ["new"], "the one that was there is not left");
    let kept = app.homes.kept.clone();
    let alice = kept.homes_of(&account()).next().unwrap();
    assert_eq!(alice.places.also, [at(NEW)]);
    assert_eq!(Kept::read(kept.write().as_bytes()), Ok(kept.clone()));
}

/// So does who adds its link, which nobody goes to for that.
#[test]
fn the_link_of_a_home_that_is_here_is_another_way_to_it() {
    let mut app = App::with_two_ways();
    let (_, link) = app.doors[ALICE].also_by_link("tcA");
    app.heard_by("alice");
    app.lists();
    app.adds(link.as_str());
    let by = app.is_led(Ok(()));
    assert_eq!(app.homes.shown(), Some(&origin("alice")));
    assert_eq!(app.kept_by(ALICE), Some(by));
    assert_eq!((app.keeps().len(), app.went().len()), (2, 0));
    assert_eq!(app.heard_by("alice"), ["tunnel", &peer().hex()]);
    app.lists();
    assert!(
        app.row(ALICE).get("by_link").is_none(),
        "a browser opens it"
    );
}

/// A home that was added by its link is opened in a browser once it was met at
/// an address that it told.
#[test]
fn a_home_by_its_link_has_an_address_once_it_was_met_there() {
    let mut app = App::with_two_ways();
    let (mut linked, link) = app.doors["https://bob.example"].also_by_link("tcA");
    let home = linked.home().clone();
    let acts = app.homes.remove(&origin("bob"), app.now());
    app.done(acts);
    let told = "https://bob.example";
    linked.tells = Some(Ways {
        at: 5,
        addresses: vec![at(told)],
        link: Some(link.clone()),
    });
    app.doors.insert(home.as_str().to_owned(), linked);
    app.lists();
    app.adds(link.as_str());
    app.is_led(Ok(()));
    app.lists();
    assert_eq!(app.row(home.as_str())["by_link"], true);
    // What it told is gone to by nobody as long as the link works, whatever
    // becomes of the computer.
    app.gone.clear();
    app.is_locked_and_opened();
    app.starts_again();
    let linked = home.as_str().to_owned();
    assert!(
        app.gone.iter().all(|(_, at)| *at == linked || *at == ALICE),
        "{:?}",
        app.gone
    );
    // The link is lost, and the home is at its address.
    app.cuts(&home);
    app.comes_to_nothing(&home, Unmet::Another);
    app.pass(STEP_MS);
    assert_eq!(app.gone.last().unwrap().1, told);
    app.lists();
    let row = app.row(told);
    assert_eq!(row["home"], home.as_str());
    assert!(row.get("by_link").is_none());
    app.submits(&json!({"page": "homes", "act": {"browse": {"home": home.as_str()}}}));
    assert!(app.did().contains(&"visit bob.example".to_owned()));
}

/// A home that is at an address and has this computer wait by its link is named
/// by that link, in the list and on the page that waits: its person signs for it,
/// and the account's page names it so too. Let in, it is where a browser finds it.
#[test]
fn a_home_that_waits_is_named_by_the_way_that_is_signed_for() {
    let mut app = App::with_two_ways();
    let (mut linked, link) = app.doors[ALICE].also_by_link("tcA");
    linked.lets = Lets::Wait;
    let by_link = linked.home().clone();
    app.doors.insert(by_link.as_str().to_owned(), linked);
    app.is_put_out_by("alice");
    app.lists();
    assert_eq!(app.row(ALICE)["home"], ALICE);
    app.adds(link.as_str());
    app.is_led(Ok(()));
    let row = app.row(by_link.as_str());
    assert_eq!(row["home"], ALICE, "{}", app.shown["page"]);
    assert_eq!(row["by_link"], true);
    assert!(row["note"].get("waits").is_some());
    let going = app.shown["page"]["adding"].clone();
    assert_eq!(
        (&going["home"], &going["origin"], &going["by_link"]),
        (&json!(ALICE), &json!(by_link.as_str()), &json!(true))
    );
    app.submits(&json!({"page": "homes", "act": {"confirm": {"home": ALICE}}}));
    let address = app.pages.pop().expect("a page is opened");
    let (_, carried) = address.split_once('#').unwrap();
    let request = Request::read(&parse_fragment(carried).unwrap()).unwrap();
    assert_eq!(request.audience, by_link);
    app.doors.get_mut(by_link.as_str()).unwrap().lets = Lets::In;
    app.hangs_up("alice", Close::TryAgain);
    app.pass(10_000);
    app.lists();
    assert!(app.row(ALICE).get("by_link").is_none());
    assert_eq!(app.row(ALICE)["home"], ALICE, "{}", app.shown["page"]);
}

/// A link that is pasted for a home that is here is tried once the way in use is
/// lost, and nothing of what works goes for it before.
#[test]
fn a_link_that_leads_nowhere_takes_no_way_from_a_home() {
    let mut app = App::with_two_ways();
    let (linked, link) = app.doors[ALICE].also_by_link("tcA");
    let (dead, other) = app.doors[ALICE].also_by_link("tcDEAD");
    app.is_told(5, &[ALICE], Some(&link));
    let by = app.is_led(Ok(()));
    app.doors.insert(linked.home().as_str().to_owned(), linked);
    let socket = |app: &App| app.homes.homes[app.homes.at(&origin("alice")).unwrap()].sockets;
    let before = socket(&app);
    app.lists();
    app.adds(other.as_str());
    app.is_led(Ok(()));
    assert_eq!(socket(&app), before, "what is open stays open");
    assert_eq!(app.kept_by(ALICE), Some(by.clone()));
    assert!(app.went().is_empty());
    // What they had leads there, and the other is not kept by being tried.
    app.is_cut();
    for _ in 0..2 {
        app.comes_to_nothing(&origin("alice"), Unmet::Unrelayed);
    }
    assert_eq!(app.through.last().unwrap().1.link, other);
    app.comes_to_nothing(&origin("alice"), Unmet::Unrelayed);
    assert_eq!(app.through.last().unwrap().1, by);
    assert_eq!(app.kept_by(ALICE), Some(by));
    drop(dead);
}

/// A way that answers, and by which nobody comes in, is left for the next one.
#[test]
fn a_way_that_opens_and_lets_nobody_in_is_left() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    app.doors.get_mut(ALICE).unwrap().is_dead = true;
    app.is_cut();
    app.pass(STEP_MS);
    assert_eq!(app.went(), [ALICE]);
    // Its socket is open, and nothing comes of that.
    app.pass(STEP_MS);
    app.pass(STEP_MS);
    assert_eq!(app.went(), [NEW]);
    assert_eq!(app.heard_by("alice").last().unwrap(), "session.unlock");
}

/// The page and the channel of one try are of one way.
#[test]
fn what_is_read_and_what_is_dialed_are_one_way() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    // The device has another key, so that it says hello: its page is read first.
    let alice = origin("alice");
    let at = app.homes.at(&alice).unwrap();
    app.is_put_out_by("alice");
    app.went();
    app.homes.homes[at].routes.begins_anew();
    app.doors.get_mut(ALICE).unwrap().lets = Lets::In;
    let now = app.now();
    let acts = app.homes.connect(&alice, None, now).unwrap();
    app.done(acts);
    assert_eq!(app.went(), [ALICE]);
    assert!(app.homes.homes[at].channel.is_in());
}

/// What another device comes by is gone by no more, also where the link was the
/// first way there.
#[test]
fn a_key_of_another_device_is_dialed_by_nobody() {
    let mut app = App::with_two_ways();
    let (mut linked, link) = app.doors["https://bob.example"].also_by_link("tcA");
    let home = linked.home().clone();
    let acts = app.homes.remove(&origin("bob"), app.now());
    app.done(acts);
    let told = "https://bob.example";
    let tells = Ways {
        at: 5,
        addresses: vec![at(told)],
        link: Some(link.clone()),
    };
    (linked.tells, linked.lists) = (Some(tells.clone()), false);
    app.doors.insert(home.as_str().to_owned(), linked);
    let bob = app.doors.get_mut(told).unwrap();
    (bob.tells, bob.lists) = (Some(tells), false);
    app.lists();
    app.adds(link.as_str());
    let first = app.is_led(Ok(()));
    app.cuts(&home);
    app.comes_to_nothing(&home, Unmet::Unrelayed);
    app.through.clear();
    app.pass(STEP_MS);
    assert_eq!(app.gone.last().unwrap().1, told);
    assert_eq!(app.kept_by(home.as_str()), None);
    // It is lost there too, before there is another key.
    app.cuts(&home);
    for _ in 0..3 {
        app.comes_to_nothing(&home, Unmet::Another);
    }
    assert!(app.through.is_empty(), "{:?}", app.through);
    let kept = app.homes.kept.clone();
    assert_eq!(Kept::read(kept.write().as_bytes()), Ok(kept));
    assert_ne!(app.is_led(Ok(())).key, first.key);
}

/// What is so of whoever answers on `/sync` is told as it is of the channel.
#[test]
fn somebody_else_on_the_second_line_is_told_of() {
    for (why, says) in [(Unmet::Another, "another"), (Unmet::TooOld, "home_older")] {
        let mut app = App::live();
        let (alice, now) = (origin("alice"), app.now());
        let socket = app.socket("alice");
        let acts = app.homes.unmet(&alice, Some(socket), why, now);
        app.done(acts);
        let row = app.row(ALICE);
        assert!(row["note"].get(says).is_some(), "{row}");
    }
}

/// An address that a home only told may be another's: whoever adds it goes
/// there, and to nobody else. What lets them in there is told to no other.
#[test]
fn an_address_that_a_home_told_is_not_its_own_for_whoever_adds_it() {
    let code = "A".repeat(43);
    for is_over in [false, true] {
        let mut app = App::with_two_ways();
        let carol = FakeHome::new(origin("carol"), app.holder.key());
        app.doors.insert(CAROL.to_owned(), carol);
        app.is_told(5, &[CAROL], None);
        if is_over {
            app.is_put_out_by("alice");
            app.doors.get_mut(ALICE).unwrap().lets = Lets::In;
        }
        app.doors.get_mut(ALICE).unwrap().texts.clear();
        app.lists();
        app.adds(&format!("{CAROL}/invite#{code}"));
        assert_eq!(app.goes_on(), CAROL);
        assert_eq!(app.keeps().len(), 3, "{:?}", app.keeps());
        assert!(app.carol().heard.contains(&"an invitation".to_owned()));
        let to_alice = &app.doors[ALICE].texts;
        assert!(
            !to_alice.iter().any(|it| it.contains(&code)),
            "{to_alice:?}"
        );
        let kept = app.homes.kept.clone();
        let alice = kept.homes_of(&account()).next().unwrap();
        assert!(alice.places.also.is_empty());
    }
}

/// A CYFR was set up anew at an address that is here of the one before, which
/// has another way: the one before hears nothing of what its person was given.
#[test]
fn a_setup_link_is_brought_by_its_own_way_alone() {
    let token = "0f".repeat(32);
    let mut app = App::with_two_ways();
    app.is_told(5, &[ALICE, NEW], None);
    app.is_put_out_by("alice");
    for it in [ALICE, NEW] {
        app.doors.get_mut(it).unwrap().lets = Lets::In;
    }
    app.lists();
    app.went();
    let page = app.homes.switcher_page().unwrap();
    let (now, mut acts) = (app.now(), Vec::new());
    let link = format!("{ALICE}/setup#{token}");
    app.homes.add(page, &link, now, &mut acts);
    // Whoever is there shows another key, and goes on to.
    for _ in 0..4 {
        let acts = app
            .homes
            .unmet(&origin("alice"), None, Unmet::Another, app.now());
        app.done(acts);
        assert!(
            app.row(ALICE)["note"].get("another").is_some(),
            "it is said"
        );
        app.clock.pass(10_000);
        let acts = app.homes.tick(app.now());
        for act in &acts {
            if let Act::Net {
                net: Net::Through(route),
                ..
            } = act
            {
                assert_eq!(route.home(), at(ALICE));
            }
        }
    }
    for it in [ALICE, NEW] {
        let texts = &app.doors[it].texts;
        assert!(!texts.iter().any(|it| it.contains(&token)), "{texts:?}");
    }
}

/// It is its one way for as long as it is brought, and no longer.
#[test]
fn a_home_that_took_what_it_was_brought_has_its_other_ways_again() {
    let mut app = App::with_two_ways();
    app.is_put_out_by("alice");
    app.doors.get_mut(ALICE).unwrap().lets = Lets::In;
    app.lists();
    app.adds(&format!("{ALICE}/invite#{}", "A".repeat(43)));
    assert!(app.keeps().contains(&("alice".to_owned(), true)));
    app.is_told(5, &[NEW], None);
    app.went();
    app.is_cut();
    app.comes_to_nothing(&origin("alice"), Unmet::Another);
    app.pass(STEP_MS);
    assert_eq!(app.went(), [ALICE, NEW]);
}

/// A home that has the device wait is waited with by the way it does: another
/// would have its person begin anew.
#[test]
fn a_home_that_waits_is_gone_to_again_by_the_same_way() {
    let mut app = App::with_two_ways();
    app.is_told(5, &[NEW], None);
    app.is_put_out_by("alice");
    for it in [ALICE, NEW] {
        app.doors.get_mut(it).unwrap().lets = Lets::Wait;
    }
    app.lists();
    app.adds(ALICE);
    for _ in 0..3 {
        app.hangs_up("alice", Close::TryAgain);
        app.pass(10_000);
        assert!(app.row(ALICE)["note"].get("waits").is_some());
    }
    let went = app.went();
    assert!(went.iter().all(|it| it == ALICE), "{went:?}");
}

/// A row that waited under an address of its own goes once it is known whose it
/// is.
#[test]
fn a_row_that_waited_joins_the_one_that_is_here() {
    let mut app = App::with_two_ways();
    app.doors.get_mut(NEW).unwrap().lets = Lets::Wait;
    app.lists();
    app.adds(NEW);
    assert_eq!(app.keeps().len(), 3, "{:?}", app.keeps());
    app.doors.get_mut(NEW).unwrap().lets = Lets::In;
    app.hangs_up("new", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.keeps().len(), 2, "{:?}", app.keeps());
    assert_eq!(app.homes.homes.len(), 2);
}

/// A home that is found at another address and had not let the device in by the
/// first does now: it is asked anew, and is one row.
#[test]
fn a_home_that_is_found_again_lets_the_device_in_there() {
    let mut app = App::with_two_ways();
    app.is_put_out_by("alice");
    app.lists();
    assert!(app.keeps().contains(&("alice".to_owned(), false)));
    app.doors.get_mut(ALICE).unwrap().lets = Lets::In;
    app.adds(NEW);
    assert_eq!(app.keeps().len(), 2, "{:?}", app.keeps());
    assert!(app.keeps().contains(&("alice".to_owned(), true)));
    assert_eq!(app.homes.shown(), Some(&origin("alice")));
}

/// A home waits by its address and by its link, as two: nobody knows yet that it
/// is one. The window goes to the address by a start. Once it lets the device in
/// there, the two are one, and the window is at that one.
#[test]
fn a_window_follows_its_home_into_the_one_that_it_is() {
    let mut app = App::homeless();
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    let mut other = FakeHome::new(origin("carol"), app.holder.key());
    other.lets = Lets::Wait;
    let (mut linked, link) = other.also_by_link("tcA");
    linked.lets = Lets::Wait;
    let second = linked.home().as_str().to_owned();
    app.doors.insert(CAROL.to_owned(), other);
    app.doors.insert(second.clone(), linked);
    app.adds(CAROL);
    app.submits(&json!({"page": "homes", "act": {"stop": {}}}));
    app.adds(link.as_str());
    app.is_led(Ok(()));
    assert_eq!(app.keeps().len(), 2);
    app.starts_again();
    assert_eq!(app.homes.shown(), Some(&origin("carol")));
    app.carol().lets = Lets::In;
    app.hangs_up("carol", Close::TryAgain);
    app.pass(10_000);
    assert_eq!(app.keeps().len(), 1);
    assert_eq!(app.goes_on(), second);
    assert_eq!(app.kept.as_ref().unwrap().shown, Some(at(&second)));
}
