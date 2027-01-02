// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What its person wrote that is not sent, as they quit or sign out, and what of
//! theirs stays on this computer.

use super::adding::{CAROL, account, row, second_of_two, written};
use super::*;
use crate::kept::{Client, Owed};
use crate::realm::leaving::{ANSWERS_MS, READS_MS};
use crate::system::page::Seen;

impl App {
    /// The person writes `words` in a thread of the home that is shown.
    pub(super) fn writes(&mut self, words: &str) {
        self.app(&json!({"t": "draft", "draft": words}));
        self.did();
    }

    pub(super) fn quits(&mut self) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.quits(now);
        self.done(acts);
        self.comes()
    }

    pub(super) fn signs_out(&mut self) -> Vec<String> {
        let now = self.now();
        let acts = self.homes.pressed(Entry::SignOut, now);
        self.done(acts);
        self.comes()
    }

    /// The window of the surface is before them by that press, where there is one.
    pub(super) fn comes(&mut self) -> Vec<String> {
        if self.homes.surface.is_there() {
            let now = self.now();
            let acts = self.homes.is_come(true, now);
            self.done(acts);
        }
        self.did()
    }

    /// The page that asks them, but for how long it waits.
    pub(super) fn leaves_by(&self) -> Json {
        let mut page = self.shown["page"].clone();
        page.as_object_mut().unwrap().remove("deadline");
        page
    }

    /// The host hears of every write that it did not hear of yet.
    pub(super) fn hears_of_writes(&mut self) {
        for came in std::mem::take(&mut self.unheard_writes) {
            let now = self.now();
            let acts = self.homes.was_kept(came, now);
            self.done(acts);
        }
    }

    /// Its person closes the window that the surface is, whatever that shows.
    pub(super) fn closes_the_window(&mut self) -> bool {
        let (instance, now) = (self.homes.surface.instance().unwrap(), self.now());
        if let Some(acts) = self.homes.system_leaves(instance, now) {
            self.done(acts);
            return false;
        }
        self.shown = Json::Null;
        for closes in [Homes::system_dismissed, Homes::system_gone] {
            let acts = closes(&mut self.homes, instance, now);
            self.done(acts);
        }
        true
    }
}

/// The window that `acts` ask for.
fn made(acts: &[Act]) -> Option<u64> {
    acts.iter().find_map(|act| match act {
        Act::CreateSystem { instance } => Some(*instance),
        _ => None,
    })
}

/// The system may say that its person is there once the host has taken their
/// word that they quit, and before the shell has carried out what comes of it.
#[test]
fn nothing_is_signed_once_the_program_ends() {
    type Ends = fn(&mut Homes, Now) -> Vec<Act>;
    // With whether what is not sent holds that back once, and what comes of it.
    let ends: [(Ends, bool, Option<&str>); 5] = [
        (Homes::quits, true, Some("quit")),
        // They close the window of an app that does not go on without it.
        (
            |homes, now| homes.closes(false, Seen::Nowhere, now).1,
            true,
            Some("quit"),
        ),
        (
            |homes, now| homes.gives_way(true, now),
            true,
            Some("give way"),
        ),
        (Homes::session_ends, false, Some("quit")),
        (Homes::signs_no_more, false, None),
    ];
    for (ends, is_held_back, comes) in ends {
        for nth in 0..4 {
            let (is_unsent, is_signed_before) = (nth / 2 == 1, nth % 2 == 1);
            let mut app = App::live();
            if is_unsent {
                app.writes("half a");
            }
            app.card("alice", &confirmation("alice", 1));
            app.takes_up();
            app.verdict("sign");
            app.did();
            if is_unsent && is_held_back {
                let now = app.now();
                let acts = ends(&mut app.homes, now);
                app.done(acts);
                assert_eq!(app.comes(), ["say \"unsent\""]);
                app.pass(READS_MS);
            }
            if is_signed_before {
                app.attends();
            }
            let now = app.now();
            let acts = ends(&mut app.homes, now);
            if !is_signed_before {
                app.attends();
            }
            app.done(acts);
            let did = app.did();
            if comes.is_some() {
                assert_eq!(did.last().map(String::as_str), comes);
            }
            assert_eq!(did.iter().any(|it| it == "end prompt"), !is_signed_before);
            let settles = app.sent["alice"]
                .iter()
                .filter(|it| it["op"] == "system.settle");
            let signed = settles.filter(|it| it["args"]["signed"].is_string());
            assert_eq!(signed.count(), usize::from(is_signed_before));
        }
    }
}

fn says(leaving: &str, homes: &[&str]) -> Json {
    json!({"page": "unsent", "leaving": leaving, "homes": homes})
}

/// What asks them how they sign out, who wrote something for the homes `unsent`.
pub(super) fn how(unsent: &[&str]) -> Json {
    json!({"page": "sign_out", "unsent": unsent})
}

/// Alice's home is kept here, and is the one that she is at.
pub(super) fn kept() -> App {
    let mut app = App::live();
    app.homes.kept.account = app.homes.sign_in.account().cloned();
    let client = Client {
        id: app.doors[origin("alice").as_str()].client(),
        key: app.holder.key().kid(),
    };
    app.homes.kept.put(row(account(), "alice", "alice", client));
    app.homes.owes.begins(&app.homes.kept);
    app.kept = Some(app.homes.kept.clone());
    app.sets_the_folder();
    app
}

