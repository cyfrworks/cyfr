// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program was shown of its person's vault: given anew to each session
//! that opens, masked in all it writes for as long as a session of its version
//! goes on, and forgotten after.

use arca::Delivery;
use opus::BrainPosted;
use opus::testkit::programs::brain::FakeBrain;
use opus::testkit::with_places;
use prima::teller::{CredentialKind, SessionOwner};
use sanctum::testing::{disclosed, enters_anew, renews, revokes, sealed, work_ended};
use sanctum::{Reader, VaultEntry};

use super::brain::{going_on, hears, saying, starting, thinker};
use super::dropped::stops;
use super::teller::secret;
use super::*;

pub(super) const MINUTE_MS: u64 = 60_000;

pub(super) fn key() -> EntryId {
    EntryId::mint(1, [1; 10])
}

/// A program as its person says of it, which is shown the credential.
pub(super) fn shown(mut program: Value) -> Value {
    program["environment"] = json!([{ "name": "TOKEN",
        "is": { "credential": { "entry": key(), "field": "access_token" } } }]);
    program
}

impl Home {
    /// One whose person keeps a credential of `kind`, and signed for
    /// `program` to be shown it.
    pub(super) async fn showing(kind: CredentialKind, program: Value) -> Self {
        Self::showing_until(kind, program, None).await
    }

    /// The same of an account whose token is good for so many minutes, which
    /// the home renews as its own client at the provider.
    pub(super) async fn with_an_account(minutes: u64, program: Value) -> Self {
        Self::showing_until(CredentialKind::Oauth, program, Some(minutes)).await
    }

    async fn showing_until(kind: CredentialKind, program: Value, minutes: Option<u64>) -> Self {
        let home = Self::live().await;
        home.backends.plays("the-shell", || {
            |heard: Heard<'_>| match heard {
                Heard::Bytes(bytes) => {
                    let pieces = bytes.split(|it| *it == b'|');
                    pieces.map(|it| Does::Writes(it.to_vec())).collect()
                }
                _ => Vec::new(),
            }
        });
        FakeBrain::plays(&home.backends, brain::COMMAND);
        let entry = VaultEntry {
            entry: key(),
            revision: 1,
            name: "GitHub".to_owned(),
            destination: definitions::destination(),
            disclosable: true,
            live: true,
            entered: 1,
            expires_at: minutes.map(|it| home.in_minutes(it)),
        };
        if minutes.is_some() {
            let client = VaultEntry {
                entry: EntryId::mint(1, [2; 10]),
                name: "This CYFR at GitHub".to_owned(),
                disclosable: false,
                expires_at: None,
                ..entry.clone()
            };
            let kind = CredentialKind::OauthClient;
            sanctum::testing::store(&home.sanctum, home.me, kind, client).await;
        }
        sanctum::testing::store(&home.sanctum, home.me, kind, entry).await;
        home.signs_for(&shown(program), false).await;
        home
    }

    /// The same home, with so many places of each kind at the teller for one
    /// person, and for all of them.
    pub(super) fn with_places(self, one: usize, home: usize) -> Self {
        let opus = Arc::new(with_places(&self.opus, one, home));
        Self { opus, ..self }
    }

    /// The time in so many minutes, by the home's clock.
    fn in_minutes(&self, minutes: u64) -> u64 {
        self.sanctum.store().now().0 + minutes * MINUTE_MS
    }

    /// Has it be so many milliseconds before the token there is may be shown
    /// to nobody new.
    async fn is_as_the_token_ends(&self, before: u64) {
        let vault = self.sanctum.vault();
        let athanor = athanor_kept(&self.sanctum, self.me).await;
        let ends = self.sanctum.store().read(move |tx| {
            let owner = arca::testkit::athanor(tx, athanor);
            Ok::<_, Refusal>(vault.entry(tx, &owner, key())?.unwrap().expires_at)
        });
        let ends = ends.await.unwrap().expect("its provider said");
        self.clock
            .advance_ms(ends - MINUTE_MS - before - self.in_minutes(0));
    }

    fn teller(&self) -> &Teller {
        self.teller.as_ref().expect("it has a teller")
    }

    /// Each process that runs: the epoch it is of and what it was shown.
    pub(super) fn were_shown(&self) -> Vec<(u64, String)> {
        let running = self.backends.running().into_iter();
        let shown = running.map(|(_, it)| (it.of.epoch, it.environment["TOKEN"].clone()));
        shown.collect()
    }

    /// The version of the program whose process was started last.
    async fn version(&self) -> SessionOwner {
        let of = self.backends.running().pop().expect("it runs").1.of;
        SessionOwner {
            athanor: athanor_kept(&self.sanctum, self.me).await,
            server: of.owner.server,
            generation: of.generation,
            epoch: of.epoch,
            boot: self.backends.boot(),
        }
    }

    async fn is_shown(&self, version: &SessionOwner) -> usize {
        let to = Reader::Session(version.clone());
        disclosed(&self.sanctum, to).await.len()
    }

    /// Hands Sanctum every end it is owed.
    async fn hears_of_every_end(&self) {
        while work_ended(&self.sanctum).await.unwrap() != Delivery::Idle {}
    }
}

