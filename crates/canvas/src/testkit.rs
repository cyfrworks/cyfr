// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Canvas for another crate's tests, and for its own: the threads and the
//! files its ports answer with, and a canvas in memory behind the handlers a
//! home has.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::testkit::{athanor, seated};
use arca::{
    AthanorRead, Delivery, HolderId, Lane, ScopedRead, ScopedTx as _, Store, StoreError, Value,
};
use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{
    AthanorId, CardId, Class, PersonId, Reason, Refusal, Revision, ScopeId, ScopeSet, Seq,
    ThreadId, ThreadRef,
};
use sanctum::testing::{Listed, NoQuota};
use sanctum::{Admitted, Event, Grant, Repeat, Source};

pub use crate::commit::{ByHand, Drawn, Passage, commit_own, commit_shared};
use crate::inspect::inspect;
use crate::open::NOT_FOUND;
pub use crate::open::{Opened, open};
use crate::ops::canvas::{Change, Op, Present};
use crate::ops::{
    CanvasAct, CanvasActAnswer, CanvasApply, CanvasApplyAnswer, CanvasApplyArgs, CanvasAsset,
    CanvasAssetAnswer, CanvasChanges, CanvasHandlers, CanvasPresence, CanvasRead, CanvasReadAnswer,
    CanvasTell, CanvasTellAnswer,
};
use crate::purge::Purge;
use crate::read::{ActsOf, answers};
use crate::scene::batch::{self, Done, Kept, Outcome, Writing};
pub use crate::scene::check::Checked;
use crate::scene::check::check;
use crate::scene::doc::{Asset, By, Doc, Gone, Used};
use crate::scene::draft::News;
use crate::scene::undo::Piece;
use crate::scene::{act, digests};
use crate::tables::{
    ADD_ASSET, ASSETS, ActRow, CanvasTables, GONE, HISTORY_KEPT, LOG_AFTER, NODES, SCENE,
    TRIM_ANSWERS, TRIM_HISTORY, There, integer,
};
use crate::{Canvas, FileAt, Files, OwnThread, OwnThreadKind, OwnThreads};

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Whose threads are whose, as a test says. Clones are the same threads.
#[derive(Clone, Default)]
pub struct FakeThreads(Arc<Mutex<BTreeMap<ThreadId, (AthanorId, OwnThread)>>>);

impl FakeThreads {
    /// `thread` is a workspace of the person whose athanor is `own`.
    pub fn has(&self, own: AthanorId, thread: ThreadId) {
        let there = OwnThread {
            kind: OwnThreadKind::Workspace,
            archived: false,
        };
        lock(&self.0).insert(thread, (own, there));
    }

    pub fn archives(&self, thread: ThreadId, archived: bool) {
        if let Some((_, there)) = lock(&self.0).get_mut(&thread) {
            there.archived = archived;
        }
    }
}

impl OwnThreads for FakeThreads {
    fn thread(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<OwnThread>, Refusal> {
        let there = lock(&self.0).get(&thread).copied();
        let own = there.filter(|(own, _)| rows.scope() == ScopeId::Athanor(*own));
        Ok(own.map(|(_, there)| there))
    }
}

/// People's files, as a test writes them. Their bytes are Arca's own.
#[derive(Clone, Default)]
pub struct FakeFiles(Arc<Mutex<Written>>);

#[derive(Default)]
struct Written {
    files: BTreeMap<(AthanorId, String), (FileAt, Revision)>,
    count: u64,
    /// The one that is deleted once it was looked at, and what is written in
    /// its place.
    anew: Option<((AthanorId, String), String)>,
}

impl FakeFiles {
    /// Once the file of `own` at `path` was looked at, it is deleted and
    /// written anew as what `with` holds: at the revision it had before.
    pub fn is_written_anew(&self, own: AthanorId, path: &str, with: &str) {
        lock(&self.0).anew = Some(((own, path.to_owned()), with.to_owned()));
    }

