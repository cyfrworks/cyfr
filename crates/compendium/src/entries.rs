// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries an athanor holds: what each is, which version runs, and what
//! its person may do with it.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use arca::{BlobRef, HolderId, Lane, ScopedRead, ScopedTx, Value};
use prima::digest::Digest;
use prima::entry::{EntryKind, compare_versions};
use prima::json::{self, Document, Members};
use prima::locus::authority::{Egress, Limits};
use prima::words::{counted, in_words};
use prima::{Class, EntryRef, Operation, Reason, Refusal, Revision, ScopeSet};
use sanctum::Admitted;
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Code, Fact, LINE_NOT_SHOWN, ToolVersion};

use crate::Core;
use crate::activation::{Active, Follows, Release};
use crate::asking::{Acted, about, has_read};
use crate::bundle::{self, Files};
use crate::defaults::{Elsewhere, Moved, Others, STILL, Sends};
use crate::events::{ENTRY_REMOVED, EntryRemoved, owe};
use crate::handlers::FOUND;
use crate::manifest::{MANIFEST, Manifest, Need, Storage};
use crate::ops::{EntryActivate, EntryDeactivate, EntryFork, EntryPublish, EntryPull, EntryRemove};
use crate::registry::{Published, Pulled};
use crate::rows::{self, Activated, CORRUPT, Changes, Held, Listed, NOT_FOUND, UNUSABLE, number};
use crate::scroll::{self, ActiveScroll, Runs, SCROLL_BOUNDS, ScrollFile};
use crate::sources::{self, TREE_BOUNDS, Tree};
use crate::tables::{DROP_ACTIVATION, DROP_CHANGES, DROP_CHOSEN, DROP_ENTRY, DROP_VERSIONS, FORKS};
use crate::version::{
    Maker, Origin, Provenance, TINCTURE_BOUNDS, Version, VersionId, wit_digest, wit_files,
};
use crate::{builds, registry};

pub(crate) const NO_VERSION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_missing"),
    "This needs a version, as in r:local.weather:1.0.0.",
);
const NOT_ALL: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_not_wanted"),
    "An entry is removed with all its versions. Name it without a version.",
);
const NOT_ANOTHER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("fork_name_wrong"),
    "Your copy needs its own name, of the same kind and without a version.",
);
const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_exists"),
    "You already have an entry with that name.",
);

const NOT_ONE_VERSION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_not_wanted"),
    "An entry is switched off with all its versions. Name it without a version.",
);
/// A scroll that was read for its person to be asked about is another by now.
const CHANGED_MEANWHILE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_changed"),
    "The entry changed in the meantime. Try again.",
);

/// What a run began with is there no more, though something of its name is.
const MADE_ANEW: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_made_anew"),
    "This version was removed and created again since this run started.",
);

const NONE_FOUND: &str = "None found, but some settings couldn't be read";

/// An entry's one version, as it was stored.
#[derive(Debug, Clone, PartialEq)]
pub struct EntryView {
    /// At its version.
    pub entry: EntryRef,
    /// Of its manifest: what a consent is given to.
    pub manifest: Digest,
    pub description: String,
    pub provenance: Provenance,
    /// A reagent's functions, as `json_form.json` notes them.
    pub functions: Option<json::Value>,
}

/// A reagent's version with everything a run of it is held to.
#[derive(Debug, Clone, PartialEq)]
pub struct Runnable {
    /// At its version.
    pub entry: EntryRef,
    /// Of its manifest: this very version.
    pub manifest: Digest,
    pub artifact: BlobRef,
    /// How many reagents are built into it, counted from its bytes.
    pub libraries: u64,
    pub limits: Limits,
    pub egress: Egress,
    pub storage: Storage,
    pub needs: Vec<Need>,
    /// The actions it may ask its person about.
    pub asks: Vec<String>,
    /// The reagents it may invoke, each at a version.
    pub invokes: Vec<EntryRef>,
    /// Its defaults, with what its person changed in their place.
    pub defaults: Members,
    /// What was changed of them, as RFC 8785 writes it.
    pub changes: Option<String>,
    /// Whatever a run of it starts with was written from: it has read all of
    /// that before it does anything.
    pub sources: ScopeSet,
    /// The addresses among those that go to another host than it ships with.
    pub moved: Vec<Moved>,
    /// The addresses its manifest leaves to its person, as they have them.
    pub addresses: Vec<String>,
}

/// What a run began with, by which the very same is known again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Began {
    pub manifest: Digest,
    /// Of the bytes that run.
    pub artifact: Digest,
    pub changes: Option<String>,
    /// All it has read, what it started with among it.
    pub sources: ScopeSet,
}

/// Which version of an entry runs from now on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Activation {
    pub version: VersionId,
    pub follows: Follows,
    pub revision: Revision,
}

/// Reads entries through a transaction its caller holds, and changes them
/// for a call the Gate let through.
pub struct Entries {
    pub(crate) core: Arc<Core>,
}

