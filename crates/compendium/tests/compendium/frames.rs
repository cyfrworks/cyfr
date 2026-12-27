// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open page is served and what it keeps, and a person's layout.

use std::sync::Arc;
use std::time::Duration;

use arca::Lane;
use compendium::ops::frame::{Kept, Subject, SubjectKind};
use compendium::ops::{
    FrameHandlers, FrameOpen, FrameOpenAnswer, FrameOpenArgs, FramePage, FramePageAnswer,
    FramePageArgs, FramePrefs, FramePrefsAnswer, FramePrefsArgs, FramePut, FramePutAnswer,
    FramePutArgs, FrameState, FrameStateSubject, LayoutChanges, LayoutChangesSubject,
    LayoutHandlers, LayoutPut, LayoutPutAnswer, LayoutPutArgs,
};
use compendium::ports::{Facts, Fences};
use compendium::testkit::{EveryThread, FakeBuilds, fill, seed_folder};
use compendium::{
    Compendium, Frames, PageSet, PageWriter, SetsPage, Shipped, StateKey, StateWrite, Writer,
};
use prima::json::{Document, Value};
use prima::{Class, FrameId, Refusal, Revision, ScopeId, ScopeSet, ThreadId, ThreadRef};
use sanctum::ops::{
    SharedThreadCreate, SharedThreadCreateAnswer, SharedThreadCreateArgs, SharedThreadHandlers,
    SharedThreadRemove, SharedThreadRemoveArgs,
};
use sanctum::testing::{Directory, LiveGate, NoQuota, Parts, alice, athanor_of, people, person};
use sanctum::{Caller, Event, ExecutionFences, RawCall, RawSubject, Sanctum, Source};
use serde::Serialize;

use crate::seed::signs_in;
use crate::support::{HEARD, Home, done, entry, heard, me};

/// A thread nobody has.
fn nobodys() -> ThreadId {
    ThreadId::mint(1, [8; 10])
}

/// One that is with somebody of their crew.
fn crews() -> ThreadId {
    ThreadId::mint(1, [7; 10])
}

/// A home whose Gate decides by its own rows, and somebody signed in to it
/// who holds the canvas and the weather.
pub struct Live {
    pub sanctum: Arc<Sanctum>,
    pub compendium: Arc<Compendium>,
    pub alice: Caller,
}

pub fn raw<A: Serialize>(args: &A) -> RawCall {
    RawCall::of(args).unwrap()
}

impl Live {
    async fn new() -> Self {
        Self::with(Arc::new(Fences)).await
    }

    /// The same, whose runs and turns are open as `fences` says.
    pub async fn with(fences: Arc<dyn ExecutionFences>) -> Self {
        let parts = Parts {
            entries: Arc::new(Facts),
            fences,
            directory: Arc::new(Directory::holding(&[&alice()])),
            catalog: compendium::ops::declare(sanctum::ops::declare(prima::Catalog::default()))
                .with::<SetPage>(),
            ..Parts::default()
        };
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[compendium::DOMAIN, HEARD])));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let threads = EveryThread {
            but: Some(nobodys()),
            crews: Some(crews()),
        };
        let compendium = Compendium::new(sanctum.clone(), builds, quota, Vec::new());
        let compendium = Arc::new(compendium.drawing(Arc::new(threads)));
        let alice = signs_in(&sanctum, &alice()).await;
        let home = Self {
            sanctum,
            compendium,
            alice,
        };
        let shipped = ["t:local.canvas:0.15.6", "t:local.weather-lookup:0.5.0"];
        let shipped = shipped.map(|named| Shipped::read(&seed_folder(), &entry(named)).unwrap());
        let athanor = home.athanor(&home.alice).await;
        fill(&home.compendium, athanor, &shipped).await.unwrap();
        home
    }

    /// The athanor of whoever calls.
    pub async fn athanor(&self, caller: &Caller) -> prima::AthanorId {
        let args = LayoutPutArgs {
            at: 9,
            document: Document::parse("{}").unwrap(),
        };
        let call = self
            .sanctum
            .gate()
            .admit::<LayoutPut>(caller, raw(&args))
            .await
            .unwrap();
        let read = self
            .sanctum
            .store()
            .read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
        read.await.unwrap()
    }

    pub async fn open(
        &self,
        named: &str,
        thread: Option<ThreadRef>,
    ) -> Result<(FrameId, String), Refusal> {
        let opened = self.opened(named, thread, None).await?;
        let FrameOpenAnswer::Opened { frame, path, .. } = opened;
        Ok((frame, path))
    }

    /// All that is answered to whoever opens `named` on `subject`.
    async fn opened(
        &self,
        named: &str,
        thread: Option<ThreadRef>,
        subject: Option<Subject>,
    ) -> Result<FrameOpenAnswer, Refusal> {
        let args = FrameOpenArgs {
            entry: entry(named),
            subject,
            thread,
        };
        let gate = self.sanctum.gate();
        let call = gate.admit::<FrameOpen>(&self.alice, raw(&args)).await;
        let call = call.map_err(|why| why.refusal().clone())?;
        FrameHandlers::open(&*self.compendium, call).await
    }

    /// Keeps `document` as Alice's preferences for the canvas of `frame`.
    async fn likes(
        &self,
        frame: FrameId,
        document: &str,
        at: u64,
    ) -> Result<(bool, String, u64), Refusal> {
        let args = FramePrefsArgs {
            at,
            document: Document::parse(document).unwrap(),
            frame,
        };
        let gate = self.sanctum.gate();
        let call = gate.admit::<FramePrefs>(&self.alice, raw(&args)).await;
        let call = call.map_err(|why| why.refusal().clone())?;
        let (is_kept, now) = match FrameHandlers::prefs(&*self.compendium, call).await? {
            FramePrefsAnswer::Written(now) => (true, now),
            FramePrefsAnswer::Changed(now) => (false, now),
        };
        Ok((
            is_kept,
            prima::json::write(now.document.value()),
            now.revision,
        ))
    }

    /// A shared thread Alice sits in alone, drawn by her canvas.
    async fn studio(&self) -> prima::SharedThreadId {
        let gate = self.sanctum.gate();
        let title = SharedThreadCreateArgs {
            title: "Studio".to_owned(),
        };
        let call = gate.admit::<SharedThreadCreate>(&self.alice, raw(&title));
        let made = SharedThreadHandlers::create(&*self.sanctum, call.await.unwrap()).await;
        let SharedThreadCreateAnswer::Created { thread } = made.unwrap();
        thread
    }

    /// Gives `thread` Alice's canvas as its first page.
    async fn sets_page(&self, thread: prima::SharedThreadId) {
        let set = self.pages(&self.alice, (thread, "t:local.canvas", 0)).await;
        assert!(set.unwrap() == FramePageAnswer::Written { revision: 1 });
    }

    /// What `who` is answered when they give `thread` the page `canvas` in
    /// place of the one it has at `at`.
    async fn pages(
        &self,
        who: &Caller,
        (thread, canvas, at): (prima::SharedThreadId, &str, u64),
    ) -> Result<FramePageAnswer, Refusal> {
        let canvas = entry(canvas);
        let args = FramePageArgs { at, canvas, thread };
        let gate = self.sanctum.gate();
        let call = gate.admit::<FramePage>(who, raw(&args)).await;
        let call = call.map_err(|why| why.refusal().clone())?;
        FrameHandlers::page(&*self.compendium, call).await
    }

    async fn put(
        &self,
        frame: FrameId,
        thread: Option<ThreadRef>,
        kept: (&str, Option<&str>, u64),
    ) -> Result<FramePutAnswer, Refusal> {
        self.puts(frame, thread, kept, None).await
    }

    /// The same, said to Alice's Aqua as well where it `send`s.
    async fn puts(
        &self,
        frame: FrameId,
        thread: Option<ThreadRef>,
        (key, value, at): (&str, Option<&str>, u64),
        send: Option<bool>,
    ) -> Result<FramePutAnswer, Refusal> {
        let args = FramePutArgs {
            at,
            frame,
            key: key.to_owned(),
            send,
            thread,
            value: value.map(str::to_owned),
        };
        let call = self
            .sanctum
            .gate()
            .admit::<FramePut>(&self.alice, raw(&args))
            .await;
        let call = call.map_err(|why| why.refusal().clone())?;
        FrameHandlers::put(&*self.compendium, call).await
    }

    async fn state(
        &self,
        frame: FrameId,
        after: Option<u64>,
    ) -> Result<Source<Event<Kept>>, Refusal> {
        let subject = FrameStateSubject {
            frame,
            thread: None,
        };
        let subject = RawSubject(raw(&subject).args);
        let grant = self
            .sanctum
            .gate()
            .open::<FrameState>(&self.alice, subject)
            .await?;
        FrameHandlers::state(&*self.compendium, grant, after.map(prima::Seq)).await
    }
}