/// All a program writes goes to the teller in one unbroken run, however it
/// is cut, and what comes back is all anybody sees.
#[tokio::test]
async fn a_credential_cut_in_two_by_what_a_program_writes_is_shown_to_nobody() {
    let home = Home::showing(CredentialKind::ApiKey, shell()).await;
    let session = home.opens("shell").await.unwrap();
    let mut screen = home.watches("shell", session, None).await.unwrap();
    // The service masks the credential as it was handed it. Written another
    // way it is the teller that knows it.
    let (known, encoded) = (secret(1), teller::encoded(1));
    let cut = |text: &str| format!("{}|{}", &text[..9], &text[9..]);
    let typed = format!("it is {} and {} there", cut(&encoded), cut(&known));
    home.types("shell", session, &typed).await.unwrap();
    let whole = "it is [REDACTED] and [REDACTED] there";
    let mut seen = String::new();
    while seen.len() < whole.len() {
        seen.push_str(&shows(&mut screen).await);
    }
    assert_eq!(seen, whole);
    let passed_on = format!("it is {encoded} and [REDACTED] there");
    assert_eq!(home.teller().raw(), passed_on);
    // Whoever reads it from the start is shown the same again, and the
    // teller is asked for nothing more.
    let mut again = home.watches("shell", session, None).await.unwrap();
    assert!(whole.starts_with(&shows(&mut again).await));
    assert_eq!(home.teller().masks(), [1]);
}

/// What cannot be masked is shown to nobody, and is said to be.
#[tokio::test(start_paused = true)]
async fn what_cannot_be_masked_ends_the_session() {
    let home = Home::showing(CredentialKind::ApiKey, shell()).await;
    let session = home.opens("shell").await.unwrap();
    home.teller().is_down(true);
    let mut screen = home.watches("shell", session, None).await.unwrap();
    home.types("shell", session, "ls").await.unwrap();
    let ended = "ended: What it writes cannot be shown safely just now.";
    assert_eq!(shows(&mut screen).await, ended);
}

/// What a session writes is masked for as long as it goes on, and a person has
/// so many of those masks at once. One more waits a while and is told so.
#[tokio::test]
async fn a_person_has_so_many_sessions_masked_at_once() {
    let home = Home::showing(CredentialKind::ApiKey, shell()).await;
    let home = home.with_places(3, 9);
    let says_hello = async |session| {
        let mut screen = home.watches("shell", session, None).await.unwrap();
        home.types("shell", session, "hello").await.unwrap();
        shows(&mut screen).await
    };
    for _ in 0..3 {
        let session = home.opens("shell").await.unwrap();
        assert_eq!(says_hello(session).await, "hello");
    }
    let session = home.opens("shell").await.unwrap();
    // From here only the clock ends its wait.
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    let ended = "ended: Too many programs that use a credential are open. Close one first.";
    assert_eq!(says_hello(session).await, ended);
    assert_eq!(began.elapsed().as_secs(), 10);
    assert_eq!(home.teller().masks(), [1; 3]);
}

