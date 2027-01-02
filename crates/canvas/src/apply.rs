// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.apply`: one batch. What needs no row is checked first, and every
//! file it brings in is read, looked into and copied before anything is
//! written. Then one transaction asks everything that counts again, and does
//! it or says why not.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, PoisonError, Weak};

use arca::{AthanorRead, BlobRef, Lane, ScopedRead as _, Tx as _, WriteTx};
use prima::canvas::NodeId;
use prima::{
    AthanorId, CardId, Class, PersonId, Reason, Refusal, Revision, ScopeId, ScopeSet, ThreadRef,
};
use sanctum::cards::{Checked as Asking, Fact, Line, LineKind};
use sanctum::{Admitted, Clearance, Execution, Repeat, Said, asking};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot};

use crate::commit::{ByHand, Drawn, Passage, commit_own, commit_shared};
use crate::inspect::inspect;
use crate::open::{Opened, look, open, own_of, reopen};
use crate::ops::canvas::{Bring, Op};
use crate::ops::{CanvasApply, CanvasApplyAnswer};
use crate::ports::{FileAt, Files};
use crate::rows::{self, Brought, load};
use crate::scene::batch::{self, Done, Kept, Outcome, Writing};
use crate::scene::bounds::MAX_ASSET_BYTES;
use crate::scene::check::{Checked, check};
use crate::scene::doc::{Asset, By, Called, Doc, Places};
use crate::scene::draft::News;
use crate::scene::{disclose, refusals, sources};
use crate::{Parts, answers};

/// The most bytes one asset is.
const MAX_ASSET: u64 = 20_000_000;
/// How much is worked out at once of what takes a processor for long: a file
/// that is looked into, which is held whole meanwhile, or the fills of a
/// batch. For everyone, and for one person, so that no one of them has all
/// others wait.
const COMPUTED_AT_ONCE: usize = 2;
const COMPUTED_FOR_ONE: usize = 1;
/// How many of what is newer are told, and how many facts a card has.
const TOLD: usize = 64;
const FACTS: usize = 32;

const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("asset_too_large"),
    "A file on a canvas can have at most 20 MB.",
);
const FILE_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_changed"),
    "A file this adds has changed in the meantime. Look at it again.",
);
const INTERNAL: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("canvas_unwritable"),
    "Something went wrong.",
);

/// The places of whoever has something worked out.
pub(crate) struct Slots {
    all: Arc<Semaphore>,
    /// The places of each person who has one or waits for one.
    own: Mutex<BTreeMap<PersonId, Weak<Semaphore>>>,
}

/// One of them, for as long as it is kept.
struct Slot {
    _all: OwnedSemaphorePermit,
    _own: OwnedSemaphorePermit,
}

impl Default for Slots {
    fn default() -> Self {
        Self {
            all: Arc::new(Semaphore::new(COMPUTED_AT_ONCE)),
            own: Mutex::default(),
        }
    }
}

impl Slots {
    /// Waits for a place of `person`'s own first, so that whatever else is
    /// theirs is not in the line that everyone waits in.
    async fn enter(&self, person: PersonId) -> Result<Slot, Refusal> {
        let own = self.of(person).acquire_owned().await;
        let own = own.map_err(|_| INTERNAL)?;
        let all = self.all.clone().acquire_owned().await;
        Ok(Slot {
            _all: all.map_err(|_| INTERNAL)?,
            _own: own,
        })
    }

    fn of(&self, person: PersonId) -> Arc<Semaphore> {
        let mut own = self.own.lock().unwrap_or_else(PoisonError::into_inner);
        own.retain(|_, it| it.strong_count() > 0);
        if let Some(there) = own.get(&person).and_then(Weak::upgrade) {
            return there;
        }
        let new = Arc::new(Semaphore::new(COMPUTED_FOR_ONE));
        own.insert(person, Arc::downgrade(&new));
        new
    }
}

