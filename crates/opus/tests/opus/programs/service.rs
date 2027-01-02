// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home and the service that runs its programs do about each other:
//! leases, another start of either, and what one owes the other.

use std::time::Duration;

use arca::Lane;
use arca::testkit::{by_hand, read_by_hand};
use opus::ops::{ScheduleHandlers, ScheduleSet};
use opus::testkit::locus::backends::answer::Disk;
use opus::testkit::locus::backends::client::{Controller, Undone};
use opus::testkit::locus::backends::{Code, Operation, client_of};
use opus::testkit::programs::brain::FakeBrain;
use opus::{BrainBlock, BrainPost, BrainSaid, BrainSession, BrainStart, SESSION_ENDED};
use prima::ThreadId;

use super::*;
use crate::support::Folder;

/// Waits for a session to end, for longer than that ever takes, and says that it
/// was `which` where none does.
async fn ends(ended: &mut tokio::sync::watch::Receiver<u64>, which: &str) {
    let changed = tokio::time::timeout(Duration::from_secs(60), ended.changed()).await;
    let changed = changed.unwrap_or_else(|_| panic!("it did not end: {which}"));
    changed.unwrap();
}

/// How often a test asks the service what it has. Each asking is a message
/// that can overtake one of the home's own.
const LOOKS_EVERY: Duration = Duration::from_millis(2);

impl Home {
    /// This opening of the home, as the service hears it.
    fn controller(&self) -> Controller {
        let store = self.sanctum.store();
        Controller {
            generation: store.generation().get(),
            opening: store.activation().to_string(),
            boot: self.backends.boot(),
        }
    }

    /// Every folder the service has, asked for as the home asks, once it has
    /// greeted the service.
    pub(super) async fn folders(&self) -> Vec<String> {
        let client = client_of(&self.locus).unwrap();
        loop {
            match client.disks(&self.controller()).await {
                Ok(disks) => return disks.into_iter().flat_map(|it| it.home_ids).collect(),
                Err(Undone::Refused(refused)) if refused.code == Code::StaleControl => {
                    tokio::time::sleep(LOOKS_EVERY).await;
                }
                Err(undone) => panic!("{undone:?}"),
            }
        }
    }

    /// Waits until the service has these folders and no other.
    pub(super) async fn until_folders(&self, expected: &[&str]) {
        while self.folders().await != expected {
            tokio::time::sleep(LOOKS_EVERY).await;
        }
    }
}

impl Home {
    /// The session `id`, as a claim on its person's rows at `fence`.
    async fn holds(&self, id: RunId, fence: u64) -> Result<(), Refusal> {
        let (sanctum, me) = (self.sanctum.clone(), self.me);
        let held = Execution::Run {
            run: id,
            attempt: Generation::new(fence).unwrap(),
        };
        let entered = self.sanctum.store().write(Lane::Normal, move |tx| {
            sanctum.enter_execution(tx, me, held, None).map(drop)
        });
        entered.await
    }

