// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Cards: the one place that asks a person to decide what only they may.
//!
//! A card is a row, raised in its asker's own transaction. Everyone who
//! shows cards reads the same row, everyone settles it with
//! `system.settle`, and which surface may give which verdict is decided
//! here.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::marker::PhantomData;
use std::sync::Arc;

use arca::{AthanorGrant, Lane, ReserveState, Store, Tx, WallTime, WriteTx};
use icu_normalizer::ComposingNormalizerBorrowed;
use icu_properties::CodePointMapData;
use icu_properties::props::GeneralCategory;
use prima::chat::Credential;
use prima::confirm::{Detail, Preview, Unconfirmable};
use prima::dest::{Destination, Method, Scheme};
use prima::digest::Digest;
use prima::flow::Widening;
use prima::identity::grammar::Home;
use prima::json::{self, Members, Value};
use prima::placement::Placement;
use prima::teller::{Binding, Envelope, SessionOwner};
use prima::words::{self, is_unseen, shortened};
use prima::{
    Actor, AthanorId, CardId, Class, EntryId, EntryRef, Generation, HomeId, OpDecl, OpName,
    Operation, PersonId, Reason, Refusal, ShareId, Stage, StandingId,
};
use serde::{Deserialize, Serialize};

use crate::custody::Reader;
use crate::deck::{self, CardSettled, Settlement};
use crate::gate::Admission;
use crate::live::Live;
use crate::ops::system::Verdict;
use crate::ops::{SystemSettle, SystemSettleAnswer};
use crate::people::{Signed, signed_by};
use crate::rows::{CardKind, DisclosureRow, Grantee, Kept};
use crate::tables::{Rows, RowsMut};
use crate::vault::VaultEntry;
use crate::writes::Writes;
use crate::{Admitted, Core};

const UNSIGNED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("signature_missing"),
    "This has to be confirmed, and it wasn't.",
);
/// Nobody is asked about a write that they cannot read. Whoever asks is told so as a
/// card is to be raised, and asks again with what it would leave
/// (`LineKind::Storage`). A write that is allowed already is made ready for no card.
pub const WRITE_NOT_SHOWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("write_not_shown"),
    "What would be written isn't shown on the card.",
);
const NO_SESSION: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("confirmation_needs_session"),
    "Sign in to this CYFR to confirm this.",
);

/// What a guarded call is about to do: one for each kind of line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LineKind {
    /// A request that carries no credential, to `host` by any of what the
    /// manifest names. The one that is asked about is of these.
    Http {
        host: String,
        schemes: Vec<Scheme>,
        methods: Vec<Method>,
    },
    /// A request a credential is attached to, for the manifest's `need`.
    Credential {
        need: String,
        /// Everywhere the manifest may send it, which is what a standing
        /// answer is for.
        destination: Destination,
        /// Where in a request the manifest has it go. A credential that is
        /// bound to go anywhere else in one does not fit.
        placement: Placement,
        /// Where this request goes, which the credential has to cover.
        to: To,
    },
    /// A file or a folder of the athanor's storage, and what is done to it.
    /// A folder's path ends in `/`.
    Storage {
        path: String,
        action: StorageAction,
        /// The path of the manifest's that covers it, which is what a
        /// standing answer is for.
        declared: String,
        /// What a write would leave there, for its person to read. No card of one
        /// is raised without it (`WRITE_NOT_SHOWN`). It is no part of what is asked: the
        /// digest of the line is of the bytes themselves.
        writes: Option<Writes>,
    },
    /// A file or a folder of a person's that a turn is about to have
    /// somewhere else. Each of the two places is written by it.
    Move {
        path: String,
        to: String,
        /// The path that covers each, which is what a standing answer is for.
        declared: [String; 2],
    },
    /// A field of the credential of the manifest's `need`, shown to the
    /// code that asks: to this one attempt of its run.
    Secret {
        need: String,
        field: String,
        /// The addresses its person had the code send to, which a standing
        /// answer is for too. None where its manifest leaves them none.
        addresses: Vec<String>,
        to: Reader,
    },
    /// What a reagent asks leave for itself: an action its manifest
    /// declares, in the reagent's own line, with exactly what it would do.
    /// An outsider wrote the last two.
    Ask {
        action: String,
        summary: String,
        payload: String,
    },
    /// A tool of an outside server's.
    Tool { server: String, tool: String },
    /// What a turn is about to have one of the home's own operations do, one
    /// whose catalog file has its person asked.
    Operation {
        operation: OpName,
        /// What it is done to, in one spelling, which is what a standing
        /// answer is for.
        on: String,
        /// What its person reads in the place of that, where it names something
        /// by an id: what it is called now, which no answer is for.
        called: Option<String>,
        /// The entry that is, or that it has run. Once that is removed no
        /// standing answer of it stands (`Cards::forgets`).
        entry: Option<EntryRef>,
        registry: Option<Registry>,
        /// Whether it would have that send where it does not now: no standing
        /// answer is for that.
        elsewhere: bool,
    },
    /// What a run or a turn is about to say where others read, which drew
    /// on what some of them could not have read.
    Aloud { widening: Widening },
}

/// A registry something is asked of or given to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Registry {
    /// In one spelling.
    pub address: String,
    /// What its person keeps for it, which goes with every request. One with
    /// none is asked as anybody would ask it.
    pub credential: Option<EntryId>,
}

/// What is done to a path of storage.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StorageAction {
    Read,
    /// Replacing a file, or adding to one.
    Write,
    List,
    Delete,
}

/// Where one request goes, over its destination's scheme and port.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct To {
    pub method: Method,
    /// Lowercase, without a trailing dot.
    pub host: String,
    /// Without its query.
    pub path: String,
}

/// A piece of code that asks, or what is known as one: a person's Aqua.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Code {
    /// Of its manifest: this very version.
    pub manifest: Digest,
    /// The tool it is a version of. What its person always allows is allowed to
    /// that, and holds for every version of it (`rows::Grantee`). None for a version that nobody
    /// chose yet: it goes by no such answer, and leaves none.
    pub tool: Option<Digest>,
    /// Whether it was made in its person's athanor, where their Aqua makes
    /// versions of it too.
    pub is_own: bool,
}

impl Code {
    /// What has no versions, and is known by `one` name for all.
    pub const fn whole(one: Digest) -> Self {
        Self {
            manifest: one,
            tool: Some(one),
            is_own: false,
        }
    }
}

/// One version of an entry as it is stored. What its person always allows a tool
/// is kept for as long as one of its versions is chosen, and no longer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ToolVersion {
    pub manifest: Digest,
    /// The tool it is a version of, chosen or not.
    pub tool: Digest,
    pub is_chosen: bool,
    pub is_own: bool,
}

impl ToolVersion {
    /// It, as whoever is asked for leave by it knows it.
    pub fn code(&self) -> Code {
        Code {
            manifest: self.manifest,
            tool: self.is_chosen.then_some(self.tool),
            is_own: self.is_own,
        }
    }
}

/// One of those that a call is asked through.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub code: Code,
    /// The entry at its version whose code it is, as its person reads it. None
    /// for their Aqua.
    pub entry: Option<EntryRef>,
}

/// Who asks: what a person, their Aqua or something that acts for them began, then
/// each that the one before it started, and at the end the one that makes the call.
/// What is always allowed is allowed to all of them together (`rows::Grantee`), and a
/// card names each.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chain(Vec<Link>);

impl Chain {
    /// `asks`, started by the last of `above`, each of which the one before it started.
    pub fn of(mut above: Vec<Link>, asks: Link) -> Self {
        above.push(asks);
        Self(above)
    }

    /// What is no entry, and has no versions (`Code::whole`).
    pub fn whole(one: Digest) -> Self {
        let code = Code::whole(one);
        Self::of(Vec::new(), Link { code, entry: None })
    }

    /// By whose answers for good it goes.
    pub(crate) fn grantee(&self) -> Option<Grantee> {
        Grantee::of(self.0.iter().map(|it| it.code.tool))
    }

    /// From what began to what makes the call.
    pub fn links(&self) -> &[Link] {
        &self.0
    }
}

/// One guarded call, asked about once: the same number with the same digest
/// is the same question, and with another it is refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Line {
    /// The run or the turn that asks.
    pub by: Actor,
    /// The fence of the attempt or the step that asks. A line is decided
    /// for one its owner holds open at this fence, and for no other.
    pub fence: Generation,
    /// Its own number for the call, from 1.
    pub number: u64,
    /// Who asks, with all that it was started by.
    pub chain: Chain,
    /// Of exactly what is about to be done.
    pub digest: Digest,
    pub kind: LineKind,
    /// What is shown of it.
    pub facts: Vec<Fact>,
    /// When whoever asks is over at the latest, however long it waited: a
    /// run's attempt has such a time, and none is asked for it on a card that
    /// would be open past that. None for a turn.
    pub until: Option<u64>,
}

/// One labelled fact on a card. What an outsider wrote is `untrusted`, and
/// shown as text that may say anything.
#[derive(Clone, PartialEq, Eq)]
pub struct Fact {
    pub label: String,
    pub value: String,
    pub untrusted: bool,
    pub kind: FactKind,
}