/// A file of the caller's own as it was found: what it is, and what whoever
/// copies it draws on.
struct Found {
    bring: Bring,
    blob: BlobRef,
    drew_on: ScopeSet,
}

/// Each file that some are of, by what its bytes hash to, with every name it
/// comes in under.
type Distinct = BTreeMap<[u8; 32], (BlobRef, BTreeSet<String>)>;

/// The same once it was looked into and copied.
struct Copied {
    asset: Asset,
    path: String,
    seen: Revision,
    from: BlobRef,
    /// What the file drew on, with whose it is.
    drew_on: ScopeSet,
}

/// Everything a batch brings in: what it says of it, in its order, and one
/// copy for each name.
#[derive(Default)]
struct Copies {
    files: Vec<Copied>,
    staged: Vec<Brought>,
}

pub(crate) async fn apply(
    parts: &Arc<Parts>,
    call: Admitted<CanvasApply>,
) -> Result<CanvasApplyAnswer, Refusal> {
    let (batch, call) = (check(call.args()), Arc::new(call));
    let batch = match batch {
        Ok(batch) => batch,
        // Whoever may not draw there is told that, and nothing of the batch.
        Err(why) => {
            let (parts, store) = (parts.clone(), parts.store().clone());
            let looks = store
                .read(move |tx| look(&call, tx, &*parts.threads, call.args().thread).map(drop));
            looks.await?;
            return Err(why);
        }
    };
    let batch = if batch.has_fills() {
        let slot = parts.computing.enter(call.person()).await?;
        let works_out = move || batch.works_out();
        computes(parts, "canvas.fills", slot, works_out).await?.1
    } else {
        batch.works_out()
    };
    let copied = brings(parts, &call, &batch).await?;
    let (parts, call) = (parts.clone(), call.clone());
    let store = parts.store().clone();
    store
        .write(Lane::Normal, move |tx| {
            draws(&parts, tx, &call, &batch, copied)
        })
        .await
}

/// A call that is made again under its key: what it was answered, for whoever
/// a first call would be answered now.
pub(crate) async fn repeat(
    parts: &Arc<Parts>,
    call: Repeat<CanvasApply>,
) -> Result<CanvasApplyAnswer, Refusal> {
    let (parts, store) = (parts.clone(), parts.store().clone());
    let kept = store.read(move |tx| {
        let thread = call.args().thread;
        let own = reopen(&call, tx, &*parts.threads, thread)?;
        answers::kept(&own, call.key(), thread)
    });
    kept.await?.ok_or(Repeat::<CanvasApply>::unanswerable())
}

/// The file of `rows` at `path`. Whatever becomes of the batch from here on is
/// worked out from it too, also where that itself is refused.
fn looks_at(
    files: &dyn Files,
    rows: &AthanorRead<'_, '_>,
    call: &Admitted<CanvasApply>,
    path: &str,
) -> Result<FileAt, Refusal> {
    let at = files.at(rows, path)?;
    if call.execution().is_some() {
        call.drew_on(rows.scope());
        at.drew_on.iter().for_each(|it| call.drew_on(*it));
    }
    Ok(at)
}