    /// A schedule of its person's, and a turn that it started.
    async fn started_by_a_schedule(&self) -> (StandingId, TurnClaim) {
        let first = self.opus.clone();
        let args = json!({
            "title": "Every morning", "when": { "cron": { "expression": "0 8 * * *", "zone": 0 } },
            "starts": { "thread": { "thread": ThreadId::mint(1, [1; 10]), "note": "Go." } },
        });
        let set = self.sanctum.gate().answer::<ScheduleSet>(
            &self.who,
            raw(&args),
            |call| Box::pin(async move { ScheduleHandlers::set(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let set = read(set.await.unwrap().get());
        let standing = StandingId::parse(set["set"]["schedule"].as_str().unwrap()).unwrap();
        let turn = self.turns.begins((9, 1), self.me, Some(standing));
        (standing, turn)
    }

    /// Suspends `standing`, as its person does.
    async fn suspends(&self, standing: StandingId) {
        let (sanctum, athanor) = (self.sanctum.clone(), self.athanor());
        let done = self.sanctum.store().write(Lane::Control, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            sanctum.standings().suspend(tx, &grant, standing)
        });
        done.await.unwrap();
    }
}

/// The service starts again in the middle of it. Whoever reads is told, and
/// the next session runs there.
#[tokio::test]
async fn a_terminal_ends_with_the_start_of_the_service_it_was_on() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    let _speaks = home.speaks();
    let first = home.opens("shell").await.unwrap();
    let mut screen = home.watches("shell", first, None).await.unwrap();
    assert_eq!(shows(&mut screen).await, "$ ");
    home.backends.starts_again();
    let ended = "ended: The part of CYFR that runs programs was restarted.";
    assert_eq!(shows(&mut screen).await, ended);
    let no = home.types("shell", first, "ls").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    let second = home.opens("shell").await.unwrap();
    let mut screen = home.watches("shell", second, None).await.unwrap();
    assert_eq!(shows(&mut screen).await, "$ ");
    // Of each version there was one session.
    let of = &home.backends.running()[0].1.of;
    assert_eq!(of.epoch, 2);
}

/// Its lease is renewed for as long as something goes on, and where the
/// service let go of it all the same its sessions are over.
#[tokio::test(start_paused = true)]
async fn a_program_runs_for_as_long_as_the_home_says_that_it_is_wanted() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    let speaks = home.speaks();
    home.opens("shell").await.unwrap();
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(home.stands().await.0, "open");
    // Nobody says so for longer than its lease.
    speaks.cancel();
    tokio::time::sleep(Duration::from_secs(60)).await;
    let _speaks = home.speaks();
    let mut ended = home.sanctum.store().signal(SESSION_ENDED);
    ended.changed().await.unwrap();
    let (state, reason) = home.stands().await;
    assert_eq!(state, "ended");
    assert_eq!(
        reason.unwrap(),
        "It was closed to make room for other work."
    );
    assert!(home.opens("shell").await.is_ok());
}

/// A Locus of another release refuses whatever is said to it, and its person is
/// told that, as long as it is one.
#[tokio::test(start_paused = true)]
async fn a_person_is_told_that_their_programs_wait_for_another_release() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    home.backends.is_another_release(true);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_other_release"));
    home.backends.is_another_release(false);
    home.opens("shell").await.unwrap();
}

/// Messages the home says at once arrive in any order, and one that others
/// overtook is not the word of a later opening.
#[tokio::test(start_paused = true)]
async fn a_message_that_others_overtook_does_not_end_the_home_s_say() {
    let home = Home::open().await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    // As often as one message is said again.
    let overtaken = |operation: Operation| {
        for _ in 0..4 {
            home.backends.refuses(operation, Code::StaleControl);
        }
    };
    overtaken(Operation::Hello);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    overtaken(Operation::Sync);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    for operation in [Operation::Renew, Operation::Disks, Operation::Release] {
        overtaken(operation);
    }
    let session = home.opens("shell").await.unwrap();
    let _speaks = home.speaks();
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(home.stands().await.0, "open");
    home.closes("shell", session).await.unwrap();
    home.backends.until_running(0).await;
}

/// A brain another turn goes on with is that one's: what its last holder
/// was at says nothing in its person's rows.
#[tokio::test]
async fn an_older_generation_of_a_session_writes_nothing() {
    let home = Home::open().await;
    FakeBrain::plays(&home.backends, "cyfr-codex");
    let thinker = json!({ "program": "thinker", "way": "brain", "command": "cyfr-codex",
        "folder": { "kept": { "megabytes": 64 } } });
    home.creates(&thinker).await.unwrap();
    let start = |goes_on: bool| BrainStart {
        program: "thinker".to_owned(),
        thread: ThreadId::mint(1, [1; 10]),
        model: None,
        effort: None,
        access: None,
        goes_on: goes_on.then(|| BrainSession {
            name: "session-1".to_owned(),
            pending: Vec::new(),
        }),
        instructions: None,
        tools: Vec::new(),
    };
    let turn = |n: u8| home.turns.begins((n, 1), home.me, None);
    let programs = home.opus.programs();
    let mut brain = programs.brain(&turn(1), start(false)).await.unwrap();
    let id = home.lists().await[0]["sessions"][0]["session"].clone();
    let id = RunId::parse(id.as_str().unwrap()).unwrap();
    let post = BrainPost {
        id: "p".to_owned(),
        content: vec![BrainBlock::Text("Hi.".to_owned())],
        context: Vec::new(),
    };
    brain.post(post).await.unwrap();
    while !brain.is_at_rest() {
        brain.next().await;
    }
    assert_eq!(
        (home.holds(id, 1).await, brain.rest().await),
        (Ok(()), None)
    );
    let _brain = programs.brain(&turn(2), start(true)).await.unwrap();
    assert_eq!(home.holds(id, 1).await.unwrap_err().class, Class::Stale);
    assert_eq!(home.holds(id, 2).await, Ok(()));
    assert_eq!(home.backends.running().len(), 1);
}