/// What a fact of a card is beside what it says.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", rename_all = "snake_case")]
pub enum FactKind {
    #[default]
    Plain,
    /// It is kept for as long as its card waits, and goes from the card's row
    /// then: what it says is not to be written down for good.
    Passing,
    /// It says that something of what is asked is not shown. Its person allows
    /// that in CYFR alone, and in no chat.
    Hidden,
    /// It says how something is done and never what, so that nobody has to judge
    /// it: a card has it last, behind *Details*.
    Aside,
}

prima::name_only!(FactKind);

prima::lengths_only! {
    Fact { label, value }
}

/// The most bytes of the path of a file or a folder of a person's, with the slash
/// that a folder's ends in. A card shows any of them whole.
pub const MAX_PATH_BYTES: usize = 1_024;
/// The most facts a list of names is shown in, beside how many they are.
const NAME_PIECES: usize = 3;

impl Fact {
    /// Something this home itself says.
    pub fn said(label: &str, value: impl ToString) -> Self {
        Self {
            label: label.to_owned(),
            value: value.to_string(),
            untrusted: false,
            kind: FactKind::Plain,
        }
    }

    /// The same, kept for as long as its card waits.
    pub fn passing(self) -> Self {
        Self {
            kind: FactKind::Passing,
            ..self
        }
    }

    /// That what `label` is of is not shown, and why.
    pub fn hidden(label: &str, why: &str) -> Self {
        Self {
            kind: FactKind::Hidden,
            ..Self::said(label, why)
        }
    }

    /// Something this home itself says of how it is done, which nobody has to judge.
    pub fn aside(label: &str, value: impl ToString) -> Self {
        Self {
            kind: FactKind::Aside,
            ..Self::said(label, value)
        }
    }

    /// Something a model or an outsider wrote, whole. A card has no room for
    /// a longer one than it shows, and is not raised.
    pub fn written(label: &str, text: impl ToString) -> Self {
        Self {
            untrusted: true,
            ..Self::said(label, spelled(&text.to_string()))
        }
    }

    /// The same of a text that may be long, in as many pieces as it takes: for
    /// what its person answers for, which no card shows a part of. One that has
    /// no room for them all is not raised.
    pub fn whole(label: &str, text: &str) -> Vec<Self> {
        // It is spelled out already.
        let written = |(label, value): (String, String)| Self {
            untrusted: true,
            ..Self::said(&label, value)
        };
        pieces(label, &spelled(text)).map(written).collect()
    }
}

/// What stands behind the label of a fact that goes on from the one before it.
const GOES_ON: &str = ", continued";

/// `text` in as many facts as it takes, each with its label: `label` for the
/// first, and for every one that goes on from it a label that says so. So one
/// long text never reads as two.
pub(crate) fn pieces(label: &str, text: &str) -> impl Iterator<Item = (String, String)> {
    let mut left = text.chars();
    let pieces = std::iter::from_fn(move || {
        let piece: String = left.by_ref().take(MAX_VALUE_CHARS).collect();
        (!piece.is_empty()).then_some(piece)
    });
    pieces
        .enumerate()
        .map(move |(at, piece)| (labelled(label, at), piece))
}

/// `text` in as few pieces as a preview holds it in, where each is one fact. One
/// piece of nothing where there is none.
fn held(text: &str) -> Vec<String> {
    let mut held = vec![String::new()];
    let mut chars = 0;
    for c in text.chars() {
        let last = held.last_mut().filter(|last| {
            chars < MAX_VALUE_CHARS && last.len() + c.len_utf8() <= prima::confirm::MAX_TEXT_BYTES
        });
        match last {
            Some(last) => last.push(c),
            None => {
                held.push(c.to_string());
                chars = 0;
            }
        }
        chars += 1;
    }
    held
}

/// The label of the fact at `at` of those that `label` takes.
fn labelled(label: &str, at: usize) -> String {
    let goes_on = if at == 0 { "" } else { GOES_ON };
    format!("{label}{goes_on}")
}

/// `items` in as few pieces as hold them, each of them whole in one.
fn packed(items: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut pieces: Vec<String> = Vec::new();
    for item in items {
        match pieces.last_mut() {
            Some(piece) if piece.chars().count() + 2 + item.chars().count() <= MAX_VALUE_CHARS => {
                piece.push_str(", ");
                piece.push_str(&item);
            }
            _ => pieces.push(item),
        }
    }
    pieces
}

/// Whether a fact labelled `label` is of the text or the list whose first is
/// labelled `first`.
pub(crate) fn is_of(label: &str, first: &str) -> bool {
    label.strip_suffix(GOES_ON).unwrap_or(label) == first
}

impl Fact {
    /// The same of a list, every item of it whole, as many to a fact as it
    /// holds. A card has no room for more than it shows, and is not raised.
    pub fn listed<'t>(label: &str, items: impl IntoIterator<Item = &'t String>) -> Vec<Self> {
        let written = |value| Self {
            untrusted: true,
            ..Self::said(label, value)
        };
        let items = items.into_iter().map(|item| spelled(item));
        packed(items).into_iter().map(written).collect()
    }

    /// Everybody of `names`, whom this home calls so, in as many facts as that
    /// takes and none of them in two: a fact that goes on says so.
    pub(crate) fn everybody(label: &str, names: impl IntoIterator<Item = String>) -> Vec<Self> {
        let facts = packed(names).into_iter().enumerate();
        facts
            .map(|(at, value)| Self::said(&labelled(label, at), value))
            .collect()
    }

    /// Names that a model or an outsider wrote: how many there are, as many of
    /// them as there is room for, and how many are not shown. None of them is
    /// shown in part, but for one that is longer than a fact by itself.
    pub fn names(label: &str, names: &[String]) -> Vec<Self> {
        if names.is_empty() {
            return vec![Self::said(label, "None")];
        }
        let mut facts = vec![Self::said(label, names.len())];
        let mut pieces: Vec<String> = Vec::new();
        let mut shown = 0;
        for name in names {
            let name = shortened(&spelled(name), MAX_VALUE_CHARS);
            let joined = pieces.last().map(|piece| format!("{piece}, {name}"));
            let joined = joined.filter(|it| it.chars().count() <= MAX_VALUE_CHARS);
            if let Some(joined) = joined {
                pieces.pop();
                pieces.push(joined);
            } else if pieces.len() == NAME_PIECES {
                break;
            } else {
                pieces.push(name);
            }
            shown += 1;
        }
        facts.extend(pieces.into_iter().map(|piece| Self {
            untrusted: true,
            ..Self::said(label, piece)
        }));
        match names.len() - shown {
            0 => {}
            more => facts.push(Self::said("Not shown", format!("{more} more"))),
        }
        facts
    }
}

/// What is said behind a text that is spelled otherwise than it is shown.
const OTHERWISE: &str = " (spelled differently than shown, …";

/// `text` as a card shows it, whoever wrote it: in the usual spelling of its
/// letters (NFC), with what nobody would see in it spelled out, as `\u{a}` for
/// the end of a line, and so with a space at either end of it. Where it is itself
/// spelled otherwise, that is said behind it, with the last letters of its digest:
/// two texts that read alike and are not the same never stand on a card alike.
/// What is asked about, compared and kept is the text, and never this.
pub fn spelled(text: &str) -> String {
    spelled_but(text, &[])
}

/// The same of a text of several lines, which end where `kept` does.
pub(crate) fn spelled_but(text: &str, kept: &[char]) -> String {
    let usual = ComposingNormalizerBorrowed::new_nfc().normalize(text);
    let shown = spelled_out(&usual, kept);
    // One that somebody ends as this does has its own behind that.
    if usual == text && !shown.contains(OTHERWISE) {
        return shown;
    }
    let digest = Digest::of(text.as_bytes()).to_string();
    let (_, end) = digest.split_at(digest.len() - 12);
    format!("{shown}{OTHERWISE}{end})")
}

/// Whether somebody who reads `c` sees it. What Unicode gives no sign to is not
/// seen, nor what it has as a space of another kind.
pub(crate) fn has_a_sign(c: char) -> bool {
    use GeneralCategory::{Control, Format, LineSeparator, ParagraphSeparator};
    use GeneralCategory::{PrivateUse, SpaceSeparator, Surrogate, Unassigned};
    match CodePointMapData::<GeneralCategory>::new().get(c) {
        Control | Format | LineSeparator | ParagraphSeparator => false,
        PrivateUse | Surrogate | Unassigned => false,
        SpaceSeparator => c == ' ',
        _ => !is_unseen(c),
    }
}

/// `text` with what nobody would see in it spelled out, but for `kept`. Of two
/// texts that differ, no two are spelled alike: each `\` that stands right before
/// something that is spelled out, or that reads as if it were, is there twice.
pub(crate) fn spelled_out(text: &str, kept: &[char]) -> String {
    let mut out = String::with_capacity(text.len());
    let mut slashes = 0;
    for (at, c) in text.char_indices() {
        if c == '\\' {
            slashes += 1;
            out.push(c);
            continue;
        }
        let is_at_an_end = at == 0 || at + c.len_utf8() == text.len();
        let is_seen = kept.contains(&c) || has_a_sign(c) && !(c == ' ' && is_at_an_end);
        if !is_seen || text[at..].starts_with("u{") {
            out.extend(std::iter::repeat_n('\\', slashes));
        }
        slashes = 0;
        if is_seen {
            out.push(c);
        } else {
            out.extend(c.escape_unicode());
        }
    }
    out
}

