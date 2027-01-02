// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Compendium owns.

use std::sync::Arc;

use arca::ScopedRead;
use prima::answer::{self, TO_A_TURN, bytes, room};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Document};
use prima::piece::{NO_PIECE, Piece, of_text, piece};
use prima::task::BoxFuture;
use prima::{Class, EntryRef, Reason, Refusal, b64};
use sanctum::{Admitted, Repeat};
use serde::de::DeserializeOwned;

use crate::activation::Active;
use crate::activation::Follows;
use crate::asking::{Acted, has_read};
use crate::builds::{self, BuildState, BuildView, Builds};
use crate::bundle;
use crate::entries;
use crate::manifest::Manifest;
use crate::ops::{
    BuildCompile, BuildCompileAnswer, BuildHandlers, BuildToolchains, BuildToolchainsAnswer,
    BuildValidate, BuildValidateAnswer, EntryActivate, EntryActivateAnswer, EntryDeactivate,
    EntryDeactivateAnswer, EntryFork, EntryForkAnswer, EntryHandlers, EntryInspect,
    EntryInspectAnswer, EntryPublish, EntryPublishAnswer, EntryPull, EntryPullAnswer, EntryRemove,
    EntryRemoveAnswer, EntrySearch, EntrySearchAnswer, RegistryAdd, RegistryAddAnswer,
    RegistryDefaults, RegistryDefaultsAnswer, RegistryHandlers, RegistryInspect,
    RegistryInspectAnswer, RegistryOffer, RegistryOfferAnswer, RegistrySearch,
    RegistrySearchAnswer, RegistrySet, RegistrySetAnswer, SourceHandlers, SourceWrite,
    SourceWriteAnswer, build, entry, registry,
};
use crate::registry::{Changed, Published, Stands, published, would_release};
use crate::rows::{self, CORRUPT, Held, NOT_ACTIVE, NOT_FOUND, UNUSABLE};
use crate::scroll::{SCROLL_BOUNDS, ScrollFile};
use crate::sources::{self, SourceWritten, TREE_BOUNDS};
use crate::started::{self, DELIVERY_ARGUMENT, Start, takes_delivery};
use crate::version::{Maker, Origin};
use crate::{Compendium, Core};

const NO_FUNCTIONS: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_functions"),
    "Only a reagent has functions.",
);
const NO_FILES: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_files"),
    "Only a version of a scroll has files to read. For the source, name the entry without a \
     version.",
);
const NOT_IN_IT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("file_not_found"),
    "This version has no such file.",
);
const NO_DIGEST: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("digest_missing"),
    "To read on, give the digest that came with the part before.",
);
const ANOTHER: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("version_replaced"),
    "This version was removed and created again. Read it from the start.",
);
const NO_BUILD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("build_not_found"),
    "There is no such build of this entry.",
);

/// The most files of a tree and versions of an entry one answer lists.
const FILES: usize = 64;
const VERSIONS: usize = 100;
/// The most entries one answer finds.
pub(crate) const FOUND: usize = 50;
/// The most functions a webhook may start that one answer names.
const OTHERS: usize = 64;

/// The piece of the file `bytes` at `path` that begins at `from`, as an answer
/// that names the path has it, and where the next one begins.
fn content(
    path: &str,
    bytes: &[u8],
    from: Option<u64>,
) -> Result<(entry::Content, Option<u64>), Refusal> {
    let (piece, next) = piece(bytes, from, TO_A_TURN - json::text_len(path))?;
    let content = match piece {
        Piece::Text(text) => entry::Content::Text(text.to_owned()),
        Piece::Bytes(bytes) => entry::Content::Base64(b64::encode(bytes)),
    };
    Ok((content, next))
}

