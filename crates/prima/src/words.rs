// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What somebody wrote, as it is shown beside words of this home's: nothing in
//! it that nobody sees, and on one line. The pages have the same rules
//! (`web/prism/shared/src/names.ts`), and `contracts/vectors/names.json` holds
//! both to them. A number of things and a value of JSON are said in words here
//! too, as every card says them.

use crate::identity::grammar::is_shown;
use crate::json::{self, Value};

/// What nobody sees in a text, or what turns it around, beside the control
/// characters: Unicode's format characters (`Cf`), what a screen draws nothing
/// for (`Default_Ignorable_Code_Point`), and the blank of Braille.
const UNSEEN: [(char, char); 26] = [
    ('\u{ad}', '\u{ad}'),
    ('\u{34f}', '\u{34f}'),
    ('\u{600}', '\u{605}'),
    ('\u{61c}', '\u{61c}'),
    ('\u{6dd}', '\u{6dd}'),
    ('\u{70f}', '\u{70f}'),
    ('\u{890}', '\u{891}'),
    ('\u{8e2}', '\u{8e2}'),
    ('\u{115f}', '\u{1160}'),
    ('\u{17b4}', '\u{17b5}'),
    ('\u{180b}', '\u{180f}'),
    ('\u{200b}', '\u{200f}'),
    ('\u{202a}', '\u{202e}'),
    ('\u{2060}', '\u{206f}'),
    ('\u{2800}', '\u{2800}'),
    ('\u{3164}', '\u{3164}'),
    ('\u{fe00}', '\u{fe0f}'),
    ('\u{feff}', '\u{feff}'),
    ('\u{ffa0}', '\u{ffa0}'),
    ('\u{fff0}', '\u{fffb}'),
    ('\u{110bd}', '\u{110bd}'),
    ('\u{110cd}', '\u{110cd}'),
    ('\u{13430}', '\u{1343f}'),
    ('\u{1bca0}', '\u{1bca3}'),
    ('\u{1d173}', '\u{1d17a}'),
    ('\u{e0000}', '\u{e0fff}'),
];

/// What reads as two marks, or more, wherever it stands, from the first to the
/// last of each run: a home's own, those of other hands and scripts, and
/// primes.
const DOUBLE: &[(char, char)] = &[
    ('\u{22}', '\u{22}'),
    ('\u{2ba}', '\u{2ba}'),
    ('\u{2dd}', '\u{2dd}'),
    ('\u{2ee}', '\u{2ee}'),
    ('\u{2f5}', '\u{2f6}'),
    ('\u{5f4}', '\u{5f4}'),
    ('\u{1cd3}', '\u{1cd3}'),
    ('\u{201c}', '\u{201f}'),
    ('\u{2033}', '\u{2034}'),
    ('\u{2036}', '\u{2037}'),
    ('\u{2057}', '\u{2057}'),
    ('\u{275d}', '\u{275e}'),
    ('\u{2760}', '\u{2760}'),
    ('\u{2e42}', '\u{2e42}'),
    ('\u{3003}', '\u{3003}'),
    ('\u{301d}', '\u{301f}'),
    ('\u{ff02}', '\u{ff02}'),
    ('\u{1f676}', '\u{1f678}'),
];
/// What reads as one mark by itself, as an apostrophe is in a name, and as a
/// home's own where it stands beside another.
const SINGLE: &[(char, char)] = &[
    ('\u{27}', '\u{27}'),
    ('\u{60}', '\u{60}'),
    ('\u{b4}', '\u{b4}'),
    ('\u{2b9}', '\u{2b9}'),
    ('\u{2bb}', '\u{2bf}'),
    ('\u{2c8}', '\u{2c8}'),
    ('\u{2ca}', '\u{2cb}'),
    ('\u{2f4}', '\u{2f4}'),
    ('\u{374}', '\u{374}'),
    ('\u{384}', '\u{384}'),
    ('\u{55a}', '\u{55b}'),
    ('\u{55d}', '\u{55d}'),
    ('\u{5f3}', '\u{5f3}'),
    ('\u{7f4}', '\u{7f5}'),
    ('\u{1fbd}', '\u{1fbd}'),
    ('\u{1fbf}', '\u{1fbf}'),
    ('\u{1fef}', '\u{1fef}'),
    ('\u{1ffd}', '\u{1ffe}'),
    ('\u{2018}', '\u{201b}'),
    ('\u{2032}', '\u{2032}'),
    ('\u{2035}', '\u{2035}'),
    ('\u{275b}', '\u{275c}'),
    ('\u{275f}', '\u{275f}'),
    ('\u{2cff}', '\u{2cff}'),
    ('\u{a78b}', '\u{a78c}'),
    ('\u{ff07}', '\u{ff07}'),
    ('\u{ff40}', '\u{ff40}'),
];