/// What is decided of a line.
#[must_use]
pub enum Checked {
    /// Do it, once.
    Allowed(Allowed),
    /// A card waits for the person. Its settling is an outbox record.
    Asked(CardId),
    Refused(Refusal),
}

/// Permission for one call. It is not copied, and what uses it takes it:
///
/// ```compile_fail,E0382
/// fn twice(allowed: sanctum::cards::Allowed) {
///     drop(allowed);
///     drop(allowed);
/// }
/// ```
#[must_use]
pub struct Allowed {
    pub(crate) line: Digest,
    /// The credential to attach and the opening that asks, for a line that
    /// names one.
    pub(crate) credential: Option<Box<Attachable>>,
    /// What it is attached by, for a credential of somebody else's.
    pub(crate) lent: Option<Lent>,
    /// The field to disclose, for a secret's line. It is attached to
    /// nothing, and what is attached is disclosed to nobody.
    pub(crate) disclosure: Option<Box<Disclosure>>,
}

/// A share as it was when a call by it was allowed, and who uses it.
#[derive(Clone, Copy)]
pub(crate) struct Lent {
    pub(crate) share: ShareId,
    pub(crate) revision: u64,
    pub(crate) by: PersonId,
}

impl Allowed {
    /// The line it was given for: the digest of the one call it allows.
    pub fn line(&self) -> Digest {
        self.line
    }

    /// Which credential it attaches, if it does. Whoever goes on with what a
    /// leave began asks for another, and compares the two.
    pub fn attaches(&self) -> Option<Attaches> {
        let binding = &self.credential.as_ref()?.binding;
        Some(Attaches {
            entry: binding.entry,
            revision: binding.revision,
        })
    }

    /// How long what it goes with may take from `now` on, in milliseconds, where
    /// that may be `most`: no longer than its account's token lasts, if that could
    /// not be renewed.
    pub fn lasts(&self, most: u64, now: WallTime) -> Result<u64, Refusal> {
        let ends_by = self.credential.as_ref().and_then(|held| held.ends_by);
        let Some(ends_by) = ends_by else {
            return Ok(most);
        };
        let left = ends_by.saturating_sub(now.0);
        (left > 0).then_some(left.min(most)).ok_or(RAN_OUT)
    }
}

/// An account's token that could not be renewed ended before it was sent.
const RAN_OUT: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("account_ran_out"),
    "The account's sign-in expired before this was sent. Try again.",
);

/// A credential as it was last entered or narrowed: one that was since is
/// another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Attaches {
    entry: EntryId,
    revision: u64,
}

/// A credential as it is handed to the teller, which alone opens it.
pub(crate) struct Attachable {
    pub(crate) generation: Generation,
    /// How the credential stood as leave to use it was given (`deck::bound`):
    /// it is handed over as that and as no other.
    pub(crate) bound: Digest,
    pub(crate) binding: Binding,
    pub(crate) envelope: Envelope,
    /// When whatever it goes with has to be over: its account's token ends then,
    /// and was not renewed. None where nothing holds it to a time.
    pub(crate) ends_by: Option<u64>,
}

/// One field of a credential that one recipient may be shown. Whoever holds
/// it holds the proof that its row is written in the transaction that
/// allowed it: `recorded` alone makes one of a home's own.
pub(crate) struct Disclosure {
    held: Attachable,
    field: String,
    to: Reader,
}

/// The sessions of a program at one version, whichever opening of the home had
/// them and whichever start of their service. What each of those was shown is
/// written down under a name that begins with this one and a `:`. The length
/// of the server's name is said before it, so that no other name, whatever is
/// in it, begins so.
pub(crate) fn sessions_of(athanor: AthanorId, server: &str, epoch: u64) -> String {
    format!("session:{athanor}:{epoch}:{}:{server}", server.len())
}

/// Who a disclosure is to, as its row names them and as whoever masks what
/// they write finds it by.
pub(crate) fn recipient(to: &Reader) -> String {
    match to {
        Reader::Attempt { run, attempt } => format!("run:{run}:{}", attempt.get()),
        Reader::Session(owner) => {
            let version = sessions_of(owner.athanor, &owner.server, owner.epoch);
            format!("{version}:{}:{}", owner.generation, owner.boot)
        }
    }
}

impl Disclosure {
    /// Writes down that `to` is shown `field` of the credential `held`, and
    /// answers the leave to do it. One recipient shown the same twice has
    /// one row of it.
    pub(crate) fn recorded(
        rows: &RowsMut<'_, '_>,
        held: Attachable,
        field: String,
        to: Reader,
        at: u64,
    ) -> Kept<Self> {
        let row = DisclosureRow {
            athanor: held.binding.athanor,
            recipient: recipient(&to),
            entry: held.binding.entry,
            revision: held.binding.revision,
            field,
            at,
        };
        let written = rows.disclosures_to(&row.recipient)?;
        let same = |it: &DisclosureRow| {
            (it.entry, it.revision, &it.field) == (row.entry, row.revision, &row.field)
        };
        if !written.iter().any(same) {
            rows.add_disclosure(&row)?;
        }
        Ok(Self {
            held,
            field: row.field,
            to,
        })
    }

    /// The credential it is of.
    pub(crate) fn held(&self) -> &Attachable {
        &self.held
    }

    /// The same leave, of the same credential as it was renewed to `held`.
    /// That is written down beside what was, which its reader may have been
    /// shown before.
    pub(crate) fn renewed(self, rows: &RowsMut<'_, '_>, held: Attachable, at: u64) -> Kept<Self> {
        Self::recorded(rows, held, self.field, self.to, at)
    }

    /// One a test's Gate allows, whose home keeps no rows.
    #[cfg(feature = "testkit")]
    pub(crate) fn unrecorded(held: Attachable, field: String, to: Reader) -> Self {
        Self { held, field, to }
    }

    /// The home whose credential it is.
    pub(crate) fn home(&self) -> HomeId {
        self.held.binding.home
    }

    /// The credential and the field `to` was allowed. None for anyone else.
    pub(crate) fn take(self, to: &Reader) -> Option<(Attachable, String)> {
        (self.to == *to).then_some((self.held, self.field))
    }
}

/// A person signed for this change, and the signature is used up in the
/// transaction `'x`: what it lets be done is done there or not at all.
#[must_use]
pub struct Confirmed<'x> {
    pub(crate) person: PersonId,
    pub(crate) digest: Digest,
    /// The call it was signed for: its operation, and the digest of its
    /// arguments.
    pub(crate) call: (OpName, Digest),
    /// What its person was shown before they signed: what the change is of,
    /// and each detail under the name of the argument it is of.
    pub(crate) resource: Option<String>,
    pub(crate) details: BTreeMap<String, Detail>,
    /// How the thing it is for stood then (`deck::Stands`).
    pub(crate) stood: Option<Digest>,
    pub(crate) used_in: PhantomData<fn(&'x ()) -> &'x ()>,
}

/// Who signed, and the digest of what: never what it said.
impl fmt::Debug for Confirmed<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} by {}", self.digest, self.person)
    }
}

impl Confirmed<'_> {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// Of what they signed.
    pub fn digest(&self) -> Digest {
        self.digest
    }
}

/// A server of tools its person connected, as they signed for it: one a
/// credential of their vault is attached to every request of.
#[derive(Clone, PartialEq, Eq)]
pub struct ToolServer {
    /// What they call it. One of theirs is called so at a time.
    pub name: String,
    /// Of the whole definition they signed for. With another it is another
    /// server.
    pub definition: Digest,
    /// Where it is, as they were shown it.
    pub url: String,
    pub entry: EntryId,
    /// Where in a request the server reads it.
    pub placement: Placement,
}

/// A program its person added, as they signed for it.
#[derive(Clone, PartialEq, Eq)]
pub struct Program {
    /// What they call it.
    pub name: String,
    /// What its sessions name it by (`SessionOwner::server`), for as long as
    /// it is there.
    pub server: String,
    /// Of the whole definition they signed for. With another it is another
    /// program.
    pub definition: Digest,
    /// What of their vault its environment holds, in the order its sessions
    /// are given it.
    pub environment: Vec<EntryField>,
    /// What of their vault is attached to what it asks its providers. It is
    /// shown none of these.
    pub keys: Vec<ProgramKey>,
}

/// A credential that is attached to a program's requests to one provider.
#[derive(Clone, PartialEq, Eq)]
pub struct ProgramKey {
    /// What its card calls the provider.
    pub provider: &'static str,
    pub entry: EntryId,
    /// The provider's base address, as its person was shown it. It is attached
    /// to nothing that is not there or below it.
    pub url: String,
    /// Where in a request the provider reads it.
    pub placement: Placement,
    /// What the program asks there.
    pub asks: &'static [ProviderAsk],
}

/// One kind of request that a program makes of a provider: by this method, at this
/// path past the provider's base address.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProviderAsk {
    pub method: Method,
    pub path: &'static str,
    /// Whether it asks a model. Whatever else a program asks is beside that, and a key
    /// for nothing but it is of no use.
    pub is_of_model: bool,
}

