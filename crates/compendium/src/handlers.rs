// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and the streams Compendium owns.

use std::sync::Arc;

use arca::{
    AthanorGrant, EitherRead, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, StoreError, Value,
};
use prima::entry::EntryKind;
use prima::json::{self, Document};
use prima::task::BoxFuture;
use prima::{Class, FrameId, PersonId, Reason, Refusal, Revision, Seq, ShareId, ThreadRef, b64};
use sanctum::{
    Admitted, CallKey, Event, FrameBinding, FrameContext, Grant, NewFrame, Repeat, Source,
};

use crate::activation::Follows;
use crate::asking::Acted;
use crate::builds::{self, BuildState, BuildView, Builds};
use crate::entries;
use crate::events::{FRAME_STATE, LAYOUT};
use crate::frames::{
    Binding, Frames, HomeRows, NOT_A_CANVAS, PageWriter, Serving, StateWrite, Writer, opened_on,
    page, sent, serving,
};
use crate::layout::Layout;
use crate::ops::frame::{Drawn, DrawnKind, OfCanvas, OfCanvasPerson, Prefs, Subject};
use crate::ops::{
    BuildCompile, BuildCompileAnswer, BuildHandlers, BuildToolchains, BuildToolchainsAnswer,
    BuildValidate, BuildValidateAnswer, EntryActivate, EntryActivateAnswer, EntryFork,
    EntryForkAnswer, EntryHandlers, EntryInspect, EntryInspectAnswer, EntryPublish,
    EntryPublishAnswer, EntryPull, EntryPullAnswer, EntryRemove, EntryRemoveAnswer, EntrySearch,
    EntrySearchAnswer, FrameHandlers, FrameOpen, FrameOpenAnswer, FramePage, FramePageAnswer,
    FramePrefs, FramePrefsAnswer, FramePut, FramePutAnswer, FrameState, LayoutChanges,
    LayoutHandlers, LayoutPut, LayoutPutAnswer, RegistryDefaults, RegistryDefaultsAnswer,
    RegistryHandlers, RegistrySet, RegistrySetAnswer, SourceHandlers, SourceWrite,
    SourceWriteAnswer, build, entry, frame, layout,
};
use crate::ports::ThreadKind;
use crate::prefs::{self, Schema};
use crate::registry::Published;
use crate::rows::{self, CORRUPT, Columns, NOT_FOUND, number};
use crate::sources::{self, SourceWritten, Sources};
use crate::state::StateKey;
use crate::tables::{
    ADD_LAYOUT, ADD_PREFS, DROP_LAYOUT, LAYOUT as LAYOUT_ROW, OPENED, OPENED_BY, PREFS, SET_PREFS,
};
use crate::tincture::rules::FramePolicy;
use crate::version::Origin;
use crate::watch::{Look, watch};
use crate::{Compendium, Core};

const NO_SESSION: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("frame_needs_session"),
    "A tincture opens in the session of whoever is signed in.",
);
const NO_FRAME: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("frame_not_found"),
    "There is no such frame.",
);
const NO_THREAD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_not_found"),
    "There is no such thread.",
);
const NO_SUBJECT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("subject_malformed"),
    "What a tincture is opened on is named by its id.",
);
const NOT_SENT_HERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("no_aqua_here"),
    "Only a page of a thread of your own says something to your Aqua.",
);
const NO_PREFS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("no_preferences"),
    "This page keeps no preferences.",
);
const NO_FUNCTIONS: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_functions"),
    "A tincture is shown and has no functions.",
);
const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("piece_invalid"),
    "Nothing is read from there. Read on from what the piece before named.",
);
const NO_BUILD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("build_not_found"),
    "There is no such build of this entry.",
);

const PUBLIC: &str = "Anyone can get this from the registry once it is published, and what they got \
                      cannot be taken back. Ask again with public to publish it.";

/// The most bytes of a file or a log one answer has: written as JSON, no
/// text of so many is longer than a frame of the kernel's socket.
const PIECE_BYTES: usize = 32 * 1024;
/// The most files of a source and versions of an entry one answer lists.
const FILES: usize = 64;
const VERSIONS: usize = 100;

/// Where the piece of `bytes` that begins at `from` ends, and where the next
/// one begins. None begins past the end or within a character of a text.
fn piece(bytes: &[u8], from: Option<u64>) -> Result<(Piece<'_>, Option<u64>), Refusal> {
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    if from > 0 && from >= bytes.len() {
        return Err(NO_PIECE);
    }
    let end = bytes.len().min(from + PIECE_BYTES);
    let Ok(text) = std::str::from_utf8(bytes) else {
        let next = (end < bytes.len()).then_some(end as u64);
        return Ok((Piece::Bytes(&bytes[from..end]), next));
    };
    let end = text.floor_char_boundary(end);
    let held = text.get(from..end).ok_or(NO_PIECE)?;
    Ok((Piece::Text(held), (end < text.len()).then_some(end as u64)))
}

