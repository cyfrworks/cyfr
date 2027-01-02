// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What whoever is answered of a file has read by it, as the Gate says it:
//! a turn repeats nothing in a shared thread that it does not count.

use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{CardId, OfferId, Operation, ScopeSet, SharedThreadId};
use sanctum::cards::Chain;
use sanctum::ops::system::Verdict;
use sanctum::testing::{athanor_of, by_device};
use sanctum::{Admitted, Caller, Clearance, Outcome, RawCall, Said};

use super::*;
use crate::core::files::MAX_FILE_BYTES;
use crate::files::home::{Home, home, live_home};
use crate::ops::file::Content;
use crate::ops::{
    FileAccept, FileAcceptArgs, FileDecline, FileDeclineArgs, FileDeleteArgs, FileHandlers,
    FileListArgs, FileLookArgs, FileMoveArgs, FileOffer, FileOfferArgs, FileOffers, FileOffersArgs,
    FileReadArgs, FileWithdraw, FileWithdrawArgs,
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
                    chain: Chain::whole(Digest::of(b"its person's Aqua")),
                    read_scopes: read,
                    digest: Digest::of(b"divorce-papers.pdf"),
                    asked: None,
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
    // Its person made both folders, by a file that is gone.
    home.puts(me, "data/in/deep/first.txt", TEN).await;
    home.puts_from(me, "data/in/a.txt", TEN, all(&[studio]))
        .await;
    home.puts_from(me, "data/in/deep/b.txt", TEN, all(&[pair]))
        .await;
    home.deletes(me, "data/in/deep/first.txt").await;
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

/// The header of a PNG, and `more` bytes behind it.
fn a_png(width: u32, height: u32, more: usize) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    bytes.extend(width.to_be_bytes());
    bytes.extend(height.to_be_bytes());
    bytes.extend([8, 6, 0, 0, 0, 1, 2, 3, 4]);
    bytes.resize(bytes.len() + more, 0);
    bytes
}

#[tokio::test]
async fn a_turn_looks_at_a_picture_and_has_read_what_it_drew_on() {
    let home = home();
    let (me, own) = (home.sender, ScopeId::Athanor(athanor_of(home.sender)));
    let studio = elsewhere(7);
    // As large as one may be, whatever its name says.
    let header = a_png(1, 1, 0).len();
    let largest = a_png(2_048, 1, 131_072 - header);
    home.puts_from(me, "data/cad/preview.txt", &largest, all(&[studio]))
        .await;
    let args = |named: &str, seen| FileLookArgs {
        path: path(named),
        seen,
    };
    let looks = async |caller: &Caller, args: FileLookArgs| {
        home.answers::<FileLook>(caller, &args, handler!(look))
            .await
    };
    let turn = home.turn(me);
    for seen in [None, Some(1)] {
        let answered = looks(&turn, args("data/cad/preview.txt", seen)).await;
        let answered = answered.unwrap_or_else(|why| panic!("{why}"));
        assert_eq!(answered.read, all(&[own, studio]));
        let said: serde_json::Value = serde_json::from_str(answered.answer.get()).unwrap();
        let picture = serde_json::json!({
            "revision": 1, "blob": Digest::of(&largest).to_string(),
            "media_type": "image/png", "size": 131_072, "width": 2_048, "height": 1,
        });
        assert_eq!(said, serde_json::json!({ "picture": picture }));
    }

    home.puts(me, "data/heavy.png", &a_png(1, 1, 131_073 - header))
        .await;
    home.puts(me, "data/wide.png", &a_png(2_049, 1, 0)).await;
    home.puts(me, "data/high.png", &a_png(1, 2_049, 0)).await;
    home.puts(me, "data/words.png", TEN).await;
    home.puts(me, "data/none.png", b"").await;
    let invalid = Class::InvalidArgument;
    for (named, seen, class, reason) in [
        ("data/heavy.png", None, invalid, "picture_too_large"),
        ("data/wide.png", None, invalid, "picture_too_large"),
        ("data/high.png", None, invalid, "picture_too_large"),
        ("data/words.png", None, invalid, "not_a_picture"),
        ("data/none.png", None, invalid, "not_a_picture"),
        ("data/cad/", None, invalid, "file_path_invalid"),
        ("data/gone.png", None, Class::NotFound, "file_not_found"),
        (
            "data/cad/preview.txt",
            Some(2),
            Class::Stale,
            "file_changed",
        ),
    ] {
        let refused = looks(&turn, args(named, seen)).await.map(drop).unwrap_err();
        let refusal = refused.refusal();
        assert_eq!((refusal.class, refusal.reason.as_str()), (class, reason));
    }

    // Nobody but a turn is offered it: a person opens their file.
    let refused = looks(&by_device(me), args("data/cad/preview.txt", None)).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.class(), Class::NotFound);
    // And a turn of anyone else finds nothing there.
    let theirs = home.turn(home.recipient);
    let refused = looks(&theirs, args("data/cad/preview.txt", None)).await;
    assert_eq!(refused.map(drop).unwrap_err().class(), Class::NotFound);
}