/// The most characters of a title or a name that are said between marks, with
/// a sign where it goes on: as much as somebody may write, some of which takes
/// more once it is composed.
pub const MOST_QUOTED_CHARS: usize = 120;

/// What something is called whose name nobody sees.
pub const NO_NAME: &str = "No name";

/// Whether `c` is none that anybody sees, or turns what is around it.
pub fn is_unseen(c: char) -> bool {
    let within = |(first, last): &(char, char)| (*first..=*last).contains(&c);
    c.is_control() || UNSEEN.iter().any(within)
}

/// Whether `text` is one line that reads in the order it is written: there is
/// something, and nothing in it ends a line, controls anything or has what is
/// around it read in another order. What nobody sees in it otherwise is for whoever
/// shows it to say, and no reason to refuse it.
pub fn is_line(text: &str) -> bool {
    is_shown(text) && !text.contains(['\u{2028}', '\u{2029}'])
}

/// So many of `one` thing: `1 byte`, `2 bytes`, `5,120 bytes`.
pub fn counted(many: u64, one: &str) -> String {
    let s = if many == 1 { "" } else { "s" };
    let digits = many.to_string();
    let mut said = String::new();
    for (at, digit) in digits.chars().enumerate() {
        if at > 0 && (digits.len() - at).is_multiple_of(3) {
            said.push(',');
        }
        said.push(digit);
    }
    format!("{said} {one}{s}")
}

/// `value` as a person reads it, whole: each member by its name with what it is,
/// and every text between quotes, so that nobody's words read as another part of
/// it. No two values are said alike.
pub fn in_words(value: &Value) -> String {
    match value.as_object() {
        Some(held) if held.iter().next().is_some() => members(value),
        _ => worded(value),
    }
}

/// The name of a member as it stands before what the member is: between quotes
/// where it would not be told from what is around it.
pub fn named(name: &str) -> String {
    let is_plain = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-');
    if !name.is_empty() && name.bytes().all(is_plain) {
        name.to_owned()
    } else {
        json::write(&name.into())
    }
}

fn members(held: &Value) -> String {
    let named = |(name, value): (&str, &Value)| format!("{}: {}", named(name), worded(value));
    let held = held.as_object().into_iter().flat_map(|it| it.iter());
    held.map(named).collect::<Vec<_>>().join(", ")
}

/// The same within another, where what holds others stands in brackets.
fn worded(value: &Value) -> String {
    match value {
        Value::Null => "nothing".to_owned(),
        Value::Bool(yes) => if *yes { "yes" } else { "no" }.to_owned(),
        Value::Integer(_) | Value::Float(_) | Value::Text(_) => json::write(value),
        Value::List(items) if items.is_empty() => "no items".to_owned(),
        Value::List(items) => {
            let items: Vec<_> = items.iter().map(worded).collect();
            format!("({})", items.join(", "))
        }
        Value::Object(held) if held.iter().next().is_none() => "no fields".to_owned(),
        Value::Object(_) => format!("({})", members(value)),
    }
}

/// A title or a name that somebody wrote, as it is shown: on one line, with one
/// space where there is any, and without what nobody sees. None where nothing
/// is left.
pub fn titled(text: &str) -> Option<String> {
    let mut words = text
        .split(|c: char| c.is_whitespace() && c != '\u{85}' || c == '\u{feff}')
        .map(|word| word.chars().filter(|c| !is_unseen(*c)).collect::<String>())
        .filter(|word| !word.is_empty());
    let first = words.next()?;
    Some(words.fold(first, |line, word| line + " " + &word))
}