// --- Whose right it was ---

/// A session a schedule's turn started ends with that schedule, by the
/// record of it, and one its person opened goes on.
#[tokio::test]
async fn a_session_ends_with_the_standing_that_started_it() {
    let home = Home::open().await;
    FakeBrain::plays(&home.backends, "cyfr-codex");
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    let thinker = json!({ "program": "thinker", "way": "brain", "command": "cyfr-codex",
        "folder": { "kept": { "megabytes": 64 } } });
    home.creates(&thinker).await.unwrap();
    let own = home.opens("shell").await.unwrap();
    let (standing, turn) = home.started_by_a_schedule().await;
    let start = BrainStart {
        program: "thinker".to_owned(),
        thread: ThreadId::mint(1, [1; 10]),
        model: None,
        effort: None,
        access: None,
        goes_on: None,
        instructions: None,
        tools: Vec::new(),
    };
    let mut brain = home.opus.programs().brain(&turn, start).await.unwrap();
    assert_eq!(home.backends.running().len(), 2);
    // Nothing but the record is there to end it in its rows.
    home.opus.start();
    let _hears = home.runs("opus.standing");
    let mut ended = home.sanctum.store().signal(SESSION_ENDED);
    home.suspends(standing).await;
    ends(&mut ended, "the session that the schedule started").await;
    let Some(BrainSaid::Over(over)) = brain.next().await else {
        panic!("it is over");
    };
    assert_eq!(
        over.reason,
        "What opened this is no longer allowed to act here."
    );
    let listed = home.lists().await;
    let of = |name: &str| listed.iter().find(|it| it["program"] == name).unwrap();
    assert_eq!(stands(of("thinker")).0, "ended");
    assert_eq!(stands(of("shell")).0, "open");
    let _speaks = home.runs("opus.programs");
    home.backends.until_running(1).await;
    assert!(home.types("shell", own, "ls").await.is_ok());
}

/// The schedule was paused and given back before anybody heard of either: a
/// session that it started since goes on. Those from before end: one as the next
/// of its program is opened, and one of another program by the record of the
/// loss, so that was heard of.
#[tokio::test]
async fn a_session_that_began_since_its_standing_was_given_back_goes_on() {
    let home = Home::open().await;
    FakeBrain::plays(&home.backends, brain::COMMAND);
    home.creates(&brain::thinker()).await.unwrap();
    let mut other = brain::thinker();
    other["program"] = json!("other");
    home.creates(&other).await.unwrap();
    let (standing, turn) = home.started_by_a_schedule().await;
    let _before = home.thinks(&turn, brain::starting()).await.unwrap();
    let of_the_other = BrainStart {
        program: "other".to_owned(),
        thread: brain::thread(3),
        ..brain::starting()
    };
    let _of_the_other = home.thinks(&turn, of_the_other).await.unwrap();
    home.suspends(standing).await;
    let (sanctum, athanor) = (home.sanctum.clone(), home.athanor());
    let given_back = home.sanctum.store().write(Lane::Control, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        sanctum.standings().reenable(tx, &grant, standing, None)
    });
    given_back.await.unwrap();
    let open = async || {
        let listed = home.lists().await;
        let of = |name: &str| {
            let program = listed.iter().find(|it| it["program"] == name).unwrap();
            program["sessions"].as_array().unwrap().len()
        };
        (of("thinker"), of("other"))
    };
    assert_eq!(open().await, (1, 1));
    let turn = home.turns.begins((8, 1), home.me, Some(standing));
    let another = BrainStart {
        thread: brain::thread(2),
        ..brain::starting()
    };
    let _since = home.thinks(&turn, another).await.unwrap();
    assert_eq!(open().await, (1, 1), "the next has the place of the last");

    home.opus.start();
    let mut ended = home.sanctum.store().signal(SESSION_ENDED);
    ended.mark_unchanged();
    let _hears = home.runs("opus.standing");
    ends(&mut ended, "the session of the other program, from before").await;
    assert_eq!(open().await, (1, 0));
    home.suspends(standing).await;
    ends(
        &mut ended,
        "the session from since, once it is paused again",
    )
    .await;
    assert_eq!(open().await, (0, 0));
}

