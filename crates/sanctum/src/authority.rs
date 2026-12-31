// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may do what, as `contracts/authority.json` says it: the tables,
//! compiled in, and the rules that read them. Each rule is a function of
//! what it is told and of the tables, and reads no row.
//!
//! What a table does not list is refused. A rule here decides nothing a
//! table does not say, so a change of authority is a change of that file,
//! and of `SECURITY.md` before it.

use std::sync::OnceLock;

use prima::entry::EntryKind;
use prima::op::{CallerClass, Effect, Fresh, ScopeClass, TurnApproval};
use prima::{OpDecl, Plane, StreamDecl};
use serde::Deserialize;
use serde::de::IgnoredAny;

use crate::ops::system::Verdict;

/// The file, as the home was built with it.
pub const WRITTEN: &str = include_str!("../../../contracts/authority.json");

/// A kind of caller the Gate meets.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CallerKind {
    Anonymous,
    /// A person, by the session of their browser.
    Session,
    /// A person, by a device that signs for them.
    Device,
    /// A chat, by the bridge that carries it or by its token.
    Channel,
    Run,
    Turn,
}

impl CallerKind {
    pub const ALL: [Self; 6] = [
        Self::Anonymous,
        Self::Session,
        Self::Device,
        Self::Channel,
        Self::Run,
        Self::Turn,
    ];
}

/// What acts for a person who is not there.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StandingKind {
    Channel,
    Schedule,
    Webhook,
    Feed,
}

impl StandingKind {
    pub const ALL: [Self; 4] = [Self::Channel, Self::Schedule, Self::Webhook, Self::Feed];
}

/// From where a card is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Surface {
    /// Prism's kernel or the CYFR app, with the card's person there.
    Kernel,
    /// A chat.
    Channel,
}

impl Surface {
    pub const ALL: [Self; 2] = [Self::Kernel, Self::Channel];
}

/// A card, as it is answered: a line that discloses a secret is answered as
/// no other line is, and one that is asked about each time is never allowed
/// for good.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Card {
    Line,
    LineOnce,
    LineSecret,
    Ask,
    FreshConfirmation,
    RestoreChecklist,
}

impl Card {
    pub const ALL: [Self; 6] = [
        Self::Line,
        Self::LineOnce,
        Self::LineSecret,
        Self::Ask,
        Self::FreshConfirmation,
        Self::RestoreChecklist,
    ];
}

/// A kind of guarded call.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LineName {
    Aloud,
    Ask,
    Credential,
    Http,
    Operation,
    Secret,
    Storage,
    Tool,
}

impl LineName {
    pub const ALL: [Self; 8] = [
        Self::Aloud,
        Self::Ask,
        Self::Credential,
        Self::Http,
        Self::Operation,
        Self::Secret,
        Self::Storage,
        Self::Tool,
    ];
}

/// Whether an answer is taken while the home's storage is depleted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Depleted {
    Always,
    Never,
    /// Where the change the card is for only takes authority away.
    Reducing,
}

/// What else has to be so for an answer to be legal.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum When {
    /// Its person enabled it for this chat.
    ChannelAllowsOnce,
}

/// Something whose states the tables list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Machine {
    Standing,
    Share,
    Card,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct CallerRow {
    kind: CallerKind,
    plane: String,
    classes: Vec<String>,
    standing: Option<StandingKind>,
    surface: Option<Surface>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct CeilingRow {
    standing: StandingKind,
    operations: Vec<String>,
    streams: Vec<String>,
    effects: Vec<String>,
    home: bool,
}

/// What of a line is allowed once at a time and never for good.
#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum OnceOnly {
    /// What is done, by its word.
    These(Vec<String>),
    /// Each operation's own declaration says it, and these are so besides.
    Declared {
        #[serde(rename = "declared")]
        _by: Declared,
        entries: Vec<OfEntries>,
    },
}