/// `text` with one apostrophe for each run of marks in it that reads as a
/// home's own. An apostrophe by itself stays as it is.
fn unmarked(text: &str) -> String {
    let is_in = |of: &[(char, char)], c: char| of.iter().any(|run| (run.0..=run.1).contains(&c));
    let is_mark = |c: char| is_in(DOUBLE, c) || is_in(SINGLE, c);
    let mut said = String::with_capacity(text.len());
    let mut letters = text.chars().peekable();
    while let Some(letter) = letters.next() {
        if !is_mark(letter) {
            said.push(letter);
            continue;
        }
        let mut is_alone = true;
        while letters.next_if(|next| is_mark(*next)).is_some() {
            is_alone = false;
        }
        said.push(if is_alone && is_in(SINGLE, letter) {
            letter
        } else {
            '\''
        });
    }
    said
}

/// `text` as far as `most` characters go, and a sign where it goes on.
pub fn shortened(text: &str, most: usize) -> String {
    if text.chars().count() <= most {
        return text.to_owned();
    }
    let kept = text.chars().take(most.saturating_sub(1));
    kept.chain(['…']).collect()
}

/// `text` in `most` characters, and a sign in its middle where some of it is
/// left out there: an address is told by how it begins and by how it ends.
pub fn abridged(text: &str, most: usize) -> String {
    let long = text.chars().count();
    if long <= most {
        return text.to_owned();
    }
    let kept = most.saturating_sub(1);
    let ends = kept / 2;
    let begins = text.chars().take(kept - ends);
    begins
        .chain(['…'])
        .chain(text.chars().skip(long - ends))
        .collect()
}

/// `text` between marks, as far as `most` characters go, on one line and with
/// nothing in it that reads as one of them: whatever somebody wrote there is
/// taken for no other words, by whoever reads it and by a model, and ends no
/// sentence. None where nothing of it is seen. No other line puts a value
/// between marks (`scripts/ci/vocabulary.sh`).
pub fn between_marks(text: &str, most: usize) -> Option<String> {
    let text = unmarked(&shortened(&titled(text)?, most));
    Some(format!("“{text}”"))
}

/// What somebody called something, as it is said among other words
/// (`between_marks`).
pub fn quoted(name: &str) -> String {
    between_marks(name, MOST_QUOTED_CHARS).unwrap_or_else(|| NO_NAME.to_owned())
}