/// What a session writes is masked for as long as it goes on and no longer,
/// however much of it nobody read, and whoever still has its screen.
#[tokio::test]
async fn a_session_that_ended_leaves_its_place_at_the_teller() {
    const MANY: u8 = 4;
    let few = |home: Home| home.with_places(3, 3);
    let home = few(Home::showing(CredentialKind::ApiKey, shell()).await);
    let mut screens = Vec::new();
    for nth in 1..=MANY {
        let session = home.opens("shell").await.unwrap();
        let mut screen = home.watches("shell", session, None).await.unwrap();
        home.types("shell", session, "hello").await.unwrap();
        assert_eq!(shows(&mut screen).await, "hello", "the terminal {nth}");
        home.types("shell", session, "goodbye").await.unwrap();
        home.closes("shell", session).await.unwrap();
        screens.push(screen);
    }

    let home = few(Home::showing(CredentialKind::ApiKey, thinker()).await);
    for nth in 1..=MANY {
        let brain = home.thinks(&home.turn(nth, 1), elsewhere(nth)).await;
        brain.expect("a place for it").end().await;
    }

    let home = few(Home::showing(CredentialKind::ApiKey, server::server()).await);
    let told = server::Told::default();
    told.plays(&home);
    home.connects().await.unwrap();
    for nth in 1..=MANY {
        let args = json!({ "do": "leave", "nth": nth });
        assert_eq!(home.uses(args.clone()).await.unwrap(), json!([args]));
    }
}

/// Two who watch one terminal leave in the moment it is closed: one was
/// reading, and the other is given the turn as they go. Neither leaves the
/// session its place at the teller.
#[tokio::test]
async fn a_session_leaves_its_place_whoever_of_its_watchers_goes_last() {
    let home = Home::showing(CredentialKind::ApiKey, shell()).await;
    let home = home.with_places(3, 3);
    for nth in 1..=6 {
        let session = home.opens("shell").await.unwrap();
        let watches = async || home.watches("shell", session, None).await.unwrap();
        let (mut one, mut other) = (watches().await, watches().await);
        home.types("shell", session, "hello").await.unwrap();
        for screen in [&mut one, &mut other] {
            assert_eq!(shows(screen).await, "hello", "the terminal {nth}");
        }
        let (mut reads, mut waits) = (Box::pin(one.next()), Box::pin(other.next()));
        for watcher in [&mut reads, &mut waits] {
            assert!(stops(watcher, 0).await.is_none(), "nothing more is said");
        }
        home.closes("shell", session).await.unwrap();
        drop(reads);
        drop(waits);
    }
}

/// Two sessions of one version were shown an account that is renewed since.
/// What they were shown is forgotten with the last of them, and never what a
/// session opened after them was, however late that is heard of.
#[tokio::test]
async fn what_a_version_of_a_program_was_shown_is_forgotten_with_its_last_session() {
    let home = Home::showing(CredentialKind::Oauth, shell()).await;
    let first = home.opens("shell").await.unwrap();
    let version = home.version().await;
    let second = home.opens("shell").await.unwrap();
    assert_eq!(home.version().await, version);
    renews(&home.sanctum, key()).await;
    home.hears_of_every_end().await;
    let kept = async || sealed(&home.sanctum, home.me).await;
    let both = vec![(key(), 1), (key(), 2)];
    assert_eq!(kept().await.0, both);
    assert_eq!(home.is_shown(&version).await, 1);

    home.closes("shell", first).await.unwrap();
    home.hears_of_every_end().await;
    assert_eq!(kept().await.0, both);
    assert_eq!(home.is_shown(&version).await, 1);
    // The other is masked of it still.
    let mut screen = home.watches("shell", second, None).await.unwrap();
    let encoded = teller::encoded(1);
    home.types("shell", second, &encoded).await.unwrap();
    assert_eq!(shows(&mut screen).await, "[REDACTED]");

    home.closes("shell", second).await.unwrap();
    // Another is opened before anybody hears of that.
    let third = home.opens("shell").await.unwrap();
    let next = home.version().await;
    assert_eq!(next.epoch, version.epoch + 1);
    home.hears_of_every_end().await;
    assert_eq!(home.is_shown(&version).await, 0);
    assert_eq!(home.is_shown(&next).await, 1);
    assert_eq!(kept().await.0, [(key(), 2)]);
    let mut screen = home.watches("shell", third, None).await.unwrap();
    let encoded = teller::encoded(2);
    home.types("shell", third, &encoded).await.unwrap();
    assert_eq!(shows(&mut screen).await, "[REDACTED]");
    // Its person never saw that anything of the program changed.
    assert_eq!(home.lists().await[0]["revision"], 1);

    // One that is removed with its sessions open is over once, too.
    home.deletes("shell").await.unwrap();
    home.hears_of_every_end().await;
    assert_eq!((home.is_shown(&next).await, kept().await.1.len()), (0, 0));
    assert_eq!(home.sanctum.store().parked().await.unwrap(), []);
}