/// What they answer there.
pub(super) fn answer(act: &str) -> Json {
    json!({"page": "sign_out", "act": {act: {}}})
}

/// The first page, as it is before whoever `left` the app just now.
pub(super) fn first_page(left: &str) -> Json {
    json!({"page": "sign_in", "step": "start", "accounts": "account.example", "left": left})
}

#[test]
fn whoever_quits_with_something_not_sent_is_told_first_and_leaves_at_the_next_press() {
    // With nothing written, or nothing any more, they quit.
    let mut app = App::live();
    assert_eq!(app.quits(), ["quit"]);
    let mut app = App::live();
    app.writes("half a");
    app.writes("");
    assert!(!app.homes.is_unsent());
    assert_eq!(app.quits(), ["quit"]);

    let mut app = App::live();
    app.writes("half a");
    assert!(app.homes.is_unsent());
    assert!(app.quits().is_empty());
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
    // Presses that are meant as one leave them the time to read it, and so does
    // a key that is held down: it repeats after a while, and then goes on.
    for ms in std::iter::once(READS_MS - 1).chain([33; 90]) {
        app.pass(ms);
        assert!(app.quits().is_empty());
    }
    app.pass(READS_MS);
    assert_eq!(app.quits(), ["quit"]);

    // Or they say so there.
    let mut app = App::live();
    app.writes("half a");
    app.quits();
    app.submits(&json!({"page": "unsent"}));
    assert_eq!(app.did(), ["quit"]);
}

/// The system let no window of the app's come before them, so they know of nothing
/// yet, however long it stands there and however often they press.
#[test]
fn nothing_goes_before_it_was_before_them() {
    let presses: [fn(&mut Homes, Now) -> Vec<Act>; 2] = [Homes::quits, |homes, now| {
        homes.pressed(Entry::SignOut, now)
    }];
    for (press, leaves) in presses.into_iter().zip([App::quits, App::signs_out]) {
        let begun = || {
            let mut app = App::live();
            app.writes("half a");
            app
        };
        let unseen = |app: &mut App| {
            let now = app.now();
            let acts = press(&mut app.homes, now);
            app.done(acts);
            assert!(app.did().is_empty() && app.homes.is_unsent());
        };
        let comes_not = |app: &mut App| {
            let now = app.now();
            let acts = app.homes.came_not(now);
            app.done(acts);
            assert!(app.did().is_empty() && app.homes.is_unsent());
        };
        let mut app = begun();
        for ms in [READS_MS, 2 * READS_MS, 5_000, 2 * ANSWERS_MS] {
            unseen(&mut app);
            app.pass(ms);
            assert!(app.did().is_empty() && app.homes.is_unsent());
            comes_not(&mut app);
        }
        assert_eq!(app.homes.leaves_at(), None);
        assert!(app.shown["page"].get("deadline").is_none());
        // This press has it before them, and the next is a word of theirs.
        assert!(leaves(&mut app).is_empty());
        app.pass(READS_MS - 1);
        assert!(leaves(&mut app).is_empty());
        app.pass(READS_MS);
        assert!(!leaves(&mut app).is_empty());

        // Whoever saw it and went knows of it.
        let mut app = begun();
        assert!(leaves(&mut app).is_empty());
        app.attended(false);
        app.pass(READS_MS);
        assert!(!leaves(&mut app).is_empty());

        // Or they come to it by themselves, and read it from then.
        let mut app = begun();
        unseen(&mut app);
        app.pass(5_000);
        comes_not(&mut app);
        assert!(app.comes().is_empty());
        app.pass(READS_MS - 1);
        unseen(&mut app);
        app.pass(READS_MS);
        assert!(!leaves(&mut app).is_empty());

        // Its window had the keyboard, and they went before its page was there.
        let mut app = begun();
        let now = app.now();
        let instance = made(&press(&mut app.homes, now)).expect("it is asked for");
        assert!(app.homes.is_come(true, now).is_empty());
        app.attended(false);
        let acts = app.homes.system_listen(instance, now);
        app.done(acts);
        app.pass(2 * ANSWERS_MS);
        unseen(&mut app);
    }
    // One that cannot say it keeps nobody.
    let mut app = App::live();
    app.writes("half a");
    let now = app.now();
    assert!(made(&app.homes.quits(now)).is_some());
    app.clock.pass(3_000);
    let now = app.now();
    app.homes.came_not(now);
    let acts = app.homes.quits(now);
    assert!(matches!(acts[..], [.., Act::Quit { failed: false }]));
}

/// The while of a sign-out begins once its page is before them, and the page says so
/// from the first where they are there.
#[test]
fn a_sign_out_counts_from_when_it_was_before_them() {
    for is_there in [true, false] {
        let mut app = App::live();
        app.writes("half a");
        let now = app.now();
        let acts = app.homes.pressed(Entry::SignOut, now);
        let instance = made(&acts).expect("it is asked for");
        if is_there {
            assert!(app.homes.is_come(true, now).is_empty());
        }
        app.clock.pass(2_000);
        let now = app.now();
        let acts = app.homes.system_listen(instance, now);
        let told = acts.iter();
        let told = told.filter(|it| matches!(it, Act::ToSystem { .. })).count();
        app.done(acts);
        if !is_there {
            assert!(app.shown["page"].get("deadline").is_none());
            app.pass(10 * ANSWERS_MS);
            assert!(app.did().is_empty() && app.homes.is_signed_in());
            assert!(app.comes().is_empty());
        }
        let begun = app.now().wall;
        assert_eq!(app.shown["page"]["deadline"], begun + ANSWERS_MS);
        assert_eq!(app.homes.leaves_at(), Some(begun + ANSWERS_MS));
        if is_there {
            assert_eq!(told, 1, "it is told once");
        }
        app.pass(ANSWERS_MS - 1);
        assert!(app.did().is_empty() && app.homes.is_signed_in());
        app.pass(1);
        assert!(!app.homes.is_signed_in());
    }
}

