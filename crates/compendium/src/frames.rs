// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a tincture's frame is served, what its binding keeps, and the page a
//! shared thread has of its own.
//!
//! What frames keep belongs to one of three bindings: a person's own thread,
//! a tincture in its owner's athanor, or a shared thread. The first two are
//! read and written with an athanor's rows. A shared thread's are reached by
//! a live seat in it and by nothing else, and a run or a turn that writes
//! there is cleared against whoever sits there as it commits.

use std::sync::Arc;

use arca::{
    AthanorRead, AthanorTx, BlobRef, Charge, HolderId, ReadTx, Record, Row, ScopedRead, ScopedTx,
    SharedRead, SharedTx, StagedBlob, StoreError, Tx, Value as Column, WallTime, WriteTx,
};
use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::{
    Actor, AthanorId, Class, EntryRef, FrameId, Operation, PersonId, Reason, Refusal, Revision,
    ScopeId, ScopeSet, SharedThreadId, ThreadId, ThreadRef,
};
use sanctum::{Admitted, Clearance, Flow, FrameBinding, Said, Widening};

use crate::Core;
use crate::entries::tincture_files;
use crate::events::{self, FRAME_SENT, FRAME_STATE, FrameSent};
use crate::manifest::Manifest;
use crate::ops::{FramePage, FramePageArgs, FramePut};
use crate::rows::{CORRUPT, Columns, NOT_FOUND as NO_ENTRY, every_version, number, text_or_null};
use crate::state::{self, Met, REMEMBERED, StateKey};
use crate::tables::{
    ADD_PAGE, ADD_SENT, ADD_STATE, CompendiumTables, DROP_PAGE, DROP_SENT, DROP_STATE,
    FIRST_SERVED, OPENED_NO_MORE, OPENED_ON, PAGE, SENT_KEYS, SERVED, SERVED_OF, SERVES,
    SERVES_NO_MORE, SET_STATE, STATE, STATE_AFTER, STATE_GONE, STATE_KEPT,
};
use crate::tincture::rules::{FramePolicy, content_type};

/// What a frame is told of a file it does not have, of a frame that ended
/// and of one that never was.
const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);
const NOT_SAID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("write_not_said"),
    "This is not the write that was asked about.",
);
pub(crate) const NOT_A_CANVAS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("canvas_needed"),
    "Only a canvas draws a thread.",
);
const PLACE_STALE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("state_place_stale"),
    "Too much has changed since. Read it from the start.",
);

/// One file of a frame.
#[derive(Clone, PartialEq, Eq)]
pub struct FrameFile {
    pub content_type: &'static str,
    pub bytes: Vec<u8>,
    pub policy: FramePolicy,
}

/// What one frame is served: a version's files, wherever they are kept.
pub(crate) struct Serving {
    pub(crate) manifest: Manifest,
    pub(crate) files: BlobRef,
}

impl Record for Serving {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let manifest = Manifest::read(&row.entry("entry")?, row.text("manifest")?.as_bytes());
        Ok(Self {
            manifest: manifest.map_err(|_| CORRUPT)?,
            files: BlobRef {
                scope: ScopeId::parse(row.text("files_scope")?).map_err(|_| CORRUPT)?,
                digest: row.digest("files_digest")?,
                size: row.count("files_bytes")?,
            },
        })
    }
}

/// What `frame` is served, if it was opened here.
pub(crate) fn serving<'x>(tx: &impl HomeRows<'x>, frame: FrameId) -> Result<Serving, Refusal> {
    let frame = frame.to_string();
    tx.served([("frame_id", Column::Text(&frame))])?
        .ok_or(NOT_FOUND)
}

/// What `frame` was opened on, as whoever opened it said.
pub(crate) fn opened_on<'x>(
    tx: &impl HomeRows<'x>,
    frame: FrameId,
) -> Result<Option<String>, Refusal> {
    let frame = frame.to_string();
    let on = tx.opened_on([("frame_id", Column::Text(&frame))])?;
    Ok(on.and_then(|it| it.0))
}

pub(crate) struct OpenedOn(Option<String>);

impl Record for OpenedOn {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.maybe("subject").map(Self)
    }
}

/// Either kind of transaction, as far as what frames are served goes.
pub(crate) trait HomeRows<'x>: Tx<'x> {
    fn served(&self, at: [(&'static str, Column<'_>); 1]) -> Result<Option<Serving>, StoreError>;

    fn opened_on(
        &self,
        at: [(&'static str, Column<'_>); 1],
    ) -> Result<Option<OpenedOn>, StoreError>;
}

