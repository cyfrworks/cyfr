// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What whoever is answered of a file has read by it, as the Gate says it:
//! a turn repeats nothing in a shared thread that it does not count.

use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{CardId, OfferId, Operation, ScopeSet, SharedThreadId};
use sanctum::ops::system::Verdict;
use sanctum::testing::{athanor_of, by_device};
use sanctum::{Admitted, Caller, Clearance, Outcome, RawCall, Said};

use super::*;
use crate::files::home::{Home, home, live_home};
use crate::ops::file::Content;
use crate::ops::{
    FileAccept, FileAcceptArgs, FileDecline, FileDeclineArgs, FileDeleteArgs, FileHandlers,
    FileListArgs, FileMoveArgs, FileOffer, FileOfferArgs, FileOffers, FileOffersArgs, FileReadArgs,
    FileWithdraw, FileWithdrawArgs,
};

/// How Opus answers one operation of the family.
type Handler<O> =
    fn(Opus, Admitted<O>) -> BoxFuture<'static, Result<<O as Operation>::Answer, Refusal>>;

macro_rules! handler {
    ($named:ident) => {
        |opus, call| Box::pin(async move { FileHandlers::$named(&opus, call).await })
    };
}

impl Home {
    async fn answers<O: Operation>(
        &self,
        caller: &Caller,
        args: &O::Args,
        handler: Handler<O>,
    ) -> Outcome
    where
        O::Args: serde::Serialize,
    {
        let (gate, opus) = (self.opus.sanctum.gate(), self.opus.clone());
        let raw = RawCall::of(args).unwrap();
        let first = move |call| handler(opus, call);
        gate.answer::<O>(caller, raw, first, sanctum::unrepeatable)
            .await
    }

    /// What `caller` has read once they are answered.
    async fn has_read<O: Operation>(
        &self,
        caller: &Caller,
        args: &O::Args,
        handler: Handler<O>,
    ) -> ScopeSet
    where
        O::Args: serde::Serialize,
    {
        let answered = self.answers::<O>(caller, args, handler).await;
        answered.unwrap_or_else(|why| panic!("{why}")).read
    }

    /// Whether whoever has read all of `read` is let say something of it in
    /// the thread before their person is asked.
    async fn says_in_the_thread(&self, caller: &Caller, read: ScopeSet) -> bool {
        let args = FileOffersArgs {
            thread: self.thread,
            before: None,
        };
        let call = self.call_as::<FileOffers>(caller, &args).await;
        let said = self.opus.sanctum.store().write(Lane::Normal, {
            let (sanctum, thread) = (self.opus.sanctum.clone(), self.thread);
            move |tx| {
                let said = Said {
                    by: call.actor(),
                    fence: Generation::FIRST,
                    manifest: Digest::of(b"its person's Aqua"),
                    read_scopes: read,
                    digest: Digest::of(b"divorce-papers.pdf"),
                };
                let rows = tx.shared(&call.seat(tx, thread)?);
                let cleared = sanctum.flow().clear(&rows, &said)?;
                Ok::<_, Refusal>(matches!(cleared, Clearance::Cleared(_)))
            }
        });
        said.await.unwrap()
    }
}

fn elsewhere(n: u8) -> ScopeId {
    ScopeId::Shared(SharedThreadId::mint(1, [n; 10]))
}

fn all(scopes: &[ScopeId]) -> ScopeSet {
    scopes.iter().copied().collect()
}

const TEN: &[u8] = b"ten bytes.";

/// A home whose sender has files that runs of theirs wrote once they had
/// read elsewhere, and one of their own beside them.
async fn written_from_elsewhere() -> (Home, [ScopeId; 3]) {
    let home = home();
    let (me, own) = (home.sender, ScopeId::Athanor(athanor_of(home.sender)));
    let [studio, pair] = [7, 8].map(elsewhere);
    home.puts_from(me, "data/in/a.txt", TEN, all(&[studio]))
        .await;
    home.puts_from(me, "data/in/deep/b.txt", TEN, all(&[pair]))
        .await;
    home.puts(me, "data/mine.txt", TEN).await;
    (home, [own, studio, pair])
}

