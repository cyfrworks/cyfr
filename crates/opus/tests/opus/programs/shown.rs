// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program was shown of its person's vault: masked in all it writes
//! for as long as a session of its version goes on, and forgotten after.

use std::time::Duration;

use arca::Delivery;
use prima::teller::{CredentialKind, Frame, Recipient, SessionOwner};
use sanctum::testing::{disclosed, renews, sealed, work_ended};
use sanctum::{Reader, VaultEntry};

use super::*;

const SECRET: &str = "sk-canary-0123456789";

fn key() -> EntryId {
    EntryId::mint(1, [1; 10])
}

impl Home {
    /// One whose program writes what it is told, and is shown a credential.
    async fn showing() -> Self {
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
        let entry = VaultEntry {
            entry: key(),
            revision: 1,
            name: "GitHub".to_owned(),
            destination: definitions::destination(),
            disclosable: true,
            live: true,
        };
        // An account's: its tokens are renewed with nobody asked.
        sanctum::testing::store(&home.sanctum, home.me, CredentialKind::Oauth, entry).await;
        let mut program = shell();
        program["environment"] = json!([{ "name": "TOKEN",
            "is": { "credential": { "entry": key(), "field": "access_token" } } }]);
        home.signs_for(&program, false).await;
        home.shows_next("shell", SECRET).await;
        home
    }

    /// Whoever the teller sealed the program's environment for last.
    fn shown_last(&self) -> Recipient {
        let asked = self.custody.asked().into_iter().rev();
        let mut to = asked.filter_map(|(job, _)| match job {
            Job::Disclose { to, .. } => Some(to),
            _ => None,
        });
        to.next().expect("the teller was asked")
    }

    /// The teller seals the credential for the version of the program after
    /// the last one it did.
    fn shows_the_next_version(&self) {
        let mut to = self.shown_last();
        let Recipient::Session { owner, .. } = &mut to else {
            panic!("it is shown to a session");
        };
        owner.epoch += 1;
        let environment = json!({ "program": { "TOKEN": SECRET } }).to_string();
        let sealed = to.seal(environment.as_bytes(), &[6; 12]).unwrap();
        let custody = self.custody.clone();
        drop(custody.answers(Ok(Answer::Disclosed { sealed })));
    }

    /// The teller answers the next mask with these pieces.
    fn masks_so(&self, pieces: &[&str]) {
        let pieces = pieces.iter().map(|it| it.as_bytes().to_vec()).collect();
        drop(
            self.custody
                .clone()
                .answers_with(Ok(Answer::Masking), pieces),
        );
    }

    /// The version of the session that was opened last.
    fn version(&self) -> SessionOwner {
        let of = &self.backends.running().pop().expect("it runs").1.of;
        let Recipient::Session { owner, .. } = self.shown_last() else {
            panic!("it is shown to a session");
        };
        assert_eq!(of.epoch, owner.epoch);
        owner
    }

    async fn is_shown(&self, version: &SessionOwner) -> usize {
        let to = Reader::Session(version.clone());
        disclosed(&self.sanctum, to).await.len()
    }

    /// Hands Sanctum every end it is owed.
    async fn hears_of_every_end(&self) {
        while work_ended(&self.sanctum).await.unwrap() != Delivery::Idle {}
    }

    fn masks(&self) -> Vec<usize> {
        let asked = self.custody.asked().into_iter();
        let masks = asked.filter_map(|(job, _)| match job {
            Job::Mask { disclosed, .. } => Some(disclosed.len()),
            _ => None,
        });
        masks.collect()
    }
}

/// All a program writes goes to the teller in one unbroken run, however it
/// is cut, and what comes back is all anybody sees. The service masks what
/// it was handed before that: here the program writes a token it was never
/// told of, too.
#[tokio::test]
async fn a_credential_cut_in_two_by_what_a_program_writes_is_shown_to_nobody() {
    let home = Home::showing().await;
    let session = home.opens("shell").await.unwrap();
    home.masks_so(&["it is [REDACTED]", " there"]);
    let token = "sk-renewed-9876543210";
    let mut screen = home.watches("shell", session, None).await.unwrap();
    let cut = |text: &str| format!("{}|{}", &text[..9], &text[9..]);
    let typed = format!("it is {} and {} there", cut(token), cut(SECRET));
    home.types("shell", session, &typed).await.unwrap();
    assert_eq!(shows(&mut screen).await, "it is [REDACTED]");
    assert_eq!(shows(&mut screen).await, " there");
    // Whoever reads it from the start is shown the same again, and the
    // teller is asked for nothing more.
    let mut again = home.watches("shell", session, None).await.unwrap();
    assert_eq!(shows(&mut again).await, "it is [REDACTED]");
    assert_eq!(home.masks(), [1]);
    // It is passed on as somebody reads.
    let to_the_teller = || {
        let heard = home.custody.heard().into_iter();
        let heard = heard.flat_map(|it| match it {
            Frame::Data(bytes) => bytes,
            Frame::Control(_) => Vec::new(),
        });
        String::from_utf8(heard.collect()).unwrap()
    };
    while !to_the_teller().ends_with(" there") {
        let more = tokio::time::timeout(Duration::from_millis(100), screen.next());
        assert!(more.await.is_err(), "nothing else is shown");
    }
    let passed_on = format!("it is {token} and [REDACTED] there");
    assert_eq!(to_the_teller(), passed_on);
}