fn written(revision: u64) -> FramePutAnswer {
    FramePutAnswer::Written { revision }
}

/// The next of a stream, which has one.
async fn next<T: Send + 'static>(source: &mut Source<Event<T>>) -> (u64, T) {
    let within = Duration::from_secs(10);
    let next = tokio::time::timeout(within, source.next()).await;
    let Event { seq, data } = next.expect("it comes").expect("it goes on");
    (seq.0, data)
}

#[tokio::test]
async fn an_open_page_is_served_its_versions_files_by_its_address_alone() {
    let home = Live::new().await;
    let (frame, path) = home.open("t:local.canvas", None).await.unwrap();
    assert_eq!(path, format!("/_t/{frame}/dist/index.html"));
    let frames = home.compendium.frames();
    let page = frames.file(frame, "dist/index.html").await.unwrap();
    let shipped = seed_folder().join("entries/local/t/canvas/0.15.6/dist/index.html");
    assert_eq!(page.bytes, std::fs::read(shipped).unwrap());
    assert_eq!(page.content_type, "text/html; charset=utf-8");
    assert_eq!(page.policy.sandbox(), "allow-scripts");
    // Its manifest is no page, and no path leaves its root.
    for path in [
        "cyfr-manifest.json",
        "vite.config.ts",
        "../x.js",
        "",
        "/dist/index.html",
    ] {
        let refused = frames.file(frame, path).await.map(drop).unwrap_err();
        assert_eq!(refused.class, Class::NotFound, "{path}");
    }
    let never = FrameId::mint(1, [9; 10]);
    let never = frames
        .file(never, "dist/index.html")
        .await
        .map(drop)
        .unwrap_err();

    // Once its kernel closes it, it is a frame that never was.
    let Caller::Person(alice) = &home.alice else {
        panic!("a person")
    };
    let (sanctum, session) = (home.sanctum.clone(), alice.session().unwrap().clone());
    let closed = home.sanctum.store().write(Lane::Normal, move |tx| {
        sanctum.frames().revoke(tx, &session, frame)
    });
    closed.await.unwrap();
    let ended = frames
        .file(frame, "dist/index.html")
        .await
        .map(drop)
        .unwrap_err();
    assert_eq!(ended, never);
    // A reagent has no page.
    assert_eq!(
        home.open("r:local.http", None).await.unwrap_err().class,
        Class::NotFound
    );
}