/// A newer app lies in this one's place, and its person starts it: it begins at
/// once, or they are asked where something is not sent.
#[test]
fn a_newer_app_is_held_back_by_what_is_not_sent_and_says_so() {
    let starts = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.gives_way(true, now);
        app.done(acts);
        app.comes()
    };
    let mut app = App::live();
    assert_eq!(starts(&mut app), ["give way"]);

    // Started by nobody's press it gives way as well, but for what is not sent: there
    // is nobody to be asked, however often that is.
    let by_itself = |app: &mut App| {
        let now = app.now();
        let acts = app.homes.gives_way(false, now);
        app.done(acts);
        app.did()
    };
    assert_eq!(by_itself(&mut App::live()), ["give way"]);

    let mut app = App::live();
    app.writes("half a");
    for _ in 0..3 {
        assert!(by_itself(&mut app).is_empty());
        app.pass(10_000);
        assert!(app.homes.is_unsent());
    }
    assert!(starts(&mut app).is_empty());
    assert_eq!(app.leaves_by(), says("newer", &["alice"]));
    app.closes();
    assert!(app.did().is_empty() && app.homes.is_unsent(), "they stay");
    starts(&mut app);
    app.submits(&json!({"page": "unsent"}));
    assert_eq!(app.did(), ["give way"]);

    // What is typed in a form goes with the app too, and is said beside it.
    let mut app = App::live();
    app.app(&host(1, "secret_form"));
    assert_eq!(app.shown["page"]["page"], "form");
    app.responds(Command::SystemCall, json!({"t": "typed", "is": true}));
    assert_eq!(starts(&mut app), ["say \"unsent\""]);
    assert!(app.homes.surface.is_open());
    app.pass(READS_MS);
    assert_eq!(starts(&mut app), ["give way"]);
    let mut app = App::live();
    app.app(&host(1, "secret_form"));
    assert_eq!(starts(&mut app), ["give way"], "nothing is typed in it");
}

/// Two that are called the same are told apart here as they are in the menu.
#[test]
fn what_is_not_sent_is_said_of_the_home_it_is_for() {
    let mut app = App::live();
    let now = app.now();
    let acts = app.homes.rename(&origin("bob"), "alice", now);
    app.done(acts);
    app.writes("half a");
    app.quits();
    assert_eq!(app.leaves_by(), says("quit", &["alice (alice.example)"]));
}

#[test]
fn whoever_stays_has_what_they_wrote_and_is_told_again_the_next_time() {
    let mut app = App::live();
    app.writes("half a");
    for _ in 0..2 {
        assert!(app.quits().is_empty());
        assert_eq!(app.leaves_by(), says("quit", &["alice"]));
        app.closes();
        assert!(app.did().is_empty() && !app.homes.surface.is_open());
        app.shown = Json::Null;
        app.pass(60_000);
    }
    // It is of whichever home, also of one that is not shown.
    app.shows("bob");
    app.did();
    app.quits();
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
    app.closes();
    app.writes("to bob");
    app.quits();
    assert_eq!(app.leaves_by(), says("quit", &["alice", "bob"]));
}

/// By the program's menu, from the list of their homes and from Security: whoever
/// signs out is asked how, whether anything is lost by it or not.
#[test]
fn whoever_signs_out_is_asked_how_each_time() {
    let signed_out = |app: &mut App, did: &[String]| {
        assert!(did.iter().any(|it| it.starts_with("destroy")), "{did:?}");
        assert!(!app.homes.is_signed_in() && !app.homes.is_unsent());
        assert_eq!(app.shown["page"], first_page("signed_out"));
        assert_eq!(app.holder.holds(), Holds::Own, "their key stays");
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
    };
    let begins: [fn(&mut App); 3] = [
        |app| drop(app.signs_out()),
        |app| {
            app.app(&host(1, "homes"));
            app.chooses(Some(Choice::All));
            app.submits(&json!({"page": "homes", "act": {"sign_out": {}}}));
            app.comes();
        },
        |app| {
            opens(app, "security");
            app.responds(Command::SystemCall, json!({"t": "sign_out", "id": 1}));
            app.comes();
        },
    ];
    for (nth, begins) in begins.into_iter().enumerate() {
        for (is_unsent, stays) in [(false, true), (false, false), (true, true), (true, false)] {
            let mut app = kept();
            let unsent: &[&str] = if is_unsent { &["alice"] } else { &[] };
            if is_unsent {
                app.writes("half a");
            }
            begins(&mut app);
            assert_eq!(app.leaves_by(), how(unsent), "{nth}");
            assert!(app.homes.is_signed_in());
            app.did();
            if !stays {
                app.submits(&answer("sign_out"));
                let did = app.did();
                signed_out(&mut app, &did);
                continue;
            }
            // They think better of it, and are where they were.
            app.closes();
            assert!(app.homes.is_signed_in() && app.homes.leaves_at().is_none());
            assert_eq!(app.homes.is_unsent(), is_unsent);
            assert_eq!(app.homes.surface.is_open(), nth == 1, "the list is there");
        }
    }
    // The next press of the menu is their word as well, once it was read.
    let mut app = kept();
    assert!(app.signs_out().is_empty());
    app.pass(READS_MS - 1);
    assert!(app.signs_out().is_empty() && app.homes.is_signed_in());
    app.pass(READS_MS);
    let did = app.signs_out();
    signed_out(&mut app, &did);
    // Whoever is out is asked nothing.
    let page = app.shown.clone();
    assert!(app.signs_out().is_empty());
    assert_eq!((app.shown.clone(), app.homes.leaves_at()), (page, None));

    // That they were told of the one is no word of the other.
    let mut app = App::live();
    app.writes("half a");
    app.quits();
    app.pass(READS_MS);
    assert!(app.signs_out().is_empty());
    assert_eq!(app.leaves_by(), how(&["alice"]));
    app.pass(READS_MS);
    assert!(app.quits().is_empty());
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
}