/// The page of `files`, each a path and its size and in the order of their
/// paths, that follows the one at `after`, and whether there are more.
fn page<'f>(
    files: impl Iterator<Item = (&'f str, u64)>,
    after: Option<&str>,
) -> (Vec<entry::File>, bool) {
    let mut later = files.filter(|(path, _)| after.is_none_or(|after| *path > after));
    let file = |(path, bytes): (&str, u64)| entry::File {
        bytes,
        path: path.to_owned(),
    };
    let listed = later.by_ref().take(FILES).map(file).collect();
    (listed, later.next().is_some())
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

/// Why a build made nothing, by the name its row has, if it is one of those
/// that everybody is told.
fn known<W: DeserializeOwned>(why: &str) -> Option<W> {
    serde_json::from_value(serde_json::Value::from(why)).ok()
}

impl From<BuildView> for entry::Build {
    fn from(view: BuildView) -> Self {
        let (state, reason) = match view.state {
            BuildState::Queued => (entry::BuildState::Queued, None),
            BuildState::Running => (entry::BuildState::Running, None),
            BuildState::Built => (entry::BuildState::Built, None),
            BuildState::Refused(why) => {
                let why = known(&why).unwrap_or(entry::Why::Other);
                (entry::BuildState::Refused, Some(why))
            }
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
            BuildState::Refused(why) => {
                let why = known(&why).unwrap_or(build::Why::Other);
                (build::BuildState::Refused, Some(why))
            }
        };
        Self {
            build: view.build,
            entry: view.entry,
            reason,
            state,
        }
    }
}

/// The files of the version `held`, if it is a scroll's and they are those that
/// whoever `goes_on` reading had.
fn files_of<'h>(
    held: &'h Held,
    digest: Option<&str>,
    goes_on: bool,
) -> Result<&'h [ScrollFile], Refusal> {
    let files = held.scroll.as_deref().ok_or(NO_FILES)?;
    if goes_on && digest.is_none() {
        return Err(NO_DIGEST);
    }
    let same = digest.is_none_or(|digest| digest == held.artifact.to_string());
    same.then_some(files).ok_or(ANOTHER)
}

/// What is said of a version that came from a registry.
fn from_a_registry((digest, signed): (Digest, bool)) -> entry::Pulled {
    entry::Pulled {
        digest: digest.to_string(),
        signed,
    }
}

/// What `entry.inspect` describes, as far as rows say, and the source whose
/// files are still to be listed.
fn described(
    core: &Core,
    rows: &impl ScopedRead,
    asked: &prima::EntryRef,
    (after, digest): (Option<&str>, Option<&str>),
) -> Result<(EntryInspectAnswer, Option<sources::Tree>), Refusal> {
    let name = asked.unversioned();
    let source = sources::find(rows, &name)?;
    let held = match core.held(rows, asked) {
        Ok(held) => Some(held),
        // It may be written and not built, or run at no version or at one that can't
        // be used.
        Err(why)
            if [NOT_FOUND, NOT_ACTIVE, UNUSABLE].contains(&why) && asked.version().is_none() =>
        {
            None
        }
        Err(why) => return Err(why),
    };
    let versions = rows::versions(rows, &name)?;
    if held.is_none() && versions.is_empty() && source.is_none() {
        return Err(NOT_FOUND);
    }
    let activated = rows::activated(rows, &name)?;
    let manifests = rows::manifests(rows, &name)?;
    let usable = |active: &&Active| {
        let mut all = manifests.iter();
        all.any(|it| it.entry.version() == Some(&*active.version))
    };
    // One that can't be used is not in use, and nothing here says it is.
    let chosen = activated.as_ref().map(|it| &it.active);
    let active = chosen.filter(usable);
    let changes = rows::last(rows, &name, activated.as_ref())?.changes;
    // Without a version, the page is of the source.
    let after = after.filter(|_| asked.version().is_some());
    let describe = |held: Held| {
        let files = match held.scroll {
            Some(_) => {
                let files = files_of(&held, digest, after.is_some())?.iter();
                let (files, more) = page(files.map(|it| (it.path.as_str(), it.size)), after);
                Some(entry::Files {
                    digest: held.artifact.to_string(),
                    files,
                    more,
                })
            }
            None => None,
        };
        Ok::<_, Refusal>(entry::Described {
            digest: held.manifest.digest.to_string(),
            files,
            manifest: document(&held.manifest.canonical)?,
            pulled: held.provenance.pulled().map(from_a_registry),
            version: held.manifest.entry.version().unwrap_or_default().to_owned(),
        })
    };
    let unused = match (&activated, &changes) {
        (Some(activated), Some(changes)) => {
            let uses = |it: &&Manifest| it.entry.version() == Some(&*activated.active.version);
            match manifests.iter().find(uses) {
                Some(uses) => uses.unused(&manifests, &changes.text)?,
                None => Vec::new(),
            }
        }
        _ => Vec::new(),
    };
    // Where the one that runs came from, or the last that was stored where
    // none does, as a list of entries has it.
    let is = match chosen {
        Some(active) => versions.iter().find(|it| it.version == active.version),
        None => versions.iter().max_by_key(|it| (it.stored_at, &it.version)),
    };
    let answer = EntryInspectAnswer::Entry {
        active: active.map(|it| it.version.clone()),
        build: builds::last(rows, &name)?.map(|row| row.view.into()),
        changes: match &changes {
            Some(changes) => Some(document(&changes.text)?),
            None => None,
        },
        follows: active.map(|it| it.follows.into()),
        offered: entries::offered(&versions, active),
        origin: is.map(|it| it.origin.into()),
        described: held.map(describe).transpose()?,
        source: None,
        unused: (!unused.is_empty()).then_some(unused),
        entry: name,
        versions: versions
            .into_iter()
            .take(VERSIONS)
            .map(|it| entry::Stored {
                digest: it.manifest.to_string(),
                origin: it.origin.into(),
                // One from a registry is its maker's own, and says so itself.
                others: (it.pulled.is_none() && !it.others.is_empty())
                    .then(|| it.others.iter().map(Maker::to_string).collect()),
                pulled: it.pulled.map(from_a_registry),
                stored_at: it.stored_at,
                version: it.version,
            })
            .collect(),
    };
    Ok((answer, source))
}

