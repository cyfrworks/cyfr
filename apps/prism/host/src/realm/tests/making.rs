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

    /// The same, and they said that they have it: their account is on its way.
    fn goes(&mut self) {
        self.has_code();
        self.app.submits(&act("saved", &json!({})));
        self.app.submits(&act("yes", &json!({})));
    }

    /// The account service does the next thing that it was asked, and the host hears of it
    /// or not.
    fn answers_one(&mut self, is_heard: bool) {
        let (number, question) = self.app.questions.pop_front().unwrap();
        let now = self.app.now();
        let came = self.accounts.answers(question, now.wall);
        if is_heard {
            let acts = self.app.homes.answered_by_accounts(number, came, now);
            self.app.done(acts);
            self.reads();
        }
    }

    /// They say on the first page that they are new.
    fn is_new(&mut self) {
        assert_eq!(self.page()["page"], "sign_in");
        self.app
            .submits(&json!({"page": "sign_in", "act": {"new": {}}}));
    }

    /// They go on with it, by as many touches as the page says.
    fn finishes(&mut self) {
        assert_eq!(self.step(), "finish", "{}", self.page());
        let touches = self.page()["touches"].as_u64().unwrap();
        self.app.submits(&act("go_on", &json!({})));
        for _ in 0..touches {
            self.touches();
            self.answers();
        }
        assert!(self.app.homes.is_signed_in());
    }

    /// Their passkey signs them in to `account`, as it does anybody.
    fn signs_in(&mut self, account: &Identifier) {
        let now = self.app.now();
        let (homes, mut acts) = (&mut self.app.homes, Vec::new());
        let begins = homes.sign_in.start(&*homes.draw, now.wall);
        homes.signed(begins, now, &mut acts);
        self.app.done(acts);
        self.touches();
        let directory = self.accounts.reads(account);
        let acts = self.app.homes.account_read(account, &directory, now);
        self.app.done(acts);
        assert!(self.app.homes.is_signed_in());
    }

    /// What is kept to be finished, by the names.
    fn unfinished(&self) -> Vec<String> {
        let kept = self.app.kept.as_ref().unwrap();
        let names = kept.unfinished.iter().map(|it| it.name.to_string());
        names.collect()
    }

    fn restarts(&mut self) {
        self.app.questions.clear();
        self.app.starts_again();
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
    assert!(new.unfinished().is_empty(), "nothing is written down");
    assert!(
        new.accounts.log.is_empty() && new.app.questions.is_empty(),
        "nor sent"
    );
    new.app.submits(&act("copy", &json!({})));
    let (page, text) = new.app.secret.take().unwrap();
    assert_eq!(*text, *code);
    let acts = new.app.homes.code_copied(page, Ok(()), new.app.now());
    new.app.done(acts);
    assert_eq!(new.page()["copied"], true);

    new.app.did();
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    assert_eq!(new.step(), "working");
    let written = new.app.kept.as_ref().unwrap().write();
    assert!(written.contains("\"unfinished\"") && !written.contains(&code));
    assert!(!new.app.homes.is_signed_in());
    new.answers();
    assert!(new.app.homes.is_signed_in());
    let account = new.accounts.names["ada"];
    assert_eq!(new.app.homes.account_id(), Some(account));
    assert!(new.unfinished().is_empty());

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
        new.goes();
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
    new.goes();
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
    new.goes();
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

/// Before they said that they saved the code *Cancel* leaves nothing of it here, and what
/// comes later is for nobody. They are at the first page again.
#[test]
fn whoever_lets_go_of_it_before_it_was_sent_leaves_nothing() {
    type Goes = fn(&mut Newcomer);
    let steps: [(&str, Goes); 3] = [
        ("name", |_| {}),
        ("passkey", |new| {
            new.app.submits(&named("ada"));
            new.answers();
        }),
        ("code", |new| drop(new.has_code())),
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
        assert!(new.unfinished().is_empty(), "{step}");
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

/// From there on there is an account that nobody else gives its name. Whoever leaves its
/// page finds it again as they say that they are new, and finishes it, however far it was.
#[test]
fn what_was_sent_is_finished_by_whoever_left_its_page() {
    for answered in 0..4 {
        for is_heard in [false, true] {
            let mut new = Newcomer::begins();
            new.goes();
            for nth in 0..answered {
                new.answers_one(is_heard || nth + 1 < answered);
            }
            new.app.submits(&act("cancel", &json!({})));
            assert_eq!((new.step(), new.page().get("yours")), ("start", None));
            assert_eq!(new.unfinished(), ["ada"]);
            new.app.questions.clear();
            // A start leads there too, and they may leave it there.
            new.restarts();
            assert_eq!(new.step(), "finish");
            new.app.submits(&act("cancel", &json!({})));
            assert_eq!(new.step(), "start");
            new.app.questions.clear();
            new.is_new();
            new.answers();
            new.finishes();
            assert_eq!(new.accounts.log.len(), 2, "{answered}");
            assert!(new.unfinished().is_empty());
        }
    }
}

/// So it is where they were asked for another name, or for newer terms.
#[test]
fn whoever_leaves_as_they_are_asked_for_more_finishes_it_later() {
    for is_taken in [true, false] {
        let mut new = Newcomer::begins();
        new.goes();
        if is_taken {
            let bob = crate::testkit::FakeLog::new(2).account();
            new.accounts.names.insert("ada".to_owned(), bob);
        } else {
            "v2".clone_into(&mut new.accounts.terms);
        }
        new.answers();
        assert_eq!(new.step(), ["terms", "another"][usize::from(is_taken)]);
        new.app.submits(&act("cancel", &json!({})));
        new.is_new();
        new.answers();
        assert_eq!(new.step(), "finish");
        new.app.submits(&act("go_on", &json!({})));
        new.touches();
        new.answers();
        if is_taken {
            new.app.submits(&act("rename", &json!({"name": "ada-2"})));
        } else {
            new.app.submits(&act("accept", &json!({"terms": "v2"})));
            new.touches();
        }
        new.answers();
        new.touches();
        new.answers();
        assert!(new.app.homes.is_signed_in());
        assert!(new.unfinished().is_empty());
    }
}

/// Somebody else at the computer is not held by it: they sign in, or have an account of
/// their own made, and what was begun before is there for its person.
#[test]
fn what_one_began_is_in_nobodys_way_and_stays_theirs() {
    let mut new = Newcomer::begins();
    new.goes();
    new.restarts();
    new.answers();
    new.app.submits(&act("another", &json!({})));
    new.answers();
    assert_eq!((new.step(), new.page().get("name")), ("name", None));
    let (adas, adas_passkey) = (
        std::mem::take(&mut new.accounts.log),
        std::mem::replace(&mut new.passkey, FakePasskey::new(2)),
    );
    new.app.submits(&named("bob"));
    new.answers();
    new.makes_passkey();
    new.app.submits(&act("saved", &json!({})));
    new.app.submits(&act("yes", &json!({})));
    assert_eq!(new.unfinished(), ["ada", "bob"]);
    new.answers();
    assert_eq!(new.page()["account"]["name"], "bob");
    assert_eq!(new.unfinished(), ["ada"]);

    // By the name that they chose, as by saying that they are new.
    let now = new.app.now();
    let acts = new.app.homes.sign_out(now);
    new.app.done(acts);
    (new.accounts.log, new.passkey) = (adas, adas_passkey);
    new.is_new();
    new.answers();
    new.app.submits(&act("another", &json!({})));
    new.answers();
    new.app.submits(&named("@Ada"));
    new.answers();
    new.finishes();
    assert_eq!(new.page()["account"]["name"], "ada");
    assert!(new.unfinished().is_empty());
}

/// Where its passkey is gone from the computer nobody finishes it here. Whoever starts again
/// has another made, by the same name.
#[test]
fn whoever_lost_its_passkey_starts_again_with_the_same_name() {
    let mut new = Newcomer::begins();
    new.goes();
    new.restarts();
    new.answers();
    new.app.submits(&act("go_on", &json!({})));
    let (ask, now) = (new.app.asked.take().unwrap(), new.app.now());
    let nothing = Err(Ungiven::Nothing);
    let acts = new.app.homes.given(&ask.challenge, nothing, now);
    new.app.done(acts);
    assert_eq!(new.page()["why"], "no_passkey");
    assert_eq!(new.unfinished(), ["ada"]);
    new.app.submits(&act("another", &json!({})));
    assert!(new.unfinished().is_empty());
    new.answers();
    new.accounts.log.clear();
    new.passkey = FakePasskey::new(3);
    new.goes();
    new.answers();
    assert!(new.app.homes.is_signed_in());
    assert_eq!(new.page()["account"]["name"], "ada");
    assert!(new.unfinished().is_empty());
}

/// That the system's window went wrong says nothing of its passkey: they go on once more,
/// and whoever starts again has let go of nothing.
#[test]
fn a_window_that_went_wrong_is_no_passkey_that_is_gone() {
    for goes_on in [true, false] {
        let mut new = Newcomer::begins();
        new.goes();
        new.restarts();
        new.answers();
        new.app.submits(&act("go_on", &json!({})));
        let (ask, now) = (new.app.asked.take().unwrap(), new.app.now());
        let failed = Err(Ungiven::Failed);
        let acts = new.app.homes.given(&ask.challenge, failed, now);
        new.app.done(acts);
        assert_eq!(new.page()["why"], "window_failed");
        if !goes_on {
            new.app.submits(&act("another", &json!({})));
            assert_eq!(new.unfinished(), ["ada"]);
            new.restarts();
            new.answers();
        }
        new.finishes();
        assert_eq!(new.page()["account"]["name"], "ada");
        assert!(new.unfinished().is_empty());
    }
}

/// The name is theirs, and the app ended before it heard so. They hear it at the next
/// start, and never that somebody has the name: that is them.
#[test]
fn whoever_has_their_name_hears_so_at_the_next_start() {
    let mut new = Newcomer::begins();
    new.goes();
    while new.app.questions.len() == 1 && new.accounts.names.is_empty() {
        new.answers_one(new.accounts.accepted.is_empty());
    }
    new.restarts();
    new.answers();
    assert_eq!((new.step(), &new.page()["yours"]), ("start", &json!("ada")));
    // So it is at each start until they are in, and the service is not asked again.
    new.restarts();
    assert!(new.app.questions.is_empty());
    assert_eq!(new.page()["yours"], "ada");
    // Whoever begins anew with it is told so, as they type and as they send it.
    new.is_new();
    new.answers();
    assert_eq!(new.step(), "name");
    let call = json!({"t": "call", "id": 1, "op": "name", "args": {"name": "ada"}});
    new.app.says_by(Command::SystemCall, call);
    new.answers();
    let heard = new.app.heard.pop().unwrap();
    assert_eq!(heard["ok"], json!({"name": "ada", "is": "yours"}));
    new.app.did();
    new.app.submits(&named("ada"));
    new.answers();
    assert_eq!(new.app.did(), [""; 0]);
    assert_eq!((new.step(), &new.page()["yours"]), ("start", &json!("ada")));
    // They sign in by their passkey, and it is said no more.
    new.signs_in(&new.accounts.names["ada"].clone());
    assert!(new.app.homes.is_signed_in());
    assert!(new.unfinished().is_empty());
}

/// Where the last step here fails, the account is theirs all the same, and the page says
/// so beside what failed.
#[test]
fn whoever_cannot_be_in_here_hears_that_the_name_is_theirs() {
    let mut new = Newcomer::begins();
    new.goes();
    new.app.holder.goes_away();
    new.answers();
    assert!(new.accounts.names.contains_key("ada"));
    let page = new.page();
    assert_eq!(
        (&page["step"], &page["why"]),
        (&json!("failed"), &json!("no_key"))
    );
    assert_eq!(page["yours"], "ada");
    assert_eq!(new.unfinished(), ["ada"]);
    // A key was made for them before their account was: with no room for another that one
    // is taken.
    let mut new = Newcomer::begins();
    new.goes();
    new.app.holder.takes_no_more();
    new.answers();
    assert!(new.app.homes.is_signed_in());
}

/// The recovery key of an account that is there signs nothing behind a lock, nor after it:
/// whoever opens the computer then may be somebody else, and its passkey says who is.
#[test]
fn after_a_lock_their_passkey_signs_what_is_left() {
    for is_taken in [true, false] {
        let mut new = Newcomer::begins();
        new.goes();
        if is_taken {
            let bob = crate::testkit::FakeLog::new(2).account();
            new.accounts.names.insert("ada".to_owned(), bob);
        } else {
            "v2".clone_into(&mut new.accounts.terms);
        }
        new.answers();
        let step = ["terms", "another"][usize::from(is_taken)];
        assert_eq!(new.step(), step);
        new.app.enters(DeviceState::Locked);
        new.app.enters(DeviceState::Unlocked);
        assert_eq!(new.step(), step);
        let (act, what) = if is_taken {
            (act("rename", &json!({"name": "ada-2"})), &["name"][..])
        } else {
            (
                act("accept", &json!({"terms": "v2"})),
                &["terms", "name"][..],
            )
        };
        new.app.submits(&act);
        new.answers();
        for what in what {
            assert!(!new.app.homes.is_signed_in());
            assert_eq!(new.app.asked_over["what"], *what);
            new.touches();
            new.answers();
        }
        assert!(new.app.homes.is_signed_in());
    }
}

/// Whoever signs in to it before it has its name is in, and may have it finished later.
#[test]
fn whoever_signs_in_without_their_name_still_finds_it_here() {
    let mut new = Newcomer::begins();
    new.goes();
    for _ in 0..2 {
        new.answers_one(true);
    }
    new.app.submits(&act("cancel", &json!({})));
    new.app.questions.clear();
    let account = Identifier::of(&Entry::read(&new.accounts.log[0]).unwrap());
    new.signs_in(&account);
    assert_eq!(new.app.homes.account_id(), Some(account));
    assert_eq!(new.unfinished(), ["ada"]);
    let now = new.app.now();
    let acts = new.app.homes.sign_out(now);
    new.app.done(acts);
    new.is_new();
    new.answers();
    new.finishes();
    assert!(new.unfinished().is_empty());
}

/// What comes of a question that was asked for an account before is nothing to this one.
#[test]
fn a_late_answer_counts_for_no_other_account() {
    let mut new = Newcomer::begins();
    let call = json!({"t": "call", "id": 1, "op": "name", "args": {"name": "ada"}});
    new.app.says_by(Command::SystemCall, call);
    let (late, _) = new.app.questions.pop_front().unwrap();
    new.app.submits(&act("cancel", &json!({})));
    new.is_new();
    new.answers();
    new.app.submits(&named("bob"));
    let now = new.app.now();
    let free = Answered::Holder(Ok(None));
    let acts = new.app.homes.answered_by_accounts(late, free, now);
    new.app.done(acts);
    assert!(new.app.to_make.is_none());
}

/// A passkey that was made for an account that never was is known for that at once, where
/// they sign in and where they let this computer in.
#[test]
fn a_passkey_of_an_account_that_was_given_up_says_so() {
    let mut new = Newcomer::begins();
    new.app.submits(&named("ada"));
    new.answers();
    let make = new.app.to_make.take().unwrap();
    let (made, now) = (new.passkey.made(&make), new.app.now());
    let acts = new.app.homes.made(&make.challenge, Ok(made), now);
    new.app.done(acts);
    new.app.submits(&act("cancel", &json!({})));
    new.app
        .submits(&json!({"page": "sign_in", "act": {"start": {}}}));
    new.app.adds(CAROL);
    let ask = new.app.asked.take().unwrap();
    let given = Ok(new.passkey.gives(&make.user_id, &ask.challenge));
    let now = new.app.now();
    let acts = new.app.homes.given(&ask.challenge, given, now);
    new.app.done(acts);
    let user_id = prima::b64::encode_url(&make.user_id);
    let account = Identifier::from_user_id(&user_id).unwrap();
    let acts = new
        .app
        .homes
        .account_read(&account, &Directory::Unknown, new.app.clock.now());
    new.app.done(acts);
    let waits = &new.page()["adding"]["note"]["waits"];
    assert_eq!(
        waits["passkey"],
        json!({"failed": {"why": "no_such_account"}})
    );
    assert!(!new.app.homes.is_signed_in());
    // They have another made from there, and are at that home by it.
    new.app.did();
    new.app
        .submits(&json!({"page": "homes", "act": {"new": {}}}));
    new.answers();
    new.passkey = FakePasskey::new(3);
    new.goes();
    new.answers();
    assert!(new.page()["confirms"].is_object(), "{}", new.page());
}

/// The system offers somebody else's passkey, or one of nobody, at the home that they gave.
/// Whatever comes of that they have an account made from there, and are at that home by it.
#[test]
fn whoever_is_new_says_so_at_the_home_they_gave() {
    for why in [Ungiven::Closed, Ungiven::Failed] {
        let mut new = Newcomer::arrives();
        new.app
            .submits(&json!({"page": "sign_in", "act": {"start": {}}}));
        new.app.adds(CAROL);
        let is_new = json!({"page": "homes", "act": {"new": {}}});
        // While the system asks nothing else is pressed.
        new.app.submits(&is_new);
        assert!(new.page()["confirms"].is_object(), "{}", new.page());
        let (ask, now) = (new.app.asked.take().unwrap(), new.app.now());
        let acts = new.app.homes.given(&ask.challenge, Err(why), now);
        new.app.done(acts);
        assert_eq!(new.page()["adding"]["home"], CAROL);
        new.app.submits(&is_new);
        new.answers();
        new.goes();
        new.answers();
        assert!(new.app.homes.is_signed_in());
        assert_eq!(new.page()["confirms"]["home"], CAROL);
        new.touches();
        let kept = new.app.kept.as_ref().unwrap();
        let mut homes = kept.homes_of(&new.accounts.names["ada"]);
        assert!(homes.any(|it| it.home.as_str() == CAROL && it.client.is_some()));
        assert_eq!(new.app.homes.shown(), Some(&origin("carol")));
        assert!(new.app.pages.is_empty(), "no browser is opened for it");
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