impl ProviderAsk {
    /// Whether a request by `method` to `path`, past that address, is one of this
    /// kind. What is read is read by itself too, below its path. Read where it is
    /// posted to, a path may list what was asked with the same account before.
    pub fn is(&self, method: Method, path: &str) -> bool {
        let past = path
            .strip_prefix(self.path)
            .filter(|_| method == self.method);
        past.is_some_and(|past| past.is_empty() || method == Method::Get && past.starts_with('/'))
    }
}

/// Which one, and never where it goes.
impl fmt::Debug for ProgramKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a key of {}", self.entry)
    }
}

/// A variable of a program's environment that holds one field of one credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EntryField {
    /// What the variable is called.
    pub variable: String,
    pub entry: EntryId,
    /// The field as it was named. Of a credential that has one value it need
    /// not be.
    pub named: Option<String>,
}

impl EntryField {
    /// What whatever is no bundle is disclosed by.
    pub(crate) const UNNAMED: &str = "value";

    /// The field that is shown: where none was named, that one.
    pub fn field(&self) -> &str {
        self.named.as_deref().unwrap_or(Self::UNNAMED)
    }
}

/// Which one, and never where it is or what it holds.
impl fmt::Debug for ToolServer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a tool server of {}", self.definition)
    }
}

impl fmt::Debug for Program {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a program of {}", self.definition)
    }
}

/// What a person signs for that is given credentials of theirs
/// (`Cards::define`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Definition {
    ToolServer(ToolServer),
    Program(Program),
}

impl Definition {
    pub(crate) fn defined(&self) -> Defined<'_> {
        match self {
            Self::ToolServer(it) => Defined::ToolServer(&it.name),
            Self::Program(it) => Defined::Program(&it.server),
        }
    }

    /// Who asks by what was signed for with it.
    pub(crate) fn caller(&self) -> Grantee {
        let (Self::ToolServer(ToolServer { definition, .. })
        | Self::Program(Program { definition, .. })) = self;
        self.defined().caller(definition)
    }

    /// What kind of thing it is, as its person reads that, and what they call it.
    pub(crate) fn called(&self) -> (&'static str, &str) {
        match self {
            Self::ToolServer(it) => ("Tool server", &it.name),
            Self::Program(it) => ("Program", &it.name),
        }
    }
}

/// The same by what its owner keeps it by, whatever its definition is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Defined<'a> {
    /// `ToolServer::name`.
    ToolServer(&'a str),
    /// `Program::server`.
    Program(&'a str),
}

impl Defined<'_> {
    /// The operations that define such a thing.
    pub(crate) const fn family(self) -> &'static str {
        match self {
            Self::ToolServer(_) => "toolserver",
            Self::Program(_) => "program",
        }
    }

    /// What an answer that was signed for with it names it by.
    pub(crate) fn word(self) -> String {
        match self {
            Self::ToolServer(name) => format!("{}:{name}", self.family()),
            Self::Program(server) => format!("{}:{server}", self.family()),
        }
    }

    /// What an answer names by `word`, if that is one of these.
    pub(crate) fn of(word: &str) -> Option<Defined<'_>> {
        let (family, its) = word.split_once(':')?;
        let each = [Defined::ToolServer(its), Defined::Program(its)];
        each.into_iter().find(|it| it.family() == family)
    }

    /// Who asks by such an answer: this at the definition `digest`, and no
    /// other. No manifest's digest is one of these.
    pub(crate) fn caller(self, digest: &Digest) -> Grantee {
        Grantee::one(Digest::of(format!("{}\n{digest}", self.word()).as_bytes()))
    }
}

/// The arguments of a call that read, for as long as its card is made of
/// them. Whoever makes the card keeps what it shows. Nothing else of the Gate
/// does, and none of it is printed.
#[derive(Clone, Copy)]
pub(crate) struct Arguments<'a>(pub(crate) &'a Members);

impl<'a> Arguments<'a> {
    /// None when `args` is no object, which no operation's are.
    pub(crate) fn of(args: &'a Value) -> Option<Self> {
        args.as_object().map(Self)
    }

    pub(crate) fn get(self, name: &str) -> Option<&'a Value> {
        self.0.get(name)
    }
}

/// What the things a call names by their id are called to their person, by the
/// argument each is named in.
pub(crate) type Called = BTreeMap<&'static str, Says>;

/// How a card says what a call names by its id.
#[derive(Debug)]
pub(crate) enum Says {
    /// By its name alone, which nothing else has.
    Name(String),
    /// By its name, and its id after that.
    NameAndId(String),
    /// Each by itself.
    Each(Vec<String>),
}

/// One thing of several that a card says under one label: what it is called there,
/// and what it `says` of it.
pub fn one_of_several(called: &str, says: &str) -> String {
    format!("{called}: {says}")
}

/// What a card says of the credential that something is shown, which is `called`
/// so there: which field of it, where one is named. A signature gives a program
/// what its card said in these very words, and nothing else (`Cards::define`).
pub fn credential_shown(called: &str, field: Option<&str>) -> String {
    match field {
        None => format!("credential {called}"),
        Some(field) => {
            let field = words::in_words(&field.into());
            format!("field {field} of credential {called}")
        }
    }
}

/// The same of one that is attached to what goes to `url` and below it.
pub fn credential_sent(called: &str, url: &str) -> String {
    format!("credential {called}, sent to {url}")
}

/// Something a card shows of a change that no argument of the call spells:
/// what its owner makes of them.
#[derive(Clone)]
pub struct Also {
    pub name: &'static str,
    pub label: &'static str,
    pub value: Detail,
}

/// The most facts a card shows, and the most characters of one's value.
pub const MAX_FACTS: usize = deck::MAX_FACTS;
pub const MAX_VALUE_CHARS: usize = deck::MAX_VALUE_CHARS;
/// Why a line is refused that no card can show whole.
pub const LINE_NOT_SHOWN: Reason = deck::LINE_NOT_SHOWN;

impl Also {
    pub(crate) fn says(name: &'static str, label: &'static str, value: impl Into<String>) -> Self {
        let value = Detail::Text(value.into());
        Self { name, label, value }
    }

    /// How many facts of its card it takes, where each item of a list too long
    /// for one has one of its own.
    pub fn facts(&self) -> usize {
        match &self.value {
            Detail::Text(text) => held(text).len(),
            Detail::List(_) => deck::values(&self.value, false).len(),
        }
    }

    /// Its details as a preview holds them, each with its name and its label: a
    /// text too long for one goes on in as many as it takes, under labels that
    /// say so.
    fn details(self) -> Vec<(String, String, Detail)> {
        let Self { name, label, value } = self;
        let text = match value {
            Detail::Text(text) => text,
            list @ Detail::List(_) => return vec![(name.to_owned(), label.to_owned(), list)],
        };
        let one = |(at, text)| {
            let name = match at {
                0 => name.to_owned(),
                at => format!("{name}_{}", at + 1),
            };
            (name, labelled(label, at), Detail::Text(text))
        };
        held(&text).into_iter().enumerate().map(one).collect()
    }
}

/// What the owner of the thing a change defines says of that change.
#[derive(Default)]
pub struct Defining {
    /// What its card shows before the other arguments.
    pub first: Vec<Also>,
    /// The credentials the thing is given by it.
    pub given: Vec<EntryId>,
    /// What else of the thing its card holds for, and does not show.
    pub kept: Option<Digest>,
}

/// All that a card of a change is made of.
pub(crate) struct Content<'a> {
    pub(crate) args: Arguments<'a>,
    pub(crate) called: &'a Called,
    /// What stands before the arguments: what the change comes to, as the owner
    /// of the thing it defines says it. An argument that is said here is not
    /// said again.
    pub(crate) first: Vec<Also>,
    /// What stands after them.
    pub(crate) also: Vec<Also>,
}

/// What its person is shown of a call of `decl` before they sign for it: the
/// resource it is on, every argument the catalog gives a label, and what its
/// owner says of it, with nothing left out and nothing said of the others.
/// An argument that holds others is shown as each of them, and what is `called`
/// something by its name.
pub(crate) fn preview(
    home: Home,
    athanor: String,
    decl: &OpDecl,
    asked: Content<'_>,
) -> Result<Preview, Unconfirmable> {
    let Content {
        args,
        called,
        first,
        also,
    } = asked;
    let mut details = BTreeMap::new();
    let mut labels = Vec::new();
    let words = Words {
        labels: decl.labels,
        worded: decl.worded,
        as_written: decl.as_written,
        called,
        said: first.iter().map(|it| it.name).collect(),
    };
    let named = |arg: &str| words.says(arg, args.get(arg)?);
    let says = |said: Vec<Also>, details: &mut BTreeMap<_, _>, labels: &mut Vec<_>| {
        for (name, label, value) in said.into_iter().flat_map(Also::details) {
            details.insert(name.clone(), value);
            labels.push((name, label));
        }
    };
    says(first, &mut details, &mut labels);
    for (name, label) in decl.labels {
        if let Some(value) = args.get(name) {
            let at = At {
                path: (*name).to_owned(),
                label: (*label).to_owned(),
            };
            words.show(&at, value, &mut details, &mut labels);
        }
    }
    // Whether it came is all a card says of these, and it says so either way.
    for (name, of, label) in decl.whether {
        let came = args.get(of).is_some_and(|it| !matches!(it, Value::Null));
        let came = if came { "Yes" } else { "No" };
        details.insert((*name).to_owned(), Detail::Text(came.to_owned()));
        labels.push(((*name).to_owned(), (*label).to_owned()));
    }
    says(also, &mut details, &mut labels);
    let resource = decl.resource.as_ref();
    let preview = Preview {
        home,
        athanor,
        operation: decl.name.clone(),
        resource: resource
            .and_then(|of| named(of.arg))
            .as_ref()
            .and_then(said),
        details,
        labels,
        known: false,
    };
    // Held to what a record may show as whoever reads it holds it.
    Preview::read(&preview.to_json())
}