/// Copies every file the batch brings in to where the thread's bytes are. None
/// is read before all of them together are known to be no more than a canvas
/// holds.
async fn brings(
    parts: &Arc<Parts>,
    call: &Arc<Admitted<CanvasApply>>,
    batch: &Checked,
) -> Result<Copies, Refusal> {
    let wanted: Vec<Bring> = batch.brings().cloned().collect();
    if wanted.is_empty() {
        return Ok(Copies::default());
    }
    let thread = call.args().thread;
    let (own, found, distinct) = {
        let (parts, call) = (parts.clone(), call.clone());
        let store = parts.store().clone();
        let found = store.read(move |tx| {
            // Whoever may not draw there reads nothing for it.
            look(&call, tx, &*parts.threads, thread)?;
            let grant = call.enter(tx)?;
            let (rows, own) = (tx.athanor(&grant), own_of(tx, &grant)?);
            let found = wanted.into_iter().map(|bring| {
                let at = looks_at(parts.files.as_ref(), &rows, &call, &bring.file)?;
                if at.revision != Revision(bring.seen) {
                    return Err(FILE_CHANGED);
                }
                if at.size > MAX_ASSET {
                    return Err(TOO_LARGE);
                }
                Ok(Found {
                    bring,
                    blob: at.blob,
                    drew_on: at.drew_on,
                })
            });
            let found: Vec<Found> = found.collect::<Result<_, Refusal>>()?;
            let mut distinct = Distinct::new();
            for file in &found {
                let digest = *file.blob.digest.as_bytes();
                let (_, names) = distinct
                    .entry(digest)
                    .or_insert_with(|| (file.blob, BTreeSet::new()));
                names.insert(file.bring.asset.clone());
            }
            let sizes = distinct.values();
            let sizes = sizes.map(|(blob, names)| blob.size * names.len() as u64);
            if sizes.sum::<u64>() > MAX_ASSET_BYTES {
                return Err(refusals::ASSET_BYTES);
            }
            Ok((own, found, distinct))
        });
        found.await?
    };
    let into = match thread {
        ThreadRef::Own(_) => ScopeId::Athanor(own),
        ThreadRef::Shared(shared) => ScopeId::Shared(shared),
    };
    let (mut read, mut staged) = (BTreeMap::new(), Vec::new());
    for (digest, (blob, names)) in distinct {
        let slot = parts.computing.enter(call.person()).await?;
        let (asset, copies) = copies(parts, slot, (own, into), blob, names).await?;
        read.insert(digest, asset);
        staged.extend(copies);
    }
    let copied = found.into_iter().map(|file| {
        let Found {
            bring,
            blob,
            mut drew_on,
        } = file;
        drew_on.insert(ScopeId::Athanor(own));
        let asset = read.get(blob.digest.as_bytes()).ok_or(INTERNAL)?.clone();
        Ok(Copied {
            asset: Asset {
                id: bring.asset,
                ..asset
            },
            path: bring.file,
            seen: Revision(bring.seen),
            from: blob,
            drew_on,
        })
    });
    Ok(Copies {
        files: copied.collect::<Result<_, Refusal>>()?,
        staged,
    })
}

/// Does `work` where that keeps no thread from anyone who waits. Whoever asked
/// may be gone before it is done, and `slot` is given back with it and not
/// before.
async fn computes<T: Send + 'static>(
    parts: &Parts,
    name: &'static str,
    slot: Slot,
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<(Slot, T), Refusal> {
    let (answers, answered) = oneshot::channel();
    let works = move || {
        let came = work();
        drop(answers.send((slot, came)));
    };
    let tasks = parts.sanctum.tasks();
    tasks.computes(name, Box::new(works));
    answered.await.map_err(|_| INTERNAL)
}

/// Reads one file and looks into it, once, and copies it for each of `names`,
/// charged to whose it is: what holds a copy is the asset of that name. Answers
/// what it is, under no name.
async fn copies(
    parts: &Parts,
    slot: Slot,
    (own, into): (AthanorId, ScopeId),
    blob: BlobRef,
    names: BTreeSet<String>,
) -> Result<(Asset, Vec<Brought>), Refusal> {
    let bytes = parts.blobs.read(&blob).await?;
    let looks = move || {
        let read = inspect(&bytes);
        (bytes, read)
    };
    let (_slot, (bytes, read)) = computes(parts, "canvas.inspects", slot, looks).await?;
    let read = read?;
    let mut staged = Vec::new();
    for asset in names {
        let charge = parts.blobs.charge(own, blob.size).await?;
        let copy = parts.blobs.stage(into, &charge, bytes.clone()).await?;
        staged.push(Brought {
            asset,
            staged: copy,
            charge,
        });
    }
    let asset = Asset {
        id: String::new(),
        blob: blob.digest,
        media: read.media,
        size: blob.size,
        texture_bytes: read.texture_bytes,
        edges: read.edges.map(|(w, h)| (w.into(), h.into())),
        model: None,
        parts: Places::default(),
        called: Called::default(),
        sources: ScopeSet::new(),
    };
    let asset = match read.model {
        Some(model) => asset.inspected(model),
        None => asset,
    };
    Ok((asset, staged))
}