#[derive(Debug, PartialEq, Eq)]
enum Piece<'b> {
    Text(&'b str),
    Bytes(&'b [u8]),
}

/// A stored text as the document it was read as.
fn document(text: &str) -> Result<Document, Refusal> {
    Ok(Document::parse(text).map_err(|_| CORRUPT)?)
}

impl From<Follows> for entry::Follows {
    fn from(follows: Follows) -> Self {
        match follows {
            Follows::Release => Self::Release,
            Follows::Pinned => Self::Pinned,
        }
    }
}

impl From<Origin> for entry::Origin {
    fn from(origin: Origin) -> Self {
        match origin {
            Origin::Seed => Self::Seed,
            Origin::Built => Self::Built,
            Origin::Pulled => Self::Pulled,
            Origin::Forked => Self::Forked,
        }
    }
}

impl From<BuildView> for entry::Build {
    fn from(view: BuildView) -> Self {
        let (state, reason) = match view.state {
            BuildState::Queued => (entry::BuildState::Queued, None),
            BuildState::Running => (entry::BuildState::Running, None),
            BuildState::Built => (entry::BuildState::Built, None),
            BuildState::Refused(why) => (entry::BuildState::Refused, Some(why)),
        };
        Self {
            build: view.build,
            entry: view.entry,
            reason,
            state,
        }
    }
}

impl From<BuildView> for build::Build {
    fn from(view: BuildView) -> Self {
        let (state, reason) = match view.state {
            BuildState::Queued => (build::BuildState::Queued, None),
            BuildState::Running => (build::BuildState::Running, None),
            BuildState::Built => (build::BuildState::Built, None),
            BuildState::Refused(why) => (build::BuildState::Refused, Some(why)),
        };
        Self {
            build: view.build,
            entry: view.entry,
            reason,
            state,
        }
    }
}

/// What `entry.inspect` describes, as far as rows say, and the source whose
/// files are still to be listed.
fn described(
    core: &Core,
    rows: &impl ScopedRead,
    asked: &prima::EntryRef,
) -> Result<(EntryInspectAnswer, Option<sources::Tree>), Refusal> {
    let name = asked.unversioned();
    let source = sources::find(rows, &name)?;
    let held = match core.held(rows, asked) {
        Ok(held) => Some(held),
        // It may be written and not built, or run at no version.
        Err(why) if why == NOT_FOUND && asked.version().is_none() => None,
        Err(why) => return Err(why),
    };
    let versions = rows::versions(rows, &name)?;
    if held.is_none() && versions.is_empty() && source.is_none() {
        return Err(NOT_FOUND);
    }
    let activated = rows::activated(rows, &name)?;
    let active = activated.as_ref().map(|it| &it.active);
    let describe = |held: rows::Held| {
        Ok::<_, Refusal>(entry::Described {
            digest: held.manifest.digest.to_string(),
            manifest: document(&held.manifest.canonical)?,
            version: held.manifest.entry.version().unwrap_or_default().to_owned(),
        })
    };
    let answer = EntryInspectAnswer::Entry {
        active: active.map(|it| it.version.clone()),
        build: builds::last(rows, &name)?.map(|row| row.view.into()),
        changes: match activated.as_ref().and_then(|it| it.changes.as_deref()) {
            Some(changes) => Some(document(changes)?),
            None => None,
        },
        follows: active.map(|it| it.follows.into()),
        offered: entries::offered(&versions, active),
        origin: rows::origin(rows, &name)?.map(Into::into),
        described: held.map(describe).transpose()?,
        source: None,
        entry: name,
        versions: versions
            .into_iter()
            .take(VERSIONS)
            .map(|it| entry::Stored {
                digest: it.manifest.to_string(),
                origin: it.origin.into(),
                stored_at: it.stored_at,
                version: it.version,
            })
            .collect(),
    };
    Ok((answer, source))
}

async fn inspect(
    core: Arc<Core>,
    call: Admitted<EntryInspect>,
) -> Result<EntryInspectAnswer, Refusal> {
    let of = core.clone();
    let (from, after) = (call.args().from, call.args().after.clone());
    let read = core.store().read(move |tx| {
        let rows = tx.athanor(&call.enter(tx)?);
        let asked = &call.args().entry;
        if let Some(build) = call.args().log {
            let row = builds::build(&rows, build)?;
            let row = row.filter(|row| row.view.entry.unversioned() == asked.unversioned());
            return Ok(Read::Log(build, row.ok_or(NO_BUILD)?.log));
        }
        if let Some(path) = &call.args().file {
            let tree = sources::needed(&rows, asked)?;
            return Ok(Read::File(path.clone(), tree));
        }
        if call.args().functions == Some(true) {
            let held = of.held(&rows, asked)?;
            let functions = held.functions.ok_or(NO_FUNCTIONS)?;
            let version = held.manifest.entry.version().unwrap_or_default();
            return Ok(Read::Functions(version.to_owned(), functions));
        }
        let (answer, source) = described(&of, &rows, asked)?;
        Ok::<_, Refusal>(Read::Entry(Box::new(answer), source))
    });
    match read.await? {
        Read::Log(build, log) => {
            let text = match log {
                Some(log) => core.bytes(&log).await?,
                None => Vec::new(),
            };
            let text = String::from_utf8_lossy(&text);
            let (piece, next) = piece(text.as_bytes(), from)?;
            let text = match piece {
                Piece::Text(text) => text.to_owned(),
                Piece::Bytes(_) => return Err(CORRUPT.into()),
            };
            Ok(EntryInspectAnswer::Log { build, next, text })
        }
        Read::Functions(version, functions) => Ok(EntryInspectAnswer::Functions {
            document: document(&format!("{{\"functions\":{functions}}}"))?,
            version,
        }),
        Read::File(path, tree) => {
            let mut files = Sources::files(&core, &tree.files).await?;
            let bytes = files.remove(&path).ok_or(sources::NO_FILE)?;
            let (piece, next) = piece(&bytes, from)?;
            let content = match piece {
                Piece::Text(text) => entry::Content::Text(text.to_owned()),
                Piece::Bytes(bytes) => entry::Content::Base64(b64::encode(bytes)),
            };
            Ok(EntryInspectAnswer::File {
                content,
                next,
                path,
                revision: tree.revision.0,
            })
        }
        Read::Entry(mut answer, tree) => {
            if let (Some(tree), EntryInspectAnswer::Entry { source, .. }) = (tree, &mut *answer) {
                let files = Sources::files(&core, &tree.files).await?;
                let file = |(path, bytes): (String, Vec<u8>)| entry::File {
                    bytes: bytes.len() as u64,
                    path,
                };
                let is_later = |path: &String| after.as_ref().is_none_or(|after| path > after);
                let mut later = files.into_iter().filter(|(path, _)| is_later(path));
                *source = Some(entry::Source {
                    files: later.by_ref().take(FILES).map(file).collect(),
                    more: later.next().is_some(),
                    revision: tree.revision.0,
                });
            }
            Ok(*answer)
        }
    }
}

/// What `entry.inspect` found in rows, before the bytes it is of are read.
enum Read {
    Entry(Box<EntryInspectAnswer>, Option<sources::Tree>),
    File(String, sources::Tree),
    /// Of which version, and its functions as they are stored.
    Functions(String, String),
    Log(prima::RunId, Option<arca::BlobRef>),
}

impl EntryHandlers for Compendium {
    fn search(
        &self,
        call: Admitted<EntrySearch>,
    ) -> BoxFuture<'_, Result<EntrySearchAnswer, Refusal>> {
        Box::pin(self.core.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let kind = args.kind.as_ref().map(|kind| match kind {
                entry::Kind::Reagent => EntryKind::Reagent,
                entry::Kind::Tincture => EntryKind::Tincture,
            });
            let found = entries::search(&rows, args.text.as_deref(), kind, args.after.as_ref());
            let (found, more) = found?;
            let found = found.into_iter().map(|it| {
                let (active, follows) = it.active.unzip();
                entry::Found {
                    active,
                    description: it.description,
                    entry: it.entry,
                    follows: follows.map(Into::into),
                    origin: it.origin.into(),
                }
            });
            Ok(EntrySearchAnswer::Entries {
                entries: found.collect(),
                more,
            })
        }))
    }

    fn inspect(
        &self,
        call: Admitted<EntryInspect>,
    ) -> BoxFuture<'_, Result<EntryInspectAnswer, Refusal>> {
        Box::pin(inspect(self.core.clone(), call))
    }

    fn pull(&self, call: Admitted<EntryPull>) -> BoxFuture<'_, Result<EntryPullAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().pull(call).await? {
                Acted::Done(pulled) => EntryPullAnswer::Pulled {
                    digest: pulled.digest.to_string(),
                    entry: pulled.entry,
                    registry: pulled.registry,
                    signed: pulled.signed,
                },
                Acted::Asked(card) => EntryPullAnswer::Asked { card },
            })
        })
    }

    fn publish(
        &self,
        call: Admitted<EntryPublish>,
    ) -> BoxFuture<'_, Result<EntryPublishAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().publish(call).await? {
                Acted::Done(Published::Not(would)) => EntryPublishAnswer::Unpublished {
                    digest: would.digest.to_string(),
                    entry: would.entry,
                    notice: PUBLIC.to_owned(),
                    registry: would.registry,
                    to_sign: would.to_sign,
                },
                Acted::Done(Published::Done {
                    entry,
                    registry,
                    digest,
                }) => EntryPublishAnswer::Published {
                    digest: digest.to_string(),
                    entry,
                    registry,
                },
                Acted::Asked(card) => EntryPublishAnswer::Asked { card },
            })
        })
    }

    fn activate(
        &self,
        call: Admitted<EntryActivate>,
    ) -> BoxFuture<'_, Result<EntryActivateAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().activate(call).await? {
                Acted::Done(activated) => EntryActivateAnswer::Activated {
                    entry: activated.version.entry().clone(),
                    revision: activated.revision.0,
                },
                Acted::Asked(card) => EntryActivateAnswer::Asked { card },
            })
        })
    }

    fn remove(
        &self,
        call: Admitted<EntryRemove>,
    ) -> BoxFuture<'_, Result<EntryRemoveAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().remove(call).await? {
                Acted::Done(entry) => EntryRemoveAnswer::Removed { entry },
                Acted::Asked(card) => EntryRemoveAnswer::Asked { card },
            })
        })
    }

    fn fork(&self, call: Admitted<EntryFork>) -> BoxFuture<'_, Result<EntryForkAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().fork(call).await? {
                Acted::Done(forked) => EntryForkAnswer::Forked {
                    entry: forked.entry,
                    source: forked.source.map(|revision| revision.0),
                },
                Acted::Asked(card) => EntryForkAnswer::Asked { card },
            })
        })
    }
}

