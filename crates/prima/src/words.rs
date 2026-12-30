// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What somebody wrote, as it is shown beside words of this home's: nothing in
//! it that nobody sees, and on one line. The pages have the same rules
//! (`web/prism/shared/src/names.ts`), and `contracts/vectors/names.json` holds
//! both to them.

use crate::identity::grammar::is_shown;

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

/// The time `at_ms`, in Unix milliseconds, for whoever reads it anywhere:
/// `2026-12-30 21:52:07 UTC`.
pub fn time(at_ms: u64) -> String {
    let seconds = at_ms / 1_000;
    let (days, of_day) = (seconds / 86_400, seconds % 86_400);
    // Days are counted in eras of 400 years from the first of March of year 0,
    // so that the leap day is a year's last.
    let since = days + 719_468;
    let (era, of_era) = (since / 146_097, since % 146_097);
    let year = (of_era - of_era / 1_460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let month = (5 * of_year + 2) / 153;
    let day = of_year - (153 * month + 2) / 5 + 1;
    let (year, month) = match month {
        0..=9 => (era * 400 + year, month + 3),
        _ => (era * 400 + year + 1, month - 9),
    };
    let (hours, minutes, seconds) = (of_day / 3_600, of_day / 60 % 60, of_day % 60);
    format!("{year:04}-{month:02}-{day:02} {hours:02}:{minutes:02}:{seconds:02} UTC")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{own_vectors, text};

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
