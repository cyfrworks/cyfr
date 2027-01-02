// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Somebody new has an account made in the app: by one touch, and by one more they are in
//! at the home that they gave. What fails on the way is the machine's to hold
//! (`making/tests.rs`).

use prima::identity::registry::Undone;
use prima::identity::{Entry, Identifier};

use super::adding::{CAROL, LINK};
use super::*;
use crate::making::Answered;
use crate::testkit::{Fails, FakeAccounts, FakePasskey, Lets};

/// Somebody at a computer that knows nobody, whose system has a window for passkeys.
struct Newcomer {
    app: App,
    accounts: FakeAccounts,
    passkey: FakePasskey,
}

fn act(what: &str, with: &Json) -> Json {
    json!({"page": "making", "act": {what: with}})
}

fn named(name: &str) -> Json {
    act("make", &json!({"name": name, "terms": "v1"}))
}

impl Newcomer {
    fn arrives() -> Self {
        let mut app = App::signed_out_on(true);
        let mut carol = FakeHome::new(origin("carol"), crate::keys::PublicKey([0; 32]));
        carol.lets = Lets::Wait;
        app.doors.insert(CAROL.to_owned(), carol);
        app.did();
        Self {
            app,
            accounts: FakeAccounts::default(),
            passkey: FakePasskey::new(1),
        }
    }

    /// The same, as they say on the first page that they are new.
    fn begins() -> Self {
        let mut new = Self::arrives();
        let says = json!({"page": "sign_in", "act": {"new": {}}});
        new.app.submits(&says);
        new.answers();
        assert_eq!(new.step(), "name");
        new
    }

    fn page(&self) -> &Json {
        &self.app.shown["page"]
    }

    fn step(&self) -> &str {
        self.page()["step"].as_str().unwrap_or_default()
    }

    /// The account service answers all that it is asked, and the log is read.
    fn answers(&mut self) {
        while let Some((number, question)) = self.app.questions.pop_front() {
            let now = self.app.now();
            let came = self.accounts.answers(question, now.wall);
            let acts = self.app.homes.answered_by_accounts(number, came, now);
            self.app.done(acts);
            self.reads();
        }
    }

    fn reads(&mut self) {
        let asked = self.app.did.iter().any(|it| it == "read");
        self.app.did.retain(|it| it != "read");
        if asked {
            let genesis = Entry::read(&self.accounts.log[0]).unwrap();
            let account = Identifier::of(&genesis);
            let directory = self.accounts.reads(&account);
            let now = self.app.now();
            let acts = self.app.homes.account_read(&account, &directory, now);
            self.app.done(acts);
        }
    }

    /// They touch, as the system asks for that over its page.
    fn makes_passkey(&mut self) {
        let make = self.app.to_make.take().unwrap();
        assert_eq!(self.app.making_over["what"], "new");
        let now = self.app.now();
        let came = Ok(self.passkey.made(&make));
        let acts = self.app.homes.made(&make.challenge, came, now);
        self.app.done(acts);
    }

    /// The same where their passkey signs.
    fn touches(&mut self) {
        let ask = self.app.asked.take().unwrap();
        let genesis = Entry::read(&self.accounts.log[0]).unwrap();
        let account = Identifier::of(&genesis);
        let given = Ok(self.passkey.gives(account.bytes(), &ask.challenge));
        let now = self.app.now();
        let acts = self.app.homes.given(&ask.challenge, given, now);
        self.app.done(acts);
        self.reads();
    }

    /// Until the code is before them.
    fn has_code(&mut self) -> String {
        self.app.submits(&named("ada"));
        self.answers();
        self.makes_passkey();
        assert_eq!(self.step(), "code");
        self.page()["code"].as_str().unwrap().to_owned()
    }

    fn restarts(&mut self) {
        self.app.questions.clear();
        self.app.starts_again();
        self.app.homes.sign_in = std::mem::replace(
            &mut self.app.homes.sign_in,
            SignIn::new(self.app.holder.clone(), directory()),
        )
        .with_passkeys(true);
    }
}