impl BuildHandlers for Compendium {
    fn compile(
        &self,
        call: Admitted<BuildCompile>,
    ) -> BoxFuture<'_, Result<BuildCompileAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.builds().compile(call).await? {
                Acted::Done(ordered) => BuildCompileAnswer::Build(ordered.into()),
                Acted::Asked(card) => BuildCompileAnswer::Asked { card },
            })
        })
    }

    fn compile_repeat(
        &self,
        call: Repeat<BuildCompile>,
    ) -> BoxFuture<'_, Result<BuildCompileAnswer, Refusal>> {
        Box::pin(self.core.store().read(move |tx| {
            let ordered = Builds::ordered(&call.read(tx)?, &call)?;
            Ok(BuildCompileAnswer::Build(ordered.into()))
        }))
    }

    fn validate(
        &self,
        call: Admitted<BuildValidate>,
    ) -> BoxFuture<'_, Result<BuildValidateAnswer, Refusal>> {
        Box::pin(async move {
            let entry = call.args().entry.unversioned();
            let (named, core) = (entry.clone(), self.core.clone());
            let tree = core.store().read(move |tx| {
                let rows = tx.athanor(&call.enter(tx)?);
                sources::needed(&rows, &named)
            });
            let tree = tree.await?;
            match self.builds().validate(&entry, &tree.files).await {
                Ok(plan) => Ok(BuildValidateAnswer::Valid {
                    entry: plan.entry().clone(),
                    toolchain: plan.toolchain.to_owned(),
                }),
                // What is wrong with the source is the answer. Anything else
                // is why there is none.
                Err(why) if why.class == Class::InvalidArgument => {
                    Ok(BuildValidateAnswer::Invalid {
                        message: why.message.to_string(),
                        reason: why.reason.as_str().to_owned(),
                    })
                }
                Err(why) => Err(why),
            }
        })
    }

    fn toolchains(
        &self,
        _call: Admitted<BuildToolchains>,
    ) -> BoxFuture<'_, Result<BuildToolchainsAnswer, Refusal>> {
        const NOTHING_BUILDS: Refusal = Refusal::new(
            Class::Unavailable,
            Reason::new("builds_unavailable"),
            "Nothing builds just now.",
        );
        Box::pin(async move {
            let found = self.builds().toolchains().await;
            let toolchains = found.map_err(|_| NOTHING_BUILDS)?;
            let offered = |it: crate::Toolchain| build::Offered {
                digest: it.digest.to_string(),
                name: it.name,
            };
            Ok(BuildToolchainsAnswer::Toolchains {
                toolchains: toolchains.into_iter().map(offered).collect(),
            })
        })
    }
}

