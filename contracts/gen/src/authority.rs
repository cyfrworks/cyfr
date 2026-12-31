// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/authority.json`, once it is known to say what one may: who
//! may call, what each standing does at most, how each card is answered
//! and what is signed for.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::Value;

use crate::model::{Operation, halves};

/// The whole file. What a table does not list is refused.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Authority {
    #[serde(rename = "$comment")]
    pub comment: String,
    pub callers: Vec<Caller>,
    pub scopes: Vec<Scope>,
    /// The families, and the single operations by their whole names, that are
    /// the home's own to administer.
    pub administered: Vec<String>,
    pub ceilings: Vec<Ceiling>,
    /// The class a call is refused with, by the step that refuses it.
    pub refusals: BTreeMap<String, String>,
    pub lines: Vec<Line>,
    /// The card that whatever a version asks is asked on that nobody chose.
    pub unchosen: String,
    pub cards: Vec<Card>,
    pub surfaces: Vec<String>,
    pub verdicts: Vec<String>,
    pub settlements: Vec<Settlement>,
    pub fresh: Vec<Row>,
    pub kernel_only: KernelOnly,
    pub machines: Machines,
}

/// A kind of caller the Gate meets.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Caller {
    pub kind: String,
    pub plane: String,
    /// The caller classes of the catalog that admit it.
    pub classes: Vec<String>,
    /// The standing whose ceiling holds it.
    pub standing: Option<String>,
    /// Where it answers a card from.
    pub surface: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Scope {
    pub scope: String,
    pub reaches: String,
    pub needs: Option<String>,
    /// The class of the refusal without what it needs.
    pub without: Option<String>,
}

/// The most a kind of standing does, whatever its person may.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Ceiling {
    pub standing: String,
    pub operations: Vec<String>,
    pub streams: Vec<String>,
    pub effects: Vec<String>,
    pub home: bool,
}

/// What of a line is allowed once at a time and never for good.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(untagged)]
pub enum OnceOnly {
    /// What is done, by its word.
    These(Vec<String>),
    /// Each operation says it of itself, and these are so besides.
    Declared {
        #[serde(rename = "declared")]
        by: Declared,
        entries: Vec<OfEntries>,
    },
}

/// An operation that is asked about each time where it is done to an entry of
/// this kind, or would have the entry send somewhere else than now.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(untagged)]
pub enum OfEntries {
    Kind(OfKind),
    Moved(OfMoved),
}

impl OfEntries {
    pub fn operation(&self) -> &str {
        match self {
            Self::Kind(of) => &of.operation,
            Self::Moved(of) => &of.operation,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OfKind {
    pub operation: String,
    /// The kind's letter.
    pub kind: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OfMoved {
    pub operation: String,
    pub elsewhere: Elsewhere,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Elsewhere {
    Sends,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Declared {
    TurnApproval,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Line {
    pub line: String,
    pub card: String,
    pub once_only: OnceOnly,
    pub standing_answer: Vec<String>,
    /// The row a standing answer for any caller is signed for under.
    pub any_caller: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Card {
    pub card: String,
    /// What `system.cards` calls it.
    pub kind: String,
    pub raised_by: Vec<String>,
}

/// One legal answer to a card.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Settlement {
    pub card: String,
    pub surface: String,
    pub verdict: String,
    pub when: Option<String>,
    /// `always`, `never`, or `reducing`.
    pub depleted: String,
}

/// A row of the confirmation table.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Row {
    pub row: String,
    pub guards: String,
    pub operations: Vec<Signed>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Signed {
    pub name: String,
    pub kernel_only: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct KernelOnly {
    pub operations: Vec<String>,
    pub streams: Vec<String>,
    pub admitting: Admitting,
}

/// The families whose every operation of these verbs lets someone in.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Admitting {
    pub families: Vec<String>,
    pub verbs: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Machines {
    pub standing: Standing,
    pub share: Machine,
    pub card: Machine,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Standing {
    pub states: Vec<String>,
    pub moves: Vec<Move>,
    pub suspended_by: Vec<Suspension>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Suspension {
    pub reason: String,
    pub reenable: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Machine {
    pub states: Vec<String>,
    pub moves: Vec<Move>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Move {
    pub from: String,
    pub on: String,
    pub to: String,
}

impl Authority {
    /// What the schema has passed, as its tables.
    pub fn read(value: &Value) -> Result<Self, String> {
        Self::deserialize(value).map_err(|why| why.to_string())
    }

    /// Every operation that is signed for, with its row.
    pub fn signed(&self) -> impl Iterator<Item = (&Row, &Signed)> {
        let rows = self.fresh.iter();
        rows.flat_map(|row| row.operations.iter().map(move |signed| (row, signed)))
    }

    /// The row the operation of this name is signed for under.
    pub fn row_of(&self, name: &str) -> Option<&str> {
        let mut signed = self.signed();
        let found = signed.find(|(_, signed)| signed.name == name);
        found.map(|(row, _)| row.row.as_str())
    }

    /// Whether the kernel alone sends the operation: it is named so, it is
    /// signed for and said to be, or it lets someone in by its verb.
    pub fn is_kernels(&self, op: &Operation) -> bool {
        let (family, action) = halves(&op.name);
        let verb = action.split('_').next().unwrap_or_default();
        let held = |names: &[String], name: &str| names.iter().any(|held| held == name);
        let admitting = &self.kernel_only.admitting;
        held(&self.kernel_only.operations, &op.name)
            || self
                .signed()
                .any(|(_, signed)| signed.name == op.name && signed.kernel_only)
            || held(&admitting.families, family) && held(&admitting.verbs, verb)
    }

    /// Whether the operation or the stream of this name is the home's own to
    /// administer, by itself or as one of its family.
    pub fn administers(&self, name: &str) -> bool {
        let family = halves(name).0;
        let mut administered = self.administered.iter();
        administered.any(|held| held == family || held == name)
    }

    /// Whether the kernel alone reads the stream of this name.
    pub fn reads_alone(&self, stream: &str) -> bool {
        self.kernel_only.streams.iter().any(|held| held == stream)
    }

    pub fn ceiling(&self, standing: &str) -> Option<&Ceiling> {
        self.ceilings.iter().find(|it| it.standing == standing)
    }

    /// Whether some standing may call the operation of this name, or read the
    /// stream of it.
    pub fn is_standings(&self, name: &str) -> bool {
        let mut ceilings = self.ceilings.iter();
        ceilings.any(|it| {
            it.operations
                .iter()
                .chain(&it.streams)
                .any(|held| held == name)
        })
    }

    /// Whether the operation of this name is asked about each time for some
    /// kind of entry, whatever it declares.
    pub fn is_each_time_of_some(&self, name: &str) -> bool {
        self.lines.iter().any(|line| match &line.once_only {
            OnceOnly::These(_) => false,
            OnceOnly::Declared { entries, .. } => entries.iter().any(|it| it.operation() == name),
        })
    }

    pub fn caller(&self, kind: &str) -> Option<&Caller> {
        self.callers.iter().find(|it| it.kind == kind)
    }

    /// The legal answers to `card` from `surface`.
    pub fn settles<'a>(
        &'a self,
        card: &'a str,
        surface: &'a str,
    ) -> impl Iterator<Item = &'a Settlement> {
        let all = self.settlements.iter();
        all.filter(move |it| it.card == card && it.surface == surface)
    }
}