/// Fails unless every file that was copied is still what its path has. The
/// same bytes may have been written again from more by then, and what is
/// brought in is from that too.
fn are_still(
    parts: &Parts,
    rows: &AthanorRead<'_, '_>,
    call: &Admitted<CanvasApply>,
    copied: &mut [Copied],
) -> Result<(), Refusal> {
    for file in copied {
        let at = looks_at(parts.files.as_ref(), rows, call, &file.path)?;
        if at.revision != file.seen || at.blob.digest != file.from.digest {
            return Err(FILE_CHANGED);
        }
        file.drew_on.absorb(&at.drew_on);
    }
    Ok(())
}

fn draws(
    parts: &Parts,
    tx: &WriteTx<'_>,
    call: &Admitted<CanvasApply>,
    batch: &Checked,
    mut copied: Copies,
) -> Result<CanvasApplyAnswer, Refusal> {
    let thread = call.args().thread;
    let opened = open(call, tx, &*parts.threads, thread)?;
    let grant = call.enter(tx)?;
    are_still(parts, &tx.read_athanor(&grant), call, &mut copied.files)?;
    let answer = match &opened {
        Opened::Own(rows, ..) => {
            let held = held(rows, thread, batch)?;
            drawn(parts, tx, call, batch, (&opened, held, copied))?
        }
        Opened::Shared(rows, ..) => {
            let held = held(rows, thread, batch)?;
            drawn(parts, tx, call, batch, (&opened, held, copied))?
        }
    };
    answers::keep(&tx.athanor(&grant), call.key(), thread, &answer)?;
    Ok(answer)
}

/// The canvas of `thread` with all that `batch` goes by: what a batch that
/// undoes puts back, and what the files are called by that it may ask of.
fn held(
    rows: &impl arca::ScopedRead,
    thread: ThreadRef,
    batch: &Checked,
) -> Result<(Doc, Kept), Refusal> {
    let thread = thread.to_string();
    let mut doc = load(rows, &thread)?;
    let kept = match batch.ops() {
        [Op::Undo(undone)] => rows::kept(rows, &thread, *undone)?,
        _ => Kept::Unasked,
    };
    let gone = batch::asks_gone(&doc, batch, &kept);
    rows::load_gone(rows, &thread, &mut doc, gone)?;
    let asked = batch::asks_names(&doc, batch, &kept);
    rows::load_names(rows, &thread, &mut doc, asked)?;
    Ok((doc, kept))
}