impl SourceHandlers for Compendium {
    fn write(
        &self,
        call: Admitted<SourceWrite>,
    ) -> BoxFuture<'_, Result<SourceWriteAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.sources().write(call).await? {
                Acted::Done(SourceWritten::Written(at)) => {
                    SourceWriteAnswer::Written { revision: at.0 }
                }
                Acted::Done(SourceWritten::Changed(at)) => {
                    SourceWriteAnswer::Changed { revision: at.0 }
                }
                Acted::Asked(card) => SourceWriteAnswer::Asked { card },
            })
        })
    }
}

impl RegistryHandlers for Compendium {
    fn set(
        &self,
        call: Admitted<RegistrySet>,
    ) -> BoxFuture<'_, Result<RegistrySetAnswer, Refusal>> {
        Box::pin(async move {
            let (own, defaults) = self.registries().set(call).await?;
            Ok(RegistrySetAnswer::Registries {
                defaults,
                namespaces: own.namespaces,
                registries: own.registries,
            })
        })
    }

    fn defaults(
        &self,
        call: Admitted<RegistryDefaults>,
    ) -> BoxFuture<'_, Result<RegistryDefaultsAnswer, Refusal>> {
        Box::pin(async move {
            let defaults = self.registries().set_defaults(call).await?;
            Ok(RegistryDefaultsAnswer::Defaults(defaults))
        })
    }
}

struct LayoutRow(String, Revision);

impl Record for LayoutRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let revision = Revision(row.count("revision")?);
        Ok(Self(row.text("document")?.to_owned(), revision))
    }
}

/// A person's layout as it stands: the shipped one, at 0, until they arrange
/// their own.
fn arranged(rows: &impl ScopedRead) -> Result<layout::Layout, Refusal> {
    let row: Option<LayoutRow> = rows.one(LAYOUT_ROW, ())?;
    let (text, revision) = match row {
        Some(LayoutRow(text, revision)) => (text, revision),
        None => (Layout::shipped()?.canonical().to_owned(), Revision(0)),
    };
    Ok(layout::Layout {
        document: document(&text)?,
        revision: revision.0,
    })
}