/// How they left is said where they are then, until they go on from there, and no
/// start of the program says it.
#[test]
fn that_they_left_is_said_until_they_go_on() {
    for (act, left) in [("sign_out", "signed_out"), ("remove", "removed")] {
        let begun = || {
            let mut app = kept();
            app.signs_out();
            app.submits(&answer(act));
            assert_eq!(app.shown["page"], first_page(left));
            app
        };
        let mut app = begun();
        app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        app.submits(&json!({"page": "sign_in", "act": {"cancel": {}}}));
        assert_eq!(app.shown["page"].get("left"), None);
        let mut app = begun();
        app.starts_again();
        assert_eq!(app.shown["page"]["step"], "start");
        assert_eq!(app.shown["page"].get("left"), None);
    }
}

/// Nothing of anybody is kept after it: of whoever was signed in here before neither.
#[test]
fn whoever_has_everything_removed_leaves_nothing_here() {
    let mut app = second_of_two();
    let both = ["https://bob.example", CAROL];
    assert!(both.iter().all(|it| written(&app).contains(it)));
    app.homes.kept.stays = Some(true);
    app.signs_out();
    let mut page = how(&[]);
    page["others"] = true.into();
    assert_eq!(app.leaves_by(), page, "it says that there are others");
    app.submits(&answer("remove"));
    assert_eq!(app.shown["page"], first_page("removed"));
    assert!(!app.homes.is_signed_in() && app.homes.homes.is_empty());
    assert_eq!((app.holder.holds(), app.holder.left()), (Holds::Nothing, 0));
    // How the program itself goes on is this computer's, and stays.
    let mut kept = app.kept.clone().unwrap();
    assert_eq!(kept.stays.take(), Some(true));
    assert_eq!(kept, Kept::default());
    assert_eq!(app.homes.sign_in.account(), None);
    // So whoever is next is as somebody new: what they begin is all there is.
    app.starts_again();
    app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(app.kept.as_ref().unwrap().begun.len(), 1);
}

/// The key goes first. Where it stays nothing else goes, and its person is told and is
/// signed in still: by nothing but their word are they out.
#[test]
fn nothing_is_removed_while_the_key_stays() {
    // The log of alice's account, which lists this device.
    let lists = |app: &App| {
        let mut log = FakeLog::new(1);
        log.add(app.holder.key());
        log
    };
    let is_gone: fn(&FakeHolder) = FakeHolder::goes_away;
    let is_locked: fn(&FakeHolder) = |holder| holder.lock(true);
    for (stays, asked) in [(is_gone, 0), (is_locked, 1)] {
        let mut app = kept();
        app.writes("half a");
        app.signs_out();
        let before = [("alice".to_owned(), true)];
        stays(&app.holder);
        app.submits(&answer("remove"));
        // It may be that their account lists this computer no more.
        assert_eq!(app.did(), ["read", "say \"key_not_deleted\""]);
        app.is_told_of(&lists(&app));
        assert_eq!(app.shown["page"], how(&["alice"]), "and no time runs");
        assert_eq!(app.holder.asked(), asked, "to have the keyring opened");
        app.pass(10 * ANSWERS_MS);
        assert!(app.homes.is_signed_in() && app.homes.is_unsent());
        assert_eq!(app.keeps(), before);
        assert_eq!(app.holder.holds(), Holds::Own);
        if asked == 0 {
            // They took this computer off their account, as they were told: that signs
            // them out, and its page offers the same.
            app.submits(&answer("remove"));
            let mut log = lists(&app);
            log.remove(app.holder.key().kid());
            app.is_told_of(&log);
            assert_eq!(app.shown["page"]["taken"]["how"], "removed");
            app.submits(&json!({"page": "sign_in", "act": {"remove": {}}}));
            assert_eq!(app.shown["page"], first_page("removed"));
            assert_eq!(app.kept.as_ref().unwrap().account, None);
            continue;
        }
        // Whoever was asked to open it did: the same press again.
        app.submits(&answer("remove"));
        assert_eq!(app.holder.holds(), Holds::Nothing);
        assert_eq!(app.shown["page"], first_page("removed"));
        assert_eq!(app.holder.asked(), asked);
    }
}