/// Does the batch to the canvas `opened` has, and writes it, or says what is
/// newer, or asks.
fn drawn<'x>(
    parts: &Parts,
    tx: &WriteTx<'x>,
    call: &Admitted<CanvasApply>,
    batch: &Checked,
    (opened, (doc, kept), copied): (&Opened<'_, 'x>, (Doc, Kept), Copies),
) -> Result<CanvasApplyAnswer, Refusal> {
    let person = call.person();
    let is_turn = call.execution().is_some();
    let by = if is_turn {
        By::aqua(person)
    } else {
        By::hand(person)
    };
    // What a turn writes was written from all it had read. What a person
    // chose to write was read for by nobody.
    let read = call.read_scopes(tx)?;
    let Copies {
        files: copied,
        staged: brought,
    } = copied;
    let mut files = ScopeSet::new();
    copied.iter().for_each(|file| files.absorb(&file.drew_on));
    let shared = match opened {
        Opened::Own(..) => None,
        Opened::Shared(_, thread, _) => Some(ScopeId::Shared(*thread)),
    };
    // What is on a shared canvas was said there, or cleared for everyone
    // there: it is of that thread and of nothing else from then on.
    let writing = Writing {
        by,
        sources: shared.map_or_else(|| read.clone(), |it| ScopeSet::from_iter([it])),
    };
    let assets = copied.iter().map(|file| {
        let mut sources = writing.sources.clone();
        if shared.is_none() {
            // A hand brings what the file drew on, and nothing of its own.
            sources.absorb(&if is_turn {
                file.drew_on.clone()
            } else {
                without(&file.drew_on, file.from.scope)
            });
        }
        Asset {
            sources,
            ..file.asset.clone()
        }
    });
    let assets: Vec<Asset> = assets.collect();
    // What is answered of an asset it names is read from that, whether or not
    // a node shows it.
    if is_turn {
        let named = batch::names_assets(batch).into_iter();
        let named = named.filter_map(|it| doc.assets.get(&it));
        let from = named.flat_map(|it| it.sources.iter());
        from.for_each(|it| call.drew_on(*it));
    }
    // And why it is refused, from the nodes it names, or from all there is where
    // a bound is passed, a revision is not reached or something is undone.
    let found_in = is_turn.then(|| {
        let named = batch::names_nodes(batch);
        (sources::of(&doc, &named), sources::all(&doc))
    });
    let is_undone = matches!(batch.ops(), [Op::Undo(_)]);
    let outcome = batch::apply(doc, batch, writing, assets.clone(), kept);
    let outcome = outcome.inspect_err(|why| {
        let of = found_in.iter().map(|(named, all)| {
            let is_of_all = is_undone || refusals::is_of_all(why);
            if is_of_all { all } else { named }
        });
        let from = of.flat_map(ScopeSet::iter);
        from.for_each(|scope| call.drew_on(*scope));
    })?;
    let done = match outcome {
        Outcome::Changed {
            doc,
            newer,
            touched,
        } => {
            rows::sound(&doc)?;
            let named = newer.iter().map(|it| it.node.clone());
            draws_on(call, &doc, touched.into_iter().chain(named));
            return Ok(CanvasApplyAnswer::Changed {
                revision: doc.revision,
                more: more(&newer),
                newer: told(&newer),
            });
        }
        Outcome::Done(done) => *done,
    };
    rows::sound(&done.doc)?;
    let (replaced, revision) = (done.replaced.clone(), done.revision);
    let from = drew_on(&done);
    // Only a turn that draws where others read is asked about, and shown for
    // that. Writing all of it out takes as long as doing it.
    let is_asked = is_turn && shared.is_some();
    let shown = is_asked.then(|| disclose::lines(batch, &done, &assets));
    let drawn = match &shown {
        None => Drawn::unasked(done, brought),
        Some(shown) => {
            let thread = call.args().thread.to_string();
            Drawn::of(&thread, batch, done, brought, shown)
        }
    };
    match opened {
        Opened::Own(rows, thread, _) => {
            commit_own(rows, *thread, drawn)?;
        }
        Opened::Shared(rows, ..) => {
            let passage = match ByHand::of(call) {
                Some(hand) => Passage::Hand(hand),
                None => {
                    let mut read = read;
                    read.absorb(&files);
                    let said = said(tx, call, read, &drawn)?;
                    match parts.sanctum.flow().clear(rows, &said)? {
                        Clearance::Cleared(clear) => Passage::Cleared(clear),
                        Clearance::Refused(why) => return Err(why),
                        Clearance::Wider(widening) => {
                            let facts = disclose::facts(shown.as_deref().unwrap_or_default());
                            let kind = LineKind::Aloud { widening };
                            let card = asks(parts, tx, said, kind, facts)?;
                            // They widen nothing the card did not show.
                            from.iter().for_each(|it| call.drew_on(*it));
                            return Ok(CanvasApplyAnswer::Asked { card });
                        }
                    }
                }
            };
            commit_shared(rows, passage, drawn)?;
        }
    }
    from.iter().for_each(|scope| call.drew_on(*scope));
    Ok(CanvasApplyAnswer::Applied {
        revision,
        more: more(&replaced),
        replaced: told(&replaced),
    })
}