/// The lists of files `answer` has, each with whether there are more, and first
/// the one that a page is asked of: the source's where no version was named.
fn lists(
    answer: &mut EntryInspectAnswer,
    of_source: bool,
) -> [Option<(&mut Vec<entry::File>, &mut bool)>; 2] {
    let EntryInspectAnswer::Entry {
        described, source, ..
    } = answer
    else {
        return [None, None];
    };
    let source = source.as_mut().map(|it| (&mut it.files, &mut it.more));
    let held = described.as_mut().and_then(|it| it.files.as_mut());
    let held = held.map(|it| (&mut it.files, &mut it.more));
    if of_source {
        [source, held]
    } else {
        [held, source]
    }
}

/// Ends each list of files in `answer` at the last that has room in it beside
/// all else it says. The one that is asked of has one file at the least, and the
/// other may have none: it is read from its start where that is asked.
fn fit(answer: &mut EntryInspectAnswer, of_source: bool, room: usize) {
    let whole = lists(answer, of_source).map(|it| it.map(|(files, _)| std::mem::take(files)));
    let mut left = answer::beside(bytes(answer), room);
    for (nth, (list, whole)) in lists(answer, of_source).into_iter().zip(whole).enumerate() {
        if let (Some((files, more)), Some(whole)) = (list, whole) {
            let (mut fitting, mut cut) = answer::page(whole, FILES, left);
            if nth > 0 && bytes(&fitting) > left {
                (fitting, cut) = (Vec::new(), true);
            }
            left = left.saturating_sub(bytes(&fitting));
            (*files, *more) = (fitting, *more || cut);
        }
    }
}

/// Whether a webhook may start `function` of `entry`, and what may be started
/// so, `from` that one of them on.
fn webhook(
    rows: &impl ScopedRead,
    entry: &EntryRef,
    function: &str,
    from: Option<u64>,
) -> Result<EntryInspectAnswer, Refusal> {
    use entry::EntryInspectWebhookIs as Is;
    let (is, at) = match started::start(rows, entry, function)? {
        Start::Unused => (Is::Unused, None),
        Start::Unknown(at) => (Is::Unknown, Some(at)),
        Start::Function(at, function) if takes_delivery(&function) => (Is::Takes, Some(at)),
        Start::Function(at, _) => (Is::TakesNone, Some(at)),
    };
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    let (others, more) = started::receiving(rows, entry, from, OTHERS)?;
    Ok(EntryInspectAnswer::Webhook {
        fills: DELIVERY_ARGUMENT.to_owned(),
        is,
        digest: at
            .map(|at| started::content(rows, &at))
            .transpose()?
            .map(|it| it.to_string()),
        next: more.then_some((from + others.len()) as u64),
        others,
    })
}