    /// Writes `bytes` as the file of `own` at `path`, from what drew on
    /// `drew_on`, and answers the revision it is at.
    pub async fn write(
        &self,
        store: &Store,
        own: AthanorId,
        path: &str,
        bytes: Vec<u8>,
        drew_on: ScopeSet,
    ) -> Revision {
        let blobs = store.blobs(Arc::new(NoQuota));
        let size = bytes.len() as u64;
        let charge = blobs.charge(own, size).await.expect("there is room");
        let scope = ScopeId::Athanor(own);
        let staged = blobs.stage(scope, &charge, bytes).await.expect("staged");
        let number = {
            let mut held = lock(&self.0);
            held.count += 1;
            held.count
        };
        let kept = store.write(Lane::Normal, move |tx| {
            // Kept among what no thread of anyone's holds.
            let rows = tx.athanor(&athanor(tx, own));
            let holder = format!("file:{number}");
            let blob = rows.publish_blob(staged, HolderId(holder.clone()), charge)?;
            let digest = blob.digest.to_string();
            let row = [
                ("thread_id", Value::Text("files")),
                ("asset", Value::Text(&holder)),
                ("digest", Value::Text(&digest)),
                ("holder", Value::Text(&holder)),
                ("media", Value::Text("png")),
                ("size", integer(blob.size)),
                ("texture_bytes", integer(0)),
                ("width", Value::Null),
                ("height", Value::Null),
                ("model", Value::Null),
                ("person_id", Value::Text("nobody")),
                ("source_scopes", Value::Text("[]")),
                ("at", integer(0)),
            ];
            rows.run::<CanvasTables>(ADD_ASSET, row)?;
            Ok::<_, arca::StoreError>(blob)
        });
        let blob = kept.await.expect("the file is kept");
        let mut held = lock(&self.0);
        let key = (own, path.to_owned());
        let at = held.files.get(&key).map_or(1, |(_, at)| at.0 + 1);
        let file = FileAt {
            blob,
            size,
            drew_on,
        };
        held.files.insert(key, (file, Revision(at)));
        Revision(at)
    }
}

/// What `args` draw by `person`'s Aqua on a canvas of their thread that has
/// nothing.
pub fn drawn(person: PersonId, args: &CanvasApplyArgs) -> Result<Drawn, Refusal> {
    let batch = check(args)?;
    let writing = Writing {
        by: By::aqua(person),
        sources: ScopeSet::new(),
    };
    let outcome = batch::apply(Doc::default(), &batch, writing, Vec::new(), Kept::Unasked)?;
    let Outcome::Done(done) = outcome else {
        return Err(NOT_FOUND);
    };
    let thread = args.thread.to_string();
    Ok(Drawn::of(&thread, &batch, *done, Vec::new(), &[]))
}

/// Lets go of every kept answer of the person whose athanor is `own`, as if
/// its time had come before the Gate's own.
pub async fn forget_answers(store: &Store, own: AthanorId) {
    let forgets = store.write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&athanor(tx, own));
        let all = [("through", integer(u64::MAX))];
        rows.run::<CanvasTables>(TRIM_ANSWERS, all).map(drop)
    });
    forgets.await.expect("the answers go");
}

/// Lets go of everything that undoes a batch of `thread`, as if so many had
/// come since.
pub async fn forget_history(store: &Store, own: AthanorId, thread: ThreadId) {
    let forgets = store.write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&athanor(tx, own));
        let thread = ThreadRef::Own(thread).to_string();
        let all = [
            ("thread", Value::Text(&thread)),
            ("through", integer(u64::MAX)),
        ];
        rows.run::<CanvasTables>(TRIM_HISTORY, all).map(drop)
    });
    forgets.await.expect("the history goes");
}

/// How many rows Canvas holds of `thread`, which is `person`'s own, whose
/// athanor is `own`, or one they are given a seat in to count them.
pub async fn held(store: &Store, (own, person): (AthanorId, PersonId), thread: ThreadRef) -> usize {
    fn count(rows: &impl ScopedRead, thread: ThreadRef) -> Result<usize, StoreError> {
        let thread = thread.to_string();
        let of = [("thread", Value::Text(&thread))];
        let log = [
            of[0],
            ("after", integer(0)),
            ("limit", Value::Integer(i64::MAX)),
        ];
        let mut count = rows.many::<_, There>(LOG_AFTER, log)?.len();
        for all in [SCENE, NODES, GONE, HISTORY_KEPT, ASSETS] {
            count += rows.many::<_, There>(all, of)?.len();
        }
        Ok(count)
    }
    let held = store.read(move |tx| match thread {
        ThreadRef::Own(_) => count(&tx.athanor(&athanor(tx, own)), thread),
        ThreadRef::Shared(shared) => count(&tx.shared(&seated(tx, shared, person)), thread),
    });
    held.await.expect("the rows are counted")
}

/// Hands the consumer that erases the next record it is owed.
pub async fn purges(canvas: &Canvas) -> Result<Delivery, StoreError> {
    let purge = Arc::new(Purge(canvas.parts.sanctum.clone()));
    canvas.parts.store().deliver(&purge).await
}

const CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_changed"),
    "This file was written again since.",
);

impl Files for FakeFiles {
    fn at(
        &self,
        rows: &AthanorRead<'_, '_>,
        path: &str,
        seen: Revision,
    ) -> Result<FileAt, Refusal> {
        let ScopeId::Athanor(own) = rows.scope() else {
            return Err(NOT_FOUND);
        };
        let mut held = lock(&self.0);
        let key = (own, path.to_owned());
        let (file, at) = held.files.get(&key).cloned().ok_or(NOT_FOUND)?;
        if let Some((_, with)) = held.anew.take_if(|(gone, _)| *gone == key) {
            let with = held.files.get(&(own, with)).cloned();
            let (with, _) = with.expect("it is written");
            held.files.insert(key, (with, at));
        }
        if at == seen { Ok(file) } else { Err(CHANGED) }
    }
}