impl<'x> HomeRows<'x> for arca::ReadTx<'x> {
    fn served(&self, at: [(&'static str, Column<'_>); 1]) -> Result<Option<Serving>, StoreError> {
        self.home::<CompendiumTables>().one(SERVED, at)
    }

    fn opened_on(
        &self,
        at: [(&'static str, Column<'_>); 1],
    ) -> Result<Option<OpenedOn>, StoreError> {
        self.home::<CompendiumTables>().one(OPENED_ON, at)
    }
}

impl<'x> HomeRows<'x> for WriteTx<'x> {
    fn served(&self, at: [(&'static str, Column<'_>); 1]) -> Result<Option<Serving>, StoreError> {
        self.home::<CompendiumTables>().one(SERVED, at)
    }

    fn opened_on(
        &self,
        at: [(&'static str, Column<'_>); 1],
    ) -> Result<Option<OpenedOn>, StoreError> {
        self.home::<CompendiumTables>().one(OPENED_ON, at)
    }
}

struct ServedFrame(FrameId);

impl Record for ServedFrame {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let frame = FrameId::parse(row.text("frame_id")?);
        frame.map(Self).map_err(|_| CORRUPT)
    }
}

/// Whose data an open page works with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Binding {
    /// A thread of the athanor's own person.
    Thread(ThreadId),
    /// A tincture of the athanor, whichever version of it is open.
    Tincture(EntryRef),
    /// Everyone who sits in a shared thread.
    Shared(SharedThreadId),
}

impl Binding {
    /// The binding of an open frame, by what its own row says.
    pub fn of(frame: &sanctum::FrameContext) -> Self {
        match frame.binding() {
            FrameBinding::Tincture => Self::Tincture(frame.entry().unversioned()),
            FrameBinding::Thread(thread) => Self::Thread(thread),
            FrameBinding::Shared(thread) => Self::Shared(thread),
        }
    }

    /// The binding as its scope's rows name it.
    pub(crate) fn text(&self) -> String {
        match self {
            Self::Thread(thread) => format!("thread:{thread}"),
            Self::Tincture(entry) => format!("tincture:{}", entry.unversioned()),
            // The scope is the thread itself.
            Self::Shared(_) => "page".to_owned(),
        }
    }

    /// The thread a call has to name to reach it, which is how the Gate
    /// finds the caller's seat.
    pub(crate) fn thread(&self) -> Option<ThreadRef> {
        match self {
            Self::Thread(thread) => Some(ThreadRef::Own(*thread)),
            Self::Shared(thread) => Some(ThreadRef::Shared(*thread)),
            Self::Tincture(_) => None,
        }
    }
}

/// Who writes into a shared thread.
#[derive(Clone, Copy)]
pub enum Writer<'a> {
    /// A person, by a press in a page of theirs: the Gate's own witness of
    /// it. They chose to say it, and nothing was read for them.
    Person(&'a Admitted<FramePut>),
    /// A run or a turn: everything it drew on, and the digest of exactly
    /// this write (`Frames::said`).
    Flow(&'a Said),
}

/// An operation by which a person gives a shared thread another page.
/// Whoever declares one says what its call sets, and it sets nothing else.
pub trait SetsPage: Operation {
    fn sets(args: &Self::Args) -> PageSet<'_>;
}

/// The page a call sets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PageSet<'a> {
    pub thread: SharedThreadId,
    /// The canvas, at its version or as the one its person runs.
    pub canvas: &'a EntryRef,
    /// The revision the page was read at.
    pub at: Revision,
}

/// Who gives a shared thread another page.
#[derive(Clone, Copy)]
pub enum PageWriter<'a, O: SetsPage> {
    /// A person who sits there, by the call that sets this very page. A run
    /// or a turn that makes the same call is no person: what it says is
    /// cleared.
    Person(&'a Admitted<O>),
    Flow(&'a Said),
}

impl SetsPage for FramePage {
    fn sets(args: &FramePageArgs) -> PageSet<'_> {
        PageSet {
            thread: args.thread,
            canvas: &args.canvas,
            at: Revision(args.at),
        }
    }
}

/// What a write came to.
#[derive(Debug, Clone, PartialEq)]
#[must_use]
pub enum StateWrite {
    Written {
        revision: Revision,
    },
    /// Somebody wrote it since it was read. `null` is a key that is not
    /// there. The writer reads it again and decides again.
    Conflict {
        current: Value,
        revision: Revision,
    },
    /// Someone seated there could not have read what this draws on. Nothing
    /// is written, and the writer's person is asked.
    Widening(Widening),
}

