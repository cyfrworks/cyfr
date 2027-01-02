// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries a release ships, read from its folder and stored in an
//! athanor as they are.
//!
//! A shipped version is read whole and checked before anything is stored, as
//! a stranger's is. Nothing of it is run.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use arca::{
    AthanorGrant, AthanorTx, Consumer, ConsumerSpec, Delivered, Delivery, Reaction, ScopedRead,
    StoreError, Value, WriteTx,
};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, ScopeSet};
use sanctum::{ATHANOR_FOLLOW, ATHANOR_MADE, Bringing, Entered, Followed, Following, Unfollowed};

use crate::activation::{Active, Release};
use crate::bundle::{self, Files};
use crate::component::{MAX_REAGENT_BYTES, WIT_BOUNDS};
use crate::entries::{Entries, fits};
use crate::keep::Keep;
use crate::manifest::{MANIFEST, MAX_MANIFEST_BYTES, Manifest};
use crate::rows::{self, Activated, Digests};
use crate::scroll::SCROLL_BOUNDS;
use crate::sources;
use crate::tables::{CompendiumTables, SHIPPED as SHIPPED_AS};
use crate::version::{
    Content, Origin, Provenance, TINCTURE_BOUNDS, Version, VersionId, is_page_file,
};
use crate::{Core, Put, lock};

/// The seed entries this release loads into an athanor: every reagent and
/// every scroll the seed folder holds.
pub const SHIPPED: [&str; 6] = [
    "r:local.files:1.1.0",
    "r:local.github-actions:1.1.0",
    "r:local.http:2.0.4",
    "r:local.openai:2.1.1",
    "r:local.openrouter:2.1.1",
    "s:local.cyfr:1.2.8",
];

const MAX_DEPTH: usize = 8;
/// Where a tincture's build keeps the packages it fetched.
pub(crate) const FETCHED: &str = "node_modules";

const MISSING: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("seed_unreadable"),
    "An entry that comes with CYFR couldn't be read.",
);
const TOO_LARGE: Refusal = crate::bundle::TOO_LARGE;
/// A row was to take bytes that nobody had staged for it.
const NOT_STAGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("seed_not_staged"),
    "What is to be stored is not there yet.",
);

/// One shipped version, read and checked, and stored nowhere yet.
#[derive(Clone)]
pub struct Shipped(pub(crate) Arc<Version>);

impl Shipped {
    /// At its version.
    pub fn entry(&self) -> &EntryRef {
        &self.0.manifest.entry
    }

    /// Of its manifest.
    pub fn manifest(&self) -> Digest {
        self.0.manifest.digest
    }

    /// Of a reagent's component, or of any other's files as one.
    pub fn artifact(&self) -> Digest {
        self.0.digest
    }

    /// The files of a scroll below `folder`, each by its path there. No other
    /// entry has any.
    pub fn below(&self, folder: &str) -> Result<Files, Refusal> {
        if self.entry().kind != EntryKind::Scroll {
            return Ok(Files::new());
        }
        let files = bundle::read(&self.0.artifact, SCROLL_BOUNDS)?.into_iter();
        let below =
            |(path, bytes): (String, _)| Some((path.strip_prefix(folder)?.to_owned(), bytes));
        Ok(files.filter_map(below).collect())
    }