/// The year, the month and the day of the month that is `days` after the
/// first of 1970, by the Gregorian calendar.
pub fn civil(days: i64) -> (i64, i64, i64) {
    // Counted from the first of March of the year 0, so that a leap day is
    // the last of its year, in eras of 400 years.
    let days = days + 719_468;
    let (era, of_era) = (days.div_euclid(146_097), days.rem_euclid(146_097));
    let year = (of_era - of_era / 1_460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let from_march = (5 * of_year + 2) / 153;
    let day = of_year - (153 * from_march + 2) / 5 + 1;
    let month = (from_march + 2) % 12 + 1;
    (year + era * 400 + i64::from(month <= 2), month, day)
}

/// The time `at_ms`, in Unix milliseconds, for whoever reads it anywhere:
/// `2026-12-30 21:52:07 UTC`.
pub fn time(at_ms: u64) -> String {
    let seconds = at_ms / 1_000;
    let (days, of_day) = (seconds / 86_400, seconds % 86_400);
    let (year, month, day) = civil(days.cast_signed());
    let (hours, minutes, seconds) = (of_day / 3_600, of_day / 60 % 60, of_day % 60);
    format!("{year:04}-{month:02}-{day:02} {hours:02}:{minutes:02}:{seconds:02} UTC")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{own_vectors, text};

    /// Every one is said whole, and none as another: a text that reads like a
    /// number, a yes or a part of something else is between quotes.
    #[test]
    fn a_value_is_said_in_words_and_no_two_alike() {
        let said = [
            (
                r#"{"url":"https://a.example","n":3}"#,
                "n: 3, url: \"https://a.example\"",
            ),
            (
                r#"{"a":{"b":[1,"1",true]},"c d":null}"#,
                "a: (b: (1, \"1\", yes)), \"c d\": nothing",
            ),
            (r#"{"a":"x, b: 2"}"#, "a: \"x, b: 2\""),
            (r#"{"a":"x","b":2}"#, "a: \"x\", b: 2"),
            ("{}", "no fields"),
            ("[]", "no items"),
            ("[{}]", "(no fields)"),
            ("null", "nothing"),
            (r#""nothing""#, "\"nothing\""),
            ("false", "no"),
            (r#""no""#, "\"no\""),
            (r#""a\nb""#, "\"a\\nb\""),
        ];
        for (value, words) in said {
            assert_eq!(in_words(&json::read(value.as_bytes()).unwrap()), words);
        }
        let all: std::collections::BTreeSet<_> = said.iter().map(|(_, words)| words).collect();
        assert_eq!(all.len(), said.len());
        let counts = [(0, "0 bytes"), (1, "1 byte"), (2, "2 bytes")];
        assert!(
            counts
                .iter()
                .all(|(many, says)| counted(*many, "byte") == *says)
        );
    }

    #[test]
    fn what_nobody_sees_is_what_the_pages_take_out() {
        let vectors = own_vectors("names");
        let code = |value: &serde_json::Value| u32::from_str_radix(text(value), 16).unwrap();
        let ranges: Vec<_> = vectors
            .cases("unseen")
            .iter()
            .map(|it| code(&it[0])..=code(&it[1]))
            .collect();
        for c in '\0'..=char::MAX {
            let expected = ranges.iter().any(|range| range.contains(&u32::from(c)));
            assert_eq!(is_unseen(c), expected, "{:x}", u32::from(c));
        }
        for case in vectors.cases("titles") {
            let shown = titled(text(&case["written"]));
            assert_eq!(shown.as_deref(), Some(text(&case["shown"])), "{case}");
        }
        for written in vectors.cases("refused") {
            assert_eq!(titled(text(written)), None, "{written}");
        }
    }

    #[test]
    fn what_is_abridged_keeps_how_it_begins_and_how_it_ends() {
        for (text, most, shown) in [
            ("https://a.example", 17, "https://a.example"),
            ("https://a.example", 16, "https://…example"),
            ("https://a.example", 7, "htt…ple"),
            ("äöüäöü", 4, "äö…ü"),
            ("abc", 1, "…"),
        ] {
            assert_eq!(abridged(text, most), shown, "{text} in {most}");
        }
    }

    #[test]
    fn nothing_between_marks_reads_as_one_of_them() {
        let vectors = own_vectors("names");
        let runs = |of: &str| -> Vec<(u32, u32)> {
            let code = |it: &serde_json::Value| u32::from_str_radix(text(it), 16).unwrap();
            let runs = vectors.section("marks")[of].as_array().unwrap().iter();
            runs.map(|run| (code(&run[0]), code(&run[1]))).collect()
        };
        let (double, single) = (runs("double"), runs("single"));
        let is_in = |of: &[(u32, u32)], c: char| {
            of.iter().any(|run| (run.0..=run.1).contains(&u32::from(c)))
        };
        for c in '\0'..=char::MAX {
            let (alone, beside) = (unmarked(&c.to_string()), unmarked(&format!("{c}{c}")));
            if is_in(&double, c) {
                assert_eq!((&*alone, &*beside), ("'", "'"), "{c:?}");
            } else if is_in(&single, c) {
                assert_eq!((alone, &*beside), (c.to_string(), "'"), "{c:?}");
            } else {
                assert_eq!((alone, beside), (c.to_string(), format!("{c}{c}")), "{c:?}");
            }
        }
    }

    #[test]
    fn what_is_said_between_marks_is_as_long_as_it_may_be_and_says_where_it_goes_on() {
        assert_eq!(between_marks("abcd", 4).as_deref(), Some("“abcd”"));
        assert_eq!(between_marks("abcde", 4).as_deref(), Some("“abc…”"));
        assert_eq!(between_marks(" \u{200b}", 4), None);
        assert_eq!(quoted("\u{200b}"), NO_NAME);
        for case in own_vectors("names").cases("quoted") {
            assert_eq!(
                quoted(text(&case["written"])),
                text(&case["says"]),
                "{case}"
            );
        }
    }

    #[test]
    fn a_time_is_said_in_utc() {
        for (at, said) in [
            (0, "1970-01-01 00:00:00 UTC"),
            (951_782_400_000, "2000-02-29 00:00:00 UTC"),
            (1_735_689_599_999, "2024-12-31 23:59:59 UTC"),
            (1_798_667_527_000, "2026-12-30 21:52:07 UTC"),
            (4_107_542_400_000, "2100-03-01 00:00:00 UTC"),
        ] {
            assert_eq!(time(at), said);
        }
    }
}