/// One key of what a binding keeps.
#[derive(Debug, Clone, PartialEq)]
pub struct Kept {
    pub key: StateKey,
    /// None for a key that was removed.
    pub value: Option<Value>,
    pub revision: Revision,
    /// When it came to be so.
    pub at: WallTime,
    /// What whoever reads it has read: the scope it is kept in and, among a
    /// person's own, all a run or a turn drew it from.
    pub sources: ScopeSet,
}

struct StateRow {
    key: String,
    value: Option<String>,
    revision: Revision,
    sources: ScopeSet,
    at: WallTime,
}

impl Record for StateRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            key: row.text("key")?.to_owned(),
            value: row.maybe("value")?,
            revision: Revision(row.count("revision")?),
            sources: serde_json::from_str(row.text("source_scopes")?).map_err(|_| CORRUPT)?,
            at: WallTime(row.count("at")?),
        })
    }
}

impl StateRow {
    fn value(&self) -> Result<Option<Value>, StoreError> {
        let read = |text: &String| json::read(text.as_bytes()).map_err(|_| CORRUPT);
        self.value.as_ref().map(read).transpose()
    }

    /// It as whoever reads the rows of `scope` is given it.
    fn kept(self, scope: ScopeId) -> Result<Kept, Refusal> {
        let value = self.value()?;
        let mut sources = self.sources;
        sources.insert(scope);
        Ok(Kept {
            key: StateKey::parse(&self.key).map_err(|_| CORRUPT)?,
            value,
            revision: self.revision,
            at: self.at,
            sources,
        })
    }
}

struct Sum {
    keys: u64,
    bytes: u64,
}

impl Record for Sum {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            keys: row.count("keys")?,
            bytes: row.count("bytes")?,
        })
    }
}

struct Gone(Revision);

impl Record for Gone {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.count("revision").map(|it| Self(Revision(it)))
    }
}

/// A key a page said to its person's Aqua.
struct SentRow(String);

impl Record for SentRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.text("key").map(|key| Self(key.to_owned()))
    }
}

/// The key of a binding's own row. No page can name it.
const HEAD: &str = "";

fn row(rows: &impl ScopedRead, binding: &str, key: &str) -> Result<Option<StateRow>, Refusal> {
    let at = [
        ("binding", Column::Text(binding)),
        ("key", Column::Text(key)),
    ];
    Ok(rows.one(STATE, at)?)
}

fn set(
    rows: &impl ScopedTx,
    binding: &str,
    key: &str,
    there: bool,
    (value, revision, sources): (Option<&str>, Revision, &ScopeSet),
) -> Result<(), Refusal> {
    let sources = serde_json::to_string(sources).map_err(|_| CORRUPT)?;
    let row = [
        ("binding", Column::Text(binding)),
        ("key", Column::Text(key)),
        ("value", text_or_null(value)),
        ("revision", Column::Integer(number(revision.0)?)),
        ("source_scopes", Column::Text(&sources)),
        ("at", Column::Integer(number(rows.now().0)?)),
    ];
    rows.run(if there { SET_STATE } else { ADD_STATE }, row)?;
    Ok(())
}