/// Whoever the home lets in no more has nothing running, whoever looks.
#[tokio::test]
async fn nothing_runs_for_a_person_who_is_let_in_no_more() {
    let home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    let session = home.opens("shell").await.unwrap();
    let mut screen = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut screen).await, "$ ");
    let _speaks = home.speaks();
    let _hears = home.runs("opus.standing");
    sanctum::testing::deny(&home.sanctum, home.me).await;
    home.backends.until_running(0).await;
    let ended = "ended: What opened this is no longer allowed to act here.";
    assert_eq!(shows(&mut screen).await, ended);
    let no = home.opens("shell").await.unwrap_err();
    assert_ne!(refused(&no).0, Class::Internal);
    assert!(home.backends.running().is_empty());
}

/// The account of the home's person is closed.
async fn is_closed(home: &Home) {
    let account = sanctum::testing::account(&home.sanctum, home.me).await;
    let (sanctum, store) = (home.sanctum.clone(), home.sanctum.store());
    let closed = store.write(arca::Lane::Control, move |tx| {
        sanctum::testing::closes_account(&sanctum, tx, &account)
    });
    closed.await.unwrap();
}

/// Nor does one begin whose process was asked for before and runs only once they
/// are back: it ends, and its process with it.
#[tokio::test]
async fn a_session_that_opened_as_its_person_s_account_was_closed_does_not_begin() {
    let home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    home.backends.holds(Operation::Open);
    let meanwhile = async {
        home.backends.until_heard(Operation::Open).await;
        is_closed(&home).await;
        sanctum::testing::resumes(&home.sanctum, home.me).await;
        home.backends.lets_go(Operation::Open);
    };
    let (opened, ()) = tokio::join!(home.opens("shell"), meanwhile);
    assert!(opened.is_err());
    let ended = Some("What opened this is no longer allowed to act here.".to_owned());
    let home = home.signed_in().await;
    assert_eq!(home.stands().await, ("ended".to_owned(), ended));
    let _speaks = home.speaks();
    home.backends.until_running(0).await;
}

/// Nothing is started for one that was being made ready meanwhile, not even to be
/// ended again: a program may act as it starts.
#[tokio::test]
async fn nothing_starts_for_a_session_whose_person_s_account_was_closed_first() {
    let home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    home.backends.holds(Operation::Sync);
    let meanwhile = async {
        home.backends.until_heard(Operation::Sync).await;
        is_closed(&home).await;
        sanctum::testing::resumes(&home.sanctum, home.me).await;
        home.backends.lets_go(Operation::Sync);
    };
    let (opened, ()) = tokio::join!(home.opens("shell"), meanwhile);
    let why = opened.map(drop).unwrap_err();
    assert_eq!(why.refusal().reason.as_str(), "session_ended");
    // Whatever ends sessions by itself has not begun, so it would run still.
    assert!(home.backends.running().is_empty());
    let home = home.signed_in().await;
    assert!(home.opens("shell").await.is_ok());
    assert_eq!(home.backends.running().len(), 1);
}