impl LayoutHandlers for Compendium {
    fn put(&self, call: Admitted<LayoutPut>) -> BoxFuture<'_, Result<LayoutPutAnswer, Refusal>> {
        Box::pin(self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let next = Layout::of(call.args().document.value())?;
            let stands = arranged(&rows)?;
            if stands.revision != call.args().at {
                // The change that was made last, asked again.
                let last = Layout::of(stands.document.value())?;
                let repeats = stands.revision == call.args().at + 1 && last == next;
                return Ok(if repeats {
                    LayoutPutAnswer::Written {
                        revision: stands.revision,
                    }
                } else {
                    LayoutPutAnswer::Changed {
                        document: stands.document,
                        revision: stands.revision,
                    }
                });
            }
            let revision = stands.revision + 1;
            let document = ("document", Value::Text(next.canonical()));
            let to = ("revision", Value::Integer(number(revision)?));
            rows.run(ADD_LAYOUT, [document, to])?;
            rows.run(DROP_LAYOUT, [to])?;
            rows.signal(LAYOUT);
            Ok(LayoutPutAnswer::Written { revision })
        }))
    }

    fn changes(
        &self,
        grant: Grant<LayoutChanges>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<layout::Layout>>, Refusal>> {
        Box::pin(async move {
            let (grant, store) = (Arc::new(grant), self.core.store().clone());
            // Whoever has seen nothing is told of the shipped one too, which
            // is at 0.
            let mut first = after.is_none();
            let of = store.clone();
            let read = move |after: Seq| {
                let (grant, starts) = (grant.clone(), std::mem::take(&mut first));
                let store = of.clone();
                let looks = move |tx: &ReadTx<'_>| {
                    let stands = arranged(&grant.read(tx)?)?;
                    let seq = Seq(stands.revision);
                    let new = starts || seq > after;
                    let event = new.then_some(Event { seq, data: stands });
                    Ok(Look {
                        events: event.into_iter().collect(),
                        upto: seq,
                    })
                };
                Box::pin(async move { store.read(looks).await }) as BoxFuture<'static, _>
            };
            watch(&store, LAYOUT, after.unwrap_or_default(), read).await
        })
    }
}

/// What `frame.open` answers of a frame that is open in `tx`: the page it
/// loads under this home's own address, and what that page is told as it
/// begins. `own` is its person's own athanor.
pub(crate) fn opened<'x>(
    core: &Core,
    tx: &impl HomeRows<'x>,
    own: &AthanorGrant<'x>,
    frame: FrameId,
) -> Result<FrameOpenAnswer, Refusal> {
    let (frames, rows) = (core.sanctum.frames(), tx.read_athanor(own));
    let open = frames.enter(tx, frame)?;
    let policy = FramePolicy::of(&serving(tx, frame)?.manifest).ok_or(NOT_FOUND)?;
    let told = frames.told(tx, &open)?;
    let thread = match open.binding() {
        FrameBinding::Tincture => None,
        FrameBinding::Thread(id) => {
            let threads = core.threads.get().ok_or(NO_THREAD)?;
            let facts = threads.thread(&rows, id)?.ok_or(NO_THREAD)?;
            Some(Drawn {
                id: ThreadRef::Own(id),
                kind: match facts.kind {
                    ThreadKind::Daily => DrawnKind::Daily,
                    ThreadKind::Workspace => DrawnKind::Workspace,
                    ThreadKind::Crew => DrawnKind::Crew,
                },
                title: facts.title,
            })
        }
        FrameBinding::Shared(id) => Some(Drawn {
            id: ThreadRef::Shared(id),
            kind: DrawnKind::Shared,
            title: told.thread.unwrap_or_default(),
        }),
    };
    let prefs = declared(&policy, &open)
        .map(|schema| kept_prefs(&rows, policy.entry())?.told(schema))
        .transpose()?;
    let person = OfCanvasPerson { name: told.person };
    let subject = opened_on(tx, frame)?;
    let subject = subject.map(|text| serde_json::from_str(&text).map_err(|_| CORRUPT));
    Ok(FrameOpenAnswer::Opened {
        canvas: policy.canvas().map(|_| OfCanvas { person, prefs }),
        entry: policy.entry().clone(),
        frame,
        path: format!("/_t/{frame}/{}", policy.page()),
        subject: subject.transpose()?,
        thread,
        title: policy.title().to_owned(),
    })
}

/// The fields of what the canvas of the frame `open` keeps for its person. A
/// shared thread's keeps none, whatever it declares, and neither does one of
/// somebody else's: what someone likes is read in no page that others gave
/// the thread or shared with them.
fn declared<'p>(policy: &'p FramePolicy, open: &FrameContext<'_>) -> Option<&'p Schema> {
    let own = open.share().is_none() && !matches!(open.binding(), FrameBinding::Shared(_));
    policy
        .canvas()
        .filter(|_| own)
        .and_then(|it| it.prefs.as_ref())
}

/// What a canvas keeps for its person, and the revision that is at: 0 of
/// whoever changed nothing yet.
struct KeptPrefs {
    document: Option<String>,
    revision: u64,
}