#[tokio::test]
async fn a_file_is_found_as_it_stands_for_whoever_copies_it() {
    let home = home();
    let me = home.sender;
    let drew_on = all(&[elsewhere(7)]);
    home.puts_from(me, "data/a.glb", TEN, drew_on.clone()).await;
    let opus = home.opus.clone();
    let at = async |who, named: &str| {
        let (opus, named) = (opus.clone(), named.to_owned());
        let found = opus.sanctum.store().read({
            let opus = opus.clone();
            move |tx| {
                let grant = arca::testkit::athanor(tx, athanor_of(who));
                let rows = tx.athanor(&grant);
                opus.files().at(&rows, &named)
            }
        });
        found
            .await
            .map_err(|why| (why.class, why.reason.as_str().to_owned()))
    };
    let found = at(me, "data/a.glb").await.unwrap();
    let blob = BlobRef {
        scope: ScopeId::Athanor(athanor_of(me)),
        digest: Digest::of(TEN),
        size: 10,
    };
    let expected = FileAt {
        blob,
        revision: Revision(1),
        size: 10,
        drew_on,
    };
    assert_eq!(found, expected);
    // Its bytes are read by the blob alone, and outside the transaction.
    assert_eq!(opus.blobs.piece(&found.blob, 0).await.unwrap(), TEN);

    let missing = Err((Class::NotFound, "file_not_found".to_owned()));
    let invalid = Err((Class::InvalidArgument, "file_path_invalid".to_owned()));
    assert_eq!(at(me, "data/b.glb").await, missing);
    assert_eq!(at(home.recipient, "data/a.glb").await, missing);
    for named in ["data/", "a.glb", "data/../a.glb", ""] {
        assert_eq!(at(me, named).await, invalid, "{named}");
    }

    // Written over, it is at another revision, by which whoever saw it knows,
    // and is still called what whoever wrote it first called it.
    home.puts(me, "data/a.glb", b"another").await;
    let found = at(me, "data/a.glb").await.unwrap();
    assert_eq!((found.revision, found.size), (Revision(2), 7));
    assert_eq!(found.drew_on, all(&[elsewhere(7)]));
}

/// A run names what it writes, so a name says something of what the run had
/// read, and so does that there is one. A folder is there by what is in it.
#[tokio::test]
async fn whoever_is_told_of_a_file_has_read_what_it_drew_on() {
    let (home, [own, studio, pair]) = written_from_elsewhere().await;
    let turn = home.turn(home.sender);
    for (folder, after, read) in [
        ("data/in/", None, &[own, studio, pair][..]),
        ("data/in/", Some("a.txt"), &[own, pair]),
        ("data/in/", Some("deep/"), &[own]),
        ("data/", None, &[own, studio, pair]),
        ("data/", Some("in/"), &[own]),
        ("data/none/", None, &[own]),
    ] {
        let args = FileListArgs {
            folder: path(folder),
            after: after.map(str::to_owned),
            whole: None,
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
            whole: None,
        };
        home.has_read::<FileDelete>(&turn, &args, handler!(delete))
            .await
    };
    assert_eq!(deletes("data/b.txt").await, all(&[own, studio]));
    assert_eq!(deletes("data/b.txt").await, all(&[own]));
    assert_eq!(deletes("data/out/").await, all(&[own, pair]));
    assert_eq!(deletes("data/c.txt").await, all(&[own]));
}