/// An operation that is asked about each time where it is done to an entry of
/// this kind, or so.
#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum OfEntries {
    Kind(OfKind),
    Moved(OfMoved),
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct OfKind {
    operation: String,
    /// The kind's letter.
    kind: char,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct OfMoved {
    operation: String,
    /// It would have the entry send somewhere else than now.
    #[serde(rename = "elsewhere")]
    _elsewhere: Elsewhere,
}

/// What a row that says `elsewhere` says of it.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Elsewhere {
    Sends,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Declared {
    TurnApproval,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct LineRow {
    line: LineName,
    card: Card,
    once_only: OnceOnly,
    #[serde(rename = "standing_answer")]
    _standing_answer: IgnoredAny,
    any_caller: Option<String>,
}

/// One legal answer to a card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Settlement {
    pub card: Card,
    pub surface: Surface,
    pub verdict: Verdict,
    pub when: Option<When>,
    pub depleted: Depleted,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Machines {
    standing: StandingMachine,
    share: MachineRow,
    card: MachineRow,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct StandingMachine {
    states: Vec<String>,
    moves: Vec<Move>,
    suspended_by: Vec<Suspension>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Suspension {
    reason: String,
    reenable: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct MachineRow {
    states: Vec<String>,
    moves: Vec<Move>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Move {
    from: String,
    on: String,
    to: String,
}

/// What a guarded call would do.
#[derive(Debug, Clone, Copy, Default)]
pub struct Done<'a> {
    /// An act of storage by its word, and an operation by its name.
    pub what: &'a str,
    /// What that operation declares.
    pub approval: Option<TurnApproval>,
    /// The kind of the entry it is done to or with: where nobody says, it may
    /// be any.
    pub entry: Option<EntryKind>,
    /// Whether it would have that entry send where it does not now.
    pub elsewhere: bool,
}

/// The whole file.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tables {
    #[serde(rename = "$comment")]
    _comment: String,
    callers: Vec<CallerRow>,
    ceilings: Vec<CeilingRow>,
    lines: Vec<LineRow>,
    unchosen: Card,
    settlements: Vec<Settlement>,
    machines: Machines,
    // What these say of an operation, a scope or a card its declaration in
    // the catalog says too, and nothing is decided by them here:
    // `contracts-gen check` holds the catalog to them, and the kernel
    // follows the catalog.
    #[serde(rename = "scopes")]
    _scopes: IgnoredAny,
    #[serde(rename = "administered")]
    _administered: IgnoredAny,
    #[serde(rename = "refusals")]
    _refusals: IgnoredAny,
    #[serde(rename = "cards")]
    _cards: IgnoredAny,
    #[serde(rename = "surfaces")]
    _surfaces: IgnoredAny,
    #[serde(rename = "verdicts")]
    _verdicts: IgnoredAny,
    #[serde(rename = "fresh")]
    _fresh: IgnoredAny,
    #[serde(rename = "kernel_only")]
    _kernel_only: IgnoredAny,
}

/// The tables. They are read once, and a home that was built with a file
/// that does not read answers nothing: `contracts-gen check` and this
/// crate's tests hold the file to its shape before any home is built.
pub fn tables() -> &'static Tables {
    static TABLES: OnceLock<Tables> = OnceLock::new();
    TABLES.get_or_init(|| match serde_json::from_str(WRITTEN) {
        Ok(tables) => tables,
        Err(why) => panic!("contracts/authority.json does not read: {why}"),
    })
}

fn holds(names: &[String], name: &str) -> bool {
    names.iter().any(|held| held == name)
}

const fn class_word(class: CallerClass) -> &'static str {
    match class {
        CallerClass::Anonymous => "anonymous",
        CallerClass::Person => "person",
        CallerClass::Channel => "channel",
        CallerClass::Any => "any",
    }
}

const fn effect_word(effect: Effect) -> &'static str {
    match effect {
        Effect::Read => "read",
        Effect::Write => "write",
        Effect::Execute => "execute",
        Effect::Destructive => "destructive",
        Effect::External => "external",
    }
}

const fn plane_word(plane: Plane) -> &'static str {
    match plane {
        Plane::External => "external",
        Plane::Run => "run",
        Plane::Turn => "turn",
    }
}

/// What is so when a card is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Circumstances {
    /// Whether the chat that answers was enabled to allow once.
    pub channel_allows_once: bool,
    /// Whether whatever asked goes on no more, however it is answered.
    pub asker_is_over: bool,
    /// Whether the home's storage is depleted.
    pub depleted: bool,
    /// Whether the change the card is for only takes authority away.
    pub reduces_authority: bool,
}

impl Tables {
    fn caller(&self, kind: CallerKind) -> Option<&CallerRow> {
        self.callers.iter().find(|row| row.kind == kind)
    }

    fn ceiling(&self, standing: StandingKind) -> Option<&CeilingRow> {
        self.ceilings.iter().find(|row| row.standing == standing)
    }

    /// The plane a caller of `kind` calls from.
    pub fn plane(&self, kind: CallerKind) -> Option<Plane> {
        let word = &self.caller(kind)?.plane;
        let planes = [Plane::External, Plane::Run, Plane::Turn].into_iter();
        planes.into_iter().find(|plane| plane_word(*plane) == word)
    }

    /// Who: whether an operation or a stream of `class` admits a caller of
    /// `kind`.
    pub fn admits(&self, kind: CallerKind, class: CallerClass) -> bool {
        let classes = self.caller(kind).map(|row| &row.classes);
        classes.is_some_and(|classes| classes.iter().any(|held| held == class_word(class)))
    }

    /// The standing whose ceiling holds a caller of `kind`, where one does.
    pub fn standing(&self, kind: CallerKind) -> Option<StandingKind> {
        self.caller(kind)?.standing
    }

    /// Where a caller of `kind` answers a card from. None for one that
    /// answers none.
    pub fn surface(&self, kind: CallerKind) -> Option<Surface> {
        self.caller(kind)?.surface
    }

