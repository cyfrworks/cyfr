// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The scrolls a person uses, on their way to the programs that load them.

use compendium::testkit::{scroll, uses};
use opus::testkit::locus::backends::{Code, Operation};
use opus::testkit::programs::brain::FakeBrain;
use prima::EntryRef;
use prima::digest::Digest;

use super::*;
use crate::support::{Folder, seed};

const COMMAND: &str = "cyfr-claude-code";
/// A file of a scroll: its path, and what it says.
type Written = (&'static str, &'static str);
pub(super) const SKILL: Written = ("SKILL.md", "# Sums\nAdd them.");
const TOOL: Written = ("bin/run.sh", "#!/bin/sh\necho 3");
const NOTE: Written = ("skills/note/SKILL.md", "# Note\nWrite it down.");
const SUMS: &str = "s:local.sums:1.0.0";

impl Home {
    /// Its person uses these scrolls from here on, each of these files, and no
    /// others.
    pub(super) async fn has_scrolls(&self, scrolls: &[(&str, &[Written])]) {
        let scrolls = scrolls.iter().map(|(named, files)| {
            let files = files.iter().map(|(path, text)| (*path, text.as_bytes()));
            scroll(&EntryRef::parse(named).unwrap(), &files.collect::<Vec<_>>())
        });
        let scrolls: Vec<_> = scrolls.collect();
        let athanor = match &self.lease {
            Some(_) => athanor_kept(&self.sanctum, self.me).await,
            None => self.athanor(),
        };
        uses(&self.compendium, athanor, &scrolls).await.unwrap();
    }

    /// One whose person has a program that loads what they use.
    async fn that_loads(self) -> Self {
        FakeBrain::plays(&self.backends, COMMAND);
        self.creates(&thinker()).await.unwrap();
        self
    }

    /// The same, who uses a scroll of two files, one of which is run.
    async fn with_a_scroll() -> Self {
        let home = Self::open().await.that_loads().await;
        home.has_scrolls(&[(SUMS, &[SKILL, TOOL])]).await;
        home
    }

    /// Opens the program at its terminal, and answers the set it has.
    async fn opens_with_scrolls(&self) -> Option<Digest> {
        self.opens("thinker").await.unwrap();
        self.backends.running().pop().unwrap().1.packs
    }

    fn archive(&self, name: Digest) -> Vec<u8> {
        let athanor = self.athanor().to_string();
        self.backends.packs(&athanor, name).expect("they are held")
    }
}

fn thinker() -> Value {
    json!({ "program": "thinker", "way": "brain", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } } })
}

/// How often `part` is in `whole`.
fn found(whole: &[u8], part: &str) -> usize {
    let part = part.as_bytes();
    whole.windows(part.len()).filter(|it| *it == part).count()
}

