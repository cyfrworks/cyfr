// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `web/prism/shared/src/gen/words.ts`: what a person is shown for each value
//! of an enumeration that has words (`x-words`). It is one file of all the
//! families, which the kernel and the application both read.

use crate::model::{Family, Type, pascal};
use crate::tree::Fragments;

/// Where it is, from the workspace's root.
pub const PLACE: &str = "web/prism/shared/src/gen/words.ts";

/// The words of each enumeration of `families` that has any, called by its
/// family and its own name.
pub fn fragments(families: &[Family]) -> Fragments {
    let mut text = super::header("contracts/catalog");
    for family in families {
        for (name, kind) in &family.defs {
            let Type::Enum { values, words } = kind else {
                continue;
            };
            if words.is_empty() {
                continue;
            }
            let called = pascal(&family.name);
            let (first, rest) = called.split_at(1);
            let called = first.to_ascii_lowercase() + rest + name;
            let said = values
                .iter()
                .map(|it| format!("  {it}: {:?},\n", words[it]));
            text += &format!(
                "\n/** What a person is shown for each `{name}` of `{}`. */\nexport const {called} = {{\n{}}} as const;\n",
                family.name,
                said.collect::<String>()
            );
        }
    }
    Fragments::from([(PLACE.to_owned(), text)])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_page_has_the_words_of_the_catalog() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let text = &fragments(&crate::load::catalog(&root).unwrap())[PLACE];
        assert!(text.contains(
            "export const programProvider = {\n  anthropic: \"Anthropic\",\n  openai: \"OpenAI\",\n  xai: \"xAI\",\n} as const;\n"
        ));
        // An enumeration without words is nothing that a person is shown.
        assert_eq!(text.matches("export const").count(), 5);
    }
}