    /// The version `entry` names, from the release's seed folder `root`,
    /// under `entries/<namespace>/<kind>/<name>/<version>`. A link anywhere
    /// below `root` refuses it: what a release ships is in its own folder.
    pub fn read(root: &Path, entry: &EntryRef) -> Result<Self, Refusal> {
        let version = entry.version().ok_or(MISSING)?;
        let kind = entry.kind.letter().to_string();
        let mut folder = root.to_owned();
        for part in ["entries", entry.namespace(), &kind, entry.name(), version] {
            folder.push(part);
            is_folder(&folder)?;
        }
        let manifest = file(&folder.join(MANIFEST), MAX_MANIFEST_BYTES)?;
        let manifest = Manifest::read(entry, &manifest)?;
        let mut files = Files::new();
        let content = match entry.kind {
            EntryKind::Reagent => {
                let component = file(&folder.join("reagent.wasm"), MAX_REAGENT_BYTES)?;
                let is_wit = |path: &str| path.ends_with(".wit");
                below(&folder.join("wit"), WIT_BOUNDS, &is_wit, &mut files)?;
                Content::Reagent {
                    component,
                    wit: files,
                }
            }
            EntryKind::Tincture => {
                below(&folder, TINCTURE_BOUNDS, &is_page_file, &mut files)?;
                Content::Tincture(files)
            }
            EntryKind::Scroll => {
                let is_its_own = |path: &str| path != MANIFEST;
                below(&folder, SCROLL_BOUNDS, &is_its_own, &mut files)?;
                Content::Scroll(files)
            }
        };
        Ok(Self(Arc::new(Version::of(manifest, content)?)))
    }

    /// Every entry this release loads, from its seed folder `root`.
    pub fn all(root: &Path) -> Result<Vec<Self>, Refusal> {
        let read = |named: &&str| {
            let entry = EntryRef::parse(named).map_err(|_| MISSING)?;
            Self::read(root, &entry)
        };
        SHIPPED.iter().map(read).collect()
    }
}

/// A link to a folder is none.
fn is_folder(path: &Path) -> Result<(), Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| MISSING)?;
    about.is_dir().then_some(()).ok_or(MISSING)
}

/// A file of at most `most` bytes. A link and a folder are no file.
fn file(path: &Path, most: usize) -> Result<Vec<u8>, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| MISSING)?;
    if !about.is_file() {
        return Err(MISSING);
    }
    if about.len() > most as u64 {
        return Err(TOO_LARGE);
    }
    let bytes = std::fs::read(path).map_err(|_| MISSING)?;
    // It may have grown since it was measured.
    (bytes.len() <= most).then_some(bytes).ok_or(TOO_LARGE)
}

/// Every file below `folder` that is `wanted`, by its path. What is neither a
/// file nor a folder, a link above all, refuses them all, and so does a name
/// that is no text. The packages a build fetched beside its sources are none
/// of what is shipped.
fn below(
    folder: &Path,
    bounds: crate::bundle::Bounds,
    wanted: &dyn Fn(&str) -> bool,
    files: &mut Files,
) -> Result<(), Refusal> {
    is_folder(folder)?;
    let mut folders = vec![(folder.to_owned(), String::new(), 0)];
    while let Some((folder, name, depth)) = folders.pop() {
        if depth > MAX_DEPTH {
            return Err(TOO_LARGE);
        }
        for item in std::fs::read_dir(folder).map_err(|_| MISSING)? {
            let item = item.map_err(|_| MISSING)?;
            let named = item.file_name();
            let named = named.to_str().ok_or(MISSING)?;
            let path = format!("{name}{named}");
            // Of the item itself, whatever a link leads to.
            let kind = item.file_type().map_err(|_| MISSING)?;
            if kind.is_dir() {
                if named != FETCHED {
                    folders.push((item.path(), format!("{path}/"), depth + 1));
                }
            } else if !kind.is_file() {
                return Err(MISSING);
            } else if wanted(&path) {
                if files.len() == bounds.files {
                    return Err(TOO_LARGE);
                }
                files.insert(path, file(&item.path(), bounds.file_bytes)?);
            }
        }
    }
    Ok(())
}

/// Shipped versions whose bytes are where one athanor's rows can take them.
#[derive(Default)]
pub struct Filling {
    shipped: Vec<(Shipped, (Put, Keep))>,
}

/// What a shipped version comes to in an athanor that follows its release.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Met {
    /// No release gave it the entry, and it has nothing of that name.
    New,
    /// It has the entry as a release gave it, and not this version.
    Another,
    /// It has this very version.
    Held,
    /// Its person removed the entry, or has one of their own by its name.
    Theirs,
}