#[tokio::test]
async fn a_person_s_scrolls_are_handed_over_once_and_seen_by_each_of_their_programs() {
    let home = Home::with_a_scroll().await;
    let first = home.opens_with_scrolls().await.expect("it has a set");
    let archive = home.archive(first);
    for (_, text) in [SKILL, TOOL] {
        assert_eq!(found(&archive, text), 1, "{text}");
    }
    // Each is named where it is listed, and again where it is.
    for path in ["sums/SKILL.md", "sums/bin/run.sh"] {
        assert_eq!(found(&archive, path), 2, "{path}");
    }
    let run = r#""path":"sums/bin/run.sh","#;
    let manifest = String::from_utf8_lossy(&archive);
    let (_, run) = manifest.split_once(run).expect("it is listed");
    let (run, _) = run.split_once('}').unwrap();
    assert!(run.ends_with(r#""executable":true"#), "{run}");
    // The service has them, and is handed none of it again.
    home.backends.refuses(Operation::PacksPut, Code::Capacity);
    assert_eq!(home.opens_with_scrolls().await, Some(first));

    // Another set is another name, and needs another handing over. A scroll
    // is found by its name, below its publisher's where that is another.
    let other = "s:example.com.sums:1.0.0";
    home.has_scrolls(&[("s:local.sums:1.1.0", &[SKILL]), (other, &[NOTE])])
        .await;
    let no = home.opens("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "program_no_room"));
    let second = home.opens_with_scrolls().await.expect("it has a set");
    assert_ne!(second, first);
    let archive = home.archive(second);
    for path in ["sums/SKILL.md", "example.com.sums/skills/note/SKILL.md"] {
        let listed = format!("\"{path}\"");
        assert_eq!(found(&archive, &listed), 1, "{path}");
    }
    let texts = [SKILL, NOTE, TOOL].map(|(_, text)| found(&archive, text));
    assert_eq!(texts, [1, 1, 0]);
    // What they use no more is not there.
    home.has_scrolls(&[]).await;
    let none = home.opens_with_scrolls().await.expect("it has a set");
    assert_eq!(found(&home.archive(none), "SKILL.md"), 0);
}

/// The scroll that ships is a set a program is given, and it is given every
/// file of it.
#[tokio::test]
async fn a_program_is_given_the_whole_scroll_that_ships() {
    let home = Home::open().await.that_loads().await;
    let shipped = compendium::Shipped::all(&seed()).unwrap();
    let scrolls = shipped.into_iter().filter(|it| it.entry().name() == "cyfr");
    let scrolls: Vec<_> = scrolls.collect();
    assert_eq!(scrolls.len(), 1);
    uses(&home.compendium, home.athanor(), &scrolls)
        .await
        .unwrap();
    let folder = seed().join("entries/local/s/cyfr/1.0.0");
    let name = home.opens_with_scrolls().await.expect("it has a set");
    let archive = home.archive(name);
    let holds = |part: &[u8]| archive.windows(part.len()).any(|it| it == part);
    let (mut folders, mut files) = (vec![folder.clone()], 0);
    while let Some(within) = folders.pop() {
        for item in std::fs::read_dir(within).unwrap() {
            let path = item.unwrap().path();
            if path.is_dir() {
                folders.push(path);
                continue;
            }
            let named = path.strip_prefix(&folder).unwrap().to_str().unwrap();
            // What an entry says of itself is no file of its pack.
            let is_given = named != compendium::MANIFEST;
            let listed = format!("\"cyfr/{named}\"");
            assert_eq!(holds(listed.as_bytes()), is_given, "{named}");
            assert_eq!(holds(&std::fs::read(&path).unwrap()), is_given, "{named}");
            files += usize::from(is_given);
        }
    }
    assert!(files > 10, "{files}");
}

/// Nobody's programs are given what another person uses.
#[tokio::test]
async fn a_program_is_given_the_scrolls_of_its_own_person_alone() {
    let home = Home::open().await.that_loads().await;
    let theirs = athanor_of(people().seated[1]);
    let named = EntryRef::parse(SUMS).unwrap();
    let scroll = scroll(&named, &[(SKILL.0, SKILL.1.as_bytes())]);
    uses(&home.compendium, theirs, &[scroll]).await.unwrap();
    let mine = home.opens_with_scrolls().await.expect("it has a set");
    assert_eq!(found(&home.archive(mine), "SKILL.md"), 0);
}

/// Another start hands over the same ones just now, and is waited for.
#[tokio::test(start_paused = true)]
async fn scrolls_that_another_start_hands_over_are_waited_for() {
    let home = Home::with_a_scroll().await;
    for _ in 0..3 {
        home.backends.refuses(Operation::PacksHold, Code::PacksBusy);
    }
    let _speaks = home.speaks();
    let since = tokio::time::Instant::now();
    assert!(home.opens_with_scrolls().await.is_some());
    assert!(since.elapsed() >= std::time::Duration::from_millis(1_500));
}

/// A scroll that is gone was removed since its row was read: what its person
/// uses now is what the program has.
#[tokio::test]
async fn scrolls_that_change_as_they_are_read_are_read_again() {
    let home = Home::with_a_scroll().await;
    home.backends.holds(Operation::PacksHold);
    let changes = async {
        home.backends.until_heard(Operation::PacksHold).await;
        home.has_scrolls(&[("s:local.notes:1.0.0", &[NOTE])]).await;
        home.backends.lets_go(Operation::PacksHold);
    };
    let (name, ()) = tokio::join!(home.opens_with_scrolls(), changes);
    let archive = home.archive(name.expect("it has a set"));
    let texts = [SKILL, TOOL, NOTE].map(|(_, text)| found(&archive, text));
    assert_eq!(texts, [0, 0, 1]);
}

/// One that is never there leaves the program unstarted, however often its row
/// is read.
#[tokio::test]
async fn a_program_is_not_run_without_a_scroll_that_is_in_use() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    FakeBrain::plays(&backends, COMMAND);
    let at = backends.endpoint();
    let home = Home::within(&folder, backends, at).await;
    home.signs_for(&thinker(), false).await;
    home.has_scrolls(&[(SUMS, &[SKILL])]).await;
    let backends = home.gives_up().await;
    let at = backends.endpoint();
    let gone = "UPDATE blobs SET state = 'dropping'";
    arca::testkit::by_hand(&folder, gone);
    let home = Home::within(&folder, backends, at).await;
    let no = home.opens("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "packs_not_ready"));
    assert!(home.backends.running().is_empty());
}