// --- Each session that opens is given leave anew ---

/// Whatever a version runs already, a session that opens is of what its
/// person lets the program have now. A credential that ended is given to
/// nobody, and one they entered anew is not until they confirm the program
/// with it: the program is another version from there on.
#[tokio::test]
async fn a_session_is_opened_only_with_what_its_person_lets_it_have_now() {
    for is_entered_anew in [false, true] {
        let home = Home::showing(CredentialKind::ApiKey, shell()).await;
        let first = home.opens("shell").await.unwrap();
        assert_eq!(home.were_shown(), [(1, secret(1))]);
        if is_entered_anew {
            enters_anew(&home.sanctum, key()).await;
        } else {
            revokes(&home.sanctum, key()).await;
        }
        let no = home.opens("shell").await.unwrap_err();
        assert_eq!(refused(&no), (Class::Forbidden, "definition_not_confirmed"));
        // Nothing was started, and nothing written down. The one that goes on
        // has what it was given, and is its person's to end.
        assert_eq!(home.were_shown(), [(1, secret(1))]);
        assert_eq!(
            home.lists().await[0]["sessions"].as_array().unwrap().len(),
            1
        );
        assert!(home.types("shell", first, "ls").await.is_ok());
        if is_entered_anew {
            let mut changed = shown(shell());
            changed.as_object_mut().unwrap().remove("way");
            changed["seen"] = 1.into();
            home.signs_for(&changed, true).await;
            home.opens("shell").await.unwrap();
            home.backends.until_running(1).await;
            assert_eq!(home.were_shown(), [(2, secret(2))]);
        }
    }
}

/// The home renews an account by itself, and that ends nothing and keeps
/// nothing from being opened. The service has one environment for what is at
/// work, which whatever is opened beside it shares, and nothing newer is said
/// to have been shown to them. Once nothing is at work the next is given what
/// there is by then.
#[tokio::test]
async fn an_account_that_was_renewed_ends_nothing_and_keeps_nothing_from_opening() {
    let home = Home::with_an_account(60, shell()).await;
    let first = home.opens("shell").await.unwrap();
    let version = home.version().await;
    for _ in 0..3 {
        renews(&home.sanctum, key()).await;
    }
    let second = home.opens("shell").await.unwrap();
    assert_eq!(home.were_shown(), [(1, secret(1)), (1, secret(1))]);
    assert_eq!(home.is_shown(&version).await, 1);
    for session in [first, second] {
        assert!(home.types("shell", session, "ls").await.is_ok());
    }
    home.closes("shell", first).await.unwrap();
    home.closes("shell", second).await.unwrap();
    home.opens("shell").await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(4))]);
    // The teller renewed none of it for this.
    assert!(home.teller().renews().is_empty());
}

/// What an account's person authorized anew is another credential, however
/// alike it is: while the last one is at work no session is opened, and the
/// next is given the new one.
#[tokio::test]
async fn an_account_that_was_authorized_anew_waits_for_what_is_at_work() {
    let home = Home::with_an_account(60, shell()).await;
    let first = home.opens("shell").await.unwrap();
    enters_anew(&home.sanctum, key()).await;
    // Renewed after, it is still another than there was.
    renews(&home.sanctum, key()).await;
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(
        refused(&no),
        (Class::Conflict, "program_credential_changed")
    );
    assert!(home.types("shell", first, "ls").await.is_ok());
    assert_eq!(home.were_shown(), [(1, secret(1))]);
    home.closes("shell", first).await.unwrap();
    home.opens("shell").await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(3))]);
}