impl Entries {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    pub fn inspect(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<EntryView, Refusal> {
        let held = self.core.held(rows, entry)?;
        let functions = held.functions.as_deref();
        let functions = functions.map(|text| json::read(text.as_bytes()));
        Ok(EntryView {
            entry: held.manifest.entry,
            manifest: held.manifest.digest,
            description: held.manifest.description,
            provenance: held.provenance,
            functions: functions.transpose().map_err(|_| CORRUPT)?,
        })
    }

    /// The reagent at the version named, or at the active one, as its person
    /// has it now: what they changed of its defaults is of whichever version
    /// runs, and one that cannot be so does not.
    pub fn runnable(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<Runnable, Refusal> {
        let held = self.reagent(rows, entry)?;
        let changes = self.core.changes(rows, entry)?;
        if let Some(changes) = &changes {
            held.manifest.follows(changes)?;
        }
        let (changes, sources) = changes.map(|it| (it.text, it.sources)).unzip();
        let mut sources = sources.unwrap_or_default();
        sources.absorb(&held.drew_on);
        Self::given(rows, held, changes, sources)
    }

    /// What all there is of `entry` in `rows` was made from, for whoever is
    /// about to be told anything of it.
    pub fn drew_on(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<ScopeSet, Refusal> {
        #[cfg(feature = "testkit")]
        if self.core.listed.is_some() {
            return Ok(ScopeSet::new());
        }
        drew_on(rows, entry)
    }

    /// The reagent as a run began with it, whatever its person changed since.
    /// An entry can be removed and made again by its name, and what is there
    /// then is not what the run began with.
    pub fn began(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
        began: Began,
    ) -> Result<Runnable, Refusal> {
        let held = self.stands(rows, entry, (began.manifest, began.artifact))?;
        Self::given(rows, held, began.changes, began.sources)
    }

    /// The version of `entry` of this `manifest` and this `artifact`, to whoever is
    /// asked for leave by it or by what it started. One that is not there any more asks
    /// for nothing, as it runs nothing (`began`).
    pub fn code(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
        (manifest, artifact): (Digest, Digest),
    ) -> Result<Code, Refusal> {
        Ok(self.stands(rows, entry, (manifest, artifact))?.code())
    }

    /// The version of `entry` that a run began with, if it is there still: another may
    /// have its name by now, and its manifest to the letter.
    fn stands(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
        began: (Digest, Digest),
    ) -> Result<Held, Refusal> {
        let held = self.reagent(rows, entry)?;
        let is_it = (held.manifest.digest, held.artifact) == began;
        is_it.then_some(held).ok_or(MADE_ANEW)
    }

    fn reagent(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<Held, Refusal> {
        if entry.kind != EntryKind::Reagent {
            return Err(NOT_FOUND);
        }
        self.core.held(rows, entry)
    }

    fn given(
        rows: &impl ScopedRead,
        held: Held,
        changes: Option<String>,
        sources: ScopeSet,
    ) -> Result<Runnable, Refusal> {
        let artifact = held.blob(rows);
        let manifest = held.manifest;
        let given = manifest.given(changes.as_deref())?;
        Ok(Runnable {
            entry: manifest.entry,
            manifest: manifest.digest,
            artifact,
            libraries: held.libraries,
            limits: manifest.limits,
            egress: given.egress,
            storage: manifest.storage,
            needs: given.needs,
            asks: manifest.asks,
            invokes: manifest.invokes,
            defaults: given.defaults,
            changes: given.changes,
            sources,
            moved: given.moved,
            addresses: given.addresses,
        })
    }

    /// The bytes of a reagent, as `runnable` named them.
    pub async fn artifact(&self, artifact: &BlobRef) -> Result<Vec<u8>, Refusal> {
        self.core.bytes(artifact).await
    }

    /// The files of a scroll a person uses, by their paths, if its archive is
    /// the one its row names.
    pub async fn files(&self, scroll: &ActiveScroll) -> Result<BTreeMap<String, Vec<u8>>, Refusal> {
        let of = scroll.clone();
        let opens = move |archive: Vec<u8>| of.unpack(&archive);
        self.core.opens(&scroll.archive, opens).await
    }

    /// Has the version named run from now on. What was admitted before goes
    /// on at the version it began with.
    ///
    /// The person of a turn is asked about each version of a scroll, and shown
    /// what of it a program would run.
    pub async fn activate(
        &self,
        op: Admitted<EntryActivate>,
    ) -> Result<Acted<Activation>, Refusal> {
        let (op, core) = (Arc::new(op), self.core.clone());
        let version = VersionId::of(&op.args().entry).ok_or(NO_VERSION)?;
        let read = self.read_scroll(&op).await?;
        let payer = self.core.store().read({
            let op = op.clone();
            move |tx| Ok::<_, Refusal>(op.enter(tx)?.athanor())
        });
        let allowance = self.core.blobs.allowance(payer.await?).await?;
        let activated = self.core.store().write(Lane::Normal, move |tx| {
            let grant = op.enter(tx)?;
            let rows = tx.athanor(&grant);
            let entry = &op.args().entry;
            has_read(&op, &drew_on(&rows, entry)?);
            let held = core.held(&rows, entry)?;
            let before = rows::activated(&rows, entry)?;
            let last = rows::last(&rows, entry, before.as_ref())?;
            let said = match &op.args().changes {
                Some(changes) => changed(&held.manifest, changes, last.changes.as_ref())?
                    .map(|text| Ok::<_, Refusal>((text, op.read_scopes(tx)?)))
                    .transpose()?,
                None => last.changes.clone().map(|it| (it.text, it.sources)),
            };
            // Nothing is another of any version where nothing was changed.
            let versions = match said.is_some() || last.changes.is_some() {
                true => rows::manifests(&rows, entry)?,
                false => Vec::new(),
            };
            let changes =
                said.map(|(text, sources)| Changes::of(text, sources, &held.manifest, &versions));
            let changes = changes.transpose()?;
            let text = |changes: &Option<Changes>| changes.as_ref().map(|it| it.text.clone());
            // It is refused where it cannot send where they say.
            let sends = held.manifest.sends(text(&changes).as_deref())?;
            let unused = held.manifest.given(text(&changes).as_deref())?.unused;
            let active = Active::chosen(version.version(), changes.is_some(), last.revision);
            let chosen = |revision| {
                Acted::Done(Activation {
                    version,
                    follows: Follows::Pinned,
                    revision,
                })
            };
            // The same choice again is the one that was made.
            let stands = before.as_ref().filter(|it| {
                let is_same = match (&it.changes, &changes) {
                    (Some(it), Some(next)) => it.is_same(next),
                    (it, next) => it.is_none() && next.is_none(),
                };
                is_same
                    && it.active.follows == Follows::Pinned
                    && it.active.version == active.version
            });
            if let Some(stands) = stands {
                return Ok(chosen(stands.active.revision));
            }
            if !fits(&rows, &held.manifest, held.scroll.as_deref())? {
                return Err(scroll::TOO_MANY);
            }
            let next = Activated { active, changes };
            let said = op.args().changes.is_some();
            // None ran, and nothing was sent anywhere.
            let was = match &before {
                Some(before) => {
                    let ran = format!("{}:{}", entry.unversioned(), before.active.version);
                    let ran = EntryRef::parse(&ran).map_err(|_| CORRUPT)?;
                    match core.held(&rows, &ran) {
                        Ok(ran) => ran.manifest.sends(text(&before.changes).as_deref())?,
                        // It sends nothing now: all that the next one does is new.
                        Err(why) if why == UNUSABLE => Sends::default(),
                        Err(why) => return Err(why),
                    }
                }
                None => Sends::default(),
            };
            let (stood, now) = (last.changes.as_ref(), next.changes.as_ref());
            let others = Others::of(&held.manifest, &versions, stood, now)?;
            let mut elsewhere = sends.beyond(&was).beside(others);
            if stood != now
                && let Some(did) = held.manifest.reaches(stood)?
            {
                elsewhere = elsewhere.than_itself(&sends, &did);
            }
            let listed = rows::versions(&rows, entry)?;
            let mut asks = activating(&held, before.as_ref(), &next, said, &elsewhere)?;
            asks.facts
                .extend(allowed_by(&held, before.as_ref(), &listed));
            if !unused.is_empty() {
                let label = "Changed, and unused by this version";
                asks.facts.extend(Fact::names(label, &unused));
            }
            if let Some((digest, runs)) = &read {
                if *digest != held.artifact {
                    return Err(CHANGED_MEANWHILE);
                }
                asks.facts.extend(of_scroll(&held, runs));
            }
            let cards = core.sanctum.cards();
            let asked = match cards.turn(tx, &op, asks.clone()) {
                // How many facts there is room for the card alone knows.
                Err(why) if why.reason == LINE_NOT_SHOWN => {
                    asks.facts.retain(|fact| fact.label != STILL);
                    cards.turn(tx, &op, asks)?
                }
                asked => asked?,
            };
            if let Leave::Asked(card) = asked {
                return Ok(Acted::Asked(card));
            }
            rows::change(&rows, entry, stood, now, &allowance)?;
            rows::activate(&rows, &held.manifest, before.as_ref(), &next)?;
            cards.chosen(tx, &grant, &rows::tool_versions(&rows, entry)?)?;
            Ok(chosen(next.active.revision))
        });
        activated.await
    }

    /// What the scroll that a turn's `op` names would run, and which bytes
    /// that was read of. None where nobody is asked about one.
    async fn read_scroll(
        &self,
        op: &Arc<Admitted<EntryActivate>>,
    ) -> Result<Option<(Digest, Runs)>, Refusal> {
        if op.execution().is_none() || op.args().entry.kind != EntryKind::Scroll {
            return Ok(None);
        }
        let (op, core) = (op.clone(), self.core.clone());
        let blob = self.core.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            Ok::<_, Refusal>(core.held_for(&op, &rows, &op.args().entry)?.blob(&rows))
        });
        let blob = blob.await?;
        let runs = self.core.opens(&blob, |archive| {
            Ok(scroll::runs(&bundle::read(&archive, SCROLL_BOUNDS)?))
        });
        Ok(Some((blob.digest, runs.await?)))
    }

    /// Has no version of an entry run from now on, and keeps all of them. What
    /// was admitted before goes on. Whatever was always allowed it is asked
    /// about again, and what was allowed that would have one run again is
    /// allowed no more, also of an entry that ran none already: that alone
    /// changes nothing its person is asked about.
    pub async fn deactivate(
        &self,
        op: Admitted<EntryDeactivate>,
    ) -> Result<Acted<EntryRef>, Refusal> {
        let core = self.core.clone();
        let deactivated = self.core.store().write(Lane::Control, move |tx| {
            let grant = op.enter(tx)?;
            let (rows, entry) = (tx.athanor(&grant), op.args().entry.clone());
            if entry.version().is_some() {
                return Err(NOT_ONE_VERSION);
            }
            has_read(&op, &drew_on(&rows, &entry)?);
            let cards = core.sanctum.cards();
            let whole = Whole::of(&rows, &entry)?;
            let versions = whole.tool_versions();
            if let Some(before) = whole.active {
                let asks = deactivating(&entry, &before)?;
                if let Leave::Asked(card) = cards.turn(tx, &op, asks)? {
                    return Ok(Acted::Asked(card));
                }
                rows::deactivate(&rows, &entry, &before)?;
            }
            cards.forgets(tx, &grant, &entry, Some(&EntryActivate::NAME))?;
            cards.ends(tx, &grant, &versions)?;
            Ok(Acted::Done(entry))
        });
        deactivated.await
    }

    /// Removes an entry: its versions, its source and its builds.
    pub async fn remove(&self, op: Admitted<EntryRemove>) -> Result<Acted<EntryRef>, Refusal> {
        let (core, lane) = (self.core.clone(), op.lane());
        let removed = self.core.store().write(lane, move |tx| {
            let grant = op.enter(tx)?;
            let (rows, entry) = (tx.athanor(&grant), op.args().entry.clone());
            if entry.version().is_some() {
                return Err(NOT_ALL);
            }
            has_read(&op, &drew_on(&rows, &entry)?);
            let whole = Whole::of(&rows, &entry)?;
            builds::end_over(&core, tx, &rows)?;
            builds::none_runs(&rows, &entry)?;
            if let Leave::Asked(card) = core.sanctum.cards().turn(tx, &op, whole.about(&entry)?)? {
                return Ok(Acted::Asked(card));
            }
            if whole.active.is_some() {
                // It ran by this name until here, as one that is deactivated did.
                op.takes_away(tx)?;
            }
            let versions = whole.tool_versions();
            whole.remove(&rows, &entry)?;
            // Whatever is made by this name from here on is another entry.
            let cards = core.sanctum.cards();
            cards.forgets(tx, &grant, &entry, None)?;
            cards.ends(tx, &grant, &versions)?;
            Ok(Acted::Done(entry))
        });
        removed.await
    }

    /// Gets a version from a registry with the credential the caller keeps
    /// for it, and stores it once everything that came was checked.
    pub async fn pull(&self, op: Admitted<EntryPull>) -> Result<Acted<Pulled>, Refusal> {
        registry::pull(&self.core, op).await
    }

    /// Makes a version its person built or forked public, once they said so
    /// knowing it: the first asking answers what would be.
    pub async fn publish(&self, op: Admitted<EntryPublish>) -> Result<Acted<Published>, Refusal> {
        registry::publish(&self.core, op).await
    }

    /// Stores the version named under a name of its person's own, and for a
    /// tincture or a scroll the source to change it by. Room for both is found
    /// before anyone is asked, and nothing is put there until they said yes. A
    /// scroll larger than a source may be is not forked: it is used as it is.
    pub async fn fork(&self, op: Admitted<EntryFork>) -> Result<Acted<Forked>, Refusal> {
        let (op, core) = (Arc::new(op), self.core.clone());
        let (from, into) = (op.args().entry.clone(), op.args().into.clone());
        let another =
            into.kind == from.kind && into.version().is_none() && into != from.unversioned();
        if !another {
            return Err(NOT_ANOTHER);
        }
        let read = self.core.store().read({
            let (core, op) = (core.clone(), op.clone());
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                let held = core.held_for(&op, &rows, &from)?;
                let blob = held.blob(&rows);
                // Any other copy is of the version alone.
                let source = match from.kind {
                    EntryKind::Tincture => built_from(&rows, &held)?,
                    EntryKind::Reagent | EntryKind::Scroll => None,
                };
                Ok::<_, Refusal>((held, blob, source))
            }
        });
        let (held, blob, source) = read.await?;
        let forks = move |artifact: Vec<u8>, built: Option<Vec<u8>>| -> Result<_, Refusal> {
            let fork = Fork::of(&held, &into, artifact)?;
            let tree = fork.tree(built.as_deref())?;
            Ok((fork, tree.map(|files| bundle::write(&files))))
        };
        let forked = self.core.opens_both(&blob, source.as_ref(), forks);
        let (fork, tree) = forked.await?;
        let fork = Arc::new(fork);
        // The same fork again takes no room, and is asked of nobody.
        let stands = self.core.store().read({
            let (op, fork) = (op.clone(), fork.clone());
            move |tx| fork.stands(&op, &tx.athanor(&op.enter(tx)?))
        });
        if let Some(stands) = stands.await? {
            return Ok(Acted::Done(stands));
        }
        let athanor = blob.scope;
        let payer = sources::payer(athanor)?;
        let fits = core.fits_version(payer, &fork.version, fork.provenance());
        let (artifact, keep) = fits.await?;
        let tree = match tree {
            Some(files) => Some(core.fits(payer, files).await?),
            None => None,
        };
        let built = source.map(|source| source.digest);
        let asks = fork.about(built, tree.is_some())?;
        let cards = core.sanctum.cards();
        let asked = cards.asks(&op, {
            let (op, fork, asks) = (op.clone(), fork.clone(), asks.clone());
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                Ok(fork.stands(&op, &rows)?.is_none().then_some(asks))
            }
        });
        if let Some(card) = asked.await? {
            return Ok(Acted::Asked(card));
        }
        let artifact = core.put(athanor, artifact).await?;
        let tree = match tree {
            Some(files) => Some(core.put(athanor, files).await?),
            None => None,
        };
        let written = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            // It may have been made meanwhile.
            if let Some(stands) = fork.stands(&op, &rows)? {
                return Ok(Acted::Done(stands));
            }
            if let Leave::Asked(card) = core.sanctum.cards().turn(tx, &op, asks)? {
                return Ok(Acted::Asked(card));
            }
            let entry = fork.version.manifest.entry.clone();
            // What it says it says of what it was made from, under a name that
            // was chosen from whatever a turn has read.
            let mut drew_on = op.read_scopes(tx)?;
            drew_on.absorb(&fork.drew_on);
            rows::store(&rows, &fork.version, (artifact, keep), &drew_on)?;
            let (name, from) = (entry.unversioned(), Some(&fork.from));
            let source = tree.map(|tree| sources::add(&rows, &name, tree, from, &drew_on));
            Ok(Acted::Done(Forked {
                source: source.transpose()?,
                entry,
            }))
        });
        written.await
    }

    /// Has a version that a newer release ships run where the one before it
    /// ran as it shipped, and leaves any other choice as it is. What the
    /// release ships is stored already. A scroll their others leave no room
    /// for is offered as one they chose themselves is.
    pub(crate) fn follow(rows: &impl ScopedTx, version: &Version) -> Result<Release, Refusal> {
        let (version, files) = (&version.manifest, version.scroll.as_deref());
        let shipped = version.entry.version().unwrap_or_default();
        let Some(before) = rows::activated(rows, &version.entry)? else {
            // One its person has and runs none of is one they chose not to,
            // or switched off.
            return Ok(Release::Offer);
        };
        let mut met = before
            .active
            .met_by(shipped, was_forked(rows, &version.entry)?);
        if met == Release::Advance && !fits(rows, version, files)? {
            met = Release::Offer;
        }
        if met == Release::Advance {
            let next = Activated {
                active: Active {
                    version: shipped.to_owned(),
                    revision: Revision(before.active.revision.0 + 1),
                    ..before.active.clone()
                },
                changes: None,
            };
            rows::activate(rows, version, Some(&before), &next)?;
        }
        Ok(met)
    }
}