impl Met {
    fn by(rows: &impl ScopedRead, Shipped(version): &Shipped) -> Result<Self, Refusal> {
        let entry = &version.manifest.entry;
        let origin = rows::origin(rows, entry)?;
        if !rows::is_seeded(rows, entry)? {
            let is_named = origin.is_some() || sources::find(rows, entry)?.is_some();
            return Ok(if is_named { Self::Theirs } else { Self::New });
        }
        if origin != Some(Origin::Seed) {
            return Ok(Self::Theirs);
        }
        match rows::digests(rows, entry)? {
            None => Ok(Self::Another),
            Some((_, from)) if from != Origin::Seed => Ok(Self::Theirs),
            Some((held, _)) if held == Digests::of(version) => Ok(Self::Held),
            Some(_) => Err(rows::CHANGED),
        }
    }

    const fn needs_its_bytes(self) -> bool {
        matches!(self, Self::New | Self::Another)
    }
}

pub struct Seed {
    core: Arc<Core>,
}

impl Seed {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Puts the bytes of `shipped` where the rows of `athanor` can take
    /// them. Nothing is stored until `follow` is.
    pub async fn stage(&self, athanor: AthanorId, shipped: &[Shipped]) -> Result<Filling, Refusal> {
        let mut staged = Vec::new();
        for one in shipped {
            let from = Provenance::Seed {};
            let put = self.core.stage_version(athanor, &one.0, from).await?;
            staged.push((one.clone(), put));
        }
        Ok(Filling { shipped: staged })
    }

    /// Those of `shipped` whose bytes `follow` takes from what is staged. What
    /// an athanor has already, what its person removed and what they have of
    /// their own by that name is none of them, and costs them nothing.
    pub fn lacks(
        &self,
        rows: &impl ScopedRead,
        shipped: &[Shipped],
    ) -> Result<Vec<Shipped>, Refusal> {
        let mut lacks = Vec::new();
        for one in shipped {
            if Met::by(rows, one)?.needs_its_bytes() {
                lacks.push(one.clone());
            }
        }
        Ok(lacks)
    }

    /// Has the athanor of `grant` follow the release that ships `shipped`,
    /// with `filling` the bytes of those it lacks (`lacks`), and answers what
    /// it stored. An entry no release gave it before runs from now on. A newer
    /// version runs where what ran was left as an earlier release shipped it.
    /// Where its person chose a version, changed a default or made an entry of
    /// their own from it, the newer one is held for them and nothing else
    /// changes. An entry they removed does not come back, and one of that name
    /// they made or got themselves stays as it is.
    pub fn follow<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        shipped: &[Shipped],
        filling: Filling,
    ) -> Result<Vec<VersionId>, Refusal> {
        let rows = tx.athanor(grant);
        let mut staged = filling.shipped;
        let mut stored = Vec::new();
        for one in shipped {
            let met = Met::by(&rows, one)?;
            if met.needs_its_bytes() {
                // The room is for what that very version says of itself.
                let of = Digests::of(&one.0);
                let at = staged.iter().position(|(it, _)| Digests::of(&it.0) == of);
                let (_, put) = staged.swap_remove(at.ok_or(NOT_STAGED)?);
                stored.extend(gives(tx, &rows, one, put)?);
            }
            match met {
                Met::New => runs(&rows, one)?,
                Met::Another | Met::Held => {
                    if Entries::follow(&rows, &one.0)? == Release::Advance {
                        let versions = rows::tool_versions(&rows, one.entry())?;
                        self.core.sanctum.cards().chosen(tx, grant, &versions)?;
                    }
                }
                Met::Theirs => {}
            }
        }
        Ok(stored)
    }

    /// Has Sanctum owe every live athanor the release this home opens with.
    /// One that ships a version with other bytes than a release before it did
    /// is owed to nobody: a version that is stored never changes, so there is
    /// nothing that could follow it. It is told by what each version came to,
    /// before anything is written and whoever has it. A home that is given no
    /// release has none to follow.
    pub async fn owes(&self) -> Result<Following, Unfollowed> {
        if self.core.shipped.is_empty() {
            return Ok(Following::default());
        }
        let core = self.core.clone();
        let is_unchanged = self.core.store().read(move |tx| {
            let home = tx.home::<CompendiumTables>();
            for Shipped(version) in &core.shipped {
                let entry = &version.manifest.entry;
                let named = entry.to_string();
                let before = home.one::<Digests>(SHIPPED_AS, [("entry", Value::Text(&named))])?;
                if before.is_some_and(|it| it != Digests::of(version)) {
                    return Err(Unfollowed::Changed(entry.clone()));
                }
            }
            Ok(())
        });
        is_unchanged.await?;
        self.core.sanctum.owes_follow().await
    }

    /// Has every athanor that is owed one of `owed` follow the release, each
    /// in a commit of its own, and answers what came of it once
    /// `compendium.fill` has passed them all. It runs before the consumer
    /// itself is started, which goes on from there.
    pub async fn brings(&self, owed: &Following) -> Result<Followed, Unfollowed> {
        let fill = Fill::new(&self.core);
        owed.passed_by(Fill::SPEC.name, &fill.came, || fill.next())
            .await
    }
}