/// However many were open as the account was closed, none takes the place of one
/// that its person opens once they are back, whoever ends them later.
#[tokio::test]
async fn sessions_from_before_a_closing_take_no_place() {
    let home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    let mut before = 0;
    let full = loop {
        match home.opens("shell").await {
            Ok(_) => before += 1,
            Err(why) => break why,
        }
    };
    assert_eq!(full.refusal().reason.as_str(), "program_sessions_limit");
    assert_eq!(before, 16);
    is_closed(&home).await;
    let home = home.signed_in().await;
    let anew = home.opens("shell").await.unwrap();
    let _speaks = home.speaks();
    home.backends.until_running(1).await;
    assert!(home.types("shell", anew, "ls").await.is_ok());
}

/// A session from before its person's account was closed is no more theirs than
/// anybody's once they are back: the first who uses it ends it, though whatever
/// ends sessions by itself has not looked yet. One they open then goes on.
#[tokio::test]
async fn a_session_from_before_its_person_s_account_was_closed_goes_on_no_more() {
    let home = Home::live().await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    let session = home.opens("shell").await.unwrap();
    assert!(home.types("shell", session, "ls").await.is_ok());
    is_closed(&home).await;
    let home = home.signed_in().await;
    assert_eq!(home.stands().await, ("open".to_owned(), None));
    let no = home.types("shell", session, "ls").await.unwrap_err();
    assert_eq!(no.refusal().reason.as_str(), "session_ended");
    let ended = Some("What opened this is no longer allowed to act here.".to_owned());
    assert_eq!(home.stands().await, ("ended".to_owned(), ended));

    let anew = home.opens("shell").await.unwrap();
    assert!(home.types("shell", anew, "ls").await.is_ok());
    let _speaks = home.speaks();
    home.backends.until_running(1).await;
    assert!(home.types("shell", anew, "ls").await.is_ok());
}

// --- The home's own openings, and what goes for good ---

/// What an earlier opening of the home left is ended by the next, which the
/// service then believes and nobody else.
#[tokio::test(start_paused = true)]
async fn a_later_opening_ends_what_the_last_one_left_and_speaks_alone() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let first = Home::within(&folder, backends, at).await;
    first.backends.plays("the-shell", || echoes);
    first.signs_for(&shell(), false).await;
    first.opens("shell").await.unwrap();
    first.opus.start();
    let (_cancel, speaks) = first.tasks.take("opus.programs").unwrap();
    let speaks = tokio::spawn(speaks);
    let backends = first.gives_up().await;
    let at = backends.address();
    let next = Home::within(&folder, backends, at).await;
    next.opus.settle().await.unwrap();
    let ended = Some("CYFR was restarted.".to_owned());
    assert_eq!(next.stands().await, ("ended".to_owned(), ended));
    let _speaks = next.speaks();
    next.backends.until_running(0).await;
    assert!(next.opens("shell").await.is_ok());
    // The first one has heard that it is not the home any more, and says
    // nothing after.
    speaks.await.unwrap();
    assert_eq!(next.backends.running().len(), 1);
    next.gives_up().await;
}

/// Nothing of an athanor that was erased is left, in the home or on Locus.
#[tokio::test]
async fn an_athanor_that_is_erased_leaves_no_folder_and_no_row() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.backends.plays("the-shell", || echoes);
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    assert_eq!(home.folders().await.len(), 1);
    let _speaks = home.speaks();
    let _hears = home.runs("opus.purge");
    sanctum::testing::purging(&home.sanctum, home.me).await;
    home.until_folders(&[]).await;
    home.backends.until_running(0).await;
    home.gives_up().await;
    for table in ["programs", "sessions", "attached", "folders"] {
        let rows = read_by_hand(&folder, &format!("SELECT 1 FROM opus_{table}"));
        assert!(rows.is_empty(), "opus_{table}");
    }
}