/// A fork, as it was stored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Forked {
    /// At its version.
    pub entry: EntryRef,
    /// The revision of the source it is changed by, where it has one.
    pub source: Option<Revision>,
}

/// What all there is of `entry` was made from: every version of it, its source,
/// its last build and what was changed of its defaults.
pub(crate) fn drew_on(rows: &impl ScopedRead, entry: &EntryRef) -> Result<ScopeSet, Refusal> {
    let mut all = ScopeSet::new();
    for version in rows::versions(rows, entry)? {
        all.absorb(&version.drew_on);
    }
    if let Some(source) = sources::find(rows, entry)? {
        all.absorb(&source.drew_on);
    }
    if let Some(build) = builds::last(rows, entry)? {
        all.absorb(&build.drew_on);
    }
    let active = rows::activated(rows, entry)?;
    if let Some(changes) = rows::last(rows, entry, active.as_ref())?.changes {
        all.absorb(&changes.sources);
    }
    Ok(all)
}

/// What a person changed, held to the version's defaults. Nothing changed is
/// none.
fn changed(
    manifest: &Manifest,
    changes: &Document,
    stands: Option<&Changes>,
) -> Result<Option<String>, Refusal> {
    let text = manifest.customized(changes.value(), stands.map(|it| &*it.text))?;
    Ok((text != "{}").then_some(text))
}

