// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program was shown of its person's vault: given anew to each session
//! that opens, masked in all it writes for as long as a session of its version
//! goes on, and forgotten after.

use arca::Delivery;
use opus::BrainPosted;
use opus::testkit::programs::brain::FakeBrain;
use prima::teller::{CredentialKind, SessionOwner};
use sanctum::testing::{disclosed, renews, revokes, sealed, work_ended};
use sanctum::{Reader, VaultEntry};

use super::brain::{going_on, hears, saying, starting, thinker};
use super::dropped::stops;
use super::teller::secret;
use super::*;

fn key() -> EntryId {
    EntryId::mint(1, [1; 10])
}

/// A program as its person says of it, which is shown the credential.
fn shown(mut program: Value) -> Value {
    program["environment"] = json!([{ "name": "TOKEN",
        "is": { "credential": { "entry": key(), "field": "access_token" } } }]);
    program
}

impl Home {
    /// One whose person keeps a credential of `kind`, and signed for
    /// `program` to be shown it.
    async fn showing(kind: CredentialKind, program: Value) -> Self {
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
            expires_at: None,
        };
        sanctum::testing::store(&home.sanctum, home.me, kind, entry).await;
        home.signs_for(&shown(program), false).await;
        home
    }

    fn teller(&self) -> &Teller {
        self.teller.as_ref().expect("it has a teller")
    }

    /// Each process that runs: the epoch it is of and what it was shown.
    fn were_shown(&self) -> Vec<(u64, String)> {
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
    let says_hello = async |session| {
        let mut screen = home.watches("shell", session, None).await.unwrap();
        home.types("shell", session, "hello").await.unwrap();
        shows(&mut screen).await
    };
    for _ in 0..8 {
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
    assert_eq!(home.teller().masks(), [1; 8]);
}

/// What a session writes is masked for as long as it goes on and no longer,
/// however much of it nobody read, and whoever still has its screen.
#[tokio::test]
async fn a_session_that_ended_leaves_its_place_at_the_teller() {
    const MANY: u8 = 10;
    let home = Home::showing(CredentialKind::ApiKey, shell()).await;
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

    let home = Home::showing(CredentialKind::ApiKey, thinker()).await;
    for nth in 1..=MANY {
        let start = opus::BrainStart {
            thread: brain::thread(nth),
            ..starting()
        };
        let brain = home.thinks(&home.turn(nth, 1), start).await;
        brain.expect("a place for it").end().await;
    }

    let home = Home::showing(CredentialKind::ApiKey, server::server()).await;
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
    for nth in 1..=10 {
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
            renews(&home.sanctum, key()).await;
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

/// The home renews an account by itself. Whoever is at work goes on with what
/// they have, and nobody new is given that: the program goes to its next
/// version as soon as nothing of it is at work.
#[tokio::test]
async fn an_account_that_was_renewed_ends_nothing_that_is_at_work() {
    let home = Home::showing(CredentialKind::Oauth, shell()).await;
    let first = home.opens("shell").await.unwrap();
    renews(&home.sanctum, key()).await;
    let no = home.opens("shell").await.unwrap_err();
    assert_eq!(
        refused(&no),
        (Class::Conflict, "program_credential_renewed")
    );
    assert!(home.types("shell", first, "ls").await.is_ok());
    assert_eq!(home.were_shown(), [(1, secret(1))]);
    home.closes("shell", first).await.unwrap();
    home.opens("shell").await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);
}

/// A brain at its work is not ended by a renewal, and one that rests makes
/// room for the next version. The turn that comes back to one that rests is
/// new work as any other: it is given leave anew.
#[tokio::test]
async fn a_brain_at_rest_is_gone_on_with_only_with_what_it_was_shown() {
    let home = Home::showing(CredentialKind::Oauth, thinker()).await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    renews(&home.sanctum, key()).await;
    let elsewhere = |n: u8| opus::BrainStart {
        thread: brain::thread(n),
        ..starting()
    };
    let no = home
        .thinks(&home.turn(2, 1), elsewhere(2))
        .await
        .unwrap_err();
    assert_eq!(no.reason.as_str(), "program_credential_renewed");
    assert_eq!(brain.post(saying("p", "Hi.")).await, Ok(BrainPosted::Taken));
    hears(&mut brain).await;
    hears(&mut brain).await;
    assert_eq!(brain.rest().await, None);
    let mut other = home.thinks(&home.turn(2, 1), elsewhere(2)).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);
    // The same of the thread's own.
    other.post(saying("q", "Hi.")).await.unwrap();
    hears(&mut other).await;
    hears(&mut other).await;
    assert_eq!(other.rest().await, None);
    let again = |n| opus::BrainStart {
        thread: brain::thread(n),
        ..going_on("session-1", &[])
    };
    let other = home.thinks(&home.turn(3, 1), again(2)).await.unwrap();
    assert_eq!(home.were_shown(), [(2, secret(2))]);
    drop(other);
    home.backends.until_running(0).await;
    let mut last = home.thinks(&home.turn(4, 1), again(2)).await.unwrap();
    last.post(saying("r", "Hi.")).await.unwrap();
    hears(&mut last).await;
    hears(&mut last).await;
    assert_eq!(last.rest().await, None);
    revokes(&home.sanctum, key()).await;
    let no = home.thinks(&home.turn(5, 1), again(2)).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "definition_not_confirmed");
    home.backends.until_running(0).await;
}

/// A server of tools is one process for whoever uses it. None of them has it
/// use what their person took back, and one whose account was renewed is
/// started again as soon as nobody waits for it.
#[tokio::test]
async fn a_server_of_tools_is_used_only_with_what_its_person_lets_it_have_now() {
    let home = Home::showing(CredentialKind::Oauth, server::server()).await;
    let told = server::Told::default();
    told.plays(&home);
    let _speaks = home.speaks();
    home.connects().await.unwrap();
    home.uses(json!({ "a": 1 })).await.unwrap();
    assert_eq!(home.were_shown(), [(1, secret(1))]);
    renews(&home.sanctum, key()).await;
    home.uses(json!({ "a": 2 })).await.unwrap();
    home.backends.until_running(1).await;
    assert_eq!(home.were_shown(), [(2, secret(2))]);
    revokes(&home.sanctum, key()).await;
    let before = told.methods().len();
    let no = home.uses(json!({ "a": 3 })).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Forbidden, "definition_not_confirmed"));
    assert_eq!(told.methods().len(), before);
}
