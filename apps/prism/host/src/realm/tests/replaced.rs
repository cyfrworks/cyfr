// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What somebody meets whose account lists this device no more, as after they
//! replaced everything on it: they are signed out, and find their homes again
//! once they have signed in, also the ones that only a link leads to.

use prima::device::shown_code;

use super::adding::{LINK, LINKED, second_of_two, written};
use super::*;
use crate::signin::Called;
use crate::testkit::Lets;

/// When everything was replaced.
const AT: u64 = 1_798_800_420_000;

impl App {
    /// The account was asked after, and its directory answers with `log`.
    pub(super) fn is_told_of(&mut self, log: &FakeLog) {
        self.is_answered(&Directory::Answered {
            log: log.values(),
            handle: Called::Held("alice".to_owned()),
        });
    }

    pub(super) fn is_answered(&mut self, directory: &Directory) {
        assert!(self.homes.sign_in.is_checking(), "it is asked");
        let (account, now) = (FakeLog::new(1).account(), self.now());
        let acts = self.homes.account_read(&account, directory, now);
        self.done(acts);
    }

    /// The account is asked after now.
    fn asks_after(&mut self) {
        let (mut acts, now) = (Vec::new(), self.now());
        self.homes.check_account(now, &mut acts);
        self.done(acts);
    }

    /// The home behind the link let this device in, and is shown.
    fn is_in_by_a_link() -> Self {
        let mut app = Self::asks_to_add_by_a_link(Lets::In);
        app.homes.kept.account = app.homes.sign_in.account().cloned();
        app.adds(LINK);
        app.is_led(Ok(()));
        assert_eq!(app.goes_on(), LINKED);
        app.did();
        app
    }

    /// Nobody answers there any more, for so long.
    fn falls_silent(&mut self, seconds: u64) {
        self.doors.get_mut(LINKED).unwrap().is_away = true;
        let (at, now) = (Home::parse(LINKED).unwrap(), self.now());
        let socket = self.homes.homes[self.homes.at(&at).unwrap()].socket(Line::Device);
        let acts = self.homes.closed(&at, socket, None, now);
        self.done(acts);
        for _ in 0..seconds {
            self.pass(1_000);
        }
    }

    fn note(&self) -> Json {
        self.row_of(LINKED).get("note").cloned().unwrap_or_default()
    }
}

/// The log of alice's account, which lists this device, and then every key of it
/// was replaced.
fn replaced(app: &App) -> FakeLog {
    let mut log = FakeLog::new(1);
    log.add(app.holder.key());
    log.replace(AT);
    log
}

/// Nothing goes on, and nothing of what she had is lost: she is told what
/// happened and when, and by the same link and the same tunnel key each of her
/// homes has her new key wait for her passkey.
#[test]
fn whoever_replaced_everything_finds_their_homes_again() {
    let mut app = App::is_in_by_a_link();
    let (by, before) = (app.kept_by(LINKED).unwrap(), app.keeps());
    let mut log = replaced(&app);
    app.asks_after();
    app.left.clear();
    app.is_told_of(&log);
    let mut left = app.left.clone();
    left.sort();
    assert_eq!(left, ["alice", "bob", "h-g4hdczs3qsndbmrid2bgpe6mfp"]);
    assert!(app.homes.homes.is_empty() && app.homes.shown().is_none());
    assert_eq!(app.holder.holds(), Holds::Nothing, "its key is of no use");
    let page = json!({
        "page": "sign_in", "step": "start", "accounts": "account.example",
        "taken": {"how": "replaced", "at": AT},
    });
    assert_eq!(app.shown["page"], page);
    assert_eq!(
        (app.kept_by(LINKED), app.keeps()),
        (Some(by.clone()), before)
    );
    // So it is at the next start, and the account is not asked after.
    app.starts_again();
    assert_eq!(app.shown["page"], page);
    assert!(!app.homes.sign_in.is_checking() && app.homes.homes.is_empty());

    app.through.clear();
    app.doors.get_mut(LINKED).unwrap().lets = Lets::Wait;
    app.signs_in(&mut log, "alice");
    let account = app.kept.as_ref().unwrap().account.clone().unwrap();
    assert!(account.signed_in && account.taken.is_none());
    assert_eq!(
        app.through.first().unwrap().1,
        by,
        "by the key it had there"
    );
    let code = shown_code(&app.holder.key().kid());
    let says = "Confirm with your passkey, on this device, to let it in.";
    let waits = json!({"waits": {"says": says, "code": code, "new_key": true}});
    assert_eq!(app.note(), waits);
    // That it has a new key is known at the next start as well, until it is in.
    app.starts_again();
    assert_eq!(app.note(), waits);
    let (at, admits) = (Home::parse(LINKED).unwrap(), app.doors[LINKED].admits());
    let socket = app.homes.homes[app.homes.at(&at).unwrap()].socket(Line::Device);
    let acts = app.homes.text(&at, socket, &admits, app.now());
    app.done(acts);
    assert_eq!(app.note(), Json::Null);
    let key = Some(app.holder.key().kid());
    assert!(app.homes.kept.is_in(&log.account(), &at, key));
}