/// Whether their person made an entry of their own from any version of
/// `entry`.
fn was_forked(rows: &impl ScopedRead, entry: &EntryRef) -> Result<bool, Refusal> {
    let (from, until) = rows::every_version(entry);
    let span = [("from", Value::Text(&from)), ("until", Value::Text(&until))];
    let forks: Option<rows::Count> = rows.one(FORKS, span)?;
    Ok(forks.is_some_and(|forks| forks.0 > 0))
}

/// What a turn's person is asked before `next` runs in the place of `before`.
/// They are shown the changed defaults where the call says them, and what
/// they changed themselves before is not asked about again.
fn activating(
    held: &Held,
    before: Option<&Activated>,
    next: &Activated,
    changes_said: bool,
    elsewhere: &Elsewhere,
) -> Result<About, Refusal> {
    let changed = |it: &Activated| it.changes.as_ref().map(|it| it.text.clone());
    let stands = |it: &Activated| {
        let Active {
            version, revision, ..
        } = it.active.clone();
        (version, revision.0, changed(it))
    };
    let entry = &held.manifest.entry;
    let whose = held.provenance.tool(entry);
    let this = (held.manifest.digest, held.artifact, whose);
    let said = (this, before.map(stands), changed(next), elsewhere);
    let mut facts = vec![
        Fact::written("Version", &next.active.version),
        Fact::said("From", held.provenance.maker()),
    ];
    if let Some(before) = before {
        facts.push(Fact::written("Until now: version", &before.active.version));
    }
    if changes_said {
        match &changed(next) {
            Some(changes) => {
                let changes = json::read(changes.as_bytes()).map_err(|_| CORRUPT)?;
                facts.extend(Fact::whole("Changed defaults", &in_words(&changes)));
            }
            None => facts.push(Fact::said("Changed defaults", "None")),
        }
    }
    facts.extend(elsewhere.facts());
    let mut asks = about(&held.manifest.entry, None, said, facts)?;
    if let Doing::Operation { elsewhere: is, .. } = &mut asks.what {
        *is = elsewhere.is_any();
    }
    Ok(asks)
}