/// The program may end after any write of a removal, and after what was done to the key
/// between two of them. Whatever the next start finds, it ends the removal before
/// anything of anybody's is there again, and so does the one after it.
#[test]
fn a_removal_that_is_cut_off_is_ended_by_the_next_start() {
    let begun = || {
        let mut app = second_of_two();
        app.signs_out();
        app
    };
    // What is on the disk, and whether the key is there, at each moment of it.
    let mut app = begun();
    app.cuts = vec![(app.kept.clone().unwrap(), app.holder.holds())];
    app.submits(&answer("remove"));
    assert_eq!(app.shown["page"], first_page("removed"));
    let cuts = std::mem::take(&mut app.cuts);
    let is_begun = |(kept, _): &(Kept, Holds)| kept.owed == Some(Owed::Removal);
    let is_done = |(kept, holds): &(Kept, Holds)| {
        let mut kept = kept.clone();
        kept.release = None;
        kept == Kept::default() && *holds == Holds::Nothing
    };
    assert!(cuts.iter().any(is_begun) && is_done(cuts.last().unwrap()));
    for (nth, cut) in cuts.iter().enumerate() {
        let is_untouched = cut.1 == Holds::Own;
        assert!(
            is_untouched || is_begun(cut) || is_done(cut),
            "{nth}: the key goes first"
        );
        if !is_begun(cut) && !is_done(cut) {
            continue;
        }
        // While it is begun the key may be there still, or locked away as it starts.
        let all = [(false, false), (true, false), (true, true)];
        let all = &all[..if is_begun(cut) { 3 } else { 1 }];
        for (is_there, is_locked) in all.iter().copied() {
            let mut app = begun();
            app.kept = Some(cut.0.clone());
            if !is_there {
                app.holder.destroy_device().unwrap();
            }
            app.holder.lock(is_locked);
            for _ in 0..2 {
                app.gone.clear();
                app.starts_again();
                let did = app.did();
                assert!(
                    !app.homes.is_signed_in() && app.homes.shown().is_none(),
                    "{nth}"
                );
                assert!(app.homes.homes.is_empty() && app.gone.is_empty(), "{nth}");
                assert!(
                    !did.iter().any(|it| it.contains("create") || it == "read"),
                    "{did:?}"
                );
                assert_eq!(app.shown["page"]["step"], "start");
                assert!(
                    is_done(&(app.kept.clone().unwrap(), app.holder.holds())),
                    "{nth}"
                );
            }
            app.holder.lock(false);
            app.starts_again();
            assert_eq!(app.holder.left(), 0, "{nth}: none is left behind");
        }
    }
}

/// That it is begun is on the disk before the key is touched, and that it is done is
/// said once nothing is there any more.
#[test]
fn a_removal_is_what_is_on_the_disk() {
    // It cannot be written that it is begun: nothing is done.
    let mut app = kept();
    app.signs_out();
    let before = app.kept.clone();
    app.folder.fails(Some(Fails::FULL));
    app.submits(&answer("remove"));
    assert_eq!(app.did(), ["say \"removal_not_written\""]);
    assert_eq!(app.shown["page"], how(&[]));
    app.pass(10 * ANSWERS_MS);
    assert!(app.homes.is_signed_in());
    assert_eq!((app.holder.holds(), &app.kept), (Holds::Own, &before));
    app.folder.fails(None);
    app.submits(&answer("remove"));
    assert_eq!(app.shown["page"], first_page("removed"));

    // It can, and not that nothing is left: that is said, tried again, and said then.
    let mut app = kept();
    app.signs_out();
    let after = Fails::STEPS;
    app.folder.fails(Some(Fails {
        after,
        ..Fails::FULL
    }));
    app.submits(&answer("remove"));
    assert_eq!(app.holder.holds(), Holds::Nothing);
    assert_eq!(app.kept.as_ref().unwrap().owed, Some(Owed::Removal));
    assert_eq!(app.shown["page"].get("left"), None);
    let said = |app: &mut App| {
        app.did()
            .into_iter()
            .filter(|it| it.starts_with("say"))
            .count()
    };
    assert_eq!(said(&mut app), 1, "{}", app.said);
    assert!(app.homes.left.is_none(), "nor is it on any page to come");
    app.pass(30_000);
    assert_eq!((said(&mut app), app.shown["page"].get("left")), (0, None));
    app.folder.fails(None);
    app.pass(30_000);
    assert_eq!(app.kept.as_ref().unwrap().account, None);
    assert_eq!(app.shown["page"], first_page("removed"));
}