/// The disk of an athanor is removed once that is erased, though its programs were
/// gone by then and with them every folder on it: also by the next opening, which
/// heard of no erasing.
#[tokio::test]
async fn a_disk_with_no_folder_goes_with_its_athanor_after_a_restart() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    let speaks = home.speaks();
    home.deletes("shell").await.unwrap();
    until(|| home.backends.kept().is_empty()).await;
    speaks.cancel();
    let left = home.backends.disks();
    assert_eq!(left.len(), 1, "a disk outlives its last folder");
    let erases = home.runs("opus.purge");
    sanctum::testing::purging(&home.sanctum, home.me).await;
    let counted = "SELECT 1 FROM opus_usage_athanors";
    until(|| read_by_hand(&folder, counted).is_empty()).await;
    erases.cancel();
    let backends = home.gives_up().await;

    let at = backends.address();
    let next = Home::opened(&folder, backends, at);
    next.opus.settle().await.unwrap();
    let _speaks = next.speaks();
    until(|| next.backends.disks().is_empty()).await;
    next.gives_up().await;
}

/// An opening takes what is nobody's and leaves everybody what they keep: whether
/// somebody is there is not asked of what counts their use, which hears of them
/// later. Nor is a disk anybody's to remove whose name is no athanor's.
#[tokio::test]
async fn an_opening_leaves_everybody_what_they_keep() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    let kept = home.backends.kept();
    let mut another = shell();
    another["program"] = json!("another");
    home.signs_for(&another, false).await;
    home.opens("another").await.unwrap();
    home.deletes("another").await.unwrap();
    assert_eq!((kept.len(), home.backends.kept().len()), (1, 2));
    let mut stays = home.backends.disks();
    stays[0].home_ids.clone_from(&kept);
    home.backends.has_disk("nobody", &[]);
    stays.push(home.backends.disks().pop().unwrap());
    // They go in the order of their names, this one after everything else.
    home.backends.has_disk(&last(), &["hom_last"]);
    let backends = home.gives_up().await;
    by_hand(&folder, "DELETE FROM opus_usage_athanors");

    let at = backends.address();
    let next = Home::within(&folder, backends, at).await;
    next.opus.settle().await.unwrap();
    let _speaks = next.speaks();
    let is_last = |it: &Disk| it.athanor == last();
    until(|| !next.backends.disks().iter().any(is_last)).await;
    assert_eq!(next.backends.disks(), stays);
    next.gives_up().await;
}

/// The athanor that is nobody's whose name comes after every other's.
fn last() -> String {
    prima::AthanorId::mint((1 << 48) - 1, [0xff; 10]).to_string()
}

/// Where it cannot be read who somebody is, nothing of anybody's is removed, and it
/// is looked at again later.
#[tokio::test(start_paused = true)]
async fn an_opening_removes_nothing_while_somebody_cannot_be_read() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.signs_for(&shell(), false).await;
    home.opens("shell").await.unwrap();
    home.backends.has_disk(&last(), &["hom_last"]);
    let stays = home.backends.disks();
    assert_eq!(stays.len(), 2);
    let backends = home.gives_up().await;
    let unread = "DELETE FROM opus_usage_athanors; \
                  UPDATE sanctum_athanors SET person_id = 'x'";
    by_hand(&folder, &format!("PRAGMA foreign_keys = OFF; {unread}"));

    let at = backends.address();
    let next = Home::opened(&folder, backends, at);
    next.opus.settle().await.unwrap();
    next.backends.holds(Operation::Disks);
    next.backends.holds(Operation::RemoveDisk);
    let _speaks = next.speaks();
    next.backends.until_heard(Operation::Disks).await;
    next.backends.holds(Operation::Disks);
    next.backends.lets_go(Operation::Disks);
    next.backends.until_answered(Operation::Disks).await;
    // By the next look the one before it is over.
    tokio::select! {
        biased;
        () = next.backends.until_heard(Operation::RemoveDisk) => panic!("a disk is removed"),
        () = next.backends.until_heard(Operation::Disks) => {}
    }
    assert_eq!(next.backends.disks(), stays);
    next.backends.lets_go(Operation::Disks);
    next.gives_up().await;
}

/// Waits until `is_so`, for as long as a test may.
async fn until(is_so: impl Fn() -> bool) {
    let so = async {
        while !is_so() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let so = tokio::time::timeout(Duration::from_secs(20), so).await;
    so.expect("it comes to be so");
}