fn without(scopes: &ScopeSet, but: ScopeId) -> ScopeSet {
    scopes.iter().copied().filter(|it| *it != but).collect()
}

/// What the answer of a batch that was done was worked out from: everything
/// it touched, as it stood and as it stands.
fn drew_on(done: &Done) -> ScopeSet {
    let named = done.replaced.iter().map(|it| &it.node);
    let mut from = sources::of(&done.doc, done.touched.iter().chain(named));
    for was in done.doc.before().into_values().flatten() {
        from.absorb(&sources::alone(&done.doc, was));
    }
    from
}

/// Says that the answer of a turn draws on whatever is told of `told`.
pub(crate) fn draws_on<O: prima::Operation>(
    call: &Admitted<O>,
    doc: &Doc,
    told: impl IntoIterator<Item = NodeId>,
) {
    if call.execution().is_some() {
        let told: Vec<NodeId> = told.into_iter().collect();
        let from = sources::of(doc, &told);
        from.iter().for_each(|scope| call.drew_on(*scope));
    }
}

fn told(news: &[News]) -> Vec<crate::ops::canvas::Newer> {
    news.iter().take(TOLD).map(News::wire).collect()
}

fn more(news: &[News]) -> u64 {
    news.len().saturating_sub(TOLD) as u64
}

/// What the step that calls is about to put in front of others.
fn said(
    tx: &WriteTx<'_>,
    call: &Admitted<CanvasApply>,
    read_scopes: ScopeSet,
    drawn: &Drawn,
) -> Result<Said, Refusal> {
    let Some(Execution::Run { attempt: fence, .. } | Execution::Turn { fence, .. }) =
        call.execution()
    else {
        return Err(INTERNAL);
    };
    let own = own_of(tx, &call.enter(tx)?)?;
    Ok(Said {
        by: call.actor(),
        fence,
        code: asking::aqua(ScopeId::Athanor(own)),
        read_scopes,
        digest: drawn.digest().ok_or(INTERNAL)?,
        asked: None,
    })
}

/// Raises the one card the whole batch is asked about on, which shows all of
/// it: one that cannot is not raised.
fn asks(
    parts: &Parts,
    tx: &WriteTx<'_>,
    said: Said,
    kind: LineKind,
    facts: Vec<Fact>,
) -> Result<CardId, Refusal> {
    let LineKind::Aloud { widening } = &kind else {
        return Err(INTERNAL);
    };
    if facts.len() > FACTS {
        return Err(refusals::DISCLOSURE_TOO_LONG);
    }
    // Another audience is another question.
    let question = format!("{} {}", said.digest, widening.audience_rev.0);
    let question = prima::digest::Digest::of(question.as_bytes());
    let cards = parts.sanctum.cards();
    let is_used_up = |number| cards.is_used_up(tx, said.by, said.fence, number);
    let line = Line {
        by: said.by,
        fence: said.fence,
        number: asking::number(question, is_used_up)?,
        code: said.code,
        entry: None,
        digest: said.digest,
        kind,
        facts,
        until: None,
    };
    let why = match cards.check(tx, line) {
        Ok(Asking::Asked(card)) => return Ok(card),
        Ok(Asking::Refused(why)) | Err(why) => why,
        // Whatever is allowed was cleared before.
        Ok(Asking::Allowed(_)) => INTERNAL,
    };
    // Sanctum puts its own facts first, and what is left of the card did not
    // hold the rest.
    Err(if why.reason.as_str() == "line_not_shown" {
        refusals::DISCLOSURE_TOO_LONG
    } else {
        why
    })
}
