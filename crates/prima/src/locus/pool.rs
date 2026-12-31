// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What holds the memory all of a machine's Locus work shares, as a start
//! refused for room is told it (`locus_pool.json`).

use crate::json::{Members, Value};

/// What the memory was held by when a start found no room.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    /// What the start needs.
    pub need: u64,
    pub free: u64,
    /// What the asking athanor's own work holds.
    pub mine: Vec<Holding>,
    /// What everyone else's holds, together. No one of them is named.
    pub others_bytes: u64,
}

/// One place of the asking athanor's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Holding {
    pub kind: HolderKind,
    /// What the place was made for, where it was the asking service's.
    pub subject: Option<String>,
    pub bytes: u64,
}

/// What holds a place in the memory.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HolderKind {
    /// A runner that waits for a run.
    Warm,
    Run,
    Build,
    Program,
    Terminal,
    /// A person's own virtual machine, less its sessions. It is no row's,
    /// so it has no subject.
    Computer,
}

impl HolderKind {
    pub const ALL: [Self; 6] = [
        Self::Warm,
        Self::Run,
        Self::Build,
        Self::Program,
        Self::Terminal,
        Self::Computer,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Warm => "warm",
            Self::Run => "run",
            Self::Build => "build",
            Self::Program => "program",
            Self::Terminal => "terminal",
            Self::Computer => "computer",
        }
    }
}

impl Held {
    /// The report a refusal carries as `held`: exactly its members, each in
    /// its bounds.
    pub fn read(value: &Value) -> Option<Self> {
        let members = value.as_object().filter(|members| members.len() == 4)?;
        Some(Self {
            need: bytes(members, "need")?,
            free: bytes(members, "free")?,
            mine: members
                .get("mine")?
                .as_list()?
                .iter()
                .map(Holding::read)
                .collect::<Option<_>>()?,
            others_bytes: bytes(members, "others_bytes")?,
        })
    }
}

impl Holding {
    fn read(value: &Value) -> Option<Self> {
        let members = value.as_object()?;
        let name = members.get("kind")?.as_text()?;
        let kind = HolderKind::ALL.into_iter().find(|it| it.name() == name)?;
        let subject = match members.get("subject") {
            None => None,
            Some(subject) => Some(
                subject
                    .as_text()
                    .filter(|text| kind != HolderKind::Computer && is_subject(text))?
                    .to_owned(),
            ),
        };
        (members.len() == 2 + usize::from(subject.is_some())).then_some(Self {
            kind,
            subject,
            bytes: bytes(members, "bytes")?,
        })
    }
}

/// 1 to 64 letters, digits and `._:-`.
fn is_subject(text: &str) -> bool {
    (1..=64).contains(&text.len())
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
}

fn bytes(members: &Members, name: &str) -> Option<u64> {
    members.get(name)?.as_integer()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json;
    use crate::testkit::{integer, text, vectors};

    type Json = serde_json::Value;

    fn read(held: &Json) -> Option<Held> {
        Held::read(&json::read(held.to_string().as_bytes()).unwrap())
    }

    #[test]
    fn locus_pool_holders() {
        let names = HolderKind::ALL.map(HolderKind::name);
        assert_eq!(vectors("locus_pool").texts("counter_kinds"), names);
    }

    #[test]
    fn keeper_protocol_held() {
        let vectors = vectors("keeper_protocol");
        let mut reports = 0;
        for held in vectors.cases("replies").iter().filter_map(|reply| {
            (reply["code"] == "no_memory")
                .then(|| reply.get("held"))
                .flatten()
        }) {
            reports += 1;
            let holding = |it: &Json| Holding {
                kind: HolderKind::ALL
                    .into_iter()
                    .find(|kind| it["kind"] == kind.name())
                    .unwrap(),
                subject: it["subject"].as_str().map(str::to_owned),
                bytes: integer(&it["bytes"]),
            };
            let expected = Held {
                need: integer(&held["need"]),
                free: integer(&held["free"]),
                mine: held["mine"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(holding)
                    .collect(),
                others_bytes: integer(&held["others_bytes"]),
            };
            assert_eq!(read(held), Some(expected));
        }
        assert_eq!(reports, 3);

        let mut refused = 0;
        for case in vectors.cases("invalid_replies") {
            let Ok(reply) = serde_json::from_str::<Json>(text(&case["line"])) else {
                continue;
            };
            if let (true, Some(held)) = (reply["code"] == "no_memory", reply.get("held")) {
                refused += 1;
                assert_eq!(read(held), None, "{held}");
            }
        }
        assert_eq!(refused, 7);
    }
}