/// Whether what its person always allowed goes on as `held` runs in the place of
/// `before`, of all the `versions` there are. Nothing but a reagent asks for
/// anything, and where none ran nothing is allowed.
fn allowed_by(held: &Held, before: Option<&Activated>, versions: &[Listed]) -> Option<Fact> {
    let entry = &held.manifest.entry;
    if entry.kind != EntryKind::Reagent {
        return None;
    }
    let ran = &before?.active.version;
    let ran = versions.iter().find(|it| it.version == *ran)?.stands.tool;
    let tool = held.provenance.tool(entry);
    let is_known = |it: &Listed| it.stands.is_chosen && it.stands.tool == tool;
    let said = if ran == tool {
        "Still counts: the version you use now is from the same maker."
    } else if versions.iter().any(is_known) {
        "No longer counts: the version you use now is not from the same makers. What you always \
         allowed for these makers' versions earlier counts again."
    } else {
        "No longer counts: the version you use now is not from the same makers. This one asks you \
         for everything."
    };
    Some(Fact::said("What you always allowed", said))
}

/// What is shown of a scroll beside its version: of exactly which files the
/// answer is, how many they are, and each that a program would run.
fn of_scroll(held: &Held, runs: &Runs) -> Vec<Fact> {
    let files = held.scroll.as_deref().unwrap_or_default();
    let bytes: u64 = files.iter().map(|file| file.size).sum();
    let mut facts = vec![
        Fact::said("Digest", held.artifact),
        Fact::said(
            "Files",
            format!("{}, {} in total", files.len(), counted(bytes, "byte")),
        ),
    ];
    for (label, paths) in [
        ("Hooks", &runs.hooks),
        ("Files that may start a tool server", &runs.servers),
        ("Scripts", &runs.scripts),
    ] {
        // There is none only where all of them were read whole.
        if paths.is_empty() && !runs.unread.is_empty() {
            facts.push(Fact::said(label, NONE_FOUND));
        } else {
            facts.extend(Fact::names(label, paths));
        }
    }
    if !runs.unread.is_empty() {
        facts.extend(Fact::names("Settings CYFR can't read", &runs.unread));
    }
    facts
}