/// Nothing is started with a token that has run out, or is about to. While
/// something is at work with it that is said, whether or not the account was
/// renewed since, and what is at work goes on. The next that opens has it
/// renewed.
#[tokio::test]
async fn a_token_that_ran_out_is_given_to_nobody_new() {
    for is_renewed in [false, true] {
        let home = Home::with_an_account(60, shell()).await;
        let first = home.opens("shell").await.unwrap();
        if is_renewed {
            renews(&home.sanctum, key()).await;
        }
        // Each opening is some moments after the last.
        home.is_as_the_token_ends(10).await;
        let second = home.opens("shell").await.unwrap();
        home.closes("shell", second).await.unwrap();
        home.clock.advance_ms(10);
        let no = home.opens("shell").await.unwrap_err();
        assert_eq!(
            refused(&no),
            (Class::Conflict, "program_credential_run_out")
        );
        assert!(home.types("shell", first, "ls").await.is_ok());
        assert!(home.teller().renews().is_empty());
        home.closes("shell", first).await.unwrap();
        home.teller().renews_until(Some(home.in_minutes(60)));
        home.opens("shell").await.unwrap();
        home.backends.until_running(1).await;
        let now = if is_renewed { 3 } else { 2 };
        assert_eq!(home.were_shown(), [(2, secret(now))]);
        assert_eq!(home.teller().renews(), [now - 1]);
    }
}

/// An account whose token is about to run out is renewed before a program is
/// shown it, once however many begin, and the program is given what it was
/// renewed to and is masked of that.
#[tokio::test]
async fn an_account_that_is_about_to_run_out_is_renewed_before_a_program_is_shown_it() {
    let home = Home::with_an_account(1, shell()).await;
    home.teller().renews_until(Some(home.in_minutes(60)));
    let (one, other) = tokio::join!(home.opens("shell"), home.opens("shell"));
    let (one, _) = (one.unwrap(), other.unwrap());
    assert_eq!(home.were_shown(), [(1, secret(2)), (1, secret(2))]);
    assert_eq!(home.teller().renews(), [1]);
    let mut screen = home.watches("shell", one, None).await.unwrap();
    let encoded = teller::encoded(2);
    home.types("shell", one, &encoded).await.unwrap();
    assert_eq!(shows(&mut screen).await, "[REDACTED]");
    // It is what the version was given: nothing newer is there for the next.
    home.opens("shell").await.unwrap();
    assert_eq!(home.were_shown().len(), 3);
    assert!(home.were_shown().iter().all(|it| *it == (1, secret(2))));
    assert_eq!(home.teller().renews(), [1]);
}

/// A provider that gives tokens which run out at once is asked for one, and
/// the program starts with that. Nothing shares it: it is as good as run out.
#[tokio::test]
async fn a_token_that_is_never_good_for_long_is_renewed_once_for_a_start() {
    let home = Home::with_an_account(1, shell()).await;
    home.teller().renews_until(Some(home.in_minutes(1)));
    home.opens("shell").await.unwrap();
    assert_eq!(home.were_shown(), [(1, secret(2))]);
    assert_eq!(home.teller().renews(), [1]);
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(
        refused(&no),
        (Class::Conflict, "program_credential_run_out")
    );
}

/// A start is refused where the account is not renewed, in the words a
/// request is refused in. Nothing runs, nothing is left open, and once its
/// person has seen to the account the program starts.
#[tokio::test]
async fn a_program_does_not_start_with_an_account_that_is_not_renewed() {
    let home = Home::with_an_account(1, shell()).await;
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(refused(&no), (Class::SetupRequired, "grant_refused"));
    assert_eq!(home.were_shown(), []);
    let listed = &home.lists().await[0];
    assert_eq!(listed["sessions"], json!([]));
    assert_eq!(listed["ended"][0]["reason"], "It could not be started.");
    home.teller().renews_until(Some(home.in_minutes(60)));
    home.opens("shell").await.unwrap();
    assert_eq!(home.were_shown(), [(2, secret(2))]);
}

/// What a brain of the thread `n` is started with.
pub(super) fn elsewhere(n: u8) -> opus::BrainStart {
    opus::BrainStart {
        thread: brain::thread(n),
        ..starting()
    }
}

/// Has `brain` do its work, and leaves it to rest.
pub(super) async fn rests(mut brain: opus::Brain) {
    assert_eq!(brain.post(saying("p", "Hi.")).await, Ok(BrainPosted::Taken));
    hears(&mut brain).await;
    hears(&mut brain).await;
    assert_eq!(brain.rest().await, None);
}

