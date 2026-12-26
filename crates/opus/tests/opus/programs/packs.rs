// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's packs on their way to the programs that load them.

use std::sync::Mutex;

use arca::{AthanorGrant, BlobRef, ReadTx};
use opus::PackMount;
use opus::ops::{FileHandlers, FileWrite};
use opus::testkit::locus::backends::{Code, Operation};
use opus::testkit::programs::brain::FakeBrain;
use prima::ScopeId;
use prima::digest::Digest;

use super::*;

const COMMAND: &str = "cyfr-claude-code";
pub(super) const SKILL: &str = "# Sums\nAdd them.";
const TOOL: &str = "#!/bin/sh\necho 3";

/// The packs of whoever asks: the next of these sets each time, and the last
/// of them from then on.
#[derive(Default)]
pub(super) struct Kept(Mutex<Vec<Vec<PackMount>>>);

impl Kept {
    /// They are these from here on.
    pub(super) fn has(&self, set: Vec<PackMount>) {
        *self.0.lock().unwrap() = vec![set];
    }
}

impl PackSource for Kept {
    fn packs<'x>(
        &self,
        _tx: &ReadTx<'x>,
        _grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal> {
        let mut sets = self.0.lock().unwrap();
        Ok(if sets.len() > 1 {
            sets.remove(0)
        } else {
            sets.first().cloned().unwrap_or_default()
        })
    }
}

/// `text` as a file of a pack at `path`.
fn mount(of: AthanorId, path: &str, text: &str) -> PackMount {
    PackMount {
        path: path.to_owned(),
        blob: BlobRef {
            scope: ScopeId::Athanor(of),
            digest: Digest::of(text.as_bytes()),
            size: text.len() as u64,
        },
    }
}

impl Home {
    pub(super) fn mounts(&self, path: &str, text: &str) -> PackMount {
        mount(self.athanor(), path, text)
    }

    /// Its person keeps the files of their packs.
    pub(super) async fn with_files(&self) {
        let home = self;
        for (path, text) in [("data/skill.md", SKILL), ("data/tool.sh", TOOL)] {
            let first = home.opus.clone();
            let args = json!({ "path": path, "content": { "text": text } });
            let written = home.sanctum.gate().answer::<FileWrite>(
                &home.who,
                raw(&args),
                |call| Box::pin(async move { FileHandlers::write(&*first, call).await }),
                sanctum::unrepeatable,
            );
            written.await.unwrap();
        }
    }

    /// One whose person has packs.
    async fn with_packs() -> (Self, Arc<Kept>) {
        let kept = Arc::new(Kept::default());
        let home = Self::with(kept.clone()).await;
        FakeBrain::plays(&home.backends, COMMAND);
        home.with_files().await;
        let program = json!({ "program": "thinker", "way": "brain", "command": COMMAND,
            "folder": { "kept": { "megabytes": 64 } } });
        home.creates(&program).await.unwrap();
        *kept.0.lock().unwrap() = vec![vec![
            mount(home.athanor(), "sums/SKILL.md", SKILL),
            mount(home.athanor(), "sums/run.sh", TOOL),
        ]];
        (home, kept)
    }

    /// Opens the program at its terminal, and answers the packs it has.
    async fn opens_with_packs(&self) -> Option<Digest> {
        self.opens("thinker").await.unwrap();
        self.backends.running().pop().unwrap().1.packs
    }

    fn archive(&self, name: Digest) -> Vec<u8> {
        let athanor = self.athanor().to_string();
        self.backends.packs(&athanor, name).expect("they are held")
    }
}

/// How often `part` is in `whole`.
fn found(whole: &[u8], part: &str) -> usize {
    let part = part.as_bytes();
    whole.windows(part.len()).filter(|it| *it == part).count()
}

#[tokio::test]
async fn a_person_s_packs_are_handed_over_once_and_seen_by_each_of_their_programs() {
    let (home, kept) = Home::with_packs().await;
    let first = home.opens_with_packs().await.expect("it has packs");
    let archive = home.archive(first);
    for part in [SKILL, TOOL] {
        assert_eq!(found(&archive, part), 1, "{part}");
    }
    // Each is named where it is listed, and again where it is.
    for path in ["sums/SKILL.md", "sums/run.sh"] {
        assert_eq!(found(&archive, path), 2, "{path}");
    }
    // The service has them, and is handed none of it again.
    home.backends.refuses(Operation::PacksPut, Code::Capacity);
    assert_eq!(home.opens_with_packs().await, Some(first));
    // Another set is another name, and needs another handing over.
    let one = mount(home.athanor(), "sums/SKILL.md", SKILL);
    *kept.0.lock().unwrap() = vec![vec![one]];
    let no = home.opens("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "program_no_room"));
    let second = home.opens_with_packs().await.expect("it has packs");
    assert_ne!(second, first);
    assert_eq!(found(&home.archive(second), TOOL), 0);
}

/// Another start hands over the same ones just now, and is waited for.
#[tokio::test(start_paused = true)]
async fn packs_that_another_start_hands_over_are_waited_for() {
    let (home, _) = Home::with_packs().await;
    for _ in 0..3 {
        home.backends.refuses(Operation::PacksHold, Code::PacksBusy);
    }
    let _speaks = home.speaks();
    let since = tokio::time::Instant::now();
    assert!(home.opens_with_packs().await.is_some());
    assert!(since.elapsed() >= std::time::Duration::from_millis(1_500));
}

/// A file that is gone was of a pack that was changed since: what the packs
/// are now is what the program has.
#[tokio::test]
async fn packs_that_change_as_they_are_read_are_read_again() {
    let (home, kept) = Home::with_packs().await;
    let of = home.athanor();
    let gone = vec![mount(of, "sums/SKILL.md", "It was changed.")];
    let now = vec![mount(of, "sums/SKILL.md", SKILL)];
    *kept.0.lock().unwrap() = vec![gone.clone(), now];
    let name = home.opens_with_packs().await.expect("it has packs");
    assert_eq!(found(&home.archive(name), SKILL), 1);
    // One that is never there is not run without its packs.
    *kept.0.lock().unwrap() = vec![gone];
    let no = home.opens("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "packs_not_ready"));
    // Neither are packs that are no set.
    *kept.0.lock().unwrap() = vec![vec![mount(of, "../out", SKILL)]];
    let no = home.opens("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "packs_too_large"));
    assert_eq!(home.backends.running().len(), 1);
}