/// Whoever signs out means it, also where the program ends before they said how: the
/// next start has them signed out, and nothing is removed. Whoever said that they stay
/// does.
#[test]
fn whoever_pressed_to_sign_out_is_out_at_the_next_start() {
    type Ends = fn(&mut App);
    let ends: [(Ends, bool); 7] = [
        (|_| (), true),
        (|app| drop(app.quits()), true),
        (
            |app| {
                let now = app.now();
                let acts = app.homes.session_ends(now);
                app.done(acts);
            },
            true,
        ),
        // They are asked as they quit too, and do.
        (
            |app| {
                app.writes("half a");
                app.quits();
                app.submits(&json!({"page": "unsent"}));
            },
            true,
        ),
        (App::closes, false),
        (|app| assert!(app.closes_the_window()), false),
        // They thought better of both.
        (
            |app| {
                app.writes("half a");
                app.quits();
                app.closes();
            },
            false,
        ),
    ];
    for (nth, (ends, is_out)) in ends.into_iter().enumerate() {
        let mut app = kept();
        app.signs_out();
        app.pass(READS_MS);
        ends(&mut app);
        app.starts_again();
        assert_eq!(app.homes.is_signed_in(), !is_out, "{nth}");
        assert_eq!(app.holder.holds(), Holds::Own);
        assert_eq!(app.keeps(), [("alice".to_owned(), true)]);
        if is_out {
            assert_eq!(app.shown["page"], first_page("signed_out"), "{nth}");
            assert!(!app.did().iter().any(|it| it.contains("create")), "{nth}");
        }
        // It is said and done once.
        app.starts_again();
        assert_eq!(app.homes.is_signed_in(), !is_out, "{nth}");
        assert_eq!(app.shown["page"].get("left"), None, "{nth}");
    }
}

/// What they said holds for what they were shown. Once they wrote more, a question that
/// was closed is asked again, by whichever way they leave.
#[test]
fn whoever_wrote_more_since_is_asked_again() {
    type Leaves = fn(&mut App) -> Vec<String>;
    type Asks = fn(&[&str]) -> Json;
    let leaves: [(Leaves, Asks); 2] = [
        (App::signs_out, how),
        (App::quits, |homes| says("quit", homes)),
    ];
    for (nth, (leaves, asks)) in leaves.into_iter().enumerate() {
        let mut app = kept();
        if nth == 1 {
            // Nobody is asked as they quit where nothing is unsent.
            app.writes("half a");
        }
        assert!(leaves(&mut app).is_empty());
        app.pass(2_000);
        assert!(app.closes_the_window());
        app.pass(1_100);
        app.writes("just a moment please");
        app.pass(1_100);
        assert!(leaves(&mut app).is_empty());
        assert!(app.homes.is_signed_in() && app.homes.is_unsent());
        assert_eq!(app.leaves_by(), asks(&["alice"]));
        // Nothing that was deleted is more, nor what was there already.
        app.pass(READS_MS);
        app.writes("just a moment please");
        assert!(!leaves(&mut app).is_empty());
    }
}

/// One that stands names it, takes no answer from before, and its minute begins again.
#[test]
fn a_question_that_stands_says_what_is_written_since() {
    let mut app = kept();
    app.signs_out();
    assert_eq!(app.leaves_by(), how(&[]));
    app.pass(ANSWERS_MS - 1_000);
    let token = app.shown["showing"]["token"].clone();
    app.writes("the last few words");
    assert_eq!(app.leaves_by(), how(&["alice"]));
    assert_ne!(app.shown["showing"]["token"], token);
    let deadline = app.now().wall + ANSWERS_MS;
    assert_eq!(app.shown["page"]["deadline"], deadline);
    // The answer that was on its way is none, and neither is the next press at once.
    for act in ["sign_out", "remove"] {
        let now = app.shown["showing"]["token"].clone();
        app.shown["showing"]["token"] = token.clone();
        app.submits(&answer(act));
        app.shown["showing"]["token"] = now;
    }
    app.did();
    let mut app = kept();
    app.signs_out();
    app.pass(ANSWERS_MS - 1_000);
    app.writes("the last few words");
    assert!(app.signs_out().is_empty() && app.homes.is_signed_in());
    app.pass(ANSWERS_MS - 1);
    assert!(app.homes.is_signed_in() && app.homes.is_unsent());
    app.pass(1);
    assert!(!app.homes.is_signed_in());

    // The same where they said that everything goes, as that is written down.
    let mut app = kept();
    app.signs_out();
    app.holds_writes = true;
    app.submits(&answer("remove"));
    app.writes("the last few words");
    app.holds_writes = false;
    app.hears_of_writes();
    assert!(app.homes.is_signed_in() && app.homes.is_unsent());
    assert_eq!(app.holder.holds(), Holds::Own);
    assert_eq!(app.leaves_by(), how(&["alice"]));
    assert_eq!(app.kept.as_ref().unwrap().owed, Some(Owed::SignOut));

    // Whoever quits has the same, for the home that was named already too.
    let mut app = kept();
    app.writes("half a");
    app.quits();
    app.pass(READS_MS);
    let token = app.shown["showing"]["token"].clone();
    app.writes("half a loaf");
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
    assert_ne!(app.shown["showing"]["token"], token);
    assert!(app.quits().is_empty());
    app.pass(READS_MS);
    assert_eq!(app.quits(), ["quit"]);
}

/// Where the key does not open nobody was asked as they signed out: the page offers the
/// removal too, and says that it takes what is kept of others.
#[test]
fn everything_can_be_removed_where_the_key_does_not_open() {
    let mut app = second_of_two();
    app.holder.shuts(true);
    app.starts_again();
    for _ in 0..6 {
        app.pass(1_000);
    }
    let page = json!({"page": "sign_in", "step": "failed", "why": "key_unopened", "others": true});
    assert_eq!(app.shown["page"], page);
    app.submits(&json!({"page": "sign_in", "act": {"remove": {}}}));
    assert_eq!(app.shown["page"], first_page("removed"));
    let kept = written(&app);
    assert!(!kept.contains("bob") && !kept.contains("carol"), "{kept}");
}