/// What cannot be masked is shown to nobody, and is said to be.
#[tokio::test(start_paused = true)]
async fn what_cannot_be_masked_ends_the_session() {
    let home = Home::showing().await;
    let session = home.opens("shell").await.unwrap();
    let mut screen = home.watches("shell", session, None).await.unwrap();
    home.types("shell", session, SECRET).await.unwrap();
    let ended = "ended: What it writes cannot be shown safely just now.";
    assert_eq!(shows(&mut screen).await, ended);
}

/// What a session writes is masked for as long as it goes on, and a person has
/// so many of those masks at once. One more waits a while and is told so.
#[tokio::test(start_paused = true)]
async fn a_person_has_so_many_sessions_masked_at_once() {
    let home = Home::showing().await;
    let opens = async |masked: &str| {
        let said = Answer::Masking;
        let begun = Some((said, vec![masked.as_bytes().to_vec()]));
        drop(home.custody.clone().stalls(begun));
        let session = home.opens("shell").await.unwrap();
        let mut screen = home.watches("shell", session, None).await.unwrap();
        home.types("shell", session, "hello").await.unwrap();
        shows(&mut screen).await
    };
    for _ in 0..8 {
        assert_eq!(opens("masked").await, "masked");
    }
    let began = tokio::time::Instant::now();
    let ended = "ended: Too many programs that use a credential are open. Close one first.";
    assert_eq!(opens("masked").await, ended);
    assert_eq!(began.elapsed(), Duration::from_secs(10));
    assert_eq!(home.masks().len(), 8);
}

/// Two sessions of one version were shown a credential that is replaced
/// since. What they were shown is forgotten with the last of them, and never
/// what a session opened after them was, however late that is heard of.
#[tokio::test]
async fn what_a_version_of_a_program_was_shown_is_forgotten_with_its_last_session() {
    let home = Home::showing().await;
    let first = home.opens("shell").await.unwrap();
    let version = home.version();
    let second = home.opens("shell").await.unwrap();
    assert_eq!(home.version(), version);
    renews(&home.sanctum, key()).await;
    home.hears_of_every_end().await;
    let kept = async || sealed(&home.sanctum, home.me).await;
    let both = vec![(key(), 1), (key(), 2)];
    assert_eq!(
        (kept().await.0, home.is_shown(&version).await),
        (both.clone(), 1)
    );

    home.closes("shell", first).await.unwrap();
    home.hears_of_every_end().await;
    assert_eq!((kept().await.0, home.is_shown(&version).await), (both, 1));
    // The other is masked of it still.
    home.masks_so(&["[REDACTED]"]);
    let mut screen = home.watches("shell", second, None).await.unwrap();
    home.types("shell", second, SECRET).await.unwrap();
    assert_eq!(shows(&mut screen).await, "[REDACTED]");
    assert_eq!(home.masks(), [1]);

    home.closes("shell", second).await.unwrap();
    // Another is opened before anybody hears of that.
    home.shows_the_next_version();
    let third = home.opens("shell").await.unwrap();
    let next = home.version();
    assert_eq!(next.epoch, version.epoch + 1);
    home.hears_of_every_end().await;
    assert_eq!(home.is_shown(&version).await, 0);
    assert_eq!(home.is_shown(&next).await, 1);
    assert_eq!(kept().await.0, [(key(), 2)]);
    home.masks_so(&["[REDACTED]"]);
    let mut screen = home.watches("shell", third, None).await.unwrap();
    home.types("shell", third, SECRET).await.unwrap();
    assert_eq!(shows(&mut screen).await, "[REDACTED]");
    assert_eq!(home.masks(), [1, 1]);
    // Its person never saw that anything of the program changed.
    assert_eq!(home.lists().await[0]["revision"], 1);

    // One that is removed with its sessions open is over once, too.
    home.deletes("shell").await.unwrap();
    home.hears_of_every_end().await;
    assert_eq!((home.is_shown(&next).await, kept().await.1.len()), (0, 0));
    assert_eq!(home.sanctum.store().parked().await.unwrap(), []);
}