fn path(path: &str) -> String {
    path.to_owned()
}

#[tokio::test]
async fn whoever_reads_a_file_has_read_what_it_drew_on() {
    let (home, [own, studio, pair]) = written_from_elsewhere().await;
    let turn = home.turn(home.sender);
    for (file, read) in [
        ("data/in/a.txt", &[own, studio][..]),
        ("data/in/deep/b.txt", &[own, pair]),
        ("data/mine.txt", &[own]),
    ] {
        let args = FileReadArgs {
            path: path(file),
            from: None,
        };
        let has = home.has_read::<FileRead>(&turn, &args, handler!(read));
        assert_eq!(has.await, all(read), "{file}");
    }
}

/// A run names what it writes, so a name says something of what the run had
/// read, and so does that there is one. A folder is there by a file in it.
#[tokio::test]
async fn whoever_is_told_of_a_file_has_read_what_it_drew_on() {
    let (home, [own, studio, pair]) = written_from_elsewhere().await;
    let turn = home.turn(home.sender);
    for (folder, after, read) in [
        ("data/in/", None, &[own, studio, pair][..]),
        ("data/in/", Some("a.txt"), &[own, pair]),
        ("data/in/", Some("deep/"), &[own]),
        ("data/", None, &[own, studio]),
        ("data/", Some("in/"), &[own]),
        ("data/none/", None, &[own]),
    ] {
        let args = FileListArgs {
            folder: path(folder),
            after: after.map(str::to_owned),
        };
        let has = home.has_read::<FileList>(&turn, &args, handler!(list));
        assert_eq!(has.await, all(read), "{folder} after {after:?}");
    }

    let moves = async |from: &str, to: &str| {
        let args = FileMoveArgs {
            path: path(from),
            to: path(to),
        };
        home.has_read::<FileMove>(&turn, &args, handler!(r#move))
            .await
    };
    let moved = moves("data/in/", "data/out/").await;
    assert_eq!(moved, all(&[own, studio, pair]));
    let moved = moves("data/out/a.txt", "data/b.txt").await;
    assert_eq!(moved, all(&[own, studio]));
    assert_eq!(moves("data/mine.txt", "data/c.txt").await, all(&[own]));

    let deletes = async |named: &str| {
        let args = FileDeleteArgs {
            path: path(named),
            seen: None,
        };
        home.has_read::<FileDelete>(&turn, &args, handler!(delete))
            .await
    };
    assert_eq!(deletes("data/b.txt").await, all(&[own, studio]));
    assert_eq!(deletes("data/b.txt").await, all(&[own]));
    assert_eq!(deletes("data/out/").await, all(&[own, pair]));
    assert_eq!(deletes("data/c.txt").await, all(&[own]));
}

/// A turn that is told its person is asked whether something may go is told
/// that it is there. One that asks to write is told nothing of what is.
#[tokio::test]
async fn whoever_has_their_person_asked_of_a_file_has_read_that_it_is_there() {
    let home = live_home().await;
    let (me, own) = (home.sender, ScopeId::Athanor(athanor_of(home.sender)));
    let [studio, pair] = [7, 8].map(elsewhere);
    home.puts_from(me, "data/in/a.txt", TEN, all(&[studio]))
        .await;
    home.puts_from(me, "data/in/deep/b.txt", TEN, all(&[pair]))
        .await;
    let turn = home.turn(me);
    for (named, read) in [
        ("data/in/a.txt", &[own, studio][..]),
        ("data/in/", &[own, studio, pair]),
    ] {
        let to = if named.ends_with('/') {
            "data/out/"
        } else {
            "data/b.txt"
        };
        let args = FileMoveArgs {
            path: path(named),
            to: path(to),
        };
        let moved = home
            .answers::<FileMove>(&turn, &args, handler!(r#move))
            .await;
        let args = FileDeleteArgs {
            path: path(named),
            seen: None,
        };
        let deleted = home
            .answers::<FileDelete>(&turn, &args, handler!(delete))
            .await;
        for asked in [moved.unwrap(), deleted.unwrap()] {
            assert!(asked.get().contains("asked"));
            assert_eq!(asked.read, all(read), "{named}");
        }
    }
    let args = FileWriteArgs {
        path: path("data/in/a.txt"),
        content: Content::Text("another".to_owned()),
        seen: None,
        behind: None,
    };
    let asked = home
        .answers::<FileWrite>(&turn, &args, handler!(write))
        .await
        .unwrap();
    assert!(asked.get().contains("asked"));
    assert_eq!(asked.read, all(&[own]));
}

/// A write that finds its bytes there says what the file has, and one that
/// finds another file how that stands. One that is made says nothing of what
/// was there before it.
#[tokio::test]
async fn whoever_writes_a_file_has_read_what_is_said_of_it() {
    let (home, [own, studio, _]) = written_from_elsewhere().await;
    let turn = home.turn(home.sender);
    let writes = async |text: &str, seen: Option<u64>, behind: Option<u64>| {
        let args = FileWriteArgs {
            path: path("data/in/a.txt"),
            content: Content::Text(text.to_owned()),
            seen,
            behind,
        };
        home.has_read::<FileWrite>(&turn, &args, handler!(write))
            .await
    };
    let its = all(&[own, studio]);
    assert_eq!(writes("ten bytes.", None, None).await, its, "it is there");
    assert_eq!(writes("another", Some(9), None).await, its, "it changed");
    assert_eq!(writes("bytes.", None, Some(4)).await, its, "it ends in it");
    assert_eq!(writes("another", None, Some(4)).await, its, "it does not");
    assert_eq!(writes(" More.", None, Some(10)).await, its, "it goes on");
    let whole = writes("another", None, None).await;
    assert_eq!(whole, all(&[own]), "nothing is left of it");
    assert_eq!(writes("another", None, None).await, all(&[own]));
}

/// What a turn writes was written from all it had read by then, and whoever
/// reads the file has read that too: a file is no way to have it said in a
/// thread unasked.
#[tokio::test]
async fn a_file_a_turn_writes_drew_on_all_the_turn_had_read() {
    let home = live_home().await;
    let me = home.sender;
    let own = ScopeId::Athanor(athanor_of(me));
    let [studio, pair] = [7, 8].map(elsewhere);
    let turn = home.turn(me);
    let writes = async |who: &Caller, text: &str, behind: Option<u64>| {
        let args = FileWriteArgs {
            path: path("data/notes.txt"),
            content: Content::Text(text.to_owned()),
            seen: None,
            behind,
        };
        let answered = home.answers::<FileWrite>(who, &args, handler!(write)).await;
        let answered = answered.unwrap();
        let answered: serde_json::Value = serde_json::from_str(answered.get()).unwrap();
        let Some(card) = answered["asked"]["card"].as_str() else {
            return assert!(answered["written"].is_object(), "{answered}");
        };
        home.says(CardId::parse(card).unwrap(), Verdict::AllowOnce)
            .await
            .unwrap();
        let written = home.answers::<FileWrite>(who, &args, handler!(write)).await;
        assert!(written.unwrap().get().contains("written"));
    };
    let read = async || {
        let args = FileReadArgs {
            path: path("data/notes.txt"),
            from: None,
        };
        let me = by_device(me);
        home.has_read::<FileRead>(&me, &args, handler!(read)).await
    };

    writes(&turn, "Of my own.", None).await;
    assert_eq!(read().await, all(&[own]));
    home.turn_reads(me, &all(&[studio]));
    writes(&turn, " And of theirs.", Some(10)).await;
    assert_eq!(read().await, all(&[own, studio]));
    assert!(!home.says_in_the_thread(&turn, read().await).await);
    // What stays of the file is of where it came from, whoever adds to it.
    home.puts_from(me, "data/notes.txt", b"Pairs.", all(&[pair]))
        .await;
    writes(&turn, " More.", Some(6)).await;
    assert_eq!(read().await, all(&[own, studio, pair]));
    // A person writes what they chose to, and nothing is left of the rest.
    writes(&by_device(me), "Mine.", None).await;
    assert_eq!(read().await, all(&[own]));
}

/// An offer is its two people's, and whoever else sits in the thread is told
/// nothing of it: neither by one of the two, nor by a turn of theirs, before
/// its person allowed it.
#[tokio::test]
async fn what_is_said_of_an_offer_is_not_said_in_its_thread() {
    let home = live_home().await;
    let [mine, theirs] = [home.sender, home.recipient]
        .map(athanor_of)
        .map(ScopeId::Athanor);
    let (studio, thread) = (elsewhere(7), ScopeId::Shared(home.thread));
    let papers = "data/divorce-papers.pdf";
    home.puts_from(home.sender, papers, TEN, all(&[studio]))
        .await;
    let offers = async |caller: &Caller| {
        let args = FileOfferArgs {
            thread: home.thread,
            to: home.recipient,
            files: vec![path(papers)],
        };
        home.answers::<FileOffer>(caller, &args, handler!(offer))
            .await
            .unwrap()
    };
    let (as_sender, as_recipient) = (home.turn(home.sender), home.turn(home.recipient));
    // A turn's person is asked first, and an offer is made of the same.
    let from = all(&[thread, mine, studio]);
    let asked = offers(&as_sender).await;
    assert!(asked.get().contains("asked"));
    assert_eq!(asked.read, from);
    let made = offers(&by_device(home.sender)).await;
    assert!(made.get().contains("offered"));
    assert_eq!(made.read, from);

    let args = FileOffersArgs {
        thread: home.thread,
        before: None,
    };
    let told = async |turn: &Caller| {
        let told = home
            .answers::<FileOffers>(turn, &args, handler!(offers))
            .await;
        let told = told.unwrap();
        assert!(told.get().contains("divorce-papers.pdf"));
        assert!(!home.says_in_the_thread(turn, told.read.clone()).await);
        told.read
    };
    // Its recipient is not told where it was written from.
    assert_eq!(told(&as_recipient).await, all(&[thread, theirs]));
    assert_eq!(told(&as_sender).await, from);
    assert!(home.says_in_the_thread(&as_sender, all(&[thread])).await);
}

/// How an offer ended is its two people's too.
#[tokio::test]
async fn whoever_ends_an_offer_has_read_their_own() {
    let home = home();
    let thread = ScopeId::Shared(home.thread);
    let of = |person| all(&[thread, ScopeId::Athanor(athanor_of(person))]);
    let offer = async || -> OfferId { home.offers(&[("a.txt", TEN)]).await };
    let args = FileWithdrawArgs {
        thread: home.thread,
        offer: offer().await,
    };
    let turn = home.turn(home.sender);
    let withdrawn = home.has_read::<FileWithdraw>(&turn, &args, handler!(withdraw));
    assert_eq!(withdrawn.await, of(home.sender));

    let caller = by_device(home.recipient);
    let args = FileDeclineArgs {
        thread: home.thread,
        offer: offer().await,
    };
    let declined = home.has_read::<FileDecline>(&caller, &args, handler!(decline));
    assert_eq!(declined.await, of(home.recipient));
    let args = FileAcceptArgs {
        thread: home.thread,
        offer: offer().await,
        folder: path("data/inbox/"),
    };
    let accepted = home.has_read::<FileAccept>(&caller, &args, handler!(accept));
    assert_eq!(accepted.await, of(home.recipient));
}
