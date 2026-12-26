// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may do what, as `contracts/authority.json` says it: the tables,
//! compiled in, and the rules that read them. Each rule is a function of
//! what it is told and of the tables, and reads no row.
//!
//! What a table does not list is refused. A rule here decides nothing a
//! table does not say, so a change of authority is a change of that file,
//! and of `SECURITY.md` before it.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use prima::op::{CallerClass, Effect, Fresh, ScopeClass};
use prima::{Class, OpDecl, Plane, StreamDecl};
use serde::Deserialize;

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
    Key,
    /// A paired chat.
    Channel,
    Run,
    Turn,
}

impl CallerKind {
    pub const ALL: [Self; 7] = [
        Self::Anonymous,
        Self::Session,
        Self::Device,
        Self::Key,
        Self::Channel,
        Self::Run,
        Self::Turn,
    ];
}

/// What acts for a person who is not there.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StandingKind {
    Key,
    Channel,
    Schedule,
    Webhook,
    Feed,
}

impl StandingKind {
    pub const ALL: [Self; 5] = [
        Self::Key,
        Self::Channel,
        Self::Schedule,
        Self::Webhook,
        Self::Feed,
    ];
}

/// From where a card is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Surface {
    /// Prism's kernel or the CYFR app, with the card's person there.
    Kernel,
    /// A paired chat.
    Channel,
    /// A key, as the `cyfr` command line calls with one.
    Key,
}

impl Surface {
    pub const ALL: [Self; 3] = [Self::Kernel, Self::Channel, Self::Key];
}

/// A card, as it is answered: a line that discloses a secret is answered as
/// no other line is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Card {
    Line,
    LineSecret,
    Ask,
    FrameRequest,
    FreshConfirmation,
    RestoreChecklist,
}