/// A value of one line, or none for a list, an object and `null`.
fn said(value: &Value) -> Option<String> {
    match value {
        // Nothing at all is not a line anyone would see.
        Value::Text(text) if text.is_empty() => Some("\"\"".to_owned()),
        Value::Text(text) => Some(text.clone()),
        Value::Bool(yes) => Some(if *yes { "Yes" } else { "No" }.to_owned()),
        Value::Integer(_) | Value::Float(_) => Some(json::write(value)),
        Value::Null | Value::List(_) | Value::Object(_) => None,
    }
}

/// `value`, which is one of a few or a list of some, in the `words` for each.
fn in_words(words: &[(&str, &str)], value: &Value) -> Value {
    if let Some(items) = value.as_list() {
        return Value::List(items.iter().map(|it| in_words(words, it)).collect());
    }
    let said = words.iter().find(|(of, _)| value.as_text() == Some(of));
    said.map_or_else(|| value.clone(), |(_, said)| (*said).into())
}

/// What a card says the arguments of its call in.
struct Words<'a> {
    /// The catalog's label of each argument, and of what one holds by its path:
    /// `destination.paths`.
    labels: &'a [(&'static str, &'static str)],
    /// The words for each value of what is one of a few, by its path.
    worded: &'a [(&'static str, &'static [(&'static str, &'static str)])],
    /// What is its caller's own and said whole, by its path.
    as_written: &'a [&'static str],
    called: &'a Called,
    /// What the owner of the thing says itself, by what its detail is named.
    said: BTreeSet<&'static str>,
}

/// Something a call says: its path from the argument that holds it, and what a
/// card calls it.
struct At {
    path: String,
    label: String,
}

impl Words<'_> {
    /// `value`, which stands at `path`, as its person calls it.
    fn says(&self, path: &str, value: &Value) -> Option<Value> {
        Some(match self.called.get(path) {
            Some(Says::Name(name)) => Value::Text(name.clone()),
            Some(Says::NameAndId(name)) => Value::Text(format!("{name} ({})", said(value)?)),
            Some(Says::Each(each)) => {
                Value::List(each.iter().map(|it| it.as_str().into()).collect())
            }
            None => match self.worded.iter().find(|(of, _)| *of == path) {
                Some((_, words)) => in_words(words, value),
                None => value.clone(),
            },
        })
    }

    /// The member of what is `at`. One that has no label of its own is called
    /// by its name, after what holds it.
    fn within(&self, at: &At, member: &str) -> At {
        let path = format!("{}.{member}", at.path);
        let mut labels = self.labels.iter();
        let own = labels.find(|(named, _)| *named == path);
        let label = own.map_or_else(
            || format!("{}: {member}", at.label),
            |(_, label)| (*label).to_owned(),
        );
        At { path, label }
    }

    fn show(
        &self,
        at: &At,
        value: &Value,
        details: &mut BTreeMap<String, Detail>,
        labels: &mut Vec<(String, String)>,
    ) {
        if self.said.contains(at.name().as_str()) {
            return;
        }
        if self.as_written.contains(&at.path.as_str()) {
            return written(at, value, details, labels);
        }
        let Some(value) = self.says(&at.path, value) else {
            return;
        };
        let detail = match &value {
            // Left out, as far as anyone can tell.
            Value::Null => return,
            Value::Object(members) => {
                for (member, value) in members.iter() {
                    let held = self.within(at, member);
                    let is_written = self.as_written.contains(&held.path.as_str());
                    match value {
                        // A case that holds nothing says all it has to by its
                        // name: `everyone`.
                        Value::Object(nothing)
                            if !is_written && nothing.iter().next().is_none() =>
                        {
                            details.insert(held.name(), Detail::Text(member.to_owned()));
                            labels.push((held.name(), at.label.clone()));
                        }
                        _ => self.show(&held, value, details, labels),
                    }
                }
                return;
            }
            // An item that is no line of its own is shown as it is written.
            Value::List(items) => {
                let line = |item: &Value| said(item).unwrap_or_else(|| words::in_words(item));
                Detail::List(items.iter().map(line).collect())
            }
            Value::Text(_) | Value::Bool(_) | Value::Integer(_) | Value::Float(_) => {
                Detail::Text(said(&value).unwrap_or_default())
            }
        };
        details.insert(at.name(), detail);
        labels.push((at.name(), at.label.clone()));
    }
}

/// Shows `value`, which stands `at`, as it is written: every member under its name
/// after what holds it, and whatever holds no other in words, so that
/// nothing at all, an empty one, a yes and the text of one each read as what
/// they are. Two that a card could not tell apart have one name in its preview,
/// which does not read.
fn written(
    at: &At,
    value: &Value,
    details: &mut BTreeMap<String, Detail>,
    labels: &mut Vec<(String, String)>,
) {
    let members = value.as_object().map(|members| members.iter());
    let mut members = members.into_iter().flatten().peekable();
    if members.peek().is_none() {
        details.insert(at.name(), Detail::Text(words::in_words(value)));
        labels.push((at.name(), at.label.clone()));
    }
    for (member, value) in members {
        let held = At {
            path: format!("{}.{member}", at.path),
            label: format!("{}: {}", at.label, words::named(member)),
        };
        written(&held, value, details, labels);
    }
}

impl At {
    /// What the detail of it is named in a preview.
    fn name(&self) -> String {
        self.path.replace(['.', '-'], "_")
    }
}

/// What a call is answered whose card could not show it: nobody is asked to
/// sign for what they cannot see.
pub(crate) fn unshowable(why: &Unconfirmable) -> Refusal {
    let message = match why {
        Unconfirmable::TooLong(_) => {
            "This is too long to show on a card, so it can't be confirmed."
        }
        Unconfirmable::NotShown(_) => "This contains characters that can't be shown.",
        Unconfirmable::Invalid(_)
        | Unconfirmable::InvalidRpId
        | Unconfirmable::PreviewMismatch
        | Unconfirmable::SecretInPreview => {
            "This can't be shown on a card, so it can't be confirmed."
        }
    };
    Refusal::new(
        Class::InvalidArgument,
        Reason::new("confirmation_not_shown"),
        message,
    )
    .at(Stage::Fresh)
}

/// Why a card nobody settled goes away.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Withdrawal {
    /// The run or turn that asked has ended.
    AskerEnded,
    /// The change it was for is no longer the one it showed.
    Superseded,
}

pub struct Cards {
    core: Arc<Core>,
}

impl Cards {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The same, for a transaction to take along.
    pub(crate) fn again(&self) -> Self {
        Self::new(self.core.clone())
    }

    pub(crate) fn store(&self) -> &Store {
        &self.core.store
    }

    /// Decides a guarded call: by a standing answer, by what was already
    /// answered to this very question, or by raising a card in `tx`.
    pub fn check(&self, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        self.core.judge.line(&self.core, tx, line, true)
    }

    /// The same for a run that nobody watches, which ends in `tx` where its
    /// person has to be asked. The card is left for them as it is raised, as
    /// `leave` does it. Where one of an earlier run of what began this one waits
    /// for them that says and covers the same, that is the card, and none is
    /// raised.
    pub fn check_unwatched(&self, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        self.core.judge.line(&self.core, tx, line, false)
    }