impl Record for KeptPrefs {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            document: Some(row.text("document")?.to_owned()),
            revision: row.count("revision")?,
        })
    }
}

impl KeptPrefs {
    fn value(&self) -> Result<json::Value, Refusal> {
        let Some(text) = &self.document else {
            return Ok(prefs::none());
        };
        prefs::kept(text).ok_or(CORRUPT.into())
    }

    /// As a canvas that declares `schema` is told of them.
    fn told(&self, schema: &Schema) -> Result<Prefs, Refusal> {
        let document = json::write(&schema.trimmed(&self.value()?));
        Ok(Prefs {
            document: Document::parse(&document).map_err(|_| CORRUPT)?,
            revision: self.revision,
        })
    }
}

/// What the canvas `entry`, at whichever version, keeps for whom `rows` are
/// of.
fn kept_prefs(rows: &impl ScopedRead, entry: &prima::EntryRef) -> Result<KeptPrefs, Refusal> {
    let entry = entry.unversioned().to_string();
    let kept = rows.one(PREFS, [("entry", Value::Text(&entry))])?;
    Ok(kept.unwrap_or(KeptPrefs {
        document: None,
        revision: 0,
    }))
}

/// Whether `subject` names a thing as an id does. What it is of is not
/// looked for: its page is told what it was told, and reads nothing by it.
fn names_one(subject: &Subject) -> bool {
    let id = subject.id.as_bytes();
    let of_id = |it: &u8| it.is_ascii_alphanumeric() || b"_.:@/-".contains(it);
    id.first().is_some_and(u8::is_ascii_alphanumeric) && id.iter().all(of_id)
}

struct OpenedRow(FrameId);

impl Record for OpenedRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let frame = FrameId::parse(row.text("frame_id")?);
        frame.map(Self).map_err(|_| CORRUPT)
    }
}

/// A caller's key as the rows of a scope others may write in have it.
fn keyed(key: &CallKey) -> String {
    format!("{}/{}", key.person(), key.key())
}

fn remember(rows: &impl ScopedTx, key: Option<&CallKey>, frame: FrameId) -> Result<(), Refusal> {
    let Some(key) = key else { return Ok(()) };
    let (key, frame) = (keyed(key), frame.to_string());
    let row = [
        ("call_key", Value::Text(&key)),
        ("frame_id", Value::Text(&frame)),
    ];
    rows.run(OPENED, row)?;
    Ok(())
}

/// The entry `frame.open` names, as its athanor has it.
fn own_serving(
    core: &Core,
    rows: &impl ScopedRead,
    asked: &prima::EntryRef,
) -> Result<Serving, Refusal> {
    let held = core.held(rows, asked)?;
    Ok(Serving {
        files: held.blob(rows),
        manifest: held.manifest,
    })
}