impl Card {
    pub const ALL: [Self; 6] = [
        Self::Line,
        Self::LineSecret,
        Self::Ask,
        Self::FrameRequest,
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
    Secret,
    Storage,
    Tool,
}

impl LineName {
    pub const ALL: [Self; 7] = [
        Self::Aloud,
        Self::Ask,
        Self::Credential,
        Self::Http,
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

/// What a call needs of its caller to reach its scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Needs {
    Seat,
    /// A seat, where the thread it names is a shared one.
    SeatWhereShared,
    Administrator,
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
struct ScopeRow {
    scope: String,
    #[serde(rename = "reaches")]
    _reaches: String,
    needs: Option<Needs>,
    without: Option<Class>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Whatever {
    Any,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum Names {
    /// Whatever the standing's effects allow.
    Any(Whatever),
    These(Vec<String>),
}

impl Names {
    fn hold(&self, name: &str) -> bool {
        match self {
            Self::Any(_) => true,
            Self::These(names) => names.iter().any(|held| held == name),
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct CeilingRow {
    standing: StandingKind,
    operations: Names,
    streams: Names,
    effects: Vec<String>,
    home: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct LineRow {
    line: LineName,
    card: Card,
    standing_answer: Vec<String>,
    any_caller: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct CardRow {
    card: Card,
    kind: crate::ops::system::CardKind,
    #[serde(rename = "raised_by")]
    _raised_by: Vec<String>,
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
struct FrameRequests {
    #[serde(rename = "needs")]
    _needs: Vec<String>,
    with_fresh: Card,
    without_fresh: Card,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct FreshRow {
    row: String,
    #[serde(rename = "guards")]
    _guards: String,
    operations: Vec<SignedRow>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct SignedRow {
    name: String,
    kernel_only: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct KernelOnly {
    operations: Vec<String>,
    streams: Vec<String>,
    admitting: Admitting,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Admitting {
    families: Vec<String>,
    verbs: Vec<String>,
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

/// The whole file.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tables {
    #[serde(rename = "$comment")]
    _comment: String,
    callers: Vec<CallerRow>,
    scopes: Vec<ScopeRow>,
    administered: Vec<String>,
    ceilings: Vec<CeilingRow>,
    refusals: BTreeMap<String, Class>,
    lines: Vec<LineRow>,
    cards: Vec<CardRow>,
    surfaces: Vec<Surface>,
    verdicts: Vec<Verdict>,
    settlements: Vec<Settlement>,
    frame_requests: FrameRequests,
    fresh: Vec<FreshRow>,
    kernel_only: KernelOnly,
    machines: Machines,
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

const fn class_word(class: CallerClass) -> &'static str {
    match class {
        CallerClass::Anonymous => "anonymous",
        CallerClass::Person => "person",
        CallerClass::Key => "key",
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

const fn scope_word(scope: ScopeClass) -> &'static str {
    match scope {
        ScopeClass::Athanor => "athanor",
        ScopeClass::Shared => "shared",
        ScopeClass::Thread => "thread",
        ScopeClass::Home => "home",
        ScopeClass::None => "none",
    }
}

const fn plane_word(plane: Plane) -> &'static str {
    match plane {
        Plane::External => "external",
        Plane::Run => "run",
        Plane::Turn => "turn",
    }
}

/// Every effect an operation declares.
pub const EFFECTS: [Effect; 5] = [
    Effect::Read,
    Effect::Write,
    Effect::Execute,
    Effect::Destructive,
    Effect::External,
];

/// What is so when a card is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Circumstances {
    /// Whether the chat that answers was enabled to allow once.
    pub channel_allows_once: bool,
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

    /// Where: what a call of `scope` needs of its caller.
    pub fn needs(&self, scope: ScopeClass) -> Option<Needs> {
        let mut rows = self.scopes.iter();
        let row = rows.find(|row| row.scope == scope_word(scope))?;
        row.needs
    }

    /// The class a call of `scope` is refused with for want of what it
    /// needs.
    pub fn unplaced(&self, scope: ScopeClass) -> Option<Class> {
        let mut rows = self.scopes.iter();
        let row = rows.find(|row| row.scope == scope_word(scope))?;
        row.without
    }

    /// Whether the operation or the stream of this name is the home's own
    /// to administer: its family is listed, or it is by its own name. Each
    /// of them is of the home's scope.
    pub fn administers(&self, name: &str) -> bool {
        let family = name.split_once('.').map_or(name, |(family, _)| family);
        let listed = |held: &String| held == family || held == name;
        self.administered.iter().any(listed)
    }

    /// May: whether a standing of `kind` that holds `effects` may call the
    /// operation `decl`. A key holds the effects it was made with, and any
    /// other standing those of its ceiling.
    pub fn may_call(&self, kind: StandingKind, effects: &[Effect], decl: &OpDecl) -> bool {
        let Some(ceiling) = self.ceiling(kind) else {
            return false;
        };
        let word = effect_word(decl.effect);
        ceiling.operations.hold(decl.name.as_str())
            && ceiling.effects.iter().any(|held| held == word)
            && effects.contains(&decl.effect)
            && (ceiling.home || decl.scope != ScopeClass::Home)
    }

    /// The same of a stream, which reads.
    pub fn may_read(&self, kind: StandingKind, effects: &[Effect], decl: &StreamDecl) -> bool {
        let Some(ceiling) = self.ceiling(kind) else {
            return false;
        };
        let word = effect_word(Effect::Read);
        ceiling.streams.hold(decl.name.as_str())
            && ceiling.effects.iter().any(|held| held == word)
            && effects.contains(&Effect::Read)
            && (ceiling.home || decl.scope != ScopeClass::Home)
    }

    /// The most effects a standing of `kind` may hold.
    pub fn effects(&self, kind: StandingKind) -> Vec<Effect> {
        let held = self.ceiling(kind).map(|row| &row.effects);
        let holds = |effect: &Effect| {
            held.is_some_and(|held| held.iter().any(|word| word == effect_word(*effect)))
        };
        EFFECTS.into_iter().filter(holds).collect()
    }

    /// The class a call is refused with at `step`.
    pub fn refusal(&self, step: &str) -> Option<Class> {
        self.refusals.get(step).copied()
    }

    /// The card a guarded call of `line` is asked on.
    pub fn card_of(&self, line: LineName) -> Option<Card> {
        let mut rows = self.lines.iter();
        rows.find(|row| row.line == line).map(|row| row.card)
    }

    /// What a standing answer to `line` names.
    pub fn standing_answer(&self, line: LineName) -> &[String] {
        let mut rows = self.lines.iter();
        let row = rows.find(|row| row.line == line);
        row.map_or(&[], |row| row.standing_answer.as_slice())
    }

    /// The row a standing answer to `line` that covers any caller is signed
    /// for under. None where no answer covers more than one.
    pub fn any_caller(&self, line: LineName) -> Option<Fresh> {
        let mut rows = self.lines.iter();
        let row = rows.find(|row| row.line == line)?;
        row.any_caller.as_deref().and_then(Fresh::of)
    }

    /// What `system.cards` calls `card`.
    pub fn shown_as(&self, card: Card) -> Option<crate::ops::system::CardKind> {
        let mut rows = self.cards.iter();
        rows.find(|row| row.card == card).map(|row| row.kind)
    }

    /// Every legal answer, as the file lists them.
    pub fn settlements(&self) -> &[Settlement] {
        &self.settlements
    }

    /// Every surface and every verdict the file knows.
    pub fn surfaces(&self) -> &[Surface] {
        &self.surfaces
    }

    pub fn all_verdicts(&self) -> &[Verdict] {
        &self.verdicts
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
        met && room
    }

    /// Every verdict that settles `card` from `surface` now, in the order
    /// the file lists them.
    pub fn verdicts(&self, card: Card, surface: Surface, now: Circumstances) -> Vec<Verdict> {
        let listed = self.settlements.iter();
        let listed = listed.filter(|it| it.card == card && it.surface == surface);
        let legal = listed.filter(|it| self.settles(card, surface, it.verdict, now));
        legal.map(|it| it.verdict).collect()
    }

    /// The card a frame's request is asked on: one that is signed for is
    /// asked on a confirmation, and never on both.
    pub fn frame_request(&self, signed_for: bool) -> Card {
        if signed_for {
            self.frame_requests.with_fresh
        } else {
            self.frame_requests.without_fresh
        }
    }

    /// The row the operation of this name is signed for under, and whether
    /// the kernel alone sends it.
    pub fn signed_under(&self, name: &str) -> Option<(Fresh, bool)> {
        self.fresh.iter().find_map(|row| {
            let mut signed = row.operations.iter();
            let signed = signed.find(|signed| signed.name == name)?;
            Some((Fresh::of(&row.row)?, signed.kernel_only))
        })
    }

    /// Every operation that is signed for, by its name.
    pub fn signed(&self) -> impl Iterator<Item = (&str, Fresh, bool)> {
        self.fresh.iter().flat_map(|row| {
            let of = Fresh::of(&row.row);
            let signed = row.operations.iter();
            signed.filter_map(move |it| Some((it.name.as_str(), of?, it.kernel_only)))
        })
    }

    /// Whether the kernel alone sends the operation of this name.
    pub fn is_kernels(&self, name: &str) -> bool {
        let (family, action) = name.split_once('.').unwrap_or((name, ""));
        let verb = action.split('_').next().unwrap_or_default();
        let held = |names: &[String], name: &str| names.iter().any(|held| held == name);
        let admitting = &self.kernel_only.admitting;
        held(&self.kernel_only.operations, name)
            || self.signed_under(name).is_some_and(|(_, kernels)| kernels)
            || held(&admitting.families, family) && held(&admitting.verbs, verb)
    }

    /// Whether the kernel alone reads the stream of this name.
    pub fn reads_alone(&self, name: &str) -> bool {
        self.kernel_only.streams.iter().any(|held| held == name)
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