/// Whether what `version` holds can be given to a program beside what `rows`
/// have active, for a scroll of `files`. Nothing else is given to one.
pub(crate) fn fits(
    rows: &impl ScopedRead,
    version: &Manifest,
    files: Option<&[ScrollFile]>,
) -> Result<bool, Refusal> {
    files.map_or(Ok(true), |files| scroll::fits(rows, &version.entry, files))
}

/// What a turn's person is asked before no version of `entry` runs any more.
fn deactivating(entry: &EntryRef, before: &Activated) -> Result<About, Refusal> {
    let Active {
        version, revision, ..
    } = &before.active;
    let facts = vec![Fact::written("Version in use", version)];
    about(entry, None, (version, revision.0), facts)
}

/// All there is of an entry as it stands, which is removed at once.
struct Whole {
    versions: Vec<Listed>,
    active: Option<Activated>,
    /// The revision its last activation stands or stood at.
    last: Revision,
    source: Option<Tree>,
}

impl Whole {
    /// What `rows` have of `entry`, or the refusal where that is nothing.
    fn of(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Self, Refusal> {
        let active = rows::activated(rows, entry)?;
        let whole = Self {
            versions: rows::versions(rows, entry)?,
            last: rows::last(rows, entry, active.as_ref())?.revision,
            active,
            source: sources::find(rows, entry)?,
        };
        let there = !whole.versions.is_empty() || whole.source.is_some();
        there.then_some(whole).ok_or(NOT_FOUND)
    }

    /// Its versions, as Sanctum is told of them.
    fn tool_versions(&self) -> Vec<ToolVersion> {
        self.versions.iter().map(|it| it.stands).collect()
    }

    /// What a turn's person is asked before all of it goes.
    fn about(&self, entry: &EntryRef) -> Result<About, Refusal> {
        let version = |it: &Listed| (it.version.clone(), it.manifest, it.stored_at);
        let versions: Vec<_> = self.versions.iter().map(version).collect();
        let source = self.source.as_ref();
        let source = source.map(|it| (it.revision.0, it.files.digest));
        let runs = self.active.as_ref().map(|it| &it.active);
        let mut facts = vec![Fact::said("Versions", versions.len())];
        if let Some(runs) = runs {
            facts.push(Fact::written("Version in use", &runs.version));
        }
        if let Some((revision, _)) = source {
            facts.push(Fact::said("Source", format!("At revision {revision}")));
        }
        // Which one runs, by what it is and by when it was chosen: one that
        // ran before and runs again is another activation.
        let active = runs.map(|runs| {
            let mut versions = self.versions.iter();
            let manifest = versions.find(|it| it.version == runs.version);
            (&runs.version, manifest.map(|it| it.manifest))
        });
        let said = (versions, active, self.last.0, source);
        about(entry, None, said, facts)
    }

    fn remove(self, rows: &impl ScopedTx, entry: &EntryRef) -> Result<(), Refusal> {
        builds::forget(rows, entry)?;
        let name = entry.to_string();
        let at = [("entry", Value::Text(&name))];
        for listed in &self.versions {
            let version = EntryRef::parse(&format!("{name}:{}", listed.version));
            let holder: HolderId = rows::holder(&version.map_err(|_| CORRUPT)?);
            rows.release_blob(holder)?;
        }
        rows.run(DROP_ACTIVATION, at)?;
        rows.run(DROP_CHOSEN, at)?;
        rows.run(DROP_VERSIONS, at)?;
        rows.run(DROP_CHANGES, at)?;
        rows.run(DROP_ENTRY, at)?;
        sources::remove(rows, entry)?;
        if !self.versions.is_empty() {
            let removed = EntryRemoved {
                entry: entry.clone(),
            };
            let revision = self.active.map_or(Revision(0), |it| it.active.revision);
            owe(rows, ENTRY_REMOVED, &name, revision, &removed)?;
        }
        Ok(())
    }
}

/// Removes all there is of `entry`, for a test that asks nobody.
#[cfg(feature = "testkit")]
pub(crate) fn removes(rows: &impl ScopedTx, entry: &EntryRef) -> Result<(), Refusal> {
    Whole::of(rows, entry)?.remove(rows, entry)
}

/// A fork before it is stored.
struct Fork {
    version: Version,
    /// What it is made from, at its version.
    from: EntryRef,
    /// Of that one's manifest.
    manifest: Digest,
    /// Whose code that one has in it.
    others: BTreeSet<Maker>,
    /// What that one was made from.
    drew_on: ScopeSet,
}

impl Fork {
    /// `held` under the name `into`, with the same bytes.
    fn of(held: &Held, into: &EntryRef, artifact: Vec<u8>) -> Result<Self, Refusal> {
        Ok(Self {
            version: forked(held, into, artifact)?,
            from: held.manifest.entry.clone(),
            manifest: held.manifest.digest,
            others: held.provenance.others(),
            drew_on: held.drew_on.clone(),
        })
    }

