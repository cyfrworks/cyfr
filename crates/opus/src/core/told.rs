// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program says, as a page may show it. Every word of a program's that leaves
//! for a person goes through `told` and through nothing else: why it did not do
//! something, and what its models and its plan are called.

use prima::words::is_unseen;

use super::credential::{masked, nameless};
use crate::locus::brain::reason::{CUT, plain};

/// What ends a line for whoever shows one.
const ENDS: [char; 6] = ['\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'];

/// One line of `text`, of at most `most` characters, with no credential in it that its
/// spelling tells and nobody's address.
///
/// What a terminal reads and nobody sees goes first, since a credential or an address
/// is none any more with that in it. Both are masked in all of the text, where the line
/// before one may say what it is, and only then is one line taken: the first that says
/// something, or where its words were cut at their start, what they end with. It is cut
/// last, so that nothing is left of half an address.
pub(crate) fn told(text: &str, most: usize) -> String {
    let text = plain(&text.replace("\r\n", "\n").replace(ENDS, "\n"));
    let shown = |c: char| match c {
        '\n' => Some(c),
        '\t' => Some(' '),
        c => (!is_unseen(c)).then_some(c),
    };
    let text: String = text.chars().filter_map(shown).collect();
    let text = nameless(&masked(&text));
    let mut lines = text.lines().map(str::trim).filter(|line| !line.is_empty());
    let first = lines.next().unwrap_or_default();
    let is_lead = |lead: &&str| lead.is_empty() || lead.ends_with(": ");
    let line = if let Some(lead) = first.strip_suffix(CUT).filter(is_lead) {
        lines.next_back().map(|last| format!("{lead}{last}"))
    } else if first.ends_with(':') {
        lines.next().map(|next| format!("{first} {next}"))
    } else {
        None
    };
    let line = line.as_deref().unwrap_or(first);
    let cut: String = line.chars().take(most).collect();
    cut.trim_end().to_owned()
}

/// `text`, where a person is told it as it is: what is used and not only shown is no
/// other once it was.
pub(crate) fn told_whole(text: &str, most: usize) -> Option<&str> {
    (!text.is_empty() && told(text, most) == text).then_some(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::locus::brain::MAX_DETAIL_BYTES;
    use crate::locus::brain::reason::reason;

    #[test]
    fn a_person_is_told_one_line_of_what_a_program_says() {
        for (said, shown) in [
            ("Sonnet", "Sonnet"),
            ("", ""),
            ("\u{200b}", ""),
            // Each of these ends a line for whoever shows it.
            ("one\ntwo", "one"),
            ("one\r\ntwo", "one"),
            ("one\rtwo", "one"),
            ("one\u{2028}two", "one"),
            ("one\u{2029}two", "one"),
            ("one\u{85}two", "one"),
            // What a terminal reads, and what nobody sees.
            ("\u{1b}[31mClaude\u{1b}[0m", "Claude"),
            (
                "\u{1b}]8;;https://evil.example\u{7}Click\u{1b}]8;;\u{7}",
                "Click",
            ),
            ("M\u{202e}ini\tone", "Mini one"),
            // The first line that says something.
            ("\n \u{200b}\n  signed out  \nmore", "signed out"),
            ("It failed:\nsigned out\nmore", "It failed: signed out"),
            ("It failed:", "It failed:"),
            ("It failed: …\n  at a\nno quota", "It failed: no quota"),
            ("…\n  at a\nno quota", "no quota"),
            ("It failed: …", "It failed: …"),
            ("Downloading…\nDone", "Downloading…"),
        ] {
            assert_eq!(told(said, 64), shown, "{said:?}");
        }
    }

    #[test]
    fn nobody_is_told_a_credential_or_an_address_a_program_says() {
        for (said, shown) in [
            (
                "Authorization: Bearer fixture-only",
                "Authorization: [REDACTED]",
            ),
            ("Bearer fixture-only is over", "Bearer [REDACTED] is over"),
            // It is one still with something in it that nobody sees.
            (
                "Bea\u{200b}rer \u{1b}[1mfixture\u{1b}[0m-only",
                "Bearer [REDACTED]",
            ),
            ("bob\u{200b}@example.com", "[REDACTED]"),
            (
                "https://a.example/?api_key=fixture",
                "https://a.example/?[REDACTED]",
            ),
            ("bob@example.xn--p1ai is out", "[REDACTED] is out"),
            // What stood before the line that is taken says what it is.
            (
                "It failed: …\nAuthorization: Bearer\n  fixture-only",
                "It failed: Authorization: [REDACTED]",
            ),
            ("Cookie:\u{2028} fixture-only", "Cookie: [REDACTED]"),
        ] {
            let told = told(said, 200);
            assert!(!told.contains("fixture"), "{said:?}: {told}");
            assert!(!told.contains('@'), "{said:?}: {told}");
            assert_eq!(told.contains("[REDACTED]"), shown.contains("[REDACTED]"));
            if !shown.contains('?') {
                assert_eq!(told, shown, "{said:?}");
            }
        }
    }

    /// Wherever a driver's bound or a page's falls, nothing is left of who is at an
    /// address, and the line says more than that the program did not do it.
    #[test]
    fn nothing_is_left_of_what_was_cut() {
        for more in 0..40 {
            let words = format!(
                "{}alice@example.com is out",
                "x".repeat(MAX_DETAIL_BYTES - 40 + more)
            );
            let said = reason("It failed", &words, MAX_DETAIL_BYTES);
            for most in [30, MAX_DETAIL_BYTES] {
                let told = told(&said, most);
                assert!(!told.contains('@'), "{more} {most}");
            }
            let told = told("signed in as alice@example.com", 10 + more);
            assert!(!told.contains("ali"), "{more}: {told}");
        }
        let words = format!("{}\nno quota", "  at a\n".repeat(MAX_DETAIL_BYTES));
        let said = reason("It failed", &words, MAX_DETAIL_BYTES);
        assert_eq!(told(&said, 64), "It failed: no quota");
    }

    #[test]
    fn what_is_used_is_told_as_it_is_or_not_at_all() {
        for (said, is_it) in [
            ("sonnet@20250101", true),
            ("anthropic/claude-sonnet:free", true),
            ("", false),
            (" sonnet", false),
            ("two\u{2028}lines", false),
            ("Bearer fixture-only", false),
            ("of bob@example.com", false),
            ("\u{1b}[1msonnet", false),
            ("a name that is longer than it may be", false),
        ] {
            assert_eq!(told_whole(said, 30).is_some(), is_it, "{said:?}");
        }
    }
}