/// Another person who signs in on that computer sees none of them, and finds
/// nothing of them where they look. They are there for her still.
#[test]
fn somebody_else_sees_none_of_the_homes_that_stay() {
    let mut app = App::is_in_by_a_link();
    let log = replaced(&app);
    app.asks_after();
    app.is_told_of(&log);
    app.through.clear();
    app.signs_in(&mut FakeLog::new(2), "bob");
    assert!(app.homes.homes.is_empty() && app.through.is_empty());
    let page = app.shown["page"].to_string();
    assert!(
        !page.contains("localhost") && !page.contains("CYFR"),
        "{page}"
    );
    assert!(app.kept_by(LINKED).is_some());
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    assert_eq!(app.shown["page"].get("taken"), None, "that was her account");
    assert!(app.kept_by(LINKED).is_some());
}

/// She has everything removed where she is told that, and need not sign in once more
/// for it. Nobody else is offered it there: whoever signed out was asked then.
#[test]
fn an_account_that_lists_the_device_no_more_is_removed_by_its_persons_word() {
    let mut app = App::is_in_by_a_link();
    let log = replaced(&app);
    app.asks_after();
    app.is_told_of(&log);
    let remove = json!({"page": "sign_in", "act": {"remove": {}}});
    app.submits(&remove);
    assert_eq!((app.kept_by(LINKED), app.keeps()), (None, Vec::new()));
    assert_eq!(app.kept.as_ref().unwrap().account, None);
    let page = json!({"page": "sign_in", "step": "start", "accounts": "account.example",
        "left": "removed"});
    assert_eq!(app.shown["page"], page);

    let mut app = App::is_in_by_a_link();
    let now = app.now();
    let acts = app.homes.sign_out(now);
    app.done(acts);
    app.did();
    app.submits(&remove);
    assert_eq!(app.did(), ["say \"malformed\""]);
    assert!(app.kept_by(LINKED).is_some());
}

/// The removal there takes what is kept of everybody, and says so.
#[test]
fn a_removal_by_whoever_was_taken_off_says_that_there_are_others() {
    let mut app = second_of_two();
    let mut log = FakeLog::new(2);
    log.passkey();
    log.takes(log.signs(app.holder.key()));
    log.remove(app.holder.key().kid());
    app.asks_after();
    let directory = Directory::Answered {
        log: log.values(),
        handle: Called::Held("bob".to_owned()),
    };
    let now = app.now();
    let acts = app.homes.account_read(&log.account(), &directory, now);
    app.done(acts);
    assert_eq!(app.shown["page"]["taken"]["how"], "removed");
    assert_eq!(app.shown["page"]["others"], true);
    app.submits(&json!({"page": "sign_in", "act": {"remove": {}}}));
    assert_eq!(app.shown["page"]["left"], "removed");
    let kept = written(&app);
    assert!(!kept.contains("bob") && !kept.contains("carol"), "{kept}");
}