    /// Whether the card `by` asked on at `fence` under `number` is over, so that
    /// the same thing again is another question, for another number. A yes to
    /// one use was used, or its time is up. A yes for good is a standing
    /// answer, which `check` finds under any number for as long as it stands.
    /// And one that was withdrawn went with what it was about.
    ///
    /// `check` refuses that number from then on, as it does one that was
    /// refused, and this alone tells the two apart: what was refused stays so.
    pub fn is_used_up<'x>(
        &self,
        tx: &impl Tx<'x>,
        by: Actor,
        fence: Generation,
        number: u64,
    ) -> Result<bool, Refusal> {
        let rows = self.core.rows(tx);
        deck::is_used_up(&rows, by, fence, (number, tx.now().0))
    }

    /// Ends what its person allowed once on `card`, if that was not used: the
    /// call of a turn that it was for has been made again. What they said of it
    /// is for no later call, though that asks the same.
    pub fn made(&self, tx: &WriteTx<'_>, card: CardId) -> Result<(), Refusal> {
        deck::made(&self.core.rows_mut(tx), card)
    }

    /// What became of `card`, as whoever asked on it is told (`CARD_SETTLED`).
    /// None while it waits, or is still to be found over, and of one that is not
    /// there.
    pub fn settled<'x>(
        &self,
        tx: &impl Tx<'x>,
        card: CardId,
    ) -> Result<Option<CardSettled>, Refusal> {
        deck::settled(&self.core.rows(tx), card)
    }

    /// `allowed` as it is handed over now, or why what it attaches may be
    /// attached no more. The credential ended, or waits for its person: it is
    /// not found. Its person entered, authorized or narrowed it since, or its
    /// provider lets it do something else: that is another one, and this is
    /// stale. Or it is somebody else's, and the share it was allowed by ended,
    /// is with others by now, or lost either of its two seats: that is not found
    /// either, and no other share is taken for it. An account that another call
    /// renewed meanwhile, as the same, goes out with what it was renewed to.
    ///
    /// Whoever sends a request asks this in the transaction that writes down
    /// that it is sent: what was allowed may be over since, and from there on
    /// nobody takes it back. A use of a share was counted as it was allowed,
    /// and is not counted here.
    pub fn stands(&self, tx: &WriteTx<'_>, allowed: Allowed) -> Result<Allowed, Refusal> {
        let judge = &self.core.judge;
        judge.stands_still(&self.core, tx, allowed)
    }

    /// Settles a card as `system.settle` was called: with a verdict the
    /// caller's surface may give it, once. The first answer wins, and a
    /// later one is told what that was. A signature is verified here,
    /// against the record the card holds, before anything is written.
    pub async fn settle(
        &self,
        call: Admitted<SystemSettle>,
    ) -> Result<SystemSettleAnswer, Refusal> {
        let core = self.core.clone();
        let args = call.args();
        let mut settlement = Settlement::of(args);
        let found = call.found();
        if args.verdict == Verdict::Sign {
            let session = call.session().map(|session| session.id());
            let device = call.device().map(|device| device.home().clone());
            // Whether its surface may sign this card at all is asked before
            // anything of the card or of what was sent with the answer.
            let looked = self.core.store.read({
                let core = core.clone();
                move |tx| {
                    let rows = core.rows(tx);
                    let row = deck::waiting(&core, &rows, &found, &settlement, tx.now().0);
                    // It is signed where its caller reached the home: at a
                    // session's address, or the one a device connected to.
                    let home = match session {
                        Some(session) => {
                            let address = rows.session(session)?.map(|row| row.address);
                            address.as_deref().and_then(Home::parse)
                        }
                        None => device,
                    };
                    Ok::<_, Refusal>((row, home))
                }
            });
            let (row, home) = match looked.await? {
                (Ok(row), home) => (row, home),
                // Nothing is verified for a card that waits no more. One
                // whose time is up ends here, and the answer is refused.
                (Err(why), _) => {
                    // A card that ends takes nothing on.
                    let core = core.clone();
                    let swept = self.core.store.write(Lane::Control, move |tx| {
                        deck::sweep(&core, tx, found.athanor)
                    });
                    swept.await?;
                    return Err(why);
                }
            };
            let signed = args.signed.clone().ok_or(UNSIGNED)?;
            let home = home.ok_or(NO_SESSION)?;
            if row.kind != CardKind::Fresh {
                return Err(UNSIGNED);
            }
            // A passkey, or a device that is let in, signed the very record the card
            // holds, at the address the card was raised at.
            let (request, _) = deck::signing(&row)?;
            let signed = Signed::read(&signed)?;
            let signer = signed_by(&core, found.person, &home, &request, &signed).await?;
            settlement.signed_by = Some(signer);
        }
        let (card, verdict) = (settlement.card, settlement.verdict);
        // While the home's storage is depleted any answer is taken where what
        // takes authority away is, and only one that does is taken there
        // (`deck::settle`): any other is told what its surface may not.
        let lane = match self.core.store.reserve() {
            ReserveState::Ok => call.lane(),
            ReserveState::Depleted => Lane::Control,
        };
        let settled = self.core.store.write(lane, move |tx| {
            drop(call.enter(tx)?);
            let settled = deck::settle(&core, tx, call.admission(), &settlement)?;
            if let Err(why) = &settled {
                call.is_refused(why);
            }
            Ok::<_, Refusal>(settled)
        });
        Ok(SystemSettleAnswer::Settled {
            card,
            revision: settled.await??,
            verdict,
        })
    }

    /// Leaves a line or an ask that nobody watches for its person: it waits
    /// for them without an end, and whoever asked goes on without it. It
    /// joins the transaction that ends what asked, so that neither is so
    /// without the other, and the asker's ending leaves it be
    /// (`Withdrawal::AskerEnded`). A confirmation is not left.
    pub fn leave(&self, tx: &WriteTx<'_>, card: CardId) -> Result<(), Refusal> {
        self.core.judge.leave(&self.core, tx, card)
    }

    /// What a pull or a push of a release allows: one request to a registry
    /// with the credential its person keeps for it, if the right the call was
    /// admitted by still stands in `tx`. The call is their own, made by
    /// themselves in a session or by a device, or a turn's that they let do
    /// this with this very credential (`Cards::turn`). The credential is one
    /// of their own athanor, and is bound to go in `placement`, where a
    /// registry reads it. Whatever else acts for them is refused here: a
    /// chat, which answers cards and is handed no credential, and a run,
    /// which asks on a line of its own. Nothing else is taken for the call,
    /// so nobody who entered an athanor another way is allowed by this:
    ///
    /// ```compile_fail,E0308
    /// fn act(cards: &sanctum::cards::Cards, tx: &arca::ReadTx<'_>, grant: &arca::AthanorGrant<'_>) {
    ///     let entry = prima::EntryId::mint(1, [1; 10]);
    ///     let placement = prima::placement::Placement::declared("x-key: {}");
    ///     let _ = cards.registry(tx, grant, entry, &placement);
    /// }
    /// ```
    pub fn registry<'x, O: Operation>(
        &self,
        tx: &impl Tx<'x>,
        call: &Admitted<O>,
        entry: EntryId,
        placement: &Placement,
    ) -> Result<Allowed, Refusal> {
        let (athanor, leave) = registry_asker(tx, call, Some(entry))?;
        let (rows, judge) = (self.core.rows(tx), &self.core.judge);
        judge.registry(&self.core, &rows, athanor, (entry, leave), placement)
    }

    /// The same of one request that carries no credential, to a registry that
    /// gives what is asked of it to anybody. Whoever may ask one with a
    /// credential may ask it so: a turn, once its person let it do this with
    /// none.
    pub fn registry_bare<'x, O: Operation>(
        &self,
        tx: &impl Tx<'x>,
        call: &Admitted<O>,
    ) -> Result<(), Refusal> {
        registry_asker(tx, call, None).map(drop)
    }

    /// Fails unless `entry` is a credential `call`'s person keeps for the
    /// registry whose every request is below `api`: one of their own for
    /// registries, in use, that something may be pulled with there, and that
    /// goes in `placement`, where that registry reads it.
    pub fn is_for_registry<'x, O: Operation>(
        &self,
        tx: &impl Tx<'x>,
        call: &Admitted<O>,
        entry: EntryId,
        api: &str,
        placement: &Placement,
    ) -> Result<(), Refusal> {
        let athanor = call.enter(tx)?.athanor();
        let (rows, judge) = (self.core.rows(tx), &self.core.judge);
        judge.is_for_registry(&rows, athanor, entry, (api, placement))
    }

    /// Whether `entry`, which `call`'s person keeps for a registry, may be sent
    /// to read `url`: one bound to its entries alone goes nowhere else there.
    pub fn registry_reads<'x, O: Operation>(
        &self,
        tx: &impl Tx<'x>,
        call: &Admitted<O>,
        entry: EntryId,
        url: &str,
    ) -> Result<bool, Refusal> {
        let athanor = call.enter(tx)?.athanor();
        let (rows, judge) = (self.core.rows(tx), &self.core.judge);
        judge.registry_reads(&rows, athanor, entry, url)
    }

    /// Has what `call`'s person just signed for be given the credentials they
    /// were shown with it, in the commit that keeps it: a tool server the one
    /// that is attached to its requests, a program what its environment
    /// holds and what is attached to its requests to each provider. `signed` is that call's own signature, under the table's row
    /// `program_definition` and for a thing of the definition's kind: a
    /// server's defines no program. Nothing is given that it did not show
    /// as it showed it: the thing is the one its card is of, a server's
    /// credential is the one shown with its address as that is spelt, and
    /// each credential of a program goes with the field, or the provider's
    /// address, shown beside it. A credential that has one value needs no field
    /// named. Each credential
    /// is the person's own, and one that may be used so.
    ///
    /// It takes the place of whatever the same server or program was given
    /// before, also where nothing is given with it. Its person finds each
    /// among their standing answers, and takes it back there.
    pub fn define<'x, O: Operation>(
        &self,
        tx: &WriteTx<'x>,
        call: &Admitted<O>,
        signed: Confirmed<'x>,
        definition: &Definition,
    ) -> Result<(), Refusal> {
        let owner = call.enter(tx)?;
        let judge = &self.core.judge;
        judge.define(
            &self.core,
            tx,
            owner.athanor(),
            call.admission(),
            signed,
            definition,
        )
    }

    /// Leave for one request with `method` to the tool server `server` of
    /// `owner`'s, with the credential its person gave it attached: to the
    /// very address they signed for, and to no other. `line` is the digest of
    /// that request, and `Custody::send` takes the leave for no other.
    ///
    /// Everything it stands on is read in `tx`: the person is let in, the
    /// credential is in use and as it was when they signed, and they have
    /// not taken it back. Whatever is not so is one refusal, which is also
    /// that of a server that never was.
    pub fn tool_server<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
        server: &ToolServer,
        method: Method,
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        let (rows, athanor) = (self.core.rows(tx), owner.athanor());
        let judge = &self.core.judge;
        judge.tool_server(&self.core, &rows, athanor, server, method, line)
    }

    /// Takes back all that was allowed about `entry` of `owner`'s, which is
    /// removed in `tx`: every standing answer, and what was allowed once and
    /// is not done yet. What waits to be answered about it is withdrawn.
    /// Another entry may be made by that name, and is asked about as any,
    /// though it is the same to the byte. With `doing`, all of it that was
    /// allowed to that operation alone: the entry stays, and is to be asked
    /// about before that is done to it again.
    pub fn forgets<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        entry: &EntryRef,
        doing: Option<&OpName>,
    ) -> Result<(), Refusal> {
        deck::forgets(&self.core.rows_mut(tx), owner.athanor(), entry, doing)
    }

    /// Has what waits for an answer say of each of `versions`, all there are of an
    /// entry of `owner`'s of which one was chosen in `tx`, which tool it is from
    /// then on, or that it is none: what was asked before is always allowed, or
    /// is allowed once alone, as what is asked after. A tool that is left with no
    /// chosen version by that loses all it was always allowed.
    pub fn chosen<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        versions: &[ToolVersion],
    ) -> Result<(), Refusal> {
        deck::are_now(&self.core.rows_mut(tx), owner.athanor(), versions)
    }

    /// Takes back all that `owner` always allowed the entry of `versions`, all
    /// there are of it, which is removed or switched off in `tx`, whoever made
    /// each and whether or not it was chosen, and withdraws what any of them waits
    /// for: whichever is used by that name from then on asks for all of it again.
    pub fn ends<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        versions: &[ToolVersion],
    ) -> Result<(), Refusal> {
        deck::ends_tools(&self.core.rows_mut(tx), owner.athanor(), versions)
    }

    /// What the environment of `program` of `owner`'s holds of their vault, if
    /// it may be shown all of it now: a credential for each of
    /// `Program::environment`, in its order. It is read as `program_session`
    /// reads it, and is refused alike, and also where one of `Program::keys` may
    /// not be attached now. Nothing is written down, and this is leave to
    /// disclose nothing.
    pub fn program_may<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        let (rows, athanor) = (self.core.rows(tx), owner.athanor());
        let judge = &self.core.judge;
        judge.program_may(&self.core, &rows, athanor, program)
    }

    /// Leave to disclose what the environment of `program` of `owner`'s holds
    /// to its session `to` (`Custody::disclose`): a leave for each of
    /// `Program::environment`, in its order, or none at all. Each is written
    /// down as disclosed in `tx`, which reads what it stands on as
    /// `tool_server` does.
    pub fn program_session<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Vec<Allowed>, Refusal> {
        let judge = &self.core.judge;
        judge.program_session(&self.core, tx, owner.athanor(), program, to)
    }

    /// Leave for one request with `method` to `url` of `program` of `owner`'s,
    /// with its `key` attached, as `tool_server` gives it: `url` is the address
    /// the key's person signed for, or one below it.
    pub fn program_key<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
        (program, key): (&Program, &ProgramKey),
        (method, url): (Method, &str),
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        let (rows, athanor) = (self.core.rows(tx), owner.athanor());
        let judge = &self.core.judge;
        judge.program_key(
            &self.core,
            &rows,
            athanor,
            (program, key),
            (method, url),
            line,
        )
    }

    /// Takes back whatever a tool server or a program of `owner`'s was given,
    /// in the commit that leaves it without a credential.
    /// One that was given nothing stays so.
    pub fn undefine<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        defined: Defined<'_>,
    ) -> Result<(), Refusal> {
        let judge = &self.core.judge;
        judge.undefine(&self.core, tx, owner.athanor(), defined)
    }

    /// The same of one that is removed, which its person calls `name`. What
    /// waits to be signed for it is withdrawn, and what was signed and not
    /// used lets nothing on: neither was for whatever is called so later. Nor
    /// was what they allowed of a server's tools, or are asked about them.
    pub fn removed<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        defined: Defined<'_>,
        name: &str,
    ) -> Result<(), Refusal> {
        deck::undefines(&self.core, tx, owner.athanor(), defined, name)?;
        if let Defined::ToolServer(server) = defined {
            let rows = self.core.rows_mut(tx);
            deck::forgets_server(&rows, owner.athanor(), server)?;
        }
        self.undefine(tx, owner, defined)
    }

    /// Ends the cards `asker` raised that still wait: the open ones when the
    /// asker has ended, since a card that was left waits for its person, and
    /// those that were left too when what they showed is superseded.
    pub fn withdraw(&self, tx: &WriteTx<'_>, asker: Actor, why: Withdrawal) -> Result<(), Refusal> {
        deck::withdraw(&self.core, tx, asker, why)
    }

    /// Those of `cards` that wait for no answer any more.
    pub async fn over(&self, cards: Vec<CardId>) -> Result<Vec<CardId>, Refusal> {
        let core = self.core.clone();
        let over = self.core.store.read(move |tx| {
            let (rows, mut over) = (core.rows(tx), Vec::new());
            for card in cards {
                if !rows.card(card)?.as_ref().is_some_and(deck::waits) {
                    over.push(card);
                }
            }
            Ok(over)
        });
        over.await
    }

    /// What a chat's own pairing allows: one request to its platform with
    /// its bot's token.
    pub async fn channel(&self, channel: StandingId) -> Result<Allowed, Refusal> {
        self.carries(channel, Credential::Bot).await
    }

    /// The same with the token its platform is connected to with, where that
    /// is another than its bot's.
    pub async fn opener(&self, channel: StandingId) -> Result<Allowed, Refusal> {
        self.carries(channel, Credential::Opener).await
    }

    async fn carries(&self, channel: StandingId, with: Credential) -> Result<Allowed, Refusal> {
        let core = self.core.clone();
        let allowed = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            deck::channel(&core, &rows, (channel, with), tx.now().0)
        });
        allowed.await
    }
}