async fn inspect(
    core: Arc<Core>,
    call: Admitted<EntryInspect>,
) -> Result<EntryInspectAnswer, Refusal> {
    // What would be public of a version is read of the version and of what is
    // chosen for its namespace, and asks no registry.
    if let Some(release) = &call.args().release {
        let (entry, registry) = (call.args().entry.clone(), release.registry.clone());
        let call = Arc::new(call);
        let would = would_release(&core, &call, &entry, registry).await?;
        return Ok(EntryInspectAnswer::Release {
            digest: would.digest.to_string(),
            entry: would.entry,
            registry: would.registry,
            to_sign: would.to_sign,
        });
    }
    let of = core.clone();
    let from = call.args().from;
    let room = room(call.execution().is_some());
    // With a version, the page is of its own files.
    let unversioned = call.args().entry.version().is_none();
    let after = call.args().after.clone().filter(|_| unversioned);
    let read = core.store().read(move |tx| {
        let rows = tx.athanor(&call.enter(tx)?);
        let digest = call.args().digest.as_deref();
        let page = (call.args().after.as_deref(), digest);
        let asked = &call.args().entry;
        if let Some(build) = call.args().log {
            let row = builds::build(&rows, build)?;
            // That it is of another entry is told of it as well.
            if let Some(row) = &row {
                has_read(&call, &row.drew_on);
            }
            let row = row.filter(|row| row.view.entry.unversioned() == asked.unversioned());
            let row = row.ok_or(NO_BUILD)?;
            return Ok(Read::Log(build, row.log));
        }
        if let Some(path) = &call.args().file {
            if let Some(version) = asked.version() {
                let held = of.held_for(&call, &rows, asked)?;
                let goes_on = from.is_some_and(|from| from > 0);
                let files = files_of(&held, digest, goes_on)?;
                if !files.iter().any(|it| it.path == *path) {
                    return Err(NOT_IN_IT);
                }
                let archive = held.blob(&rows);
                return Ok(Read::Held(version.to_owned(), path.clone(), archive));
            }
            let tree = of.source_for(&call, &rows, asked)?;
            return Ok(Read::File(path.clone(), tree));
        }
        if call.args().functions == Some(true) {
            let held = of.held_for(&call, &rows, asked)?;
            let digest = started::content_of(&rows, &held);
            let functions = held.functions.ok_or(NO_FUNCTIONS)?;
            let version = held.manifest.entry.version().unwrap_or_default();
            return Ok(Read::Functions(version.to_owned(), digest, functions));
        }
        has_read(&call, &entries::drew_on(&rows, asked)?);
        if let Some(function) = &call.args().webhook {
            let answer = webhook(&rows, asked, function, from)?;
            return Ok(Read::Entry(Box::new(answer), None));
        }
        let (answer, source) = described(&of, &rows, asked, page)?;
        Ok::<_, Refusal>(Read::Entry(Box::new(answer), source))
    });
    match read.await? {
        Read::Log(build, log) => {
            let text = match log {
                Some(log) => core.bytes(&log).await?,
                None => Vec::new(),
            };
            let text = String::from_utf8_lossy(&text);
            let (text, next) = of_text(&text, from, TO_A_TURN)?;
            let text = text.to_owned();
            Ok(EntryInspectAnswer::Log { build, next, text })
        }
        Read::Functions(version, digest, functions) => Ok(EntryInspectAnswer::Functions {
            digest: digest.to_string(),
            document: document(&format!("{{\"functions\":{functions}}}"))?,
            version,
        }),
        Read::File(path, tree) => {
            let wanted = path.clone();
            let read = core.opens(&tree.files, move |archive| {
                let bytes = bundle::file(&archive, TREE_BOUNDS, &wanted)?;
                content(&wanted, &bytes.ok_or(sources::NO_FILE)?, from)
            });
            let (content, next) = read.await?;
            Ok(EntryInspectAnswer::File {
                content,
                next,
                path,
                revision: tree.revision.0,
            })
        }
        Read::Held(version, path, archive) => {
            let digest = archive.digest.to_string();
            let wanted = path.clone();
            let read = core.opens(&archive, move |archive| {
                let bytes = bundle::file(&archive, SCROLL_BOUNDS, &wanted)?;
                content(&wanted, &bytes.ok_or(CORRUPT)?, from)
            });
            let (content, next) = read.await?;
            Ok(EntryInspectAnswer::Held {
                content,
                digest,
                next,
                path,
                version,
            })
        }
        Read::Entry(mut answer, tree) => {
            if let (Some(tree), EntryInspectAnswer::Entry { source, .. }) = (tree, &mut *answer) {
                let listed = core.opens(&tree.files, move |archive| {
                    let files = bundle::read(&archive, TREE_BOUNDS)?;
                    let files = files
                        .iter()
                        .map(|(path, bytes)| (path.as_str(), bytes.len() as u64));
                    Ok(page(files, after.as_deref()))
                });
                let (files, more) = listed.await?;
                *source = Some(entry::Source {
                    files,
                    more,
                    revision: tree.revision.0,
                });
            }
            fit(&mut answer, unversioned, room);
            Ok(*answer)
        }
    }
}