/// A keyring that was locked as the account said so lets go of the key as soon as it
/// is open, at a start too. It is the device's no more from the first moment.
#[test]
fn a_dead_key_that_is_locked_away_goes_as_that_is_opened() {
    for at_a_start in [false, true] {
        let mut app = App::is_in_by_a_link();
        let log = replaced(&app);
        app.holder.lock(true);
        app.asks_after();
        app.is_told_of(&log);
        assert_eq!((app.holder.holds(), app.holder.left()), (Holds::Nothing, 1));
        app.holder.lock(false);
        if at_a_start {
            app.starts_again();
        } else {
            let now = app.now();
            let acts = app.homes.device(DeviceState::Unlocked, now);
            app.done(acts);
        }
        assert_eq!(app.holder.left(), 0);
        assert_eq!(app.shown["page"]["taken"]["how"], "replaced");
    }
}

/// So it is with a key that was offered, and that its person gave the sign-in up for,
/// also one that was sent to their account. Locked away it keeps nothing here from
/// being removed.
#[test]
fn a_key_that_was_offered_and_stays_keeps_no_account_here() {
    for was_sent in [false, true] {
        let mut app = App::is_in_by_a_link();
        let mut log = replaced(&app);
        app.asks_after();
        app.is_told_of(&log);
        if was_sent {
            app.sends_its_key(&mut log);
        } else {
            app.submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        }
        app.holder.lock(true);
        app.submits(&json!({"page": "sign_in", "act": {"cancel": {}}}));
        app.did();
        app.submits(&json!({"page": "sign_in", "act": {"remove": {}}}));
        assert_eq!((app.kept_by(LINKED), app.keeps()), (None, Vec::new()));
        assert_eq!(app.kept.as_ref().unwrap().account, None);
        assert!(!app.did().iter().any(|it| it.contains("key_not_deleted")));
        assert_eq!((app.holder.holds(), app.holder.left()), (Holds::Nothing, 1));
        app.holder.lock(false);
        app.starts_again();
        assert_eq!(app.holder.left(), 0);
    }
}

/// What was begun here is of the sign-in that is over, as its person's key is.
#[test]
fn what_was_begun_goes_with_the_key() {
    let mut app = App::is_in_by_a_link();
    let mut log = replaced(&app);
    app.asks_after();
    app.is_told_of(&log);
    app.signs_in(&mut log, "alice");
    assert_eq!(app.kept.as_ref().unwrap().begun.len(), 1);
    log.replace(AT);
    app.asks_after();
    app.is_told_of(&log);
    assert!(app.kept.as_ref().unwrap().begun.is_empty());
}

/// A home that is silent by its link may be so because it knows the account and
/// not this device any more. So the account is asked, once, and nothing is said of
/// the home before.
#[test]
fn a_home_by_its_link_is_said_to_be_silent_only_once_the_account_was_read() {
    let mut app = App::is_in_by_a_link();
    app.falls_silent(29);
    assert!(!app.homes.sign_in.is_checking(), "it is given a while");
    app.falls_silent(40);
    assert_eq!(app.did().iter().filter(|it| *it == "read").count(), 1);
    assert_eq!(app.note(), Json::Null, "nothing is said of it yet");
    let now = app.now();
    assert!(app.homes.due(now).is_none_or(|due| due > now.steady));
    let mut log = FakeLog::new(1);
    log.add(app.holder.key());
    app.is_told_of(&log);
    assert_eq!(app.note(), json!({"unreached": {}}));
    app.did();
    app.falls_silent(90);
    assert!(!app.did().contains(&"read".to_owned()), "it was asked");

    // One that cannot be read holds nothing up.
    let mut app = App::is_in_by_a_link();
    app.falls_silent(40);
    app.is_answered(&Directory::Unreachable);
    assert_eq!(app.note(), json!({"unreached": {}}));

    // Where it lists the device no more, that is what is said.
    let mut app = App::is_in_by_a_link();
    app.falls_silent(40);
    let log = replaced(&app);
    app.is_told_of(&log);
    assert_eq!(app.shown["page"]["taken"]["how"], "replaced");

    // One at an address is known by that, and is silent by itself.
    let mut app = App::live();
    app.doors.get_mut("https://bob.example").unwrap().is_away = true;
    app.hangs_up("bob", Close::TryAgain);
    app.did();
    for _ in 0..40 {
        app.pass(1_000);
    }
    assert_eq!(
        app.row_of("https://bob.example")["note"],
        json!({"unreached": {}})
    );
    assert!(!app.did().contains(&"read".to_owned()));
}