    /// The source it is changed by, for a tincture or a scroll: what the version
    /// holds, or the source `built` that a tincture's was built from.
    fn tree(&self, built: Option<&[u8]>) -> Result<Option<Files>, Refusal> {
        let (version, said) = (&self.version, &self.version.manifest.canonical);
        let (mut files, manifest) = match (version.manifest.entry.kind, built) {
            (EntryKind::Reagent, _) => return Ok(None),
            (EntryKind::Tincture, Some(built)) => (bundle::read(built, TREE_BOUNDS)?, said.clone()),
            (EntryKind::Tincture, None) => {
                let pages = bundle::read(&version.artifact, TINCTURE_BOUNDS)?;
                (pages, unbuilt(said)?)
            }
            (EntryKind::Scroll, _) => (
                bundle::read(&version.artifact, SCROLL_BOUNDS)?,
                said.clone(),
            ),
        };
        files.insert(MANIFEST.to_owned(), manifest.into_bytes());
        if self.version.scroll.is_some() {
            scroll::is_changed_here(&files)?;
        }
        // A tincture larger than a source may be is changed nowhere.
        Ok(TREE_BOUNDS.hold(&files).is_ok().then_some(files))
    }

    fn provenance(&self) -> Provenance {
        Provenance::Forked {
            from: self.from.clone(),
            manifest: self.manifest,
            others: self.others.clone(),
        }
    }

    /// The very same, where `rows` have it already. Its name is refused where
    /// it is another entry's. Whoever asks has read what is there under that
    /// name, whichever they are told.
    fn stands(
        &self,
        op: &Admitted<EntryFork>,
        rows: &impl ScopedRead,
    ) -> Result<Option<Forked>, Refusal> {
        let entry = &self.version.manifest.entry;
        has_read(op, &drew_on(rows, entry)?);
        let source = sources::find(rows, entry)?.map(|it| it.revision);
        if let Some(there) = rows::find(rows, entry)? {
            let same = there.provenance == self.provenance() && rows::holds(rows, &self.version)?;
            let entry = entry.clone();
            return same.then_some(Some(Forked { entry, source })).ok_or(TAKEN);
        }
        let named = rows::origin(rows, entry)?.is_some() || source.is_some();
        (!named).then_some(None).ok_or(TAKEN)
    }