/// Writes `key` at the revision its writer read. `clears` is asked once the
/// write would be made, and before any of it is.
fn write(
    rows: &impl ScopedTx,
    binding: &str,
    key: &StateKey,
    value: &Value,
    at: Revision,
    clears: impl FnOnce() -> Result<Result<ScopeSet, Widening>, Refusal>,
) -> Result<StateWrite, Refusal> {
    let text = state::written(value)?;
    let held = row(rows, binding, key.as_str())?;
    let stands = held.as_ref().map_or(Revision(0), |it| it.revision);
    let kept = held.as_ref().and_then(|it| it.value.as_deref());
    match state::met(stands, kept, text.as_deref(), at) {
        Met::Repeats => return Ok(StateWrite::Written { revision: stands }),
        Met::Conflicts => {
            let current = held.as_ref().map(StateRow::value).transpose()?.flatten();
            return Ok(StateWrite::Conflict {
                current: current.unwrap_or(Value::Null),
                revision: stands,
            });
        }
        Met::Writes => {}
    }
    let others = [
        ("binding", Column::Text(binding)),
        ("key", Column::Text(key.as_str())),
    ];
    let others: Option<Sum> = rows.one(STATE_KEPT, others)?;
    let others = others.ok_or(CORRUPT)?;
    state::room(others.keys, others.bytes, key, text.as_deref())?;
    let sources = match clears()? {
        Ok(sources) => sources,
        Err(widening) => return Ok(StateWrite::Widening(widening)),
    };
    let head = row(rows, binding, HEAD)?;
    let revision = Revision(head.as_ref().map_or(0, |it| it.revision.0) + 1);
    let written = (text.as_deref(), revision, &sources);
    set(rows, binding, key.as_str(), held.is_some(), written)?;
    // The keys removed longest ago are forgotten, and up to where is kept.
    let past = [
        ("binding", Column::Text(binding)),
        ("most", Column::Integer(REMEMBERED)),
    ];
    let past: Option<Gone> = rows.one(STATE_GONE, past)?;
    let mut floor = head.as_ref().and_then(|it| it.value.clone());
    if let Some(Gone(through)) = past {
        let through = through.0;
        let gone = [
            ("binding", Column::Text(binding)),
            ("through", Column::Integer(number(through)?)),
        ];
        rows.run(DROP_STATE, gone)?;
        floor = Some(through.to_string());
    }
    let nothing = ScopeSet::new();
    let next = (floor.as_deref(), revision, &nothing);
    set(rows, binding, HEAD, head.is_some(), next)?;
    rows.signal(FRAME_STATE);
    Ok(StateWrite::Written { revision })
}

/// Rows a seat opened: a shared thread's, and never an athanor's.
pub trait SeatedRead: ScopedRead + sealed::Seated {}

impl SeatedRead for SharedTx<'_, '_> {}
impl SeatedRead for SharedRead<'_, '_> {}

/// Rows a grant opened: an athanor's, and never a shared thread's.
pub trait OwnRead: ScopedRead + sealed::Own {}

impl OwnRead for AthanorTx<'_, '_> {}
impl OwnRead for AthanorRead<'_, '_> {}

mod sealed {
    pub trait Seated {}
    impl Seated for arca::SharedTx<'_, '_> {}
    impl Seated for arca::SharedRead<'_, '_> {}

    pub trait Own {}
    impl Own for arca::AthanorTx<'_, '_> {}
    impl Own for arca::AthanorRead<'_, '_> {}
}

/// A shared thread's page, as its row has it.
pub(crate) struct PageRow {
    pub(crate) manifest: Manifest,
    files: (Digest, u64),
    pub(crate) revision: Revision,
}

impl Record for PageRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let manifest = Manifest::read(&row.entry("entry")?, row.text("manifest")?.as_bytes());
        Ok(Self {
            manifest: manifest.map_err(|_| CORRUPT)?,
            files: (row.digest("files_digest")?, row.count("files_bytes")?),
            revision: Revision(row.count("revision")?),
        })
    }
}

/// The page of a shared thread, or none where nobody gave it one.
pub(crate) fn page(rows: &impl SeatedRead) -> Result<Option<(PageRow, Serving)>, Refusal> {
    let found: Option<PageRow> = rows.one(PAGE, ())?;
    Ok(found.map(|row| {
        let serving = Serving {
            manifest: row.manifest.clone(),
            files: BlobRef {
                scope: rows.scope(),
                digest: row.files.0,
                size: row.files.1,
            },
        };
        (row, serving)
    }))
}

/// A canvas version about to be copied into a shared thread.
#[derive(Clone)]
pub struct PageCopy {
    manifest: Manifest,
    files: BlobRef,
}

impl PageCopy {
    /// Whether `page` is a copy of it: the same manifest and the same bytes.
    pub(crate) fn is(&self, page: &PageRow) -> bool {
        self.manifest.digest == page.manifest.digest && self.files.digest == page.files.0
    }

    /// At its version.
    pub fn entry(&self) -> &EntryRef {
        &self.manifest.entry
    }
}

/// A copy whose bytes are where the thread's rows can take them.
pub struct StagedPage {
    manifest: Manifest,
    staged: StagedBlob,
    charge: Charge,
}

impl StagedPage {
    /// Of exactly this page, set where the thread's is at `at`.
    pub fn digest(&self, thread: SharedThreadId, at: Revision) -> Result<Digest, Refusal> {
        let write = object([
            ("what", "frame.page".into()),
            ("thread", thread.to_string().as_str().into()),
            ("entry", self.manifest.entry.to_string().as_str().into()),
            ("manifest", self.manifest.digest.to_string().as_str().into()),
            (
                "files",
                self.staged.blob().digest.to_string().as_str().into(),
            ),
            ("at", at.0.into()),
        ]);
        Ok(Digest::of_json(&write).map_err(|_| CORRUPT)?)
    }
}