/// From a home that they gave first: one touch makes the account, one more lets this
/// computer in there, and nobody gives anything twice.
#[test]
fn somebody_new_is_in_at_the_home_they_gave_by_two_touches() {
    let mut new = Newcomer::arrives();
    new.app
        .submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    assert_eq!(new.page()["first"], true);
    new.app.adds(CAROL);
    // The system has no passkey for that, and they say that they are new.
    let ask = new.app.asked.take().unwrap();
    let now = new.app.now();
    let nothing = Err(Ungiven::Nothing);
    let acts = new.app.homes.given(&ask.challenge, nothing, now);
    new.app.done(acts);
    assert_eq!(new.page()["elsewhere"], true);
    assert!(new.app.pages.is_empty(), "no browser is opened for it");
    new.app
        .submits(&json!({"page": "homes", "act": {"new": {}}}));
    assert_eq!(
        (new.page()["page"].clone(), new.step()),
        (json!("making"), "name")
    );
    assert!(
        new.app.homes.homes.is_empty(),
        "nobody is gone to meanwhile"
    );
    new.answers();
    assert_eq!(new.page()["terms"]["version"], "v1");

    // Whether a name is free they hear as they type.
    let bob = crate::testkit::FakeLog::new(2).account();
    new.accounts.names.insert("bob".to_owned(), bob);
    for (nth, (typed, name, is)) in [
        ("@Bob", "bob", "taken"),
        ("ada", "ada", "free"),
        ("ada lovelace", "ada lovelace", "none"),
    ]
    .into_iter()
    .enumerate()
    {
        let id = nth + 1;
        let call = json!({"t": "call", "id": id, "op": "name", "args": {"name": typed}});
        new.app.says_by(Command::SystemCall, call);
        new.answers();
        let heard = new.app.heard.pop().unwrap();
        assert_eq!(
            (&heard["id"], &heard["ok"]),
            (&json!(id), &json!({"name": name, "is": is}))
        );
    }
    // One that is taken is said on the page, which stands.
    new.app.did();
    new.app.submits(&named("bob"));
    new.answers();
    assert_eq!(new.app.did(), ["say \"name_taken\""]);
    assert!(new.app.to_make.is_none());

    let code = new.has_code();
    assert!(code.starts_with("CYFR-") && code.len() == 130);
    assert_eq!(
        new.app.kept.as_ref().unwrap().making,
        None,
        "nothing is written down"
    );
    assert!(
        new.accounts.log.is_empty() && new.app.questions.is_empty(),
        "nor sent"
    );
    new.app.submits(&act("copy", &json!({})));
    let (page, text) = new.app.secret.take().unwrap();
    assert_eq!(text.as_str(), code);
    let acts = new.app.homes.code_copied(page, Ok(()), new.app.now());
    new.app.done(acts);
    assert_eq!(new.page()["copied"], true);

    new.app.did();
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    assert_eq!(new.step(), "working");
    let written = new.app.kept.as_ref().unwrap().write();
    assert!(written.contains("\"making\"") && !written.contains(&code));
    assert!(!new.app.homes.is_signed_in());
    new.answers();
    assert!(new.app.homes.is_signed_in());
    let account = new.accounts.names["ada"];
    assert_eq!(new.app.homes.account_id(), Some(account));
    assert_eq!(new.app.kept.as_ref().unwrap().making, None);

    // They are at the home that they gave, which asks for their passkey.
    assert_eq!(new.page()["account"]["name"], "ada");
    assert_eq!(new.page()["named"], true);
    assert!(new.page()["confirms"].is_object(), "{}", new.page());
    new.app.carol().heard.clear();
    new.touches();
    assert_eq!(new.app.carol().heard[0], "let_in_answer");
    assert_eq!(new.app.homes.shown(), Some(&origin("carol")));
}