/// What stands there is there again after it. A form's document has what is
/// typed in it, so that stands, and says it itself.
#[test]
fn it_is_said_before_whatever_stands_there() {
    let mut app = App::live();
    app.writes("half a");
    app.card("alice", &line(1));
    assert_eq!(app.shown["card"]["title"], "Send a request");
    assert!(app.quits().is_empty());
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
    app.closes();
    assert_eq!(app.shown["card"]["title"], "Send a request");

    let mut app = App::live();
    app.writes("half a");
    opens(&mut app, "secret_form");
    app.did();
    let form = app.shown.clone();
    assert_eq!(app.quits(), ["say \"unsent\""]);
    assert_eq!(app.shown, form, "with all that is typed in it");
    for ms in std::iter::once(READS_MS - 1).chain([33; 90]) {
        app.pass(ms);
        assert!(app.quits().is_empty());
    }
    // Whoever goes on with the form is told once more, later.
    app.pass(10_001);
    assert_eq!(app.quits(), ["say \"unsent\""]);
    app.pass(READS_MS);
    assert_eq!(app.quits(), ["quit"]);
}

/// A card that is being signed gives way to nothing: it is said beside it, and
/// the system goes on asking.
#[test]
fn it_is_said_beside_a_card_that_is_being_signed() {
    let mut app = App::live();
    app.writes("half a");
    app.card("alice", &confirmation("alice", 1));
    app.takes_up();
    app.verdict("sign");
    app.did();
    assert_eq!(app.quits(), ["say \"unsent\""]);
    assert_eq!(app.shown["card"]["title"], "Store this credential");
    app.pass(READS_MS);
    assert_eq!(app.quits(), ["end prompt", "say \"not_answered\"", "quit"]);
}

/// Whoever closes the page's own window was told, whatever that showed them,
/// and has not said that they stay. So whoever leaves by nothing but the
/// windows' own close gets out.
#[test]
fn whoever_closes_the_window_that_says_it_leaves_at_the_next_press() {
    // Its page is there, and may hang.
    for leaves in [App::quits, App::signs_out] {
        let mut app = App::live();
        app.writes("half a");
        assert!(leaves(&mut app).is_empty());
        app.pass(5_000);
        assert!(app.closes_the_window());
        assert!(app.did().is_empty() && !app.homes.surface.is_open());
        // That is no press of its own yet.
        assert!(leaves(&mut app).is_empty());
        app.pass(READS_MS);
        assert!(!leaves(&mut app).is_empty());
    }
    // Later it is said again, and by then nothing had gone by itself.
    for (leaves, says) in [
        (
            App::quits as fn(&mut App) -> Vec<String>,
            says("quit", &["alice"]),
        ),
        (App::signs_out, how(&["alice"])),
    ] {
        let mut app = App::live();
        app.writes("half a");
        leaves(&mut app);
        app.pass(5_000);
        assert!(app.closes_the_window());
        app.pass(ANSWERS_MS);
        assert!(app.did().is_empty() && app.homes.is_signed_in());
        assert!(leaves(&mut app).is_empty());
        assert_eq!(app.leaves_by(), says);
    }
    // A key that is held down closes one window, and not the next with it.
    let mut app = App::live();
    app.writes("half a");
    app.quits();
    for ms in std::iter::once(READS_MS - 1).chain([33; 90]) {
        app.pass(ms);
        assert!(!app.closes_the_window());
    }
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
    app.pass(READS_MS);
    assert!(app.closes_the_window());

    // A window that stays blank.
    let mut app = App::live();
    app.writes("half a");
    let quits = |app: &mut App| {
        let now = app.now();
        app.homes.quits(now)
    };
    let instance = made(&quits(&mut app)).expect("it is asked for");
    app.clock.pass(4_000);
    let now = app.now();
    assert!(app.homes.system_leaves(instance, now).is_none());
    app.homes.system_dismissed(instance, now);
    app.homes.system_gone(instance, now);
    app.clock.pass(READS_MS);
    assert!(matches!(quits(&mut app)[..], [Act::Quit { failed: false }]));
}

/// Whoever signs out and walks away is signed out, and nobody finds the page
/// there later. Whoever quits is waited for.
#[test]
fn a_sign_out_that_nobody_answers_goes_by_itself() {
    let is_out = |app: &App| !app.homes.is_signed_in() && app.shown["page"]["page"] == "sign_in";
    let mut app = App::live();
    app.writes("half a");
    let begun = app.now().wall;
    app.signs_out();
    assert_eq!(app.shown["page"]["deadline"], begun + ANSWERS_MS);
    app.pass(ANSWERS_MS - 1);
    assert!(app.did().is_empty() && app.homes.is_signed_in());
    let now = app.now();
    assert!(app.homes.due(now).is_some_and(|at| at <= now.steady + 1));
    app.pass(1);
    assert!(is_out(&app), "{}", app.shown);
    // It is over by then: whoever signs in next is not signed out by it.
    assert_eq!(app.homes.leaves_at(), None);
    // Nothing was removed: that takes a word of theirs.
    assert_eq!(app.shown["page"]["left"], "signed_out");
    assert_eq!(app.holder.holds(), Holds::Own);

    // Also where the computer is locked meanwhile, and not where its page never came:
    // nobody was told of anything.
    let mut app = App::live();
    app.writes("half a");
    app.signs_out();
    app.watch.enter(DeviceState::Locked);
    let now = app.now();
    let acts = app.homes.device(DeviceState::Locked, now);
    app.done(acts);
    app.pass(ANSWERS_MS);
    assert!(!app.homes.is_signed_in());
    let mut app = App::live();
    app.writes("half a");
    let now = app.now();
    app.homes.pressed(Entry::SignOut, now);
    app.clock.pass(ANSWERS_MS);
    let now = app.now();
    app.homes.tick(now);
    assert!(app.homes.is_signed_in() && app.homes.is_unsent());

    // Whoever says that they stay does, and whoever quits is waited for.
    let mut app = App::live();
    app.writes("half a");
    app.signs_out();
    app.closes();
    app.pass(ANSWERS_MS);
    assert!(app.homes.is_signed_in() && app.homes.is_unsent());
    assert!(app.quits().is_empty());
    assert!(app.shown["page"].get("deadline").is_none());
    app.pass(10 * ANSWERS_MS);
    assert!(app.did().is_empty());
    assert_eq!(app.leaves_by(), says("quit", &["alice"]));
}