/// Whether `said` may be written in this transaction: what it drew on, or
/// who would learn something new.
fn cleared(flow: &Flow, tx: &SharedTx<'_, '_>, said: &Said) -> Result<Option<Widening>, Refusal> {
    match flow.clear(tx, said)? {
        Clearance::Wider(widening) => Ok(Some(widening)),
        Clearance::Cleared(cleared) => {
            let here = ScopeId::Shared(cleared.thread()) == tx.scope();
            (here && cleared.digest() == said.digest)
                .then_some(None)
                .ok_or(NOT_SAID)
        }
    }
}

/// What is stored beside what `said` writes into `thread`, once `asks`
/// found that it may be written, or what its person is asked about. It has
/// to be of `digest`.
///
/// What was cleared for everyone seated in a thread is that thread's from
/// then on, and of nothing else: whoever reads it there has read the
/// thread. What it was drawn from stays with whoever wrote it.
fn said_of(
    said: &Said,
    thread: SharedThreadId,
    digest: Digest,
    asks: impl FnOnce(&Said) -> Result<Option<Widening>, Refusal>,
) -> Result<Result<ScopeSet, Widening>, Refusal> {
    if said.digest != digest {
        return Err(NOT_SAID);
    }
    Ok(match asks(said)? {
        None => Ok(ScopeSet::from_iter([ScopeId::Shared(thread)])),
        Some(widening) => Err(widening),
    })
}

pub struct Frames {
    pub(crate) core: Arc<Core>,
}

impl Frames {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The file at `path` of an open frame's version. An ended frame, one
    /// that never was and a file it does not have are refused alike.
    pub async fn file(&self, frame: FrameId, path: &str) -> Result<FrameFile, Refusal> {
        let sanctum = self.core.sanctum.clone();
        let served = self.core.store().read(move |tx| {
            // The frame's own row says whether it is open and of what. The
            // address reads nothing else of the home.
            let open = sanctum.frames().enter(tx, frame).map_err(|_| NOT_FOUND)?;
            let served = serving(tx, frame)?;
            let same = served.manifest.digest == open.manifest();
            same.then_some(served).ok_or(NOT_FOUND)
        });
        let served = served.await?;
        let content_type = content_type(path).ok_or(NOT_FOUND)?;
        let policy = FramePolicy::of(&served.manifest).ok_or(NOT_FOUND)?;
        let files = self.core.bytes(&served.files).await.map_err(|why| {
            // The entry was removed while its page was open.
            if why.class == Class::NotFound {
                NOT_FOUND
            } else {
                why
            }
        })?;
        let mut files = tincture_files(&files)?;
        Ok(FrameFile {
            content_type,
            bytes: files.remove(path).ok_or(NOT_FOUND)?,
            policy,
        })
    }

