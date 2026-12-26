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
    pub cards: Vec<Card>,
    pub surfaces: Vec<String>,
    pub verdicts: Vec<String>,
    pub settlements: Vec<Settlement>,
    pub frame_requests: FrameRequests,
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

/// Names, or whatever a standing's effects allow.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Names {
    Any,
    These(Vec<String>),
}

impl<'de> Deserialize<'de> for Names {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        match Value::deserialize(deserializer)? {
            Value::String(any) if any == "any" => Ok(Self::Any),
            Value::Array(names) => {
                let names = names.iter().map(|name| name.as_str().map(str::to_owned));
                let names: Option<Vec<String>> = names.collect();
                names
                    .map(Self::These)
                    .ok_or_else(|| serde::de::Error::custom("a name is text"))
            }
            _ => Err(serde::de::Error::custom("names, or any")),
        }
    }
}

impl Names {
    pub fn hold(&self, name: &str) -> bool {
        match self {
            Self::Any => true,
            Self::These(names) => names.iter().any(|held| held == name),
        }
    }
}

/// The most a kind of standing does, whatever its person may.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Ceiling {
    pub standing: String,
    pub operations: Names,
    pub streams: Names,
    pub effects: Vec<String>,
    pub home: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Line {
    pub line: String,
    pub card: String,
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

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FrameRequests {
    pub needs: Vec<String>,
    pub with_fresh: String,
    pub without_fresh: String,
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