/// Beside a form there is no page to stay by: whoever sends the form or closes
/// it is there, and stays. One that is left open goes.
#[test]
fn a_sign_out_beside_a_form_goes_by_itself_unless_its_person_goes_on() {
    let begun = || {
        let mut app = App::live();
        app.writes("half a");
        opens(&mut app, "secret_form");
        app.did();
        assert_eq!(app.signs_out(), ["say \"unsent\""]);
        app
    };
    let mut app = begun();
    // What the form reads by itself is no word of theirs.
    app.calls(1, "vault.list", &json!({}));
    app.pass(ANSWERS_MS);
    assert!(!app.homes.is_signed_in());
    let goes_on: [fn(&mut App); 2] = [
        |app| app.calls(1, "vault.put", &json!({"name": "a"})),
        App::closes,
    ];
    for goes_on in goes_on {
        let mut app = begun();
        goes_on(&mut app);
        app.pass(ANSWERS_MS);
        assert!(app.homes.is_signed_in());
    }
}

/// Security holds what is typed in it, so a press of the menu is said beside it. Its
/// own button asks in its place, and nothing that was said before counts for that.
#[test]
fn a_sign_out_from_security_is_asked_about_in_its_place() {
    for waits in [0, READS_MS] {
        let mut app = App::live();
        opens(&mut app, "security");
        app.did();
        assert_eq!(app.signs_out(), ["say \"unsent\""]);
        assert!(app.homes.leaves_at().is_some());
        app.pass(waits);
        app.responds(Command::SystemCall, json!({"t": "sign_out", "id": 1}));
        assert!(app.homes.is_signed_in());
        assert_eq!(app.leaves_by(), how(&[]));
        app.closes();
        assert_eq!(app.homes.leaves_at(), None);
        app.pass(ANSWERS_MS);
        assert!(app.homes.is_signed_in());
    }
}

/// Nobody is kept by a window that does not come.
#[test]
fn a_program_that_cannot_say_it_is_left() {
    let quits = |app: &mut App| {
        let now = app.now();
        app.homes.quits(now)
    };
    let is_quit = |acts: &[Act]| matches!(acts, [Act::Quit { failed: false }]);
    let mut app = App::live();
    app.writes("half a");
    // Its window is asked for, and nothing is heard of it.
    assert!(made(&quits(&mut app)).is_some());
    app.clock.pass(2_999 - GUARD_MS);
    assert!(quits(&mut app).is_empty());
    app.clock.pass(GUARD_MS);
    assert!(quits(&mut app).is_empty());
    app.clock.pass(GUARD_MS);
    assert!(
        quits(&mut app)
            .iter()
            .any(|it| matches!(it, Act::Quit { failed: false }))
    );

    // Or it cannot be made, however often that is tried.
    let mut app = App::live();
    app.writes("half a");
    let mut asked = quits(&mut app);
    while !app.homes.surface.is_unmade() {
        if let Some(instance) = made(&asked) {
            let now = app.now();
            app.homes.system_failed(instance, now);
        }
        app.clock.pass(1_000);
        let now = app.now();
        asked = app.homes.tick(now);
    }
    assert!(is_quit(&quits(&mut app)));
}

/// Whoever was asked before they quit is signed out meanwhile, since their
/// account lists this device no more: what they wrote is gone, and nobody is asked
/// about it. The same where that page waits behind another.
#[test]
fn nobody_is_asked_about_what_went_with_their_account() {
    for is_behind in [false, true] {
        let mut app = App::live();
        app.homes.kept.account = app.homes.sign_in.account().cloned();
        app.writes("unfinished");
        app.quits();
        assert_eq!(app.leaves_by(), says("quit", &["alice"]));
        if is_behind {
            let acts = app.homes.says_first(Notice::NotKept, app.now());
            app.done(acts);
        }
        let log = FakeLog::new(1);
        let read = Directory::Answered {
            log: log.values(),
            handle: Called::Held("alice".to_owned()),
        };
        let (now, mut acts) = (app.now(), Vec::new());
        app.homes.check_account(now, &mut acts);
        acts.extend(app.homes.account_read(&log.account(), &read, now));
        app.done(acts);
        assert!(!app.homes.is_signed_in());
        if app.shown["page"]["page"] == "notice" {
            app.closes();
        }
        assert_eq!(app.shown["page"]["page"], "sign_in", "{is_behind}");
    }
}