    /// What a page of `frame` may ask, while the frame is served anything.
    pub fn policy<'x>(&self, tx: &ReadTx<'x>, frame: FrameId) -> Result<FramePolicy, Refusal> {
        FramePolicy::of(&serving(tx, frame)?.manifest).ok_or(NOT_FOUND)
    }

    /// Writes down what `frame`, opened in this transaction on `subject`, is
    /// served, and forgets a few frames that ended.
    pub(crate) fn serves(
        core: &Core,
        tx: &WriteTx<'_>,
        frame: FrameId,
        serving: &Serving,
        subject: Option<&str>,
    ) -> Result<(), Refusal> {
        let home = tx.home::<CompendiumTables>();
        let first: Vec<ServedFrame> = home.many(FIRST_SERVED, ())?;
        for ServedFrame(earlier) in first {
            let over = core.sanctum.frames().enter(tx, earlier);
            if over.is_err_and(|why| why.class == Class::NotFound) {
                let earlier = earlier.to_string();
                home.run(SERVES_NO_MORE, [("frame_id", Column::Text(&earlier))])?;
            }
        }
        let Serving { manifest, files } = serving;
        let (frame, entry) = (frame.to_string(), manifest.entry.to_string());
        let (scope, digest) = (files.scope.to_string(), files.digest.to_string());
        home.run(
            SERVES,
            [
                ("frame_id", Column::Text(&frame)),
                ("entry", Column::Text(&entry)),
                ("manifest", Column::Text(&manifest.canonical)),
                ("files_scope", Column::Text(&scope)),
                ("files_digest", Column::Text(&digest)),
                ("files_bytes", Column::Integer(number(files.size)?)),
                ("subject", text_or_null(subject)),
            ],
        )?;
        Ok(())
    }

    /// Forgets what the open frames of a tincture that is removed were
    /// served, and the calls that opened them: each is a frame of nothing
    /// from then on, whatever comes to be under the same name.
    pub(crate) fn serves_no_more(
        tx: &WriteTx<'_>,
        rows: &impl ScopedTx,
        entry: &EntryRef,
    ) -> Result<(), Refusal> {
        let (home, scope) = (tx.home::<CompendiumTables>(), rows.scope().to_string());
        let (from, until) = every_version(entry);
        let of = [
            ("files_scope", Column::Text(&scope)),
            ("from", Column::Text(&from)),
            ("until", Column::Text(&until)),
        ];
        let served: Vec<ServedFrame> = home.many(SERVED_OF, of)?;
        for ServedFrame(frame) in served {
            let frame = frame.to_string();
            rows.run(OPENED_NO_MORE, [("frame_id", Column::Text(&frame))])?;
            home.run(SERVES_NO_MORE, [("frame_id", Column::Text(&frame))])?;
        }
        Ok(())
    }

    /// What a binding keeps that rose after `after`, in the order it rose.
    /// From the start, that is every key it has. `binding` is one of `rows`.
    pub fn state(
        &self,
        rows: &impl ScopedRead,
        binding: &Binding,
        after: Revision,
    ) -> Result<Vec<Kept>, Refusal> {
        let binding = placed(rows.scope(), binding)?;
        let head = row(rows, &binding, HEAD)?;
        let floor = head.and_then(|it| it.value?.parse::<u64>().ok());
        if after != Revision(0) && floor.is_some_and(|floor| after.0 < floor) {
            return Err(PLACE_STALE);
        }
        let from = [
            ("binding", Column::Text(&binding)),
            ("after", Column::Integer(number(after.0)?)),
        ];
        let found: Vec<StateRow> = rows.many(STATE_AFTER, from)?;
        let mut kept = Vec::new();
        for row in found {
            // A reader from the start is told of what is there alone.
            if row.value.is_some() || after != Revision(0) {
                kept.push(row.kept(rows.scope())?);
            }
        }
        Ok(kept)
    }

    /// The revision a binding is at: that of the last write of any key.
    pub fn revision(&self, rows: &impl ScopedRead, binding: &Binding) -> Result<Revision, Refusal> {
        let head = row(rows, &placed(rows.scope(), binding)?, HEAD)?;
        Ok(head.map_or(Revision(0), |it| it.revision))
    }

    /// Writes one key of a person's own thread's or a tincture's state, at
    /// the revision its writer read. Only its owner reads there, so nothing
    /// said there can widen, and `drew_on` is kept beside it all the same:
    /// whoever reads the key has read that too.
    pub fn write_own(
        &self,
        tx: &AthanorTx<'_, '_>,
        binding: &Binding,
        drew_on: &ScopeSet,
        key: &StateKey,
        value: &Value,
        at: Revision,
    ) -> Result<StateWrite, Refusal> {
        let binding = placed(tx.scope(), binding)?;
        write(tx, &binding, key, value, at, || Ok(Ok(drew_on.clone())))
    }

    /// What a run or a turn says it writes (`Said::digest`) when it is to
    /// write `value` under `key` of `thread` at `at`.
    pub fn said(
        thread: SharedThreadId,
        key: &StateKey,
        value: &Value,
        at: Revision,
    ) -> Result<Digest, Refusal> {
        state::digest(ScopeId::Shared(thread), key, value, at)
    }

    /// Writes one key of a shared thread's state, at the revision its writer
    /// read. `tx` is a live seat's. What a run or a turn writes is cleared in
    /// this very transaction against whoever sits there now, and is the
    /// thread's from then on: whoever reads the key has read the thread, and
    /// nothing its writer drew on. `null` removes the key.
    pub fn write(
        &self,
        tx: &SharedTx<'_, '_>,
        by: Writer<'_>,
        key: &StateKey,
        value: &Value,
        at: Revision,
    ) -> Result<StateWrite, Refusal> {
        let flow = self.core.sanctum.flow();
        write_shared(tx, by, (key, value, at), |said| cleared(&flow, tx, said))
    }

    /// Says `key` of what a page of `thread` keeps to its person's Aqua. The
    /// Aqua is told once of all that was said until then, each key as it
    /// stands.
    pub(crate) fn sends(
        &self,
        tx: &AthanorTx<'_, '_>,
        (thread, person): (ThreadId, PersonId),
        key: &StateKey,
        revision: Revision,
    ) -> Result<(), Refusal> {
        let id = thread.to_string();
        let sent: Vec<SentRow> = tx.many(SENT_KEYS, [("thread", Column::Text(&id))])?;
        // Whoever is handed the first takes all that is there by then, and the
        // rest find nothing. One that was passed over takes none with it.
        events::owe(tx, FRAME_SENT, &id, revision, &FrameSent { thread, person })?;
        if sent.iter().any(|SentRow(it)| it == key.as_str()) {
            return Ok(());
        }
        let row = [
            ("thread_id", Column::Text(&id)),
            ("key", Column::Text(key.as_str())),
        ];
        tx.run(ADD_SENT, row)?;
        Ok(())
    }

    /// What pages of `thread` said to its person's Aqua and it was not told
    /// yet, each key as it stands, for whoever tells it in `tx`.
    pub fn takes_sent(
        &self,
        tx: &AthanorTx<'_, '_>,
        thread: ThreadId,
    ) -> Result<Vec<Kept>, Refusal> {
        let id = thread.to_string();
        let of = [("thread", Column::Text(&id))];
        let sent: Vec<SentRow> = tx.many(SENT_KEYS, of)?;
        tx.run(DROP_SENT, of)?;
        let binding = placed(tx.scope(), &Binding::Thread(thread))?;
        let mut kept = Vec::new();
        for SentRow(key) in sent {
            // One that was removed so long ago that it is forgotten says
            // nothing any more.
            if let Some(row) = row(tx, &binding, &key)? {
                kept.push(row.kept(tx.scope())?);
            }
        }
        Ok(kept)
    }

    /// The canvas version named, or the active one, to copy into a shared
    /// thread: read from the athanor of the member who sets it.
    pub fn canvas(&self, rows: &impl OwnRead, canvas: &EntryRef) -> Result<PageCopy, Refusal> {
        let held = self.core.held(rows, canvas)?;
        let page = held.manifest.page.as_ref().ok_or(NO_ENTRY)?;
        if page.canvas.is_none() {
            return Err(NOT_A_CANVAS);
        }
        Ok(PageCopy {
            files: held.blob(rows),
            manifest: held.manifest,
        })
    }

    /// Copies the canvas's bytes into `thread`, at the cost of the member
    /// whose athanor `payer` is.
    pub async fn stage_page(
        &self,
        copy: PageCopy,
        thread: SharedThreadId,
        payer: AthanorId,
    ) -> Result<StagedPage, Refusal> {
        let files = self.core.bytes(&copy.files).await?;
        let scope = ScopeId::Shared(thread);
        let (staged, charge) = self.core.stage(scope, payer, files).await?;
        Ok(StagedPage {
            manifest: copy.manifest,
            staged,
            charge,
        })
    }

    /// Gives a shared thread its own copy of a canvas, in place of the one
    /// it has at `at`. From then on it needs no member's athanor: its frames
    /// are served this copy, and removing the entry it was copied from
    /// changes nothing there.
    pub fn copy_page<O: SetsPage>(
        &self,
        tx: &SharedTx<'_, '_>,
        by: PageWriter<'_, O>,
        page: StagedPage,
        at: Revision,
    ) -> Result<StateWrite, Refusal> {
        let flow = self.core.sanctum.flow();
        copy_page(tx, by, page, at, |said| cleared(&flow, tx, said))
    }

    /// The version a shared thread is drawn by and the revision of its page,
    /// or none where nobody gave it one.
    pub fn page(&self, rows: &impl SeatedRead) -> Result<Option<(EntryRef, Revision)>, Refusal> {
        Ok(page(rows)?.map(|(row, _)| (row.manifest.entry, row.revision)))
    }
}