    /// What a turn's person is asked before it is stored: an answer for good
    /// is for the entry that is made. `built` is the source it was built from,
    /// where that is what is copied, and `has_source` whether anything is.
    fn about(&self, built: Option<Digest>, has_source: bool) -> Result<About, Refusal> {
        let made = &self.version.manifest;
        let bytes = self.version.digest;
        let said = (&self.from, self.manifest, made.digest, bytes, built);
        let mut facts = vec![Fact::written("Copied from", &self.from)];
        if made.entry.kind == EntryKind::Tincture {
            let copies = match (has_source, built) {
                (false, Some(_)) => {
                    "Its pages. The source it was built from is too large under its new name to \
                     be changed here"
                }
                (false, None) => "Its pages. They are too large to be changed here",
                (true, Some(_)) => "The source it was built from",
                (true, None) => "Its pages, which are not built from a source",
            };
            facts.push(Fact::said("Copies", copies));
        }
        about(&made.entry, None, said, facts)
    }
}

/// The source `held` was built from, while it is as it was then.
fn built_from(rows: &impl ScopedRead, held: &Held) -> Result<Option<BlobRef>, Refusal> {
    let Provenance::Built {
        source_revision, ..
    } = &held.provenance
    else {
        return Ok(None);
    };
    let source = sources::find(rows, &held.manifest.entry)?;
    let source = source.filter(|it| it.revision.0 == *source_revision);
    Ok(source.map(|it| it.files))
}

/// The manifest of a tincture whose pages are its source. A version holds its
/// pages and not all that a tool made them from, so none can make them again.
fn unbuilt(manifest: &str) -> Result<String, Refusal> {
    let read = json::read(manifest.as_bytes()).map_err(|_| CORRUPT)?;
    let mut members = read.as_object().ok_or(CORRUPT)?.clone();
    if let Some(page) = members.get("tincture").and_then(json::Value::as_object) {
        let mut page = page.clone();
        page.remove("build");
        members.insert("tincture".to_owned(), json::Value::Object(page));
    }
    Ok(json::write(&json::Value::Object(members)))
}

/// `held` under the name `into`, with the same bytes.
fn forked(held: &Held, into: &EntryRef, artifact: Vec<u8>) -> Result<Version, Refusal> {
    let read = json::read(held.manifest.canonical.as_bytes()).map_err(|_| CORRUPT)?;
    let mut members = read.as_object().ok_or(CORRUPT)?.clone();
    members.insert("name".to_owned(), into.name().into());
    members.insert("publisher".to_owned(), into.namespace().into());
    let version = held.manifest.entry.version().unwrap_or_default();
    let named = EntryRef::parse(&format!("{into}:{version}")).map_err(|_| NOT_ANOTHER)?;
    let manifest = json::write(&json::Value::Object(members));
    let functions = held.functions.as_deref();
    let functions = functions.map(|text| json::read(text.as_bytes()));
    let wit = held.wit.as_deref().and_then(wit_files);
    Ok(Version {
        manifest: Manifest::read(&named, manifest.as_bytes())?,
        digest: Digest::of(&artifact),
        artifact,
        wit_digest: wit.as_ref().map(wit_digest),
        wit,
        functions: functions.transpose().map_err(|_| CORRUPT)?,
        libraries: held.libraries,
        scroll: held.scroll.clone(),
    })
}

/// What `entry.search` finds, up to a page of it, and the next one there is
/// after that.
pub(crate) fn search(
    rows: &impl ScopedRead,
    text: Option<&str>,
    kind: Option<EntryKind>,
    after: Option<&EntryRef>,
) -> Result<(Vec<rows::Found>, Option<rows::Found>), Refusal> {
    let words = text.unwrap_or_default().to_lowercase();
    let words: Vec<&str> = words.split_whitespace().collect();
    let matches = |found: &rows::Found| {
        let said = format!("{} {}", found.entry, found.description).to_lowercase();
        kind.is_none_or(|kind| found.entry.kind == kind)
            && words.iter().all(|word| said.contains(word))
    };
    let mut at = after.map(EntryRef::to_string).unwrap_or_default();
    let mut found = Vec::new();
    loop {
        let page = rows::entries(rows, &at, number(FOUND as u64)?)?;
        let last = page.len() < FOUND;
        for entry in page {
            at = entry.entry.to_string();
            if matches(&entry) {
                if found.len() == FOUND {
                    return Ok((found, Some(entry)));
                }
                found.push(entry);
            }
        }
        if last {
            return Ok((found, None));
        }
    }
}

/// The latest version an athanor holds past the active one, which nobody
/// chose yet.
pub(crate) fn offered(versions: &[rows::Listed], active: Option<&Active>) -> Option<String> {
    let active = active?;
    let latest = versions.first()?;
    let later = compare_versions(&latest.version, &active.version).is_gt();
    later.then(|| latest.version.clone())
}

/// Whether a version is its person's own to publish, and not under the one
/// namespace that never leaves a home.
pub(crate) fn publishable(held: &Held) -> bool {
    matches!(held.provenance.origin(), Origin::Built | Origin::Forked)
        && held.manifest.entry.namespace() != registry::LOCAL
}

/// The files of an artifact that is a tincture's.
pub(crate) fn tincture_files(artifact: &[u8]) -> Result<Files, Refusal> {
    bundle::read(artifact, TINCTURE_BOUNDS)
}