/// A turn chooses what a file is called and where it is from all it has read,
/// so a name says something of that to whoever finds it there. What its person
/// calls a file they chose themselves.
#[tokio::test]
async fn what_a_turn_moves_draws_on_what_the_turn_had_read() {
    let (home, [own, studio, pair]) = written_from_elsewhere().await;
    let (me, read) = (home.sender, elsewhere(9));
    let moves = async |who: &Caller, from: &str, to: &str| {
        let args = FileMoveArgs {
            path: path(from),
            to: path(to),
        };
        home.has_read::<FileMove>(who, &args, handler!(r#move))
            .await;
    };
    let drew_on = async |named: &str| {
        let named = FilePath::parse(named).unwrap();
        let found = home.rows(me, move |rows| tree::find(rows, &named)).await;
        found.unwrap().unwrap().drew_on
    };
    moves(&by_device(me), "data/in/", "data/kept/").await;
    moves(&by_device(me), "data/mine.txt", "data/kept/mine.txt").await;
    assert_eq!(drew_on("data/kept/a.txt").await, all(&[studio]));
    assert_eq!(drew_on("data/kept/mine.txt").await, all(&[]));

    let turn = home.turn(me);
    home.turn_reads(me, &all(&[read]));
    moves(&turn, "data/kept/mine.txt", "data/Tuesday.txt").await;
    assert_eq!(drew_on("data/Tuesday.txt").await, all(&[own, read]));
    // Each file of a folder goes on drawing on what it did, and on no more
    // than the turn had read beside that.
    home.puts(me, "data/kept/plain.txt", TEN).await;
    moves(&turn, "data/kept/", "data/Tuesday/").await;
    for (named, from) in [
        ("data/Tuesday/a.txt", &[own, studio, read][..]),
        ("data/Tuesday/deep/b.txt", &[own, pair, read]),
        ("data/Tuesday/plain.txt", &[own, read]),
    ] {
        assert_eq!(drew_on(named).await, all(from), "{named}");
    }

    // Whoever finds one there later has read it too.
    let later = home.turn(me);
    let args = FileReadArgs {
        path: path("data/Tuesday.txt"),
        from: None,
    };
    let has = home.has_read::<FileRead>(&later, &args, handler!(read));
    assert_eq!(has.await, all(&[own, read]));
}

/// What a file is called stays what a turn chose from what it had read, whatever
/// is written into it and wherever it goes with its name. It is no more once
/// its person calls it something else.
#[tokio::test]
async fn a_name_draws_on_what_it_was_chosen_from_for_as_long_as_the_file_has_it() {
    let home = home();
    let (me, own) = (home.sender, ScopeId::Athanor(athanor_of(home.sender)));
    let (read, mine) = (elsewhere(9), by_device(me));
    let moves = async |who: &Caller, from: &str, to: &str| {
        let args = FileMoveArgs {
            path: path(from),
            to: path(to),
        };
        home.has_read::<FileMove>(who, &args, handler!(r#move))
            .await;
    };
    let lists = async |folder: &str| {
        let args = FileListArgs {
            folder: path(folder),
            after: None,
            whole: None,
        };
        let turn = home.turn(me);
        home.has_read::<FileList>(&turn, &args, handler!(list))
            .await
    };
    home.puts(me, "data/mine.txt", TEN).await;
    let turn = home.turn(me);
    home.turn_reads(me, &all(&[read]));
    moves(&turn, "data/mine.txt", "data/in/they said it.txt").await;
    assert_eq!(lists("data/in/").await, all(&[own, read]));

    let args = FileWriteArgs {
        path: path("data/in/they said it.txt"),
        content: Content::Text("Mine again.".to_owned()),
        seen: None,
        behind: None,
    };
    home.has_read::<FileWrite>(&mine, &args, handler!(write))
        .await;
    assert_eq!(lists("data/in/").await, all(&[own, read]));
    moves(&mine, "data/in/", "data/out/").await;
    assert_eq!(lists("data/out/").await, all(&[own, read]));
    moves(&mine, "data/out/they said it.txt", "data/they said it.txt").await;
    assert_eq!(lists("data/").await, all(&[own, read]));
    moves(&mine, "data/they said it.txt", "data/notes.txt").await;
    assert_eq!(lists("data/").await, all(&[own]));
}

/// What a folder is called was chosen as it came to be, and stays so for as long
/// as anything is in it: whatever that is called, whoever put it there, and
/// though what made the folder is gone.
#[tokio::test]
async fn a_folder_draws_on_what_its_name_was_chosen_from_for_as_long_as_it_is_there() {
    let me = home().sender;
    let (own, read) = (ScopeId::Athanor(athanor_of(me)), elsewhere(9));
    let moves = async |home: &Home, who: &Caller, from: &str, to: &str| {
        let args = FileMoveArgs {
            path: path(from),
            to: path(to),
        };
        home.has_read::<FileMove>(who, &args, handler!(r#move))
            .await;
    };
    let lists = async |home: &Home, folder: &str| {
        let args = FileListArgs {
            folder: path(folder),
            after: None,
            whole: None,
        };
        home.has_read::<FileList>(&home.turn(me), &args, handler!(list))
            .await
    };
    let (told, clean) = (all(&[own, read]), all(&[own]));
    let mine = by_device(me);
    // A turn that read elsewhere makes it, of a file its person wrote.
    let made = async |to: &str| {
        let home = home();
        home.puts(me, "data/a.txt", TEN).await;
        let turn = home.turn(me);
        home.turn_reads(me, &all(&[read]));
        moves(&home, &turn, "data/a.txt", to).await;
        assert_eq!(lists(&home, "data/").await, told, "{to}");
        home
    };

    let home = made("data/Tuesday/a.txt").await;
    moves(&home, &mine, "data/Tuesday/a.txt", "data/Tuesday/b.txt").await;
    assert_eq!(lists(&home, "data/").await, told, "it is called otherwise");
    home.puts(me, "data/Tuesday/deep/c.txt", TEN).await;
    home.deletes(me, "data/Tuesday/b.txt").await;
    assert_eq!(lists(&home, "data/").await, told, "another is there");
    home.puts(me, "data/mine/d.txt", TEN).await;
    moves(&home, &mine, "data/mine/", "data/Tuesday/mine/").await;
    home.deletes(me, "data/Tuesday/deep/c.txt").await;
    assert_eq!(lists(&home, "data/").await, told, "a folder is there");
    moves(&home, &mine, "data/Tuesday/mine/d.txt", "data/d.txt").await;
    assert_eq!(lists(&home, "data/").await, clean, "nothing is there");
    home.puts(me, "data/Tuesday/a.txt", TEN).await;
    assert_eq!(lists(&home, "data/").await, clean, "it is another");

    // What a file in it is called says nothing of the folder, nor of what
    // else is there.
    let home = made("data/a said.txt").await;
    home.puts(me, "data/mine/b.txt", TEN).await;
    moves(&home, &mine, "data/a said.txt", "data/mine/a said.txt").await;
    assert_eq!(lists(&home, "data/mine/").await, told);
    home.puts(me, "data/mine/c.txt", TEN).await;
    home.deletes(me, "data/mine/a said.txt").await;
    assert_eq!(lists(&home, "data/").await, clean);

    // Nor does what a folder in it is called, wherever that sorts, and though
    // nothing is in it but by folders of its own. Below that folder it does,
    // also once what is above it is called otherwise.
    for theirs in ["alpha", "zulu"] {
        let home = made(&format!("data/notes/{theirs}/a.txt")).await;
        // `notes` is its person's own, who puts the other into it.
        let notes = format!("data/notes/{theirs}/");
        moves(&home, &mine, &notes, &format!("data/{theirs}/")).await;
        home.puts(me, "data/notes/kilo/b.txt", TEN).await;
        moves(&home, &mine, &format!("data/{theirs}/"), &notes).await;
        home.puts(me, "data/notes/mine.txt", TEN).await;
        home.puts(me, "data/notes/mike/c.txt", TEN).await;
        home.puts(me, &format!("{notes}deep/d.txt"), TEN).await;
        home.deletes(me, &format!("{notes}a.txt")).await;
        moves(&home, &mine, "data/notes/", "data/ours/").await;
        for (folder, read) in [
            (format!("data/ours/{theirs}/deep/"), &told),
            ("data/ours/mike/".to_owned(), &clean),
            ("data/ours/kilo/".to_owned(), &clean),
            ("data/ours/".to_owned(), &told),
        ] {
            assert_eq!(lists(&home, &folder).await, *read, "{theirs}: {folder}");
        }
        moves(
            &home,
            &mine,
            &format!("data/ours/{theirs}/"),
            "data/ours/other/",
        )
        .await;
        assert_eq!(
            lists(&home, "data/").await,
            clean,
            "{theirs}: nothing is called so"
        );
    }
}

/// A folder is called what it is by all that is in it, and not by the file
/// that comes first.
#[tokio::test]
async fn a_folder_is_told_from_everything_that_is_in_it() {
    let (home, [own, studio, pair]) = written_from_elsewhere().await;
    let me = home.sender;
    home.puts(me, "data/in/0.txt", TEN).await;
    home.puts(me, "data/in/deep/0.txt", TEN).await;
    home.puts(me, "data/in/z.txt", TEN).await;
    let turn = home.turn(me);
    for (folder, after, read) in [
        ("data/", None, &[own, studio, pair][..]),
        ("data/", Some("in/"), &[own]),
        ("data/in/", Some("a.txt"), &[own, pair]),
        ("data/in/", Some("deep/"), &[own]),
        ("data/in/deep/", None, &[own, pair]),
    ] {
        let args = FileListArgs {
            folder: path(folder),
            after: after.map(str::to_owned),
            whole: None,
        };
        let has = home.has_read::<FileList>(&turn, &args, handler!(list));
        assert_eq!(has.await, all(read), "{folder} after {after:?}");
    }
    let folder = FolderPath::parse("data/in/").unwrap();
    let there = home.rows(me, move |rows| tree::there_by(rows, &folder));
    assert_eq!(there.await.unwrap(), Some(all(&[studio, pair])));
}

/// A refusal tells of a file as well: that it is there, that it is another
/// than was seen, what it is not, or that it is in the way.
#[tokio::test]
async fn whoever_is_refused_something_for_a_file_has_read_what_it_drew_on() {
    let (home, [_, studio, pair]) = written_from_elsewhere().await;
    let me = home.sender;
    let turn = home.turn_beside(me, Some(home.thread));
    let refused = |what: &str, came: Outcome| {
        let why = came.map(drop).expect_err(what);
        let reason = why.refusal().reason.as_str().to_owned();
        (reason, why.read().clone())
    };
    let told = |reason: &str, from: &[ScopeId]| (reason.to_owned(), all(from));

    let looks = async |named: &str, seen: Option<u64>| {
        let path = path(named);
        let args = FileLookArgs { path, seen };
        let came = home.answers::<FileLook>(&turn, &args, handler!(look)).await;
        refused(named, came)
    };
    let it = "data/in/a.txt";
    assert_eq!(looks(it, None).await, told("not_a_picture", &[studio]));
    assert_eq!(looks(it, Some(9)).await, told("file_changed", &[studio]));
    // Of what is not there, there is nothing to tell.
    assert_eq!(looks("data/no", None).await, told("file_not_found", &[]));

    let moves = async |from: &str, to: &str| {
        let args = FileMoveArgs {
            path: path(from),
            to: path(to),
        };
        let came = home
            .answers::<FileMove>(&turn, &args, handler!(r#move))
            .await;
        refused(to, came)
    };
    for (from, to, read) in [
        ("data/mine.txt", it, &[studio][..]),
        (it, "data/mine.txt", &[studio]),
        ("data/in/deep/b.txt", it, &[studio, pair]),
        ("data/mine.txt", "data/in/a.txt/b.txt", &[studio]),
        ("data/in/deep/", "data/in/a.txt/", &[studio, pair]),
    ] {
        let taken = told("file_path_taken", read);
        assert_eq!(moves(from, to).await, taken, "{from} to {to}");
    }
    let nothing = told("file_not_found", &[]);
    assert_eq!(moves("data/none.txt", it).await, nothing);

    let writes = async |named: &str, text: &str, behind: Option<u64>| {
        let args = FileWriteArgs {
            path: path(named),
            content: Content::Text(text.to_owned()),
            seen: None,
            behind,
        };
        let came = home
            .answers::<FileWrite>(&turn, &args, handler!(write))
            .await;
        refused(named, came)
    };
    for (named, read) in [
        ("data/in", &[studio, pair][..]),
        ("data/in/a.txt/b.txt", &[studio]),
    ] {
        let taken = told("file_path_taken", read);
        assert_eq!(writes(named, "x", None).await, taken, "{named}");
    }

    let args = FileDeleteArgs {
        path: path(it),
        seen: Some(9),
        whole: None,
    };
    let came = home
        .answers::<FileDelete>(&turn, &args, handler!(delete))
        .await;
    assert_eq!(refused(it, came), told("file_changed", &[studio]));

    // How large it is, is told by there being no more that goes behind it,
    // and by there being no room for as much again.
    let most = MAX_FILE_BYTES;
    let full = vec![b'x'; usize::try_from(most).unwrap()];
    home.puts_from(me, "data/full.txt", &full, all(&[pair]))
        .await;
    let over = writes("data/full.txt", "!", Some(most)).await;
    assert_eq!(over, told("file_too_large", &[pair]));
    home.rooms.at(me, 1);
    let (_, read) = writes(it, "!", Some(10)).await;
    assert_eq!(read, all(&[studio]));
    let args = FileOfferArgs {
        thread: home.thread,
        to: home.recipient,
        files: vec![path(it)],
    };
    let came = home
        .answers::<FileOffer>(&turn, &args, handler!(offer))
        .await;
    let thread = ScopeId::Shared(home.thread);
    assert_eq!(refused(it, came).1, all(&[studio, thread]));
}

/// A file may come to be in the way of a write once that has found its place
/// free. It is refused for that file all the same, as it is asked about and as
/// it is made.
#[tokio::test]
async fn whoever_is_refused_for_what_came_in_the_way_has_read_what_that_drew_on() {
    for home in [home(), live_home().await] {
        let (me, studio) = (home.sender, elsewhere(7));
        let turn = home.turn(me);
        let args = FileWriteArgs {
            path: path("data/in"),
            content: Content::Text("a folder's".to_owned()),
            seen: None,
            behind: None,
        };
        let slow = home.rooms.holds_next();
        let comes = async {
            slow.came.await.unwrap();
            home.puts_from(me, "data/in/a.txt", TEN, all(&[studio]))
                .await;
            slow.go.send(()).unwrap();
        };
        let writes = home.answers::<FileWrite>(&turn, &args, handler!(write));
        let why = tokio::join!(writes, comes).0.map(drop).unwrap_err();
        assert_eq!(why.refusal().reason.as_str(), "file_path_taken");
        assert_eq!(*why.read(), all(&[studio]));
    }
}

/// Who sits in a thread, and how an offer there ended, is told by a refusal
/// as well: it is told from the thread.
#[tokio::test]
async fn whoever_is_refused_something_of_an_offer_has_read_its_thread() {
    let home = home();
    let [thread, own] = [
        ScopeId::Shared(home.thread),
        ScopeId::Athanor(athanor_of(home.sender)),
    ];
    let turn = home.turn_beside(home.sender, Some(home.thread));
    home.puts(home.sender, "data/a.txt", TEN).await;
    let args = FileOfferArgs {
        thread: home.thread,
        to: PersonId::mint(1, [99; 10]),
        files: vec![path("data/a.txt")],
    };
    let offered = home.answers::<FileOffer>(&turn, &args, handler!(offer));
    let why = offered.await.map(drop).unwrap_err();
    assert_eq!(why.refusal().reason.as_str(), "recipient_not_seated");
    assert_eq!(*why.read(), all(&[thread]));

    let (thread_id, offer) = (home.thread, home.offers(&[("a.txt", TEN)]).await);
    let args = FileDeclineArgs {
        thread: thread_id,
        offer,
    };
    let theirs = by_device(home.recipient);
    home.has_read::<FileDecline>(&theirs, &args, handler!(decline))
        .await;
    let args = FileWithdrawArgs {
        thread: thread_id,
        offer,
    };
    let late = home.answers::<FileWithdraw>(&turn, &args, handler!(withdraw));
    let why = late.await.map(drop).unwrap_err();
    assert_eq!(why.refusal().reason.as_str(), "offer_declined");
    assert_eq!(*why.read(), all(&[thread, own]));
}

/// A turn that is told its person is asked whether something may go, or may be
/// written over, is told that it is there.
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
            whole: None,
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
    assert_eq!(asked.read, all(&[own, studio]));
}

/// A write is compared with what is there, and what comes of it tells how
/// that went: its bytes were there already, or another file was, which it
/// takes the place of or not.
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
    assert_eq!(writes("another", None, None).await, its, "it was there");
    // Nothing is left of its bytes, and it is called what it was.
    assert_eq!(writes("another", None, None).await, its, "it has its name");
}

/// What goes behind a file keeps the bytes there are, and those are from all
/// that they are from as it is written: also from what somebody had read who
/// wrote the very same while it waited for room.
#[tokio::test]
async fn what_an_append_keeps_is_from_all_that_was_there_as_it_was_written() {
    let home = home();
    let (me, read) = (home.sender, elsewhere(9));
    let at = "data/a.txt";
    home.puts(me, at, TEN).await;
    let adds = FileWriteArgs {
        path: path(at),
        content: Content::Text(" More.".to_owned()),
        seen: None,
        behind: Some(10),
    };
    let slow = home.rooms.holds_next();
    let meanwhile = async {
        slow.came.await.unwrap();
        home.puts_from(me, at, TEN, all(&[read])).await;
        slow.go.send(()).unwrap();
    };
    let person = by_device(me);
    let wrote = home.has_read::<FileWrite>(&person, &adds, handler!(write));
    let (wrote, ()) = tokio::join!(wrote, meanwhile);
    assert!(wrote.contains(&read));
    let args = FileReadArgs {
        path: path(at),
        from: None,
    };
    let turn = home.turn(me);
    let found = home.answers::<FileRead>(&turn, &args, handler!(read));
    let found = found.await.unwrap();
    assert!(found.get().contains("ten bytes. More."), "{}", found.get());
    assert!(found.read.contains(&read));

    // What is written over it has none of those bytes.
    home.puts(me, at, b"Another.").await;
    let found = home.has_read::<FileRead>(&turn, &args, handler!(read));
    assert!(!found.await.contains(&read));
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
    let [as_sender, as_recipient] =
        [home.sender, home.recipient].map(|who| home.turn_beside(who, Some(home.thread)));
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

/// What is offered in a thread is said there. A turn asked elsewhere is told of
/// it where its person has their Aqua listen, and one they asked beside the
/// thread whatever they have it do; a person is told always.
#[tokio::test]
async fn an_aqua_is_told_of_the_offers_where_it_listens_or_was_asked() {
    let home = home();
    home.offers(&[("divorce-papers.pdf", TEN)]).await;
    let me = home.recipient;
    let args = FileOffersArgs {
        thread: home.thread,
        before: None,
    };
    let told = async |caller: &Caller| {
        let told = home.answers::<FileOffers>(caller, &args, handler!(offers));
        let told = told.await.map_err(|why| {
            let why = why.refusal();
            (why.class, why.reason.as_str().to_owned())
        });
        told.map(|it| it.get().contains("divorce-papers.pdf"))
    };
    let not_there = (Class::Forbidden, "aqua_not_listening".to_owned());
    assert_eq!(told(&home.turn(me)).await, Err(not_there.clone()));
    assert_eq!(told(&by_device(me)).await, Ok(true));
    let beside = home.turn_beside(me, Some(home.thread));
    assert_eq!(told(&beside).await, Ok(true));
    home.rights.listens(me, home.thread, true);
    assert_eq!(told(&home.turn(me)).await, Ok(true));
    home.rights.listens(me, home.thread, false);
    assert_eq!(told(&home.turn(me)).await, Err(not_there));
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
    let turn = home.turn_beside(home.sender, Some(home.thread));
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

    // What was accepted is from the thread from then on, and so is its name.
    let args = FileListArgs {
        folder: path("data/inbox/"),
        after: None,
        whole: None,
    };
    let turn = home.turn(home.recipient);
    let listed = home.has_read::<FileList>(&turn, &args, handler!(list));
    assert_eq!(listed.await, of(home.recipient));
}