/// `binding` as the rows of `scope` name it: a shared thread's own are in
/// that thread's rows, and every other is in an athanor's.
fn placed(scope: ScopeId, binding: &Binding) -> Result<String, Refusal> {
    let here = match (scope, binding) {
        (ScopeId::Shared(thread), Binding::Shared(bound)) => thread == *bound,
        (ScopeId::Athanor(_), Binding::Thread(_) | Binding::Tincture(_)) => true,
        _ => false,
    };
    here.then(|| binding.text()).ok_or(NOT_FOUND)
}

fn seated(scope: ScopeId) -> Result<SharedThreadId, Refusal> {
    match scope {
        ScopeId::Shared(thread) => Ok(thread),
        ScopeId::Athanor(_) => Err(CORRUPT.into()),
    }
}

/// `Frames::write`, with whoever clears what a run or a turn says.
fn write_shared(
    tx: &SharedTx<'_, '_>,
    by: Writer<'_>,
    (key, value, at): (&StateKey, &Value, Revision),
    clears: impl FnOnce(&Said) -> Result<Option<Widening>, Refusal>,
) -> Result<StateWrite, Refusal> {
    let thread = seated(tx.scope())?;
    if let Writer::Person(call) = by {
        // The press is one of whoever sits here, on this key of this thread,
        // as it stood: no other write is theirs.
        let args = call.args();
        let text = state::written(value)?;
        let theirs = call.person() == tx.person()
            && args.thread == Some(ThreadRef::Shared(thread))
            && args.key == key.as_str()
            && Revision(args.at) == at
            && pressed(args.value.as_deref())? == text;
        if !theirs {
            return Err(NOT_SAID);
        }
    }
    let binding = Binding::Shared(thread).text();
    write(tx, &binding, key, value, at, || match by {
        Writer::Person(_) => Ok(Ok(ScopeSet::new())),
        Writer::Flow(said) => {
            let digest = Frames::said(thread, key, value, at)?;
            said_of(said, thread, digest, clears)
        }
    })
}