/// One canvas of `FakeCanvas`.
#[derive(Default)]
struct Held {
    doc: Doc,
    pieces: BTreeMap<u64, (By, Vec<Piece>)>,
    acts: Vec<(NodeId, u64, ActRow)>,
}

/// The rules of a canvas over memory, behind the handlers a home has: it
/// reads, applies and acts, and keeps no row. Who may is the Gate's to have
/// said, and whether a wider audience is asked is a test's.
#[derive(Default)]
pub struct FakeCanvas {
    held: Mutex<BTreeMap<String, Held>>,
    files: Mutex<BTreeMap<String, Vec<u8>>>,
    others: Mutex<VecDeque<(PersonId, CanvasApplyArgs)>>,
    asks: Mutex<VecDeque<CardId>>,
}

impl FakeCanvas {
    /// The file at `path` of whoever brings it in is `bytes`.
    pub fn has_file(&self, path: &str, bytes: Vec<u8>) {
        lock(&self.files).insert(path.to_owned(), bytes);
    }

    /// `person` draws `args` by hand just before the next call is done.
    pub fn draws_first(&self, person: PersonId, args: CanvasApplyArgs) {
        lock(&self.others).push_back((person, args));
    }

    /// The next batch is answered with `card`, and not done.
    pub fn asks(&self, card: CardId) {
        lock(&self.asks).push_back(card);
    }

    fn does(&self, by: By, args: &CanvasApplyArgs) -> Result<CanvasApplyAnswer, Refusal> {
        let batch = check(args)?;
        let brought = batch.brings().map(|bring| {
            let files = lock(&self.files);
            let bytes = files.get(&bring.file).ok_or(NOT_FOUND)?;
            let read = inspect(bytes)?;
            let (model, parts, plays) = read
                .model
                .map_or_else(Default::default, |it| (Some(it.facts), it.parts, it.plays));
            Ok(Asset {
                id: bring.asset.clone(),
                blob: Digest::of(bytes),
                media: read.media,
                size: bytes.len() as u64,
                texture_bytes: read.texture_bytes,
                edges: read.edges.map(|(w, h)| (w.into(), h.into())),
                model,
                parts,
                plays,
                sources: ScopeSet::new(),
            })
        });
        let brought = brought.collect::<Result<Vec<_>, Refusal>>()?;
        let mut canvases = lock(&self.held);
        let held = canvases.entry(args.thread.to_string()).or_default();
        let kept = match batch.ops() {
            [Op::Undo(undone)] => {
                held.pieces
                    .get(undone)
                    .map_or(Kept::Gone, |(by, pieces)| Kept::There {
                        by: *by,
                        pieces: pieces.clone(),
                    })
            }
            _ => Kept::Unasked,
        };
        let writing = Writing {
            by,
            sources: ScopeSet::new(),
        };
        let told = |news: &[News]| news.iter().map(News::wire).collect();
        match batch::apply(held.doc.clone(), &batch, writing, brought, kept)? {
            Outcome::Changed { doc, newer, .. } => Ok(CanvasApplyAnswer::Changed {
                more: 0,
                newer: told(&newer),
                revision: doc.revision,
            }),
            Outcome::Done(done) => {
                let answer = CanvasApplyAnswer::Applied {
                    more: 0,
                    replaced: told(&done.replaced),
                    revision: done.revision,
                };
                held.keeps(*done);
                Ok(answer)
            }
        }
    }

    fn others_draw(&self) -> Result<(), Refusal> {
        let next = lock(&self.others).pop_front();
        next.map_or(Ok(()), |(person, args)| {
            self.does(By::hand(person), &args).map(drop)
        })
    }
}

impl Held {
    fn keeps(&mut self, done: Done) {
        let Done {
            doc,
            revision,
            by,
            pieces,
            ..
        } = done;
        let mut gone = doc.gone.clone();
        for (id, was) in doc.before() {
            match (was, doc.get(id)) {
                (Some(_), None) => {
                    gone.insert(id.clone(), Gone { at: revision, by });
                }
                (_, Some(_)) => {
                    gone.remove(id);
                }
                (None, None) => {}
            }
        }
        let nodes: Vec<_> = doc.nodes().cloned().collect();
        self.doc = Doc::new(revision, nodes, doc.assets.into_values());
        self.doc.gone = gone;
        self.pieces.insert(revision, (by, pieces));
    }
}

const NO_REPEAT: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("answer_lost"),
    "What was asked may or may not have happened.",
);