/// What is decided of cards: a guarded call, a card nobody watches, a
/// credential its person uses themselves or gives what they define, and a
/// signature that is used up.
pub(crate) trait Asking: Send + Sync {
    /// Uses up the signature `admission` was repeated with.
    fn confirmed<'x>(
        &self,
        core: &Core,
        tx: &WriteTx<'x>,
        admission: &Admission,
    ) -> Result<Confirmed<'x>, Refusal>;

    /// Decides a guarded call, of whoever waits for the answer or of a run that
    /// nobody watches (`Cards::check`, `Cards::check_unwatched`).
    fn line(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        line: Line,
        is_watched: bool,
    ) -> Result<Checked, Refusal>;

    /// What `allowed` attaches, if it may be attached still (`Cards::stands`).
    fn stands_still(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        allowed: Allowed,
    ) -> Result<Allowed, Refusal>;

    /// Leaves a card nobody watches for its person (`Cards::leave`).
    fn leave(&self, core: &Core, tx: &WriteTx<'_>, card: CardId) -> Result<(), Refusal>;

    /// What a person's own pull or push of a release allows, and a turn's with
    /// the revision of the entry it has leave to use (`Cards::registry`).
    fn registry(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: (EntryId, Option<u64>),
        placement: &Placement,
    ) -> Result<Allowed, Refusal>;

    /// Whether a person keeps a credential for a registry
    /// (`Cards::is_for_registry`).
    fn is_for_registry(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
        reads: (&str, &Placement),
    ) -> Result<(), Refusal>;

    /// Whether a registry's credential may read `url` (`Cards::registry_reads`).
    fn registry_reads(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
        url: &str,
    ) -> Result<bool, Refusal>;

    /// Gives what was signed for with `admission`'s call its credentials
    /// (`Cards::define`).
    fn define<'x>(
        &self,
        core: &Core,
        tx: &WriteTx<'x>,
        athanor: AthanorId,
        admission: &Admission,
        signed: Confirmed<'x>,
        definition: &Definition,
    ) -> Result<(), Refusal>;

    /// Fails unless a tool server or a program may be given every credential
    /// that it names (`Cards::define`). Answers what each of a program's keys is for
    /// that is not for all that it asks with it.
    fn fits(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        definition: &Definition,
    ) -> Result<Vec<String>, Refusal>;

    /// The credentials a tool server or a program was signed for with and is
    /// not given any more.
    fn lost(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        definition: &Definition,
    ) -> Result<Vec<EntryId>, Refusal>;

    /// Leave for one request to a tool server (`Cards::tool_server`).
    fn tool_server(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        server: &ToolServer,
        method: Method,
        line: Digest,
    ) -> Result<Allowed, Refusal>;

    /// What a program's environment holds, if it may be shown it
    /// (`Cards::program_may`).
    fn program_may(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        program: &Program,
    ) -> Result<Vec<VaultEntry>, Refusal>;

    /// Leave to disclose a program's environment to its session
    /// (`Cards::program_session`).
    fn program_session(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        athanor: AthanorId,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Vec<Allowed>, Refusal>;

    /// Leave for one request of a program's to a provider
    /// (`Cards::program_key`).
    fn program_key(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        of: (&Program, &ProgramKey),
        to: (Method, &str),
        line: Digest,
    ) -> Result<Allowed, Refusal>;

    /// Takes back what a tool server or a program was given
    /// (`Cards::undefine`).
    fn undefine(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        athanor: AthanorId,
        defined: Defined<'_>,
    ) -> Result<(), Refusal>;
}