    /// May: whether a standing of `kind` may call the operation `decl`.
    pub fn may_call(&self, kind: StandingKind, decl: &OpDecl) -> bool {
        let Some(ceiling) = self.ceiling(kind) else {
            return false;
        };
        let word = effect_word(decl.effect);
        holds(&ceiling.operations, decl.name.as_str())
            && holds(&ceiling.effects, word)
            && (ceiling.home || decl.scope != ScopeClass::Home)
    }

    /// The same of a stream, which reads.
    pub fn may_read(&self, kind: StandingKind, decl: &StreamDecl) -> bool {
        let Some(ceiling) = self.ceiling(kind) else {
            return false;
        };
        let word = effect_word(Effect::Read);
        holds(&ceiling.streams, decl.name.as_str())
            && holds(&ceiling.effects, word)
            && (ceiling.home || decl.scope != ScopeClass::Home)
    }

    /// Whether a standing of `kind` reaches the home's own scope, where its
    /// person administers the home.
    pub fn reaches_home(&self, kind: StandingKind) -> bool {
        self.ceiling(kind).is_some_and(|ceiling| ceiling.home)
    }

    /// The card a guarded call of `line` is asked on, where this is done.
    pub fn card_of(&self, line: LineName, done: Done<'_>) -> Option<Card> {
        let Done {
            what,
            approval,
            entry,
            elsewhere,
        } = done;
        let mut rows = self.lines.iter();
        let row = rows.find(|row| row.line == line)?;
        let each_time = match &row.once_only {
            OnceOnly::These(these) => holds(these, what),
            // One that nobody declares is asked about as strictly as any.
            OnceOnly::Declared { entries, .. } => {
                let is_it = |it: &OfEntries| match it {
                    OfEntries::Kind(of) => {
                        of.operation == what && entry.is_none_or(|kind| kind.letter() == of.kind)
                    }
                    OfEntries::Moved(of) => of.operation == what && elsewhere,
                };
                approval != Some(TurnApproval::Scoped) || entries.iter().any(is_it)
            }
        };
        Some(if each_time { Card::LineOnce } else { row.card })
    }

    /// The card that whatever a version asks is asked on that nobody chose,
    /// whichever line it is.
    pub fn unchosen(&self) -> Card {
        self.unchosen
    }

    /// The row a standing answer to `line` that covers any caller is signed
    /// for under. None where no answer covers more than one.
    pub fn any_caller(&self, line: LineName) -> Option<Fresh> {
        let mut rows = self.lines.iter();
        let row = rows.find(|row| row.line == line)?;
        row.any_caller.as_deref().and_then(Fresh::of)
    }

    /// Whether `verdict` settles `card` from `surface`, as things are
    /// `now`. Anything the file does not list does not.
    pub fn settles(
        &self,
        card: Card,
        surface: Surface,
        verdict: Verdict,
        now: Circumstances,
    ) -> bool {
        let listed = self
            .settlements
            .iter()
            .find(|it| it.card == card && it.surface == surface && it.verdict == verdict);
        let Some(listed) = listed else {
            return false;
        };
        let met = match listed.when {
            None => true,
            Some(When::ChannelAllowsOnce) => now.channel_allows_once,
        };
        let room = !now.depleted
            || match listed.depleted {
                Depleted::Always => true,
                Depleted::Never => false,
                Depleted::Reducing => now.reduces_authority,
            };
        // What is allowed once is allowed to whoever asked.
        let heard = verdict != Verdict::AllowOnce || !now.asker_is_over;
        met && heard && room
    }

    /// Every verdict that settles `card` from `surface` now, in the order
    /// the file lists them.
    pub fn verdicts(&self, card: Card, surface: Surface, now: Circumstances) -> Vec<Verdict> {
        let listed = self.settlements.iter();
        let listed = listed.filter(|it| it.card == card && it.surface == surface);
        let legal = listed.filter(|it| self.settles(card, surface, it.verdict, now));
        legal.map(|it| it.verdict).collect()
    }

    fn machine(&self, of: Machine) -> (&[String], &[Move]) {
        let machines = &self.machines;
        match of {
            Machine::Standing => (&machines.standing.states, &machines.standing.moves),
            Machine::Share => (&machines.share.states, &machines.share.moves),
            Machine::Card => (&machines.card.states, &machines.card.moves),
        }
    }

    /// Every state of `of`.
    pub fn states(&self, of: Machine) -> &[String] {
        self.machine(of).0
    }

    /// Where `on` takes `of` from the state `from`, or none when nothing
    /// moves it so.
    pub fn moved(&self, of: Machine, from: &str, on: &str) -> Option<&str> {
        let mut moves = self.machine(of).1.iter();
        let found = moves.find(|it| it.from == from && it.on == on);
        found.map(|it| it.to.as_str())
    }

    /// Who gives back a standing suspended for `reason`: its person, the
    /// chat that sends its code, or its person under a row of the
    /// confirmation table.
    pub fn reenabled_by(&self, reason: &str) -> Option<&str> {
        let mut reasons = self.machines.standing.suspended_by.iter();
        let found = reasons.find(|it| it.reason == reason);
        found.map(|it| it.reenable.as_str())
    }
}