/// Stores `one`, which there is room for in `put`, as what a release gave the
/// athanor of `rows`.
fn gives(
    tx: &WriteTx<'_>,
    rows: &AthanorTx<'_, '_>,
    Shipped(version): &Shipped,
    put: (Put, Keep),
) -> Result<Option<VersionId>, Refusal> {
    rows::store(rows, version, put, &ScopeSet::new())?;
    rows::seeds(rows, &tx.home(), version)?;
    Ok(VersionId::of(&version.manifest.entry))
}

/// Stores each version of `filling` in the athanor of `rows`, and has it run where
/// the athanor runs none of that entry, for a test that wants several of one.
#[cfg(feature = "testkit")]
pub(crate) fn stores(
    tx: &WriteTx<'_>,
    rows: &AthanorTx<'_, '_>,
    filling: Filling,
) -> Result<Vec<VersionId>, Refusal> {
    let mut stored = Vec::new();
    for (one, put) in filling.shipped {
        stored.extend(gives(tx, rows, &one, put)?);
        if rows::activated(rows, one.entry())?.is_none() {
            runs(rows, &one)?;
        }
    }
    Ok(stored)
}

/// Has `one` run where nothing of its entry did. A scroll their others leave
/// no room for is held, and its person decides.
fn runs(rows: &AthanorTx<'_, '_>, one: &Shipped) -> Result<(), Refusal> {
    if !fits(rows, &one.0.manifest, one.0.scroll.as_deref())? {
        return Ok(());
    }
    let last = rows::last(rows, one.entry(), None)?.revision;
    let next = Activated {
        active: Active::shipped(one.entry().version().unwrap_or_default(), last),
        changes: None,
    };
    rows::activate(rows, &one.0.manifest, None, &next)
}

/// Gives each athanor what the release ships and it has not met: all of it as
/// the athanor is made, and what is new of it at each opening. The rows and this
/// consumer's place are one commit.
///
/// A reaction writes rows and waits for nothing, and bytes are staged before
/// a row can take them. So one that finds none staged asks for them and
/// refuses its record, which comes again: `run` stops handing records out,
/// stages them, and goes on. A record that is refused so often for want of
/// bytes that cannot be staged is given up on as any other is. One that needs
/// none asks for none.
pub(crate) struct Fill {
    core: Arc<Core>,
    /// The athanor whose bytes are asked for, and of what.
    wanted: Mutex<Option<(AthanorId, Vec<Shipped>)>>,
    /// What came of it, for the next reaction and no later one.
    ready: Mutex<Option<(AthanorId, Result<Filling, Refusal>)>>,
    /// Stops the handing out of records.
    stop: Mutex<Option<Canceller>>,
    /// What came of the release in each athanor that follows it.
    came: Arc<Bringing>,
    /// Whether what nobody holds was collected since there was no room.
    collected: AtomicBool,
}

impl Fill {
    fn new(core: &Arc<Core>) -> Arc<Self> {
        Arc::new(Self {
            core: core.clone(),
            wanted: Mutex::default(),
            ready: Mutex::default(),
            stop: Mutex::default(),
            came: Arc::default(),
            collected: AtomicBool::new(false),
        })
    }