/// Whoever stopped after they saved the code comes back to finish it, by the passkey that
/// they made: twice, and once where the terms were accepted by then. They are in by that.
#[test]
fn whoever_stopped_halfway_finishes_by_their_passkey() {
    for is_accepted in [false, true] {
        let mut new = Newcomer::begins();
        new.has_code();
        new.app.submits(&act("saved", &json!({})));
        new.app.submits(&act("yes", &json!({})));
        if is_accepted {
            // The two entries, the log, and the terms.
            for _ in 0..3 {
                let (number, question) = new.app.questions.pop_front().unwrap();
                let now = new.app.now();
                let came = new.accounts.answers(question, now.wall);
                let acts = new.app.homes.answered_by_accounts(number, came, now);
                new.app.done(acts);
                new.reads();
            }
        }
        new.restarts();
        let finish = json!({"page": "making", "step": "finish", "accounts": "account.example",
                            "name": "ada", "touches": if is_accepted { 1 } else { 2 }});
        assert_eq!(*new.page(), finish);
        // What can be done without them is.
        new.answers();
        assert_eq!(new.accounts.log.len(), 2);
        assert!(new.app.asked.is_none() && !new.app.homes.is_signed_in());

        new.app.submits(&act("go_on", &json!({})));
        let mut touches = 0;
        while new.app.asked.is_some() {
            let what = ["terms", "name"][usize::from(is_accepted || touches == 1)];
            assert_eq!(new.app.asked_over["what"], what);
            new.touches();
            new.answers();
            touches += 1;
        }
        assert_eq!(touches, if is_accepted { 1 } else { 2 });
        assert!(new.app.homes.is_signed_in());
        assert_eq!(new.page()["account"]["name"], "ada");
    }
}

/// A passkey of another account says who somebody else is: nothing goes out by it, and the
/// page says that it is another.
#[test]
fn nothing_is_finished_by_another_passkey() {
    let mut new = Newcomer::begins();
    new.has_code();
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    new.restarts();
    new.answers();
    let own = std::mem::replace(&mut new.passkey, FakePasskey::new(2));
    new.app.submits(&act("go_on", &json!({})));
    new.touches();
    assert_eq!(
        (new.step(), &new.page()["why"]),
        ("finish", &json!("unknown_passkey"))
    );
    assert!(new.app.questions.is_empty() && !new.app.homes.is_signed_in());
    new.passkey = own;
    new.app.submits(&act("go_on", &json!({})));
    for _ in 0..2 {
        new.touches();
        new.answers();
    }
    assert!(new.app.homes.is_signed_in());
}

/// Whoever is to wait is not asked for a touch that would be refused again. They are once
/// the time is over.
#[test]
fn whoever_finishes_it_too_often_waits_before_they_touch_again() {
    let mut new = Newcomer::begins();
    new.has_code();
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    new.restarts();
    new.answers();
    new.app.submits(&act("go_on", &json!({})));
    new.touches();
    let (number, _) = new.app.questions.pop_front().unwrap();
    let came = Answered::Did(Err(Undone::TooOften(Some(60))));
    let now = new.app.now();
    let acts = new.app.homes.answered_by_accounts(number, came, now);
    new.app.done(acts);
    let too_often = (json!("finish"), json!("too_often"));
    let says = |new: &Newcomer| (json!(new.step()), new.page()["why"].clone());
    assert_eq!(says(&new), too_often);
    new.app.did();
    new.app.submits(&act("go_on", &json!({})));
    assert_eq!(new.app.did(), ["say \"too_often\""]);
    assert!(new.app.asked.is_none());
    assert_eq!(says(&new), too_often);
    new.app.pass(60_000);
    new.app.submits(&act("go_on", &json!({})));
    assert!(new.app.asked.is_some());
}

/// Nothing is sent before it is on the disk. Where that has no room its person is told, on
/// that page alone, and it goes on once there is some.
#[test]
fn nothing_is_sent_that_could_not_be_written_down() {
    let mut new = Newcomer::begins();
    new.has_code();
    new.app.sets_the_folder();
    new.app.folder.fails(Some(Fails::FULL));
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    assert_eq!(
        (new.step(), &new.page()["trouble"]),
        ("working", &json!({"disk": {}}))
    );
    assert!(new.app.questions.is_empty());
    new.app.pass(30_000);
    assert!(new.app.questions.is_empty());
    new.app.folder.fails(None);
    new.app.pass(30_000);
    assert_eq!(new.app.questions.len(), 1);
    new.answers();
    assert!(new.app.homes.is_signed_in());
}

/// The code is out of sight behind a lock, and after it until they have it shown: somebody
/// else may be there. It is the same one then.
#[test]
fn the_code_is_covered_by_a_lock() {
    let mut new = Newcomer::begins();
    let code = new.has_code();
    new.app.enters(DeviceState::Locked);
    new.app.enters(DeviceState::Unlocked);
    assert_eq!((new.step(), new.page().get("code")), ("code", None));
    new.app.secret = None;
    new.app.submits(&act("copy", &json!({})));
    assert!(new.app.secret.is_none(), "what is covered is not copied");
    new.app.submits(&act("show", &json!({})));
    assert_eq!(new.page()["code"], code);
}

