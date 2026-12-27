// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The words something is looked for by, and the part of a text that has
//! them.

/// The most words that are looked for at once: the longest there are, which
/// say the most of what is meant in any language.
const MAX_WORDS: usize = 8;
/// A word this long is looked for as the beginning of one too.
const BEGINS_FROM: usize = 4;
/// The most characters shown of one memory.
pub(crate) const PASSAGE_CHARS: usize = 2_000;
/// How much of a passage comes before the first word that was found.
const LEAD_CHARS: usize = 200;

/// The words of what a person typed, as they are looked for: each once,
/// without what is around it, the longest first.
pub(crate) struct Words(Vec<String>);

impl Words {
    pub(crate) fn of(typed: &str) -> Self {
        let mut words: Vec<String> = Vec::new();
        for word in typed.split_whitespace() {
            let word = word.trim_matches(|c: char| !c.is_alphanumeric());
            let word = word.replace('\0', "").to_lowercase();
            if !word.is_empty() && !words.contains(&word) {
                words.push(word);
            }
        }
        words.sort_by_key(|word| std::cmp::Reverse(word.chars().count()));
        words.truncate(MAX_WORDS);
        Self(words)
    }

    /// The FTS5 expression that finds any of them, or none where there are
    /// no words. Each is quoted, so nothing in one is taken for the
    /// language it is written in.
    pub(crate) fn expression(&self) -> Option<String> {
        let quoted = self.0.iter().map(|word| {
            let begins = if word.chars().count() >= BEGINS_FROM {
                " *"
            } else {
                ""
            };
            format!("\"{}\"{begins}", word.replace('"', "\"\""))
        });
        let all = quoted.collect::<Vec<_>>().join(" OR ");
        (!all.is_empty()).then_some(all)
    }

    /// The part of `text` that has the first of them, or its beginning.
    pub(crate) fn passage(&self, text: &str) -> String {
        let starts = |word: &str| {
            let word = word.to_lowercase();
            self.0.iter().any(|of| word.starts_with(of.as_str()))
        };
        let mut before = 0;
        let mut found = None;
        for word in text.split_inclusive(|c: char| !c.is_alphanumeric()) {
            if starts(word) {
                found = Some(before);
                break;
            }
            before += word.chars().count();
        }
        let whole = text.chars().count();
        let from = found.unwrap_or(0).saturating_sub(LEAD_CHARS);
        let from = from.min(whole.saturating_sub(PASSAGE_CHARS));
        text.chars().skip(from).take(PASSAGE_CHARS).collect()
    }
}

/// `captured` as it is found: its words, with one space between any two.
pub(crate) fn distilled(captured: &str) -> String {
    captured.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn expression(typed: &str) -> String {
        Words::of(typed).expression().unwrap_or_default()
    }

    #[test]
    fn nothing_a_person_types_is_read_as_a_query() {
        assert_eq!(expression("Dentist?"), "\"dentist\" *");
        assert_eq!(expression("a NEAR(b)"), "\"near(b\" * OR \"a\"");
        assert_eq!(
            expression("say \"hi\" ho\"ho"),
            "\"ho\"\"ho\" * OR \"say\" OR \"hi\""
        );
        assert_eq!(expression("tea Tea, TEA"), "\"tea\"");
        assert_eq!(Words::of(" ?! \0 ").expression(), None);
    }

    #[test]
    fn the_longest_words_are_looked_for() {
        let typed = "aa bbb cccc ddddd eeeeee fffffff gggggggg hhhhhhhhh iiiiiiiiii";
        let expression = expression(typed);
        assert_eq!(expression.matches(" OR ").count(), MAX_WORDS - 1);
        assert!(expression.starts_with("\"iiiiiiiiii\""), "{expression}");
        assert!(!expression.contains("\"aa\""), "{expression}");
    }

    #[test]
    fn a_passage_has_what_was_looked_for() {
        let words = Words::of("dentist");
        assert_eq!(words.passage("The Dentist called"), "The Dentist called");
        let long = format!("{}Dentists {}", "é ".repeat(3_000), "ö ".repeat(3_000));
        let passage = words.passage(&long);
        assert_eq!(passage.chars().count(), PASSAGE_CHARS);
        assert!(passage.contains("Dentists"));
        // Found near the end, it is not cut short.
        let late = format!("{}dentist", "é ".repeat(3_000));
        let passage = words.passage(&late);
        assert_eq!(passage.chars().count(), PASSAGE_CHARS);
        assert!(passage.ends_with("dentist"));
        // Found by its meaning alone, it is shown from its beginning.
        assert!(words.passage(&"tooth ".repeat(1_000)).starts_with("tooth "));
    }

    #[test]
    fn what_is_found_has_single_spaces() {
        assert_eq!(distilled("  a\n\n b\tc "), "a b c");
        assert_eq!(distilled(" \n"), "");
    }
}