/// The athanor of whoever `call` may ask a registry for, with `credential` or
/// with none, if the right it was admitted by still stands in `tx`, and the
/// revision of that credential a turn's person let it use.
fn registry_asker<'x, O: Operation>(
    tx: &impl Tx<'x>,
    call: &Admitted<O>,
    credential: Option<EntryId>,
) -> Result<(AthanorId, Option<u64>), Refusal> {
    const NOT_ITS_PERSON: Refusal = Refusal::new(
        Class::Forbidden,
        Reason::new("registry_not_its_person"),
        "Only the person it belongs to can do this.",
    );
    let owner = call.enter(tx)?;
    let leave = call.goes_with();
    let with = leave.map(|it| it.map(|(entry, _)| entry));
    let theirs = match call.actor() {
        Actor::Person(_) => call.execution().is_none(),
        Actor::Turn { .. } => with == Some(credential),
        Actor::Standing { .. } | Actor::Run { .. } | Actor::Home => false,
    };
    theirs
        .then_some((
            owner.athanor(),
            leave.flatten().map(|(_, revision)| revision),
        ))
        .ok_or(NOT_ITS_PERSON)
}

impl Asking for Live {
    fn confirmed<'x>(
        &self,
        core: &Core,
        tx: &WriteTx<'x>,
        admission: &Admission,
    ) -> Result<Confirmed<'x>, Refusal> {
        deck::confirmed(core, tx, admission)
    }

    fn line(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        line: Line,
        is_watched: bool,
    ) -> Result<Checked, Refusal> {
        deck::line(core, tx, line, is_watched)
    }

    fn stands_still(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        allowed: Allowed,
    ) -> Result<Allowed, Refusal> {
        deck::stands(core, tx, allowed)
    }

    fn leave(&self, core: &Core, tx: &WriteTx<'_>, card: CardId) -> Result<(), Refusal> {
        deck::leave(core, tx, card)
    }

    fn registry(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: (EntryId, Option<u64>),
        placement: &Placement,
    ) -> Result<Allowed, Refusal> {
        deck::registry(core, rows, athanor, entry, placement)
    }

    fn is_for_registry(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
        (api, placement): (&str, &Placement),
    ) -> Result<(), Refusal> {
        deck::is_for_registry(rows, athanor, entry, api, placement)
    }

    fn registry_reads(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
        url: &str,
    ) -> Result<bool, Refusal> {
        deck::registry_reads(rows, athanor, entry, url)
    }

    fn define<'x>(
        &self,
        core: &Core,
        tx: &WriteTx<'x>,
        athanor: AthanorId,
        admission: &Admission,
        signed: Confirmed<'x>,
        definition: &Definition,
    ) -> Result<(), Refusal> {
        deck::define(core, tx, athanor, admission, &signed, definition)
    }

    fn fits(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        definition: &Definition,
    ) -> Result<Vec<String>, Refusal> {
        let given = deck::given_to(rows, athanor, definition)?.into_iter();
        Ok(given.filter_map(deck::Given::in_part).collect())
    }

    fn lost(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        definition: &Definition,
    ) -> Result<Vec<EntryId>, Refusal> {
        deck::lost(core, rows, athanor, definition)
    }

    fn tool_server(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        server: &ToolServer,
        method: Method,
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        deck::tool_server(core, rows, athanor, server, method, line)
    }

    fn program_may(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        program: &Program,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        deck::program_may(core, rows, athanor, program)
    }

    fn program_session(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        athanor: AthanorId,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Vec<Allowed>, Refusal> {
        deck::program_session(core, tx, athanor, program, to)
    }

    fn program_key(
        &self,
        core: &Core,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        of: (&Program, &ProgramKey),
        to: (Method, &str),
        line: Digest,
    ) -> Result<Allowed, Refusal> {
        deck::program_key(core, rows, athanor, of, to, line)
    }

    fn undefine(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        athanor: AthanorId,
        defined: Defined<'_>,
    ) -> Result<(), Refusal> {
        Ok(core
            .rows_mut(tx)
            .drop_answers_of(athanor, &defined.word())?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What its person says yes to is told from everything it is not, a line that
    /// ends from the letters that spell one among it.
    #[test]
    fn no_two_texts_are_spelled_alike() {
        let texts = [
            "a\nb",
            r"a\u{a}b",
            r"a\\u{a}b",
            "a\\\nb",
            "a\\\\\nb",
            r"a\nb",
            r"a\\nb",
            r"a\b",
        ];
        let spelled = texts.map(spelled);
        assert_eq!(spelled[0], r"a\u{a}b");
        assert_eq!(spelled[1], r"a\\u{a}b");
        assert_eq!(spelled[5], texts[5], "what reads as itself stays");
        let each: std::collections::BTreeSet<_> = spelled.iter().collect();
        assert_eq!(each.len(), texts.len(), "{spelled:?}");
        // The pieces of a text are the whole of it, and spelled out once.
        let whole = Fact::whole("Said", "a\nb");
        assert_eq!(whole[0].value, spelled[0]);
    }

    /// A name stands as it is read. One that reads as another does, and is not
    /// the same, says so: nobody has to read codes for their own language.
    #[test]
    fn a_name_that_is_spelled_otherwise_than_it_reads_says_so() {
        for usual in [
            "한글.md",
            "ज\u{93c}\u{94d}यादा",
            "သင\u{1037}\u{103a}",
            "ที่เป็นศูนย์",
            "ẹ\u{308}",
            "data/a  b/ c.md",
        ] {
            assert_eq!(spelled(usual), usual);
        }
        let pairs = [
            (
                "한글.md",
                "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.md",
            ),
            ("café", "cafe\u{301}"),
            ("data/ộ", "data/ô\u{323}"),
            ("কো", "ক\u{9c7}\u{9be}"),
            ("क\u{93c}", "\u{958}"),
            ("K", "\u{212a}"),
        ];
        for (usual, other) in pairs {
            let (one, two) = (spelled(usual), spelled(other));
            assert_eq!(one, usual);
            let digest = Digest::of(other.as_bytes()).to_string();
            let end = &digest[digest.len() - 12..];
            assert_eq!(
                two,
                format!("{usual} (spelled differently than shown, …{end})")
            );
            // Whoever calls something as that reads is told from it.
            assert_ne!(spelled(&two), two);
        }
        assert_ne!(spelled("e\u{323}\u{302}"), spelled("e\u{302}\u{323}"));
        assert_eq!(spelled("plan.md "), "plan.md\\u{20}");
        assert_eq!(spelled(" plan\\ "), "\\u{20}plan\\\\\\u{20}");
        assert_eq!(spelled("❤\u{fe0f}"), "❤\\u{fe0f}");
        assert_eq!(spelled("a\u{2028}b"), "a\\u{2028}b");
    }

    #[test]
    fn what_nobody_would_see_is_spelled_out_and_all_of_it_is_accounted_for() {
        assert_eq!(
            spelled("src/été, ne pas \"lire\".rs"),
            "src/été, ne pas \"lire\".rs"
        );
        assert_eq!(spelled("你好，世界"), "你好，世界");
        assert_eq!(
            spelled("a\u{202e}b\u{200b}\n"),
            "a\\u{202e}b\\u{200b}\\u{a}"
        );
        let short = Fact::whole("Said", "ab");
        assert_eq!((short.len(), short[0].value.as_str()), (1, "ab"));
        let long = Fact::whole("Said", &"é".repeat(MAX_VALUE_CHARS * 20 + 3));
        assert_eq!(long.len(), 21);
        assert!(long.iter().all(|it| it.untrusted));
        assert_eq!(long[20].value, "ééé");
        assert!(Fact::whole("Said", "").is_empty());

        let of = |names: &[String]| -> Vec<_> {
            let facts = Fact::names("Hooks", names).into_iter();
            facts
                .map(|it| (it.label, it.value, it.untrusted))
                .collect::<Vec<_>>()
        };
        let label = || "Hooks".to_owned();
        assert_eq!(of(&[]), [(label(), "None".to_owned(), false)]);
        let hidden = of(&["a\u{202e}b".to_owned(), "c".to_owned()]);
        assert_eq!(hidden[0], (label(), "2".to_owned(), false));
        assert_eq!(hidden[1], (label(), "a\\u{202e}b, c".to_owned(), true));
        assert_eq!(hidden.len(), 2);
        // Every one is shown or counted.
        let many: Vec<_> = (0..1_000).map(|at| format!("hooks/{at:04}.sh")).collect();
        let many = of(&many);
        assert_eq!(many.len(), 1 + NAME_PIECES + 1);
        let pieces = &many[1..=NAME_PIECES];
        assert!(
            pieces
                .iter()
                .all(|it| it.1.chars().count() <= MAX_VALUE_CHARS)
        );
        let shown: usize = pieces.iter().map(|it| it.1.split(", ").count()).sum();
        let more = format!("{} more", 1_000 - shown);
        assert_eq!(many.last().unwrap(), &("Not shown".to_owned(), more, false));
        // One that no fact has room for is there all the same.
        let long = of(&["\u{202e}".repeat(200)]);
        assert_eq!(
            (long.len(), long[1].1.chars().count()),
            (2, MAX_VALUE_CHARS)
        );
    }
}