impl FrameHandlers for Compendium {
    fn open(&self, call: Admitted<FrameOpen>) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store().write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let own = tx.athanor(&grant);
            let (asked, thread) = (&call.args().entry, call.args().thread);
            let seat = match thread {
                Some(ThreadRef::Shared(thread)) => Some(call.seat(tx, thread)?),
                Some(ThreadRef::Own(_)) | None => None,
            };
            let serving = match &seat {
                None => own_serving(&core, &own, asked)?,
                // Its own copy, which is of no member's athanor.
                Some(seat) => {
                    let page = page(&tx.shared(seat))?.map(|(_, serving)| serving);
                    let named = page.filter(|page| {
                        let entry = &page.manifest.entry;
                        entry == asked || entry.unversioned() == *asked
                    });
                    named.ok_or(NOT_FOUND)?
                }
            };
            let policy = FramePolicy::of(&serving.manifest).ok_or(NOT_FOUND)?;
            // What draws a thread writes where every canvas of it does.
            if thread.is_some() && policy.canvas().is_none() {
                return Err(NOT_A_CANVAS);
            }
            let session = call.session().ok_or(NO_SESSION)?;
            let subject = call.args().subject.as_ref();
            if subject.is_some_and(|subject| !names_one(subject)) {
                return Err(NO_SUBJECT);
            }
            let subject = subject.map(|it| serde_json::to_string(it).map_err(|_| CORRUPT));
            let subject = subject.transpose()?;
            let frame = NewFrame {
                entry: policy.entry().clone(),
                manifest: policy.manifest(),
                binding: match thread {
                    None => FrameBinding::Tincture,
                    Some(ThreadRef::Own(thread)) => FrameBinding::Thread(thread),
                    Some(ThreadRef::Shared(thread)) => FrameBinding::Shared(thread),
                },
            };
            let frames = core.sanctum.frames();
            let frame = match &seat {
                None => frames.open(tx, &grant, session, frame)?,
                Some(seat) => frames.open_seated(tx, &grant, seat, session, frame)?,
            };
            Frames::serves(&core, tx, frame, &serving, subject.as_deref())?;
            match &seat {
                None => remember(&own, call.key(), frame)?,
                Some(seat) => remember(&tx.shared(seat), call.key(), frame)?,
            }
            opened(&core, tx, &grant, frame)
        }))
    }

    fn open_repeat(
        &self,
        call: Repeat<FrameOpen>,
    ) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store().read(move |tx| {
            let key = keyed(call.key());
            let rows = call.read(tx)?;
            let frame: Option<OpenedRow> =
                rows.one(OPENED_BY, [("call_key", Value::Text(&key))])?;
            let gone = Repeat::<FrameOpen>::unanswerable;
            let OpenedRow(frame) = frame.ok_or(gone())?;
            // One that has ended since is nothing any more.
            opened(&core, tx, &call.enter(tx)?, frame).map_err(|why| match why.class {
                Class::NotFound => gone(),
                _ => why,
            })
        }))
    }

    fn put(&self, call: Admitted<FramePut>) -> BoxFuture<'_, Result<FramePutAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store().write(Lane::Normal, move |tx| {
            let args = call.args();
            let (binding, share) = bound(&core, tx, (args.frame, args.thread), call.person())?;
            let (key, value) = (StateKey::parse(&args.key)?, sent(args.value.as_deref())?);
            let (frames, at) = (Frames::new(core.clone()), Revision(args.at));
            let sends = args.send.unwrap_or(false);
            // One's Aqua is told in a thread of one's own, and nowhere else.
            let is_own = matches!(binding, Binding::Thread(_)) && share.is_none();
            if sends && !is_own {
                return Err(NOT_SENT_HERE);
            }
            let came = match &binding {
                Binding::Shared(thread) => {
                    let rows = call.seat(tx, *thread)?;
                    let by = Writer::Person(&call);
                    frames.write(&tx.shared(&rows), by, &key, &value, at)?
                }
                Binding::Thread(_) | Binding::Tincture(_) => {
                    let (own, nothing) = (call.enter(tx)?, prima::ScopeSet::new());
                    // Whoever visits a tincture works with what is its
                    // owner's, as its owner does.
                    let used = share.map(|share| {
                        let shares = core.sanctum.shares();
                        shares.enter(tx, call.person(), share)
                    });
                    let used = used.transpose()?;
                    let rows = tx.athanor(used.as_ref().map_or(&own, |used| used.grant()));
                    let before = frames.revision(&rows, &binding)?;
                    let came = frames.write_own(&rows, &binding, &nothing, &key, &value, at)?;
                    // The same press made again was said the first time.
                    if let (true, Binding::Thread(thread), StateWrite::Written { revision }) =
                        (sends, &binding, &came)
                        && *revision > before
                    {
                        frames.sends(&rows, (*thread, call.person()), &key, *revision)?;
                    }
                    came
                }
            };
            match came {
                StateWrite::Written { revision } => Ok(FramePutAnswer::Written {
                    revision: revision.0,
                }),
                StateWrite::Conflict { current, revision } => {
                    let there = current != json::Value::Null;
                    Ok(FramePutAnswer::Changed {
                        revision: revision.0,
                        value: there.then(|| json::write(&current)),
                    })
                }
                // A person who writes chose to, and nobody is asked.
                StateWrite::Widening(_) => Err(CORRUPT.into()),
            }
        }))
    }

    fn page(&self, call: Admitted<FramePage>) -> BoxFuture<'_, Result<FramePageAnswer, Refusal>> {
        let (core, call) = (self.core.clone(), Arc::new(call));
        Box::pin(async move {
            let (frames, thread) = (Frames::new(core.clone()), call.args().thread);
            let (of, held) = (call.clone(), core.clone());
            let named = core.store().read(move |tx| {
                let own = of.enter(tx)?;
                let copy = Frames::new(held).canvas(&tx.athanor(&own), &of.args().canvas)?;
                let page = page(&tx.shared(&of.seat(tx, thread)?))?;
                Ok::<_, Refusal>((own.athanor(), copy, page.map(|(row, _)| row)))
            });
            let (own, copy, stands) = named.await?;
            let at = stands.as_ref().map_or(0, |page| page.revision.0);
            if at != call.args().at {
                return Ok(match stands {
                    // It is the page this call set, asked for again.
                    Some(page)
                        if at > call.args().at && page.manifest.digest == copy.manifest() =>
                    {
                        FramePageAnswer::Written { revision: at }
                    }
                    stands => FramePageAnswer::Changed {
                        canvas: stands.map(|page| page.manifest.entry),
                        revision: at,
                    },
                });
            }
            let staged = frames.stage_page(copy, thread, own).await?;
            let of = core.clone();
            let set = core.store().write(Lane::Normal, move |tx| {
                let seat = call.seat(tx, thread)?;
                let (rows, by) = (tx.shared(&seat), PageWriter::Person(&call));
                let at = Revision(call.args().at);
                match frames.copy_page(&rows, by, staged, at)? {
                    StateWrite::Written { revision } => {
                        // Whoever has the page before it open is shown this one.
                        of.sanctum.frames().redrawn(tx, &seat)?;
                        Ok(FramePageAnswer::Written {
                            revision: revision.0,
                        })
                    }
                    StateWrite::Conflict { revision, .. } => Ok(FramePageAnswer::Changed {
                        canvas: frames.page(&rows)?.map(|(entry, _)| entry),
                        revision: revision.0,
                    }),
                    // A person who sets it chose to, and nobody is asked.
                    StateWrite::Widening(_) => Err(CORRUPT.into()),
                }
            });
            set.await
        })
    }

    fn prefs(
        &self,
        call: Admitted<FramePrefs>,
    ) -> BoxFuture<'_, Result<FramePrefsAnswer, Refusal>> {
        let (core, call) = (self.core.clone(), Arc::new(call));
        Box::pin(async move {
            let at = call.clone();
            let whose = core.store().read(move |tx| {
                let grant = at.enter(tx)?;
                Ok::<_, Refusal>(grant.athanor())
            });
            // Whoever has no room left keeps nothing more, small as this is.
            // Its row costs them nothing once it is there: there is one for
            // each canvas, and it is no larger than a document may be.
            let bytes = call.args().document.bytes() as u64;
            let room = core.blobs.charge(whose.await?, bytes).await?;
            let store = core.store().clone();
            let kept = store.write(Lane::Normal, move |tx| {
                let args = call.args();
                let rows = tx.athanor(&call.enter(tx)?);
                let open = core.sanctum.frames().enter(tx, args.frame)?;
                if open.person() != call.person() || open.share().is_some() {
                    return Err(NO_FRAME);
                }
                let served = serving(tx, args.frame).map_err(|why| match why.class {
                    Class::NotFound => NO_FRAME,
                    _ => why,
                })?;
                let policy = FramePolicy::of(&served.manifest).ok_or(NO_FRAME)?;
                let schema = declared(&policy, &open).ok_or(NO_PREFS)?;
                let stands = kept_prefs(&rows, policy.entry())?;
                let next = schema.laid(&stands.value()?, args.document.value())?;
                if stands.revision != args.at {
                    // The change that was made last, asked again.
                    let repeats =
                        stands.revision == args.at + 1 && stands.document.as_ref() == Some(&next);
                    let told = stands.told(schema)?;
                    return Ok(if repeats {
                        FramePrefsAnswer::Written(told)
                    } else {
                        FramePrefsAnswer::Changed(told)
                    });
                }
                let entry = policy.entry().unversioned().to_string();
                let now = KeptPrefs {
                    document: Some(next),
                    revision: stands.revision + 1,
                };
                let row = [
                    ("entry", Value::Text(&entry)),
                    ("document", rows::text_or_null(now.document.as_deref())),
                    ("revision", Value::Integer(number(now.revision)?)),
                ];
                let is_new = stands.document.is_none();
                rows.run(if is_new { ADD_PREFS } else { SET_PREFS }, row)?;
                Ok::<_, Refusal>(FramePrefsAnswer::Written(now.told(schema)?))
            });
            let kept = kept.await;
            drop(room);
            kept
        })
    }

    fn state(
        &self,
        grant: Grant<FrameState>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<frame::Kept>>, Refusal>> {
        Box::pin(async move {
            let (grant, core) = (Arc::new(grant), self.core.clone());
            let of = core.clone();
            let read = move |after: Seq| {
                let (grant, core) = (grant.clone(), of.clone());
                let store = of.store().clone();
                let looks = move |tx: &ReadTx<'_>| {
                    let subject = grant.subject();
                    let named = (subject.frame, subject.thread);
                    let (binding, share) = bound(&core, tx, named, grant.person())?;
                    let frames = Frames::new(core.clone());
                    let used = share.map(|share| {
                        let shares = core.sanctum.shares();
                        shares.enter(tx, grant.person(), share)
                    });
                    let used = used.transpose()?;
                    let rows = match &used {
                        None => grant.read(tx)?,
                        Some(used) => EitherRead::Athanor(tx.athanor(used.grant())),
                    };
                    let kept = frames.state(&rows, &binding, Revision(after.0))?;
                    let upto = Seq(frames.revision(&rows, &binding)?.0);
                    let event = |kept: crate::Kept| Event {
                        seq: Seq(kept.revision.0),
                        data: frame::Kept {
                            key: kept.key.as_str().to_owned(),
                            revision: kept.revision.0,
                            value: kept.value.as_ref().map(json::write),
                        },
                    };
                    Ok(Look {
                        events: kept.into_iter().map(event).collect(),
                        upto,
                    })
                };
                Box::pin(async move { store.read(looks).await }) as BoxFuture<'static, _>
            };
            watch(core.store(), FRAME_STATE, after.unwrap_or_default(), read).await
        })
    }
}

/// The binding of a frame `person` has open, with the share it is a visit
/// by, if `thread` is the thread it draws: the Gate found the caller's seat by what the call named, and the
/// frame's own row says what it is of. One whose tincture was removed is of
/// nothing any more.
fn bound<'x>(
    core: &Core,
    tx: &impl HomeRows<'x>,
    (frame, thread): (FrameId, Option<ThreadRef>),
    person: PersonId,
) -> Result<(Binding, Option<ShareId>), Refusal> {
    let open = core.sanctum.frames().enter(tx, frame)?;
    let binding = Binding::of(&open);
    serving(tx, frame).map_err(|why| match why.class {
        Class::NotFound => NO_FRAME,
        _ => why,
    })?;
    (open.person() == person && binding.thread() == thread)
        .then_some((binding, open.share()))
        .ok_or(NO_FRAME)
}