#[tokio::test]
async fn a_page_keeps_what_it_writes_at_the_revision_it_read() {
    let home = Live::new().await;
    let (frame, _) = home.open("t:local.weather-lookup", None).await.unwrap();
    let put = async |key, value, at| home.put(frame, None, (key, value, at)).await;
    assert!(put("city", Some(r#""Lisbon""#), 0).await.unwrap() == written(1));
    assert!(put("days", Some("3"), 0).await.unwrap() == written(2));
    let changed = FramePutAnswer::Changed {
        revision: 1,
        value: Some(r#""Lisbon""#.to_owned()),
    };
    assert!(put("city", Some(r#""Porto""#), 0).await.unwrap() == changed);
    assert!(put("city", Some(r#""Porto""#), 1).await.unwrap() == written(3));
    // The answer was lost, and it is asked again.
    assert!(put("city", Some(r#""Porto""#), 1).await.unwrap() == written(3));
    assert!(put("days", None, 2).await.unwrap() == written(4));
    let gone = FramePutAnswer::Changed {
        revision: 4,
        value: None,
    };
    assert!(put("days", Some("5"), 2).await.unwrap() == gone);
    for (key, value, reason) in [
        ("two words", Some("1"), "state_key_invalid"),
        ("a", Some("{"), "state_value_invalid"),
    ] {
        let refused = put(key, value, 0).await.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), reason);
    }

    // Another page of the same tincture has the same state, whichever
    // version it is of, and another tincture's page has its own.
    let (beside, _) = home
        .open("t:local.weather-lookup:0.5.0", None)
        .await
        .unwrap();
    let mut state = home.state(beside, None).await.unwrap();
    let (at, kept) = next(&mut state).await;
    let city = Kept {
        key: "city".to_owned(),
        revision: 3,
        value: Some(r#""Porto""#.to_owned()),
    };
    assert!(at == 3 && kept == city);
    let (other, _) = home.open("t:local.canvas", None).await.unwrap();
    assert!(home.put(other, None, ("city", Some("1"), 0)).await.unwrap() == written(1));

    // What changes from here on comes as it does, a removal too.
    assert!(put("unit", Some(r#""C""#), 0).await.unwrap() == written(5));
    let (at, kept) = next(&mut state).await;
    assert_eq!((at, kept.key.as_str()), (5, "unit"));
    assert!(put("city", None, 3).await.unwrap() == written(6));
    let (at, kept) = next(&mut state).await;
    assert_eq!((at, kept.key.as_str(), kept.value), (6, "city", None));
    // One that was away hears of what it missed, a removal among it.
    let mut later = home.state(beside, Some(3)).await.unwrap();
    let missed = [
        next(&mut later).await.0,
        next(&mut later).await.0,
        next(&mut later).await.0,
    ];
    assert_eq!(missed, [4, 5, 6]);
}

#[tokio::test]
async fn an_own_threads_page_keeps_apart_what_it_is_of() {
    let home = Live::new().await;
    let [one, two] = [1, 2].map(|n| ThreadRef::Own(ThreadId::mint(1, [n; 10])));
    let (frame, _) = home.open("t:local.canvas", Some(one)).await.unwrap();
    assert!(
        home.put(frame, Some(one), ("a", Some("1"), 0))
            .await
            .unwrap()
            == written(1)
    );
    // The thread a call names is the one its frame draws.
    for wrong in [None, Some(two)] {
        let refused = home.put(frame, wrong, ("a", Some("2"), 1)).await;
        assert_eq!(refused.map(drop).unwrap_err().class, Class::NotFound);
    }
    let (other, _) = home.open("t:local.canvas", Some(two)).await.unwrap();
    assert!(
        home.put(other, Some(two), ("a", Some("9"), 0))
            .await
            .unwrap()
            == written(1)
    );
}

/// Every canvas of a thread keeps what the others do, and nothing else may
/// write there.
#[tokio::test]
async fn only_a_canvas_is_opened_on_a_thread() {
    let home = Live::new().await;
    let thread = ThreadRef::Own(ThreadId::mint(1, [1; 10]));
    let (canvas, _) = home.open("t:local.canvas", Some(thread)).await.unwrap();
    let put = home.put(canvas, Some(thread), ("a", Some("1"), 0));
    assert!(put.await.unwrap() == written(1));
    let refused = home.open("t:local.weather-lookup", Some(thread)).await;
    assert_eq!(refused.unwrap_err().reason.as_str(), "canvas_needed");
}

#[tokio::test]
async fn a_page_of_a_tincture_that_was_removed_writes_nothing_more() {
    let home = Live::new().await;
    let (frame, path) = home.open("t:local.weather-lookup", None).await.unwrap();
    let (canvas, _) = home.open("t:local.canvas", None).await.unwrap();
    let put = async |frame, at| home.put(frame, None, ("city", Some("1"), at)).await;
    assert!(put(frame, 0).await.unwrap() == written(1));

    let args = compendium::ops::EntryRemoveArgs {
        entry: entry("t:local.weather-lookup"),
    };
    let call = home
        .sanctum
        .gate()
        .admit::<compendium::ops::EntryRemove>(&home.alice, raw(&args))
        .await
        .unwrap();
    done(home.compendium.entries().remove(call).await.unwrap());
    let is_gone = async |at| {
        let refused = put(frame, at).await.map(drop).unwrap_err();
        assert_eq!(refused.class, Class::NotFound);
        assert!(home.state(frame, None).await.is_err());
        let file = path
            .rsplit_once("/dist/")
            .map_or("index.html", |_| "dist/index.html");
        assert!(home.compendium.frames().file(frame, file).await.is_err());
    };
    is_gone(0).await;
    is_gone(1).await;
    // Another tincture's page goes on.
    assert!(put(canvas, 0).await.unwrap() == written(1));

    // It comes back with nothing of what it was, and the page that was open
    // before is still of nothing.
    let shipped = Shipped::read(&seed_folder(), &entry("t:local.weather-lookup:0.5.0"));
    let athanor = home.athanor(&home.alice).await;
    fill(&home.compendium, athanor, &[shipped.unwrap()])
        .await
        .unwrap();
    is_gone(0).await;
    let (again, _) = home.open("t:local.weather-lookup", None).await.unwrap();
    assert!(put(again, 0).await.unwrap() == written(1));
}

/// A shared thread is drawn by its own copy of a canvas: whoever sits there
/// opens it by their seat, whatever they have in their own athanor.
#[tokio::test]
async fn a_shared_thread_is_drawn_by_the_page_it_has_of_its_own() {
    let home = Live::new().await;
    let me = home.alice.person().unwrap();
    let gate = home.sanctum.gate();
    let thread = home.studio().await;
    let there = Some(ThreadRef::Shared(thread));
    let is_nowhere = async || {
        let refused = home.open("t:local.canvas", there).await.unwrap_err();
        assert_eq!(refused.class, Class::NotFound);
    };
    is_nowhere().await;

    home.sets_page(thread).await;

    // It is the thread's by now, and removing what it was copied from takes
    // nothing of it away.
    let (own, _) = home.open("t:local.canvas", None).await.unwrap();
    let (early, _) = home.open("t:local.canvas", there).await.unwrap();
    home.removes("t:local.canvas").await;
    assert!(home.open("t:local.canvas", None).await.is_err());
    assert!(home.put(own, None, ("a", Some("1"), 0)).await.is_err());
    let (late, _) = home.open("t:local.canvas", there).await.unwrap();
    assert!(home.put(early, there, ("a", Some("1"), 0)).await.unwrap() == written(1));
    assert!(home.put(late, there, ("a", Some("2"), 1)).await.unwrap() == written(2));
    let file = home.compendium.frames().file(late, "index.html").await;
    assert!(file.is_ok());
    // It is that page of the thread and no other tincture there.
    let other = home.open("t:local.weather-lookup", there).await;
    assert_eq!(other.unwrap_err().class, Class::NotFound);

    // Whoever sits there no more has nothing of it open.
    let leaves = SharedThreadRemoveArgs { person: me, thread };
    let call = gate.admit::<SharedThreadRemove>(&home.alice, raw(&leaves));
    let left = SharedThreadHandlers::remove(&*home.sanctum, call.await.unwrap()).await;
    assert!(left.is_ok());
    let refused = home.put(late, there, ("a", Some("3"), 2)).await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::NotFound);
    is_nowhere().await;
}

/// Whoever sits there gives a shared thread another page, and everyone who
/// had the one before open is shown the new one.
#[tokio::test]
async fn another_page_ends_what_was_open_on_the_one_before() {
    let home = Live::new().await;
    let thread = home.studio().await;
    let there = Some(ThreadRef::Shared(thread));
    let pages = async |canvas, at| home.pages(&home.alice, (thread, canvas, at)).await;
    // Only a canvas draws a thread, and only one its person has.
    let refused = pages("t:local.weather-lookup", 0).await.map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "canvas_needed");
    let refused = pages("t:local.nothing", 0).await.map(drop);
    assert_eq!(refused.unwrap_err().class, Class::NotFound);
    let none = FramePageAnswer::Changed {
        canvas: None,
        revision: 0,
    };
    assert!(pages("t:local.canvas", 3).await.unwrap() == none);

    home.sets_page(thread).await;
    let (first, _) = home.open("t:local.canvas", there).await.unwrap();
    let (own, _) = home.open("t:local.canvas", None).await.unwrap();
    // The answer was lost, and it is asked again: nothing is set anew.
    let set = |revision| FramePageAnswer::Written { revision };
    assert!(pages("t:local.canvas", 0).await.unwrap() == set(1));
    assert!(home.put(first, there, ("a", Some("1"), 0)).await.unwrap() == written(1));

    let athanor = home.athanor(&home.alice).await;
    let kanban = Shipped::read(&seed_folder(), &entry("t:local.kanban:1.4.1")).unwrap();
    fill(&home.compendium, athanor, &[kanban]).await.unwrap();
    let changed = FramePageAnswer::Changed {
        canvas: Some(entry("t:local.canvas:0.15.6")),
        revision: 1,
    };
    assert!(pages("t:local.kanban", 0).await.unwrap() == changed);
    assert!(pages("t:local.kanban", 1).await.unwrap() == set(2));
    // What was open there is over, and what she has open of her own is not.
    let refused = home.put(first, there, ("a", Some("2"), 1)).await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::NotFound);
    let file = home.compendium.frames().file(first, "index.html").await;
    assert!(file.is_err());
    assert!(home.put(own, None, ("a", Some("1"), 0)).await.unwrap() == written(1));
    assert!(home.open("t:local.canvas", there).await.is_err());
    // The page is another, and what the thread kept is not.
    let (next, _) = home.open("t:local.kanban", there).await.unwrap();
    assert!(home.put(next, there, ("a", Some("2"), 1)).await.unwrap() == written(2));

    // Whoever does not sit there gives it nothing.
    let elsewhere = prima::SharedThreadId::mint(1, [6; 10]);
    let refused = home
        .pages(&home.alice, (elsewhere, "t:local.canvas", 0))
        .await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::NotFound);
}

/// The same manifest over other bytes is another page: whoever asks for that
/// is not told that it is there.
#[tokio::test]
async fn a_page_of_other_bytes_is_not_the_one_that_was_set() {
    let home = Live::new().await;
    let thread = home.studio().await;
    home.sets_page(thread).await;
    let made = Folder::new();
    let named = "entries/local/t/canvas/0.15.6";
    copies(&seed_folder().join(named), &made.0.join(named));
    let page = made.0.join(named).join("dist/index.html");
    let bytes = [std::fs::read(&page).unwrap(), b"<!-- -->".to_vec()].concat();
    std::fs::write(&page, bytes).unwrap();
    let other = Shipped::read(&made.0, &entry("t:local.canvas:0.15.6")).unwrap();
    let first = Shipped::read(&seed_folder(), &entry("t:local.canvas:0.15.6")).unwrap();
    assert_eq!(other.manifest(), first.manifest());
    assert_ne!(other.artifact(), first.artifact());

    home.removes("t:local.canvas").await;
    let athanor = home.athanor(&home.alice).await;
    fill(&home.compendium, athanor, &[other]).await.unwrap();
    let asks = async |at| {
        let asked = home.pages(&home.alice, (thread, "t:local.canvas", at));
        asked.await.unwrap()
    };
    let changed = FramePageAnswer::Changed {
        canvas: Some(entry("t:local.canvas:0.15.6")),
        revision: 1,
    };
    assert!(asks(0).await == changed);
    assert!(asks(1).await == FramePageAnswer::Written { revision: 2 });
    // And that one is there now, however often it is asked for.
    assert!(asks(1).await == FramePageAnswer::Written { revision: 2 });
}

/// A folder of a test's own, which goes with it.
struct Folder(std::path::PathBuf);

impl Folder {
    fn new() -> Self {
        let name = format!("cyfr-page-{}", std::process::id());
        Self(std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join(name))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn copies(from: &std::path::Path, to: &std::path::Path) {
    std::fs::create_dir_all(to).unwrap();
    for held in std::fs::read_dir(from).unwrap() {
        let held = held.unwrap();
        let to = to.join(held.file_name());
        if held.file_type().unwrap().is_dir() {
            copies(&held.path(), &to);
        } else {
            std::fs::copy(held.path(), to).unwrap();
        }
    }
}

/// A page says something to its person's Aqua in a thread of theirs, once
/// however often it does before the Aqua is told.
#[tokio::test]
async fn a_page_of_ones_own_thread_says_what_it_keeps_to_ones_aqua() {
    let home = Live::new().await;
    let own = ThreadId::mint(1, [1; 10]);
    let there = Some(ThreadRef::Own(own));
    let (page, _) = home.open("t:local.canvas", there).await.unwrap();
    let store = home.sanctum.store().clone();
    heard(&store).await;
    let sends = async |key, value, at| {
        let kept = (key, value, at);
        home.puts(page, there, kept, Some(true)).await.unwrap()
    };
    assert!(
        home.put(page, there, ("quiet", Some("0"), 0))
            .await
            .unwrap()
            == written(1)
    );
    assert!(sends("draft", Some("1"), 0).await == written(2));
    assert!(sends("draft", Some("2"), 2).await == written(3));
    assert!(sends("days", Some("[4]"), 0).await == written(4));
    // Of one that is another by now nothing is kept, and nothing said.
    assert!(matches!(
        sends("quiet", Some("9"), 0).await,
        FramePutAnswer::Changed { .. }
    ));
    let me = home.alice.person().unwrap();
    let owed = (
        "compendium.frame.sent".to_owned(),
        serde_json::json!({ "thread": own, "person": me }),
    );
    // Each is owed, and the first that is heard takes all there is.
    assert_eq!(heard(&store).await, [owed.clone(), owed.clone(), owed]);
    let athanor = home.athanor(&home.alice).await;
    let takes = async || {
        let frames = home.compendium.frames();
        let taken = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            frames.takes_sent(&rows, own)
        });
        let taken = taken.await.unwrap().into_iter();
        taken
            .map(|it| {
                (
                    it.key.as_str().to_owned(),
                    it.value.map(|it| prima::json::write(&it)),
                )
            })
            .collect::<Vec<_>>()
    };
    let kept = |key: &str, value: Option<&str>| (key.to_owned(), value.map(str::to_owned));
    let first = [kept("days", Some("[4]")), kept("draft", Some("2"))];
    assert_eq!(takes().await, first);
    assert!(takes().await.is_empty());
    // A press whose answer was lost was said the first time.
    assert!(sends("days", Some("[4]"), 0).await == written(4));
    assert!(heard(&store).await.is_empty() && takes().await.is_empty());
    assert!(sends("days", None, 4).await == written(5));
    assert_eq!(heard(&store).await.len(), 1);
    assert_eq!(takes().await, [kept("days", None)]);
}

/// A page that others look at, or that draws no thread, says nothing to
/// anyone's Aqua, and keeps nothing it was to say.
#[tokio::test]
async fn no_other_page_says_anything_to_an_aqua() {
    let home = Live::new().await;
    let thread = home.studio().await;
    home.sets_page(thread).await;
    let store = home.sanctum.store().clone();
    heard(&store).await;
    for (named, there) in [
        ("t:local.canvas", Some(ThreadRef::Shared(thread))),
        ("t:local.canvas", None),
        ("t:local.weather-lookup", None),
    ] {
        let (page, _) = home.open(named, there).await.unwrap();
        let sent = home
            .puts(page, there, ("a", Some("1"), 0), Some(true))
            .await;
        let refused = sent.map(drop).unwrap_err();
        assert_eq!(refused.class, Class::InvalidArgument, "{named}");
        assert_eq!(refused.reason.as_str(), "no_aqua_here", "{named}");
        // It was not kept either: the first to be is.
        let kept = home
            .puts(page, there, ("b", Some("1"), 0), Some(false))
            .await;
        assert!(
            matches!(kept, Ok(FramePutAnswer::Written { .. })),
            "{named}"
        );
        let again = home.put(page, there, ("a", Some("1"), 0)).await;
        assert!(
            matches!(again, Ok(FramePutAnswer::Written { .. })),
            "{named}"
        );
        home.puts(page, there, ("a", None, 2), None).await.unwrap();
        home.puts(page, there, ("b", None, 1), None).await.unwrap();
    }
    assert!(heard(&store).await.is_empty());
}

/// What a page is told as it begins is what the home keeps of whom it is
/// shown to and where, and never what its opener says but for the subject.
#[tokio::test]
async fn a_page_is_told_what_it_is_opened_on() {
    let home = Live::new().await;
    let told = async |named, thread, subject| {
        let opened = home.opened(named, thread, subject).await.unwrap();
        let FrameOpenAnswer::Opened {
            canvas,
            thread,
            subject,
            ..
        } = opened;
        serde_json::json!({ "canvas": canvas, "thread": thread, "subject": subject })
    };
    let nothing = serde_json::json!({ "canvas": null, "thread": null, "subject": null });
    assert_eq!(told("t:local.weather-lookup", None, None).await, nothing);
    let subject = Subject {
        id: "trips/lisbon.png".to_owned(),
        kind: SubjectKind::File,
    };
    let on = told("t:local.weather-lookup", None, Some(subject.clone())).await;
    assert_eq!(
        on["subject"],
        serde_json::json!({ "kind": "file", "id": "trips/lisbon.png" })
    );
    for wrong in ["../etc", " a", "a b", "a\nb", "é"] {
        let subject = Subject {
            id: wrong.to_owned(),
            ..subject.clone()
        };
        let refused = home.opened("t:local.weather-lookup", None, Some(subject));
        let refused = refused.await.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "subject_malformed", "{wrong}");
    }

    let me = sanctum::testing::account(&home.sanctum, home.alice.person().unwrap()).await;
    let prefs = serde_json::json!({ "document": { "widgets": {}, "canvas": {} }, "revision": 0 });
    let own = ThreadId::mint(1, [1; 10]);
    let canvas = serde_json::json!({ "person": { "name": me }, "prefs": prefs });
    for (thread, kind) in [(own, "workspace"), (crews(), "crew")] {
        assert_eq!(
            told("t:local.canvas", Some(ThreadRef::Own(thread)), None).await,
            serde_json::json!({
                "canvas": canvas, "subject": null,
                "thread": { "kind": kind, "id": thread, "title": "Move the blog" },
            })
        );
    }
    // One that is not theirs, or never was, is opened by nobody.
    let refused = home.open("t:local.canvas", Some(ThreadRef::Own(nobodys())));
    let refused = refused.await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "thread_not_found");

    // A shared thread's page is told nothing of what its person likes.
    let thread = home.studio().await;
    home.sets_page(thread).await;
    assert_eq!(
        told("t:local.canvas", Some(ThreadRef::Shared(thread)), None).await,
        serde_json::json!({
            "canvas": { "person": { "name": me } }, "subject": null,
            "thread": { "kind": "shared", "id": thread, "title": "Studio" },
        })
    );
}

#[tokio::test]
async fn a_call_that_opened_a_frame_is_answered_again_as_it_was() {
    let home = Live::new().await;
    let args = FrameOpenArgs {
        entry: entry("t:local.canvas"),
        subject: Some(Subject {
            id: "run_1".to_owned(),
            kind: SubjectKind::Run,
        }),
        thread: Some(ThreadRef::Own(ThreadId::mint(1, [1; 10]))),
    };
    let opens = async || {
        let (first, again) = (home.compendium.clone(), home.compendium.clone());
        let call = RawCall {
            idem: Some("once".to_owned()),
            ..raw(&args)
        };
        let answered = home.sanctum.gate().answer::<FrameOpen>(
            &home.alice,
            call,
            move |call| Box::pin(async move { FrameHandlers::open(&*first, call).await }),
            move |call| Box::pin(async move { again.open_repeat(call).await }),
        );
        answered.await.map(|answer| answer.get().to_owned())
    };
    let opened = opens().await.unwrap();
    assert!(
        opened.contains(r#""subject":{"id":"run_1","kind":"run"}"#),
        "{opened}"
    );
    assert_eq!(opens().await.unwrap(), opened);
    // Once it has ended there is nothing of it to answer.
    home.removes("t:local.canvas").await;
    assert_eq!(opens().await.unwrap_err().class(), Class::Uncertain);
}

#[tokio::test]
async fn how_a_person_likes_a_canvas_is_one_document_for_every_frame_of_it() {
    let home = Live::new().await;
    let (frame, _) = home.open("t:local.canvas", None).await.unwrap();
    let there = Some(ThreadRef::Own(ThreadId::mint(1, [1; 10])));
    let (other, _) = home.open("t:local.canvas", there).await.unwrap();
    let is = |is_kept: bool, document: &str, at: u64| Ok((is_kept, document.to_owned(), at));
    let runs = r#"{"widgets":{"runs":{"on":false}}}"#;
    let first = r#"{"canvas":{},"widgets":{"runs":{"on":false}}}"#;
    assert_eq!(home.likes(frame, runs, 0).await, is(true, first, 1));
    // The very change, asked again, is the one that was made.
    assert_eq!(home.likes(frame, runs, 0).await, is(true, first, 1));
    let more = r#"{"widgets":{"attention":{"on":true}}}"#;
    assert_eq!(home.likes(other, more, 0).await, is(false, first, 1));
    let both = r#"{"canvas":{},"widgets":{"attention":{"on":true},"runs":{"on":false}}}"#;
    assert_eq!(home.likes(other, more, 1).await, is(true, both, 2));

    let reason = |came: Result<_, Refusal>| came.unwrap_err().reason.as_str().to_owned();
    let wild = home.likes(frame, r#"{"widgets":{"clock":{}}}"#, 2).await;
    assert_eq!(reason(wild), "preferences_undeclared");
    let (weather, _) = home.open("t:local.weather-lookup", None).await.unwrap();
    assert_eq!(reason(home.likes(weather, runs, 0).await), "no_preferences");
    let gone = FrameId::mint(1, [9; 10]);
    assert_eq!(reason(home.likes(gone, runs, 0).await), "frame_not_found");
    // A shared thread's page is others' too: it neither reads nor writes any.
    let thread = home.studio().await;
    home.sets_page(thread).await;
    let shared = Some(ThreadRef::Shared(thread));
    let (shared, _) = home.open("t:local.canvas", shared).await.unwrap();
    assert_eq!(reason(home.likes(shared, runs, 2).await), "no_preferences");

    // It goes with the canvas, whose name begins with none.
    home.removes("t:local.canvas").await;
    let canvas = Shipped::read(&seed_folder(), &entry("t:local.canvas:0.15.6"));
    let athanor = home.athanor(&home.alice).await;
    fill(&home.compendium, athanor, &[canvas.unwrap()])
        .await
        .unwrap();
    let opened = home.opened("t:local.canvas", None, None).await.unwrap();
    let FrameOpenAnswer::Opened { canvas, .. } = opened;
    assert_eq!(canvas.unwrap().prefs.unwrap().revision, 0);
}

/// The call by which a person gives a shared thread a page, as whoever owns
/// shared threads declares one.
struct SetPage;

#[derive(Clone, Serialize, serde::Deserialize)]
struct SetPageArgs {
    thread: prima::SharedThreadId,
    canvas: prima::EntryRef,
    at: u64,
}

impl prima::op::Bounded for SetPageArgs {
    fn check(&self) -> Result<(), prima::op::OutOfBounds> {
        Ok(())
    }
}

impl prima::Operation for SetPage {
    const NAME: prima::OpName = prima::OpName::declared("test.page");
    const DECL: &'static prima::op::OpDecl = &prima::op::OpDecl {
        name: Self::NAME,
        planes: &[prima::Plane::External, prima::Plane::Turn],
        caller: prima::op::CallerClass::Any,
        scope: prima::op::ScopeClass::Thread,
        ..*FramePut::DECL
    };
    type Args = SetPageArgs;
    type Answer = ();

    fn thread(args: &SetPageArgs) -> Option<ThreadRef> {
        Some(ThreadRef::Shared(args.thread))
    }
}

impl SetsPage for SetPage {
    fn sets(args: &SetPageArgs) -> PageSet<'_> {
        PageSet {
            thread: args.thread,
            canvas: &args.canvas,
            at: Revision(args.at),
        }
    }
}

#[tokio::test]
async fn a_shared_threads_page_is_set_by_a_persons_own_call_for_that_page() {
    // A turn of theirs goes on meanwhile.
    let (turn, first) = (prima::TurnId::mint(1, [1; 10]), prima::Generation::FIRST);
    let fences = sanctum::testing::Fences::default();
    let turn = Caller::Turn(sanctum::TurnClaim::new(turn, first, me(), None));
    fences.open(me(), turn.execution().unwrap());
    let parts = Home::parts();
    let parts = Parts {
        catalog: parts.catalog.with::<SetPage>(),
        fences: Arc::new(fences),
        ..parts
    };
    let home = Home::of(Arc::new(FakeBuilds::default()), parts);
    let canvas = Shipped::read(&seed_folder(), &entry("t:local.canvas:0.15.6")).unwrap();
    home.fill(athanor_of(me()), &[canvas]).await.unwrap();

    let (thread, pair) = (people().thread, people().pair);
    let sets = |thread, canvas: &str, at| SetPageArgs {
        thread,
        canvas: entry(canvas),
        at,
    };
    let set = async |caller: &Caller, args: SetPageArgs, at: u64| {
        let call = home.admit_as::<SetPage>(caller, args).await;
        let frames = home.compendium.frames();
        let copy = home.read(athanor_of(me()), |compendium, rows| {
            compendium.frames().canvas(rows, &entry("t:local.canvas"))
        });
        let copy = copy.await.unwrap();
        let page = frames.stage_page(copy, thread, athanor_of(me())).await;
        let page = page.unwrap();
        let set = home.sanctum.store().write(Lane::Normal, move |tx| {
            let seat = call.seat(tx, thread)?;
            let by = PageWriter::Person(&call);
            frames.copy_page(&tx.shared(&seat), by, page, Revision(at))
        });
        set.await
    };
    let person = person(me());
    let good = || sets(thread, "t:local.canvas", 0);
    for (label, caller, args, at) in [
        ("a turn", &turn, good(), 0),
        (
            "another thread's",
            &person,
            sets(pair, "t:local.canvas", 0),
            0,
        ),
        ("another page", &person, sets(thread, "t:local.board", 0), 0),
        (
            "another version",
            &person,
            sets(thread, "t:local.canvas:0.15.5", 0),
            0,
        ),
        (
            "another revision",
            &person,
            sets(thread, "t:local.canvas", 3),
            0,
        ),
    ] {
        let refused = set(caller, args, at).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "write_not_said", "{label}");
    }
    let done = |revision| StateWrite::Written {
        revision: Revision(revision),
    };
    assert_eq!(set(&person, good(), 0).await, Ok(done(1)));
    let next = sets(thread, "t:local.canvas:0.15.6", 1);
    assert_eq!(set(&person, next, 1).await, Ok(done(2)));
}

#[tokio::test]
async fn a_binding_forgets_the_keys_that_went_longest_ago_and_says_so() {
    let home = Home::new();
    let compendium = home.compendium.clone();
    let athanor = athanor_of(me());
    let turned = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let (rows, frames) = (tx.athanor(&grant), compendium.frames());
        let binding = compendium::Binding::Tincture(entry("t:local.canvas"));
        let nothing = ScopeSet::new();
        let put = |key: &str, value: Value, at| {
            let key = StateKey::parse(key).unwrap();
            frames.write_own(&rows, &binding, &nothing, &key, &value, Revision(at))
        };
        assert!(matches!(
            put("kept", 1_u64.into(), 0)?,
            StateWrite::Written { .. }
        ));
        for n in 0..300_u64 {
            let key = format!("k{n}");
            let StateWrite::Written { revision } = put(&key, n.into(), 0)? else {
                panic!("nobody else writes")
            };
            assert!(matches!(
                put(&key, Value::Null, revision.0)?,
                StateWrite::Written { .. }
            ));
        }
        let from = |at| frames.state(&rows, &binding, Revision(at));
        // From the start there is what there is, and from a place that is
        // forgotten there is no telling what went.
        assert_eq!(from(0)?.len(), 1);
        assert_eq!(from(3).unwrap_err().reason.as_str(), "state_place_stale");
        assert_eq!(from(597)?.len(), 2);
        // A run that reads it has read this athanor.
        let sources: Vec<_> = from(0)?[0].sources.iter().copied().collect();
        assert_eq!(sources, [ScopeId::Athanor(athanor)]);
        Ok::<_, Refusal>(())
    });
    turned.await.unwrap();
}

/// A press of `who` in a page of the shared thread.
fn press(value: &str, at: u64) -> FramePutArgs {
    FramePutArgs {
        at,
        frame: FrameId::mint(1, [1; 10]),
        key: "card:1".to_owned(),
        send: None,
        thread: Some(ThreadRef::Shared(people().thread)),
        value: Some(value.to_owned()),
    }
}

/// Writes as the page's handler does, for a press the Gate let through.
async fn presses(
    home: &Home,
    who: usize,
    pressed: FramePutArgs,
    (key, value, at): (&str, u64, u64),
) -> Result<StateWrite, Refusal> {
    let call = home
        .admit_as::<FramePut>(&person(people().seated[who]), pressed)
        .await;
    let (compendium, key) = (home.compendium.clone(), StateKey::parse(key).unwrap());
    let written = home.sanctum.store().write(Lane::Normal, move |tx| {
        let seat = call.seat(tx, people().thread)?;
        let (rows, by) = (tx.shared(&seat), Writer::Person(&call));
        compendium
            .frames()
            .write(&rows, by, &key, &value.into(), Revision(at))
    });
    written.await
}

#[tokio::test]
async fn of_two_seated_who_write_at_once_the_second_reads_again() {
    let home = Home::new();
    let written = |revision| StateWrite::Written {
        revision: Revision(revision),
    };
    let key = "card:1";
    assert_eq!(
        presses(&home, 0, press("1", 0), (key, 1, 0)).await,
        Ok(written(1))
    );
    let late = presses(&home, 1, press("2", 0), (key, 2, 0)).await;
    let conflict = StateWrite::Conflict {
        current: 1_u64.into(),
        revision: Revision(1),
    };
    assert_eq!(late, Ok(conflict));
    assert_eq!(
        presses(&home, 1, press("2", 1), (key, 2, 1)).await,
        Ok(written(2))
    );
    // A press is good for the write it was, and for no other.
    for other in [(key, 3, 2), ("card:2", 2, 2), (key, 2, 1)] {
        let refused = presses(&home, 0, press("2", 2), other).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "write_not_said", "{other:?}");
    }
    let own = FramePutArgs {
        send: None,
        thread: None,
        ..press("2", 2)
    };
    assert!(presses(&home, 0, own, (key, 2, 2)).await.is_err());
    // What a person pressed was drawn from nothing they did not know.
    let compendium = home.compendium.clone();
    let kept = home.sanctum.store().read(move |tx| {
        let thread = people().thread;
        let seat = arca::testkit::seated(tx, thread, people().seated[2]);
        let binding = compendium::Binding::Shared(thread);
        compendium
            .frames()
            .state(&tx.shared(&seat), &binding, Revision(0))
    });
    let [kept] = &kept.await.unwrap()[..] else {
        panic!("one key")
    };
    let thread = ScopeId::Shared(people().thread);
    assert_eq!(kept.sources.iter().copied().collect::<Vec<_>>(), [thread]);
}

#[tokio::test]
async fn whoever_does_not_sit_there_writes_nothing() {
    let home = Home::new();
    let outside = person(people().administrator);
    let args = LayoutPutArgs {
        at: 0,
        document: Document::parse("{}").unwrap(),
    };
    let call = home.admit_as::<LayoutPut>(&outside, args).await;
    let sat = home.sanctum.store().write(Lane::Normal, move |tx| {
        call.seat(tx, people().thread).map(drop)
    });
    assert_eq!(sat.await.unwrap_err().class, Class::NotFound);
}

#[tokio::test]
async fn what_a_turn_says_it_writes_is_what_it_is_asked_about() {
    let key = StateKey::parse("a").unwrap();
    let said =
        |value: u64, at| Frames::said(people().thread, &key, &value.into(), Revision(at)).unwrap();
    assert_eq!(said(1, 1), said(1, 1));
    assert!(said(1, 1) != said(2, 1) && said(1, 1) != said(1, 2));
}

#[tokio::test]
async fn a_layout_is_arranged_at_the_revision_it_was_read_at() {
    let home = Live::new().await;
    let layout = |daily: &str| {
        format!(r#"{{"daily":"{daily}","postures":{{}},"version":4,"workspace":"t:local.canvas"}}"#)
    };
    let put = async |document: &str, at| {
        let args = LayoutPutArgs {
            at,
            document: Document::parse(document).unwrap(),
        };
        let call = home
            .sanctum
            .gate()
            .admit::<LayoutPut>(&home.alice, raw(&args))
            .await;
        LayoutHandlers::put(&*home.compendium, call.unwrap()).await
    };
    let watch = async |after: Option<u64>| {
        let subject = RawSubject(raw(&LayoutChangesSubject {}).args);
        let grant = home
            .sanctum
            .gate()
            .open::<LayoutChanges>(&home.alice, subject)
            .await;
        let changes =
            LayoutHandlers::changes(&*home.compendium, grant.unwrap(), after.map(prima::Seq));
        changes.await.unwrap()
    };
    let mut changes = watch(None).await;
    // Until its person arranges one, it is the one that ships.
    let (at, shipped) = next(&mut changes).await;
    assert_eq!((at, shipped.revision), (0, 0));

    let (one, two) = (layout("t:local.one"), layout("t:local.two"));
    let written = |revision| LayoutPutAnswer::Written { revision };
    assert!(put(&one, 0).await.unwrap() == written(1));
    assert!(put(&one, 0).await.unwrap() == written(1));
    let LayoutPutAnswer::Changed { revision, document } = put(&two, 0).await.unwrap() else {
        panic!("another screen was first")
    };
    assert_eq!((revision, document), (1, Document::parse(&one).unwrap()));
    assert!(put(&two, 1).await.unwrap() == written(2));
    let (at, stands) = next(&mut changes).await;
    assert_eq!((at, stands.document), (2, Document::parse(&two).unwrap()));
    let refused = put(r#"{"version":3}"#, 2).await.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "layout_invalid");
    // One that has it already hears of the next change alone.
    let mut caught_up = watch(Some(2)).await;
    assert!(put(&one, 2).await.unwrap() == written(3));
    assert_eq!(next(&mut caught_up).await.0, 3);
}
