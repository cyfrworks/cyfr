// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The kinds of card and what a person may answer each, for both of Prism's
//! hosts, from `contracts/authority.json`: a card is asked on the kernel's
//! own surface in a browser and in the desktop app alike.

use crate::authority::Authority;
use crate::model::pascal;
use crate::tree::Fragments;

const NATIVE: &str = "apps/prism/host/src/gen/cards.rs";
const BROWSER: &str = "web/prism/kernel/src/gen/cards.ts";
/// Where they are, from the workspace's root.
pub const PLACES: [&str; 2] = [NATIVE, BROWSER];

/// The surface both hosts show, as the settlements name it.
const SURFACE: &str = "kernel";

/// Each kind of card, in the order the cards have, with every verdict that
/// some card of it takes there, in the order the verdicts have.
fn kinds(authority: &Authority) -> Vec<(&str, Vec<&str>)> {
    let mut kinds: Vec<(&str, Vec<&str>)> = Vec::new();
    for card in &authority.cards {
        if kinds.iter().any(|(kind, _)| *kind == card.kind) {
            continue;
        }
        let of_kind = authority.cards.iter().filter(|it| it.kind == card.kind);
        let taken: Vec<&str> = of_kind
            .flat_map(|it| authority.settles(&it.card, SURFACE))
            .map(|it| &*it.verdict)
            .collect();
        let verdicts = authority.verdicts.iter().map(|it| &**it);
        kinds.push((
            &card.kind,
            verdicts.filter(|it| taken.contains(it)).collect(),
        ));
    }
    kinds
}

/// Both files.
pub fn fragments(authority: &Authority) -> Fragments {
    let kinds = kinds(authority);
    let verdicts: Vec<&str> = authority.verdicts.iter().map(|it| &**it).collect();
    let from = super::header("contracts/authority.json");
    Fragments::from([
        (
            NATIVE.to_owned(),
            format!("{from}\n{}", native(&kinds, &verdicts)),
        ),
        (BROWSER.to_owned(), format!("{from}\n{}", browser(&kinds))),
    ])
}

fn browser(kinds: &[(&str, Vec<&str>)]) -> String {
    let rows = kinds.iter().map(|(kind, verdicts)| {
        let verdicts: Vec<String> = verdicts.iter().map(|it| format!("{it:?}")).collect();
        format!("  {kind}: [{}],\n", verdicts.join(", "))
    });
    format!(
        "/** The kinds of card, and what its person may answer each on the kernel's own surface. */\n\
         export const kinds = {{\n{}}} as const;\n",
        rows.collect::<String>()
    )
}

/// Spelled as rustfmt spells it, which the host's workspace holds each of its
/// files to.
fn native(kinds: &[(&str, Vec<&str>)], verdicts: &[&str]) -> String {
    let variants = |names: &[&str]| -> String {
        names
            .iter()
            .map(|it| format!("    {},\n", pascal(it)))
            .collect()
    };
    let parse = |names: &[&str]| -> String {
        let arms = names
            .iter()
            .map(|it| format!("            {it:?} => Self::{},\n", pascal(it)));
        format!(
            "    pub fn parse(text: &str) -> Option<Self> {{\n        \
             Some(match text {{\n{}            _ => return None,\n        }})\n    }}\n",
            arms.collect::<String>()
        )
    };
    let named: Vec<&str> = kinds.iter().map(|(kind, _)| *kind).collect();
    let answers = kinds.iter().map(|(kind, verdicts)| {
        let verdicts = verdicts.iter().map(|it| format!("Verdict::{}", pascal(it)));
        let verdicts: Vec<String> = verdicts.collect();
        format!(
            "            Self::{} => &[{}],\n",
            pascal(kind),
            verdicts.join(", ")
        )
    });
    format!(
        "//! The kinds of card, and what a person may answer each on the kernel's\n\
         //! own surface.\n\n\
         use serde::Serialize;\n\n\
         /// What a person may answer a card.\n\
         #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]\n\
         #[serde(rename_all = \"snake_case\")]\n\
         pub enum Verdict {{\n{}}}\n\n\
         impl Verdict {{\n{}}}\n\n\
         #[derive(Debug, Clone, Copy, PartialEq, Eq)]\n\
         pub enum Kind {{\n{}}}\n\n\
         impl Kind {{\n{}\n    \
         /// What its person may answer it, and nothing beside.\n    \
         pub const fn verdicts(self) -> &'static [Verdict] {{\n        \
         match self {{\n{}        }}\n    }}\n}}\n",
        variants(verdicts),
        parse(verdicts),
        variants(&named),
        parse(&named),
        answers.collect::<String>()
    )
}