/// A brain at its work is ended by no renewal, and another thread's thinks
/// beside it with the same. One that rests gives way: the turn that comes
/// back to it is new work as any other, and is given what there is by then,
/// unless something is at work that keeps the program's environment what it
/// is.
#[tokio::test]
async fn a_brain_at_rest_gives_way_to_what_its_person_has_by_now() {
    let home = Home::with_an_account(60, thinker()).await;
    let _speaks = home.speaks();
    let again = |n| opus::BrainStart {
        thread: brain::thread(n),
        ..going_on("session-1", &[])
    };
    let first = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    renews(&home.sanctum, key()).await;
    let other = home.thinks(&home.turn(2, 1), elsewhere(2)).await.unwrap();
    assert_eq!(home.were_shown(), [(1, secret(1)), (1, secret(1))]);
    // The first is at work, so the other goes on as it is.
    let started = home.backends.running()[1].0.clone();
    rests(other).await;
    let other = home.thinks(&home.turn(3, 1), again(2)).await.unwrap();
    assert_eq!(home.backends.running()[1].0, started);
    rests(other).await;
    rests(first).await;
    // Both rest, and the one that is gone on with begins anew.
    let other = home.thinks(&home.turn(4, 1), again(2)).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);
    rests(other).await;

    // One that has what there is goes on with it. Its token runs out, and it
    // gives way though nothing was renewed yet.
    let started = home.backends.running()[0].0.clone();
    let other = home.thinks(&home.turn(5, 1), again(2)).await.unwrap();
    assert_eq!(home.backends.running()[0].0, started);
    home.clock.advance_ms(59 * MINUTE_MS);
    rests(other).await;
    home.teller().renews_until(Some(home.in_minutes(60)));
    let other = home.thinks(&home.turn(6, 1), again(2)).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(3, secret(3))]);
    rests(other).await;

    revokes(&home.sanctum, key()).await;
    let no = home.thinks(&home.turn(7, 1), again(2)).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "definition_not_confirmed");
    home.backends.until_running(0).await;
}

/// A server of tools is one process for whoever uses it. None of them has it
/// use what their person took back, and one whose account was renewed, or
/// whose token has run out, is started again before its next use as soon as
/// nobody waits for it.
#[tokio::test]
async fn a_server_of_tools_is_used_only_with_what_its_person_lets_it_have_now() {
    let home = Home::with_an_account(60, server::server()).await;
    let told = server::Told::default();
    told.plays(&home);
    let _speaks = home.speaks();
    home.connects().await.unwrap();
    home.uses(json!({ "a": 1 })).await.unwrap();
    assert_eq!(home.were_shown(), [(1, secret(1))]);
    {
        // It is at work for somebody.
        let mut waits = Box::pin(home.uses(json!({ "do": "hold" })));
        tokio::select! {
            _ = &mut waits => unreachable!("nothing answers it"),
            () = told.until(|told| told.last()["params"]["arguments"]["do"] == "hold") => {}
        }
        renews(&home.sanctum, key()).await;
        home.uses(json!({ "a": 2 })).await.unwrap();
        assert_eq!(home.were_shown(), [(1, secret(1))]);
    }
    home.uses(json!({ "a": 3 })).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);

    home.clock.advance_ms(59 * MINUTE_MS);
    home.teller().renews_until(Some(home.in_minutes(60)));
    home.uses(json!({ "a": 4 })).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(3, secret(3))]);

    revokes(&home.sanctum, key()).await;
    let before = told.methods().len();
    let no = home.uses(json!({ "a": 5 })).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Forbidden, "definition_not_confirmed"));
    assert_eq!(told.methods().len(), before);
}

/// The process of a server of tools that nobody asks anything is at nothing:
/// it gives way to its program's own terminal, which is given what there is
/// by now. While the terminal is at work the server shares that.
#[tokio::test]
async fn an_idle_server_of_tools_gives_way_to_its_programs_terminal() {
    let home = Home::with_an_account(60, server::server()).await;
    let told = server::Told::default();
    told.plays(&home);
    let _speaks = home.speaks();
    home.connects().await.unwrap();
    home.uses(json!({ "a": 1 })).await.unwrap();
    renews(&home.sanctum, key()).await;
    let terminal = home.opens("tools").await.unwrap();
    assert_eq!(home.version().await.epoch, 2);
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);

    renews(&home.sanctum, key()).await;
    home.uses(json!({ "a": 2 })).await.unwrap();
    home.uses(json!({ "a": 3 })).await.unwrap();
    assert_eq!(home.were_shown(), [(2, secret(2)), (2, secret(2))]);
    assert_eq!(told.greeted(), 2, "it was started once more and goes on");

    home.closes("tools", terminal).await.unwrap();
    home.uses(json!({ "a": 4 })).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(3, secret(3))]);
}