/// The same of one that lets the device in no more: neither its row nor the list
/// that comes by itself says so before.
#[test]
fn a_home_by_its_link_is_said_to_refuse_only_once_the_account_was_read() {
    for is_listed in [true, false] {
        let mut app = App::is_in_by_a_link();
        app.is_put_out(&Home::parse(LINKED).unwrap());
        assert_eq!(app.did(), ["read"]);
        assert_eq!(app.note(), Json::Null);
        assert!(!app.homes.surface.is_open(), "no list comes");
        let mut log = FakeLog::new(1);
        log.add(app.holder.key());
        if !is_listed {
            log.remove(app.holder.key().kid());
        }
        app.is_told_of(&log);
        if is_listed {
            assert!(app.note().get("refused").is_some(), "{}", app.note());
            assert_eq!(app.shown["page"]["page"], "homes", "its person is told");
        } else {
            let taken = json!({"how": "removed", "at": 1});
            assert_eq!(app.shown["page"]["taken"], taken);
        }
    }
}

/// A computer that has no place there any more hears nothing by the link, which is
/// not to be told from a home that is off: both are said to be possible.
#[test]
fn a_silent_home_that_has_not_let_this_key_in_may_not_know_it() {
    let mut app = App::is_in_by_a_link();
    let mut log = replaced(&app);
    app.asks_after();
    app.is_told_of(&log);
    app.doors.get_mut(LINKED).unwrap().is_away = true;
    app.signs_in(&mut log, "alice");
    for _ in 0..40 {
        app.pass(1_000);
    }
    app.is_told_of(&log);
    assert_eq!(app.note(), json!({"unplaced": {}}));
}

/// What was said of a silent home stands while the log is read again, which goes on for
/// as long as that cannot be: its row says nothing else for that, whatever the next try
/// there comes to.
#[test]
fn a_silence_that_was_said_stands_while_the_account_is_read_again() {
    for (unmet, says) in [(None, "unplaced"), (Some(Unmet::Unrelayed), "unrelayed")] {
        let mut app = App::is_in_by_a_link();
        let mut log = replaced(&app);
        app.asks_after();
        app.is_told_of(&log);
        let door = app.doors.get_mut(LINKED).unwrap();
        (door.is_away, door.unmet) = (true, unmet);
        app.signs_in(&mut log, "alice");
        for _ in 0..40 {
            app.pass(1_000);
        }
        assert_eq!(app.note(), Json::Null);
        app.is_answered(&Directory::Unreachable);
        let (mut again, mut is_checking) = (0, false);
        for second in 0..300 {
            assert_eq!(app.note(), json!({says: {}}), "{second}");
            app.pass(1_000);
            if app.homes.sign_in.is_checking() && !is_checking {
                again += 1;
            }
            is_checking = app.homes.sign_in.is_checking();
            if is_checking && second % 10 == 0 {
                app.is_answered(&Directory::Unreachable);
            }
        }
        assert!(again > 2, "it is read again");
    }
}