/// A link to a home that is pressed meanwhile takes nobody from the page of it, and is
/// there for them once they are in.
#[test]
fn a_link_that_is_pressed_meanwhile_waits() {
    let mut new = Newcomer::begins();
    let code = new.has_code();
    new.app.comes_back(LINK);
    assert_eq!(new.page()["code"], code);
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    new.answers();
    assert!(new.app.homes.is_signed_in());
    assert_eq!(new.page()["offered"], LINK);
}

/// Whoever closes the window ends the app. What they had not saved is nowhere, and what
/// was written down they come back to.
#[test]
fn whoever_closes_its_window_ends_the_app() {
    for is_saved in [false, true] {
        let mut new = Newcomer::begins();
        new.has_code();
        if is_saved {
            new.app.submits(&act("saved", &json!({})));
            new.app.submits(&act("yes", &json!({})));
        }
        new.app.did();
        new.app.closes();
        assert!(new.app.comes().contains(&"quit".to_owned()));
        assert!(new.accounts.log.is_empty());
        new.restarts();
        let step = if is_saved { "finish" } else { "start" };
        assert_eq!(new.step(), step);
    }
}

/// *Cancel* leaves nothing of it here, however far it is, and what comes later is for
/// nobody. They are at the first page again.
#[test]
fn whoever_lets_go_of_it_leaves_nothing() {
    type Goes = fn(&mut Newcomer);
    let steps: [(&str, Goes); 4] = [
        ("name", |_| {}),
        ("passkey", |new| {
            new.app.submits(&named("ada"));
            new.answers();
        }),
        ("code", |new| drop(new.has_code())),
        ("working", |new| {
            new.has_code();
            new.app.submits(&act("saved", &json!({})));
            new.app.submits(&act("yes", &json!({})));
        }),
    ];
    for (step, goes) in steps {
        let mut new = Newcomer::begins();
        goes(&mut new);
        assert_eq!(new.step(), step);
        let late = new.app.questions.pop_front();
        new.app.submits(&act("cancel", &json!({})));
        assert_eq!(
            (new.page()["page"].clone(), new.step()),
            (json!("sign_in"), "start")
        );
        assert_eq!(new.app.kept.as_ref().unwrap().making, None, "{step}");
        assert_eq!(new.app.holder.holds(), Holds::Nothing, "{step}");
        if let Some((number, question)) = late {
            let now = new.app.now();
            let came = new.accounts.answers(question, now.wall);
            let acts = new.app.homes.answered_by_accounts(number, came, now);
            new.app.done(acts);
        }
        if let Some(make) = new.app.to_make.take() {
            let now = new.app.now();
            let came = Ok(new.passkey.made(&make));
            let acts = new.app.homes.made(&make.challenge, came, now);
            new.app.done(acts);
        }
        assert_eq!(new.step(), "start", "{step}");
        new.restarts();
        assert_eq!(new.page()["page"], "sign_in", "{step}");
        assert!(!new.app.homes.is_signed_in());
    }
}

/// A computer that can keep no key signs nobody in, so no account is made there that its
/// person could not use. Where the system makes no passkey the browser is the way.
#[test]
fn what_a_computer_cannot_do_is_said_before_there_is_an_account() {
    let mut new = Newcomer::begins();
    new.app.holder.goes_away();
    new.app.submits(&named("ada"));
    assert_eq!(
        (new.step(), &new.page()["why"]),
        ("failed", &json!("no_key"))
    );
    new.app.holder.comes_back();
    new.app.submits(&act("again", &json!({})));
    assert_eq!(new.step(), "name");

    new.app.submits(&named("ada"));
    new.answers();
    let make = new.app.to_make.take().unwrap();
    let now = new.app.now();
    let acts = new
        .app
        .homes
        .made(&make.challenge, Err(Ungiven::Nothing), now);
    new.app.done(acts);
    assert_eq!(
        (new.step(), &new.page()["why"]),
        ("failed", &json!("no_window"))
    );
    new.app.did();
    new.app.submits(&act("browse", &json!({})));
    assert!(new.app.did().contains(&"open".to_owned()));
    assert_eq!(new.page()["step"], "waiting");
    assert!(new.app.homes.making.is_none());
}