/// A value as a page sent it, spelt as it is kept.
fn pressed(text: Option<&str>) -> Result<Option<String>, Refusal> {
    state::written(&sent(text)?)
}

/// A value as a page sent it: JSON text, or none to remove the key.
pub(crate) fn sent(text: Option<&str>) -> Result<Value, Refusal> {
    const UNREAD: Refusal = Refusal::new(
        Class::InvalidArgument,
        Reason::new("state_value_invalid"),
        "The value is not JSON.",
    );
    match text {
        None => Ok(Value::Null),
        Some(text) => json::read(text.as_bytes()).map_err(|_| UNREAD),
    }
}

/// `Frames::copy_page`, with whoever clears what a run or a turn says.
fn copy_page<O: SetsPage>(
    tx: &SharedTx<'_, '_>,
    by: PageWriter<'_, O>,
    page: StagedPage,
    at: Revision,
    clears: impl FnOnce(&Said) -> Result<Option<Widening>, Refusal>,
) -> Result<StateWrite, Refusal> {
    let before = self::page(tx)?.map(|(row, _)| row);
    let stands = before.as_ref().map_or(Revision(0), |it| it.revision);
    if stands != at {
        let entry = before.map(|it| it.manifest.entry.to_string());
        return Ok(StateWrite::Conflict {
            current: entry.as_deref().map_or(Value::Null, Value::from),
            revision: stands,
        });
    }
    match by {
        PageWriter::Person(call) => {
            let (set, entry) = (O::sets(call.args()), &page.manifest.entry);
            let theirs = call.actor() == Actor::Person(tx.person())
                && set.thread == seated(tx.scope())?
                && set.at == at
                && (set.canvas == entry || *set.canvas == entry.unversioned());
            if !theirs {
                return Err(NOT_SAID);
            }
        }
        PageWriter::Flow(said) => {
            let thread = seated(tx.scope())?;
            let digest = page.digest(thread, at)?;
            if let Err(widening) = said_of(said, thread, digest, clears)? {
                return Ok(StateWrite::Widening(widening));
            }
        }
    }
    let holder = |revision: Revision| HolderId(format!("page:{}", revision.0));
    let revision = Revision(stands.0 + 1);
    let to = ("revision", Column::Integer(number(revision.0)?));
    if before.is_some() {
        tx.release_blob(holder(stands))?;
        tx.run(DROP_PAGE, [to])?;
    }
    let (held_by, blob) = (holder(revision), page.staged.blob());
    let (entry, digest) = (
        page.manifest.entry.to_string(),
        page.manifest.digest.to_string(),
    );
    let files = blob.digest.to_string();
    tx.run(
        ADD_PAGE,
        [
            ("entry", Column::Text(&entry)),
            ("manifest", Column::Text(&page.manifest.canonical)),
            ("manifest_digest", Column::Text(&digest)),
            ("files_digest", Column::Text(&files)),
            ("files_holder", Column::Text(&held_by.0)),
            ("files_bytes", Column::Integer(number(blob.size)?)),
            to,
        ],
    )?;
    tx.publish_blob(page.staged, held_by, page.charge)?;
    tx.signal(FRAME_STATE);
    Ok(StateWrite::Written { revision })
}

#[cfg(test)]
mod tests;