impl CanvasHandlers for FakeCanvas {
    fn act(&self, call: Admitted<CanvasAct>) -> BoxFuture<'_, Result<CanvasActAnswer, Refusal>> {
        Box::pin(async move {
            self.others_draw()?;
            let args = call.args();
            let mut canvases = lock(&self.held);
            let held = canvases.entry(args.thread.to_string()).or_default();
            let revision = held.doc.revision;
            let changed = Ok(CanvasActAnswer::Changed { revision });
            let id = NodeId::parse(&args.node).map_err(|_| NOT_FOUND)?;
            let seen = Digest::parse(&args.seen).ok();
            let node = held.doc.get(&id).cloned();
            let node = node.filter(|it| digests::face(&held.doc, it) == seen);
            let Some(node) = node.filter(|_| seen.is_some()) else {
                return changed;
            };
            let effect = act::effect(&held.doc, &node, &args.did)?;
            let person = call.person();
            let is_again = |(of, made, row): &(NodeId, u64, ActRow)| {
                *of == id && *made == node.made && row.person == person
            };
            let before = held.acts.iter().any(is_again);
            let used = Used {
                people: node.used.map_or(0, |it| it.people) + u64::from(!before),
                last: revision + 1,
                by: person,
            };
            let writes = effect.writes.as_ref();
            let writes = writes.map(|(node, what, value)| (node, what.as_str(), value.clone()));
            let writing = Writing {
                by: By::hand(person),
                sources: ScopeSet::new(),
            };
            let outcome = batch::writes(held.doc.clone(), writing, writes, (&id, used))?;
            let Outcome::Done(done) = outcome else {
                return changed;
            };
            held.keeps(*done);
            held.acts.retain(|it| !is_again(it));
            let row = ActRow {
                person,
                revision: revision + 1,
                did: args.did.clone(),
                at: 0,
                sources: ScopeSet::new(),
            };
            held.acts.push((id, node.made, row));
            Ok(CanvasActAnswer::Acted {
                revision: revision + 1,
                told: effect.tells && matches!(args.thread, ThreadRef::Own(_)),
            })
        })
    }

    fn act_repeat(
        &self,
        _call: Repeat<CanvasAct>,
    ) -> BoxFuture<'_, Result<CanvasActAnswer, Refusal>> {
        Box::pin(async { Err(NO_REPEAT) })
    }

    fn apply(
        &self,
        call: Admitted<CanvasApply>,
    ) -> BoxFuture<'_, Result<CanvasApplyAnswer, Refusal>> {
        Box::pin(async move {
            self.others_draw()?;
            if let Some(card) = lock(&self.asks).pop_front() {
                return Ok(CanvasApplyAnswer::Asked { card });
            }
            let by = if call.execution().is_some() {
                By::aqua(call.person())
            } else {
                By::hand(call.person())
            };
            self.does(by, call.args())
        })
    }

    fn apply_repeat(
        &self,
        _call: Repeat<CanvasApply>,
    ) -> BoxFuture<'_, Result<CanvasApplyAnswer, Refusal>> {
        Box::pin(async { Err(NO_REPEAT) })
    }

    fn asset(
        &self,
        _call: Admitted<CanvasAsset>,
    ) -> BoxFuture<'_, Result<CanvasAssetAnswer, Refusal>> {
        Box::pin(async { Err(NOT_FOUND) })
    }

    fn read(&self, call: Admitted<CanvasRead>) -> BoxFuture<'_, Result<CanvasReadAnswer, Refusal>> {
        Box::pin(async move {
            let mut canvases = lock(&self.held);
            let held = canvases.entry(call.args().thread.to_string()).or_default();
            let acts = |of: ActsOf<'_>| {
                let own = held.acts.iter();
                let own =
                    own.filter(|(node, made, _)| *node == of.node.id && *made == of.node.made);
                let own = own.map(|(_, _, row)| row);
                let own = own.filter(|row| row.person.to_string().as_str() > of.after);
                let mut rows: Vec<ActRow> = own.cloned().collect();
                rows.sort_unstable_by_key(|row| row.person);
                rows.truncate(of.most);
                Ok(rows)
            };
            answers(&call, &held.doc, &acts)
        })
    }

    fn tell(
        &self,
        _call: Admitted<CanvasTell>,
    ) -> BoxFuture<'_, Result<CanvasTellAnswer, Refusal>> {
        Box::pin(async { Ok(CanvasTellAnswer::Told {}) })
    }

    fn changes(
        &self,
        _grant: Grant<CanvasChanges>,
        _after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Change>>, Refusal>> {
        Box::pin(async { Ok(Source::new(Listed(VecDeque::new()))) })
    }

    fn presence(
        &self,
        _grant: Grant<CanvasPresence>,
        _after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Present>>, Refusal>> {
        Box::pin(async { Ok(Source::new(Listed(VecDeque::new()))) })
    }
}