    pub(crate) fn start(core: &Arc<Core>) {
        let fill = Self::new(core);
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let fill = fill.clone();
            Box::pin(async move {
                fill.run(&token).await;
                Exit::Done
            })
        };
        let tasks = core.sanctum.tasks();
        tasks.run(Self::SPEC.name, Box::new(work));
    }

    async fn run(self: Arc<Self>, token: &Token) {
        loop {
            let (stop, stopped) = Token::new();
            *lock(&self.stop) = Some(stop);
            let either = token.or(&stopped);
            self.core.store().consume(self.clone(), either).await;
            // It ended by itself where nothing is asked for: the home is
            // closing.
            if token.is_cancelled() || !self.stages().await {
                return;
            }
        }
    }

    /// Hands it the next record it is owed, with whatever that asks to have
    /// staged.
    async fn next(self: &Arc<Self>) -> Result<Delivery, StoreError> {
        loop {
            match self.core.store().deliver(self).await? {
                Delivery::Failed(..) if self.stages().await => {}
                delivery => return Ok(delivery),
            }
        }
    }

    /// Has what a reaction asked for staged, and says whether one did.
    async fn stages(&self) -> bool {
        let wanted = lock(&self.wanted).take();
        let Some((athanor, shipped)) = wanted else {
            return false;
        };
        let seed = Seed::new(self.core.clone());
        let mut filling = seed.stage(athanor, &shipped).await;
        // Whoever held bytes pays for them until they are collected, and what a
        // release holds no more is let go of as the home opens with it. Once is
        // enough: nothing is let go of on the way.
        if filling.as_ref().is_err_and(Bringing::is_no_room)
            && !self.collected.swap(true, Ordering::Relaxed)
            && self.core.store().collect().await.is_ok()
        {
            filling = seed.stage(athanor, &shipped).await;
        }
        *lock(&self.ready) = Some((athanor, filling));
        true
    }
}

impl Consumer for Fill {
    type Domain = CompendiumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "compendium.fill",
        subscribes: &[ATHANOR_MADE, ATHANOR_FOLLOW],
        cursors: "compendium_outbox_cursors",
        parked: "compendium_parked",
        undone: "An athanor may lack entries that this release brings until CYFR is started again.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        match self.fills(tx, record) {
            Ok(Some(reaction)) => Ok(reaction),
            // It has not failed: it comes again with what it asked for.
            Ok(None) => Err(NOT_STAGED),
            Err(why) => {
                if record.is(ATHANOR_FOLLOW) {
                    self.came.fails(record.seq(), &why);
                }
                Err(why)
            }
        }
    }
}

impl Fill {
    /// Gives the athanor `record` is of what it lacks. None where nothing of
    /// that is staged, and it asked for the bytes.
    fn fills<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<Option<Reaction>, Refusal> {
        let entered = self.core.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(Some(Reaction::Done));
        };
        let (seed, shipped) = (Seed::new(self.core.clone()), &self.core.shipped);
        let follows = record.is(ATHANOR_FOLLOW);
        let athanor = grant.athanor();
        let ready = lock(&self.ready).take();
        let ready = ready.filter(|(of, _)| *of == athanor);
        let filling = match ready.map(|(_, staged)| staged) {
            // Whoever there is no room for keeps what they have, and nobody
            // waits for them.
            Some(Err(why)) if follows && self.came.passes(tx, athanor, &why) => {
                return Ok(Some(Reaction::Done));
            }
            Some(staged) => staged?,
            None => {
                let wanted = seed.lacks(&tx.athanor(&grant), shipped)?;
                if !wanted.is_empty() {
                    *lock(&self.wanted) = Some((grant.athanor(), wanted));
                    if let Some(stop) = lock(&self.stop).take() {
                        stop.cancel();
                    }
                    return Ok(None);
                }
                Filling::default()
            }
        };
        // One that was just made has met no release, and is given all of it. Where
        // that is heard of late its person may have removed some of it since.
        seed.follow(tx, &grant, shipped, filling)?;
        if follows {
            self.came.brings(tx, athanor);
        }
        Ok(Some(Reaction::Done))
    }
}