/// What `entry.inspect` found in rows, before the bytes it is of are read.
enum Read {
    Entry(Box<EntryInspectAnswer>, Option<sources::Tree>),
    File(String, sources::Tree),
    /// Of which version of a scroll, the file's path, and that version's files.
    Held(String, String, arca::BlobRef),
    /// Of which version, what all of that is, and its functions as they are
    /// stored.
    Functions(String, Digest, String),
    Log(prima::RunId, Option<arca::BlobRef>),
}

impl From<Published> for EntryPublishAnswer {
    fn from(published: Published) -> Self {
        Self::Published {
            digest: published.digest.to_string(),
            entry: published.entry,
            registry: published.registry,
            signed: published.signed,
        }
    }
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
                entry::Kind::Scroll => EntryKind::Scroll,
            });
            let found = entries::search(&rows, args.text.as_deref(), kind, args.after.as_ref());
            let (found, next) = found?;
            // That there is more says that the next one matches too.
            let told = found.iter().chain(&next);
            told.for_each(|it| has_read(&call, &it.drew_on));
            let found = found.into_iter().map(|it| {
                let (active, follows) = it.active.unzip();
                entry::Found {
                    active,
                    description: it.description,
                    entry: it.entry,
                    follows: follows.map(Into::into),
                    origin: it.origin.map(Into::into),
                }
            });
            let entries: Vec<entry::Found> = found.collect();
            let room = room(call.execution().is_some());
            let (entries, cut) = answer::page(entries, FOUND, room);
            Ok(EntrySearchAnswer::Entries {
                entries,
                more: cut || next.is_some(),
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
                Acted::Done(published) => published.into(),
                Acted::Asked(card) => EntryPublishAnswer::Asked { card },
            })
        })
    }

    fn publish_repeat(
        &self,
        call: Repeat<EntryPublish>,
    ) -> BoxFuture<'_, Result<EntryPublishAnswer, Refusal>> {
        Box::pin(self.core.store().read(move |tx| {
            call.read(tx)?;
            Ok(published(&call)?.into())
        }))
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

    fn deactivate(
        &self,
        call: Admitted<EntryDeactivate>,
    ) -> BoxFuture<'_, Result<EntryDeactivateAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.entries().deactivate(call).await? {
                Acted::Done(entry) => EntryDeactivateAnswer::Deactivated { entry },
                Acted::Asked(card) => EntryDeactivateAnswer::Asked { card },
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
            let read = core.store().read(move |tx| {
                let rows = tx.athanor(&call.enter(tx)?);
                // It may be told that its version is stored already.
                has_read(&call, &entries::drew_on(&rows, &named)?);
                let tree = sources::needed(&rows, &named)?;
                Ok::<_, Refusal>((tree, rows::versions(&rows, &named)?))
            });
            let (tree, versions) = read.await?;
            let is_stored = |entry: &prima::EntryRef| {
                let mut versions = versions.iter();
                versions.any(|it| Some(it.version.as_str()) == entry.version())
            };
            let invalid = |why: &Refusal| BuildValidateAnswer::Invalid {
                message: why.message.to_string(),
                reason: why.reason.as_str().to_owned(),
            };
            match self.builds().validate(&entry, &tree.files).await {
                Ok(plan) if is_stored(plan.entry()) => Ok(invalid(&builds::VERSION_STORED)),
                Ok(plan) => Ok(BuildValidateAnswer::Valid {
                    entry: plan.entry().clone(),
                    toolchain: plan.toolchain.to_owned(),
                }),
                // What is wrong with the source is the answer. Anything else
                // is why there is none.
                Err(why) if why.class == Class::InvalidArgument => Ok(invalid(&why)),
                Err(why) => Err(why),
            }
        })
    }

    fn toolchains(
        &self,
        call: Admitted<BuildToolchains>,
    ) -> BoxFuture<'_, Result<BuildToolchainsAnswer, Refusal>> {
        const NOTHING_BUILDS: Refusal = Refusal::new(
            Class::Unavailable,
            Reason::new("builds_unavailable"),
            "Nothing can be built right now. Try again in a moment.",
        );
        Box::pin(async move {
            let whose = self
                .core
                .store()
                .read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
            let found = self.builds().toolchains(whose.await?).await;
            let Some(toolchains) = found.map_err(|_| NOTHING_BUILDS)? else {
                return Ok(BuildToolchainsAnswer::Unknown {});
            };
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

impl From<Stands> for registry::Standing {
    fn from(stands: Stands) -> Self {
        Self {
            defaults: stands.defaults,
            namespaces: stands.own.namespaces,
            registries: stands.own.registries,
            revision: stands.at.0,
        }
    }
}

impl RegistryHandlers for Compendium {
    fn inspect(
        &self,
        call: Admitted<RegistryInspect>,
    ) -> BoxFuture<'_, Result<RegistryInspectAnswer, Refusal>> {
        Box::pin(async move {
            let stands = self.registries().inspect(call).await?;
            Ok(RegistryInspectAnswer::Registries(stands.into()))
        })
    }

    fn add(
        &self,
        call: Admitted<RegistryAdd>,
    ) -> BoxFuture<'_, Result<RegistryAddAnswer, Refusal>> {
        Box::pin(async move {
            let added = self.registries().add(call).await?;
            Ok(RegistryAddAnswer::Registries(added.into()))
        })
    }

    fn add_repeat(
        &self,
        call: Repeat<RegistryAdd>,
    ) -> BoxFuture<'_, Result<RegistryAddAnswer, Refusal>> {
        Box::pin(async move {
            let added = self.registries().added(call).await?;
            Ok(RegistryAddAnswer::Registries(added.into()))
        })
    }

    fn offer(
        &self,
        call: Admitted<RegistryOffer>,
    ) -> BoxFuture<'_, Result<RegistryOfferAnswer, Refusal>> {
        Box::pin(async move {
            let offered = self.registries().offer(call).await?;
            Ok(RegistryOfferAnswer::Defaults(offered))
        })
    }

    fn offer_repeat(
        &self,
        call: Repeat<RegistryOffer>,
    ) -> BoxFuture<'_, Result<RegistryOfferAnswer, Refusal>> {
        Box::pin(async move {
            let offered = self.registries().offered(call).await?;
            Ok(RegistryOfferAnswer::Defaults(offered))
        })
    }

    fn set(
        &self,
        call: Admitted<RegistrySet>,
    ) -> BoxFuture<'_, Result<RegistrySetAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.registries().set(call).await? {
                Changed::Done(stands) => RegistrySetAnswer::Registries(stands.into()),
                Changed::Meanwhile(at) => {
                    RegistrySetAnswer::Changed(registry::Changed { revision: at.0 })
                }
            })
        })
    }

    fn defaults(
        &self,
        call: Admitted<RegistryDefaults>,
    ) -> BoxFuture<'_, Result<RegistryDefaultsAnswer, Refusal>> {
        Box::pin(async move {
            Ok(match self.registries().set_defaults(call).await? {
                Changed::Done(defaults) => RegistryDefaultsAnswer::Defaults(defaults),
                Changed::Meanwhile(at) => {
                    RegistryDefaultsAnswer::Changed(registry::Changed { revision: at.0 })
                }
            })
        })
    }

    fn search(
        &self,
        call: Admitted<RegistrySearch>,
    ) -> BoxFuture<'_, Result<RegistrySearchAnswer, Refusal>> {
        Box::pin(async move {
            let found = self.registries().search(call).await?;
            Ok(RegistrySearchAnswer::Published {
                entries: found.entries,
                next: found.next,
                registry: found.registry,
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// Names that are written twice as long as they are.
    fn answer(named: &str) -> EntryInspectAnswer {
        let files: Vec<_> = (0..FILES)
            .map(|nth| json!({ "bytes": 1, "path": format!("{nth:02}{}", named) }))
            .collect();
        let digest = Digest::of(b"").to_string();
        let held = json!({ "digest": digest, "files": files, "more": false });
        let described = json!({
            "digest": digest, "files": held, "manifest": { "a": "b" }, "version": "1.0.0",
        });
        let source = json!({ "files": files, "more": false, "revision": 1 });
        let whole = json!({ "entry": {
            "entry": "s:local.a", "versions": [], "described": described, "source": source,
        } });
        serde_json::from_value(whole).unwrap()
    }

    #[test]
    fn the_files_of_an_entry_end_where_its_answer_is_full_and_say_so() {
        let long = "\"".repeat(1_000);
        for room in [answer::TO_A_TURN, answer::TO_A_PERSON] {
            for of_source in [true, false] {
                let mut answer = answer(&long);
                fit(&mut answer, of_source, room);
                assert!(bytes(&answer) <= room + 64, "{}", bytes(&answer));
                let [asked, other] = lists(&mut answer, of_source).map(Option::unwrap);
                // As many as there is room for, from the first.
                let (held, more) = asked;
                assert!(held[0].path.starts_with("00") && !held.is_empty());
                assert!(held.len() == FILES || *more && other.0.is_empty() && *other.1);
                assert!(other.0.len() < FILES && *other.1);
            }
        }
        // A head that fills the room by itself is told in short, and the files
        // go on. Each of these had them gone.
        let (item, text) = ("x".repeat(100), "x".repeat(40_000));
        let versions = |it: &mut serde_json::Value| {
            let one = json!({
                "digest": Digest::of(b"").to_string(), "origin": "seed", "stored_at": u64::MAX >> 11,
                "version": format!("1.0.0-{}", "a".repeat(100)),
            });
            it["versions"] = json!(vec![one; VERSIONS]);
        };
        let list = |it: &mut serde_json::Value| it["changes"] = json!({ "a": vec![&item; 400] });
        let long_text = |it: &mut serde_json::Value| it["changes"] = json!({ "a": text });
        let heads: [&dyn Fn(&mut serde_json::Value); 3] = [&versions, &list, &long_text];
        for (head, room) in heads.into_iter().zip([answer::TO_A_TURN; 3]) {
            let mut whole = serde_json::to_value(answer(&long)).unwrap();
            head(&mut whole["entry"]);
            let mut whole: EntryInspectAnswer = serde_json::from_value(whole).unwrap();
            fit(&mut whole, true, room);
            let told = json::read(json::text(&whole).unwrap().as_bytes()).unwrap();
            let told = json::write(&answer::told(told));
            assert!(told.len() <= answer::MAX_RESULT_BYTES, "{}", told.len());
            let told: serde_json::Value = serde_json::from_str(&told).unwrap();
            let source = &told["entry"]["source"];
            assert_eq!(source["more"], true);
            assert!(
                source["files"][0]["path"]
                    .as_str()
                    .unwrap()
                    .starts_with("00")
            );
        }
        let mut short = answer("a");
        let whole = bytes(&short);
        fit(&mut short, true, answer::TO_A_TURN);
        assert_eq!(bytes(&short), whole);
    }
}
