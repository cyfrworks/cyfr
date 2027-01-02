// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The words something is looked for by, and the part of a text that has
//! them.

/// The most words that are looked for at once: the longest there are, which
/// say the most of what is meant where words are written apart. Writing that puts
/// nothing between its words, as Chinese and Japanese do, is one word here from one
/// mark to the next, as it is to the index: it is found by all of that, or by how it
/// begins (`BEGINS_FROM`).
const MAX_WORDS: usize = 8;
/// A word this long is looked for as the beginning of one too.
const BEGINS_FROM: usize = 4;
/// The most characters shown of one memory.
pub(crate) const PASSAGE_CHARS: usize = 2_000;
/// How much of a passage comes before the first word that was found.
const LEAD_CHARS: usize = 200;

/// Whether `c` is of a word: a letter or a digit, or an accent that is written
/// after its letter. The index parts words there too.
fn is_of_a_word(c: char) -> bool {
    c.is_alphanumeric() || ('\u{300}'..='\u{36f}').contains(&c)
}

/// The words of what a person typed, as they are looked for: each once, the
/// longest first.
pub(crate) struct Words(Vec<String>);

impl Words {
    pub(crate) fn of(typed: &str) -> Self {
        let mut words: Vec<String> = Vec::new();
        for word in typed.split(|c| !is_of_a_word(c)) {
            let word = word.to_lowercase();
            if !word.is_empty() && !words.contains(&word) {
                words.push(word);
            }
        }
        words.sort_by_key(|word| std::cmp::Reverse(word.chars().count()));
        // The `s` of "sister's" is in every other text. It says something
        // where there is nothing else.
        let says_more = |word: &String| word.len() > 1;
        if words.iter().any(says_more) {
            words.retain(says_more);
        }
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
            format!("\"{word}\"{begins}")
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
        for word in text.split_inclusive(|c| !is_of_a_word(c)) {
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
        assert_eq!(expression("a NEAR(b)"), "\"near\" *");
        assert_eq!(
            expression("say \"hi\" ho\"ho"),
            "\"say\" OR \"hi\" OR \"ho\""
        );
        assert_eq!(expression("text:own* ^-"), "\"text\" * OR \"own\"");
        assert_eq!(expression("tea Tea, TEA"), "\"tea\"");
        assert_eq!(Words::of(" ?! \0 ").expression(), None);
    }

    #[test]
    fn a_word_ends_where_its_letters_do() {
        assert_eq!(expression("sister's name"), "\"sister\" * OR \"name\" *");
        assert_eq!(expression("sister\u{2019}s"), "\"sister\" *");
        assert_eq!(expression("e-mail/fax"), "\"mail\" * OR \"fax\"");
        // A letter by itself is looked for where there is nothing else.
        assert_eq!(expression("C"), "\"c\"");
        assert_eq!(expression("猫 cat"), "\"cat\" OR \"猫\"");
        // An accent written after its letter does not end the word.
        assert_eq!(expression("cafe\u{301}"), "\"cafe\u{301}\" *");
        assert_eq!(
            expression("re\u{301}sume\u{301}"),
            "\"re\u{301}sume\u{301}\" *"
        );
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
