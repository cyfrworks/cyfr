// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program's own words for why it stopped, as they are carried and
//! passed on: plain text, and cut so that no cut takes a credential's head
//! and leaves its value. Whoever passes them on knows a credential by its
//! head.

/// What stands where words were cut.
pub(crate) const CUT: &str = "…";

/// A driver's sentence of why something failed: `kind`, a colon, and the
/// program's `words`, or `kind` alone where it said none.
///
/// Words past `bound` lose whole units from their start, where a program
/// says least: a unit is a line and each line after it that begins with a
/// space or a tab or is blank, so that a folded header goes with its value.
/// The one last unit, past the bound alone, loses its end.
#[cfg(feature = "testkit")]
pub(crate) fn reason(kind: &str, words: &str, bound: usize) -> String {
    let words = plain(words);
    match words.trim() {
        "" => format!("{kind}."),
        words => cut(format!("{kind}: "), words, bound),
    }
}

/// A driver's `sentence` within `bound` again. Whoever passes one on masks
/// it first, which can make it longer, and then cuts it as a driver does,
/// its kind kept.
pub(crate) fn held(sentence: &str, bound: usize) -> String {
    let sentence = plain(sentence);
    let sentence = sentence.trim();
    match sentence.split_once(": ") {
        Some((kind, words)) if sentence.len() > bound && kind.len() < bound / 2 => {
            cut(format!("{kind}: "), words, bound)
        }
        _ => cut(String::new(), sentence, bound),
    }
}

/// `lead` and `text` after it, in at most `bound` bytes.
fn cut(mut lead: String, text: &str, bound: usize) -> String {
    let room = bound.saturating_sub(lead.len());
    if text.len() <= room {
        lead.push_str(text);
        return lead;
    }
    let begins = |(at, _): (usize, &str)| {
        let next = text[at + 1..].chars().next();
        next.filter(|next| !matches!(next, ' ' | '\t' | '\n'))
            .map(|_| at + 1)
    };
    let units: Vec<usize> = text.match_indices('\n').filter_map(begins).collect();
    let marked = CUT.len() + 1;
    let Some(last) = units.last().copied() else {
        return ended(lead, text, room);
    };
    lead.push_str(CUT);
    lead.push('\n');
    match units
        .into_iter()
        .find(|at| text.len() - at + marked <= room)
    {
        Some(at) => {
            lead.push_str(&text[at..]);
            lead
        }
        None => ended(lead, &text[last..], room.saturating_sub(marked)),
    }
}

/// `text` after `lead` without its end, cut between two characters.
fn ended(mut lead: String, text: &str, room: usize) -> String {
    let end = text.floor_char_boundary(room.saturating_sub(CUT.len()));
    lead.push_str(&text[..end]);
    lead.push_str(CUT);
    lead
}

/// `text` without a terminal's control sequences and without a control
/// character but a newline and a tab.
pub(crate) fn plain(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(next) = rest.chars().next() {
        let taken = if next == '\u{1b}' {
            sequence(rest)
        } else {
            if matches!(next, '\n' | '\t') || !next.is_control() {
                out.push(next);
            }
            next.len_utf8()
        };
        rest = &rest[taken..];
    }
    out
}

/// The bytes of the terminal sequence `text` begins with, its escape first.
/// One that does not end runs to the end.
fn sequence(text: &str) -> usize {
    let bytes = text.as_bytes();
    let past = |from: usize, held: fn(&u8) -> bool| {
        from + bytes[from..].iter().take_while(|byte| held(byte)).count()
    };
    let final_byte = |at: usize, held: std::ops::RangeInclusive<u8>| {
        at + usize::from(bytes.get(at).is_some_and(|byte| held.contains(byte)))
    };
    match bytes.get(1) {
        Some(b'[') => final_byte(past(2, |byte| (0x20..=0x3f).contains(byte)), 0x40..=0x7e),
        // It is looked for once, and no further than its end: a text can be
        // one such sequence after another.
        Some(b']') => {
            let ends = |at: &usize| bytes[*at] == 0x07 || bytes[*at..].starts_with(b"\x1b\\");
            let end = (2..bytes.len()).find(ends);
            end.map_or(bytes.len(), |at| at + if bytes[at] == 0x07 { 1 } else { 2 })
        }
        _ => final_byte(past(1, |byte| (0x20..=0x2f).contains(byte)), 0x30..=0x7e),
    }
}

#[cfg(test)]
mod tests {
    use super::super::MAX_DETAIL_BYTES;
    use super::*;

    #[test]
    fn a_terminal_s_sequences_and_controls_are_no_words() {
        let said = "\u{1b}[1;31mquota\u{1b}[0m exhausted\r\n\u{7}line\ttwo\u{1b}]0;title\u{7} \
                    three\u{1b}]2;t\u{1b}\\ four\u{1b}(B\u{7f}\u{9b}\u{85}";
        let expected = "quota exhausted\nline\ttwo three four";
        assert_eq!(
            reason("It failed", said, 2_048),
            format!("It failed: {expected}")
        );
        // Each ends where it first does, whatever follows.
        for (said, expected) in [
            ("\u{1b}]\u{7}a\u{1b}\\b", "ab"),
            ("\u{1b}]t\u{1b}\\a\u{7}b", "ab"),
            ("\u{1b}]\u{1b}]\u{7}a", "a"),
            ("\u{1b}]é\u{7}é", "é"),
        ] {
            assert_eq!(plain(said), expected, "{said:?}");
        }
        // A sequence that does not end takes the rest with it.
        for unended in [
            "a\u{1b}",
            "a\u{1b}[",
            "a\u{1b}[1;",
            "a\u{1b}]title é",
            "a\u{1b}(",
        ] {
            assert_eq!(plain(unended), "a", "{unended:?}");
        }
    }

    /// What a home masked and holds to the bound again keeps the driver's
    /// kind and the last thing the program said.
    #[test]
    fn a_sentence_passed_on_is_cut_as_its_driver_cuts_it() {
        let short = "It failed: quota exhausted";
        assert_eq!(held(short, MAX_DETAIL_BYTES), short);
        assert_eq!(held("It failed.", 40), "It failed.");
        let long = format!("It failed: starting\n{}quota exhausted", "é é\n".repeat(20));
        let cut = held(&long, 60);
        assert!(cut.len() <= 60, "{cut}");
        assert!(cut.starts_with("It failed: …\né é\n"), "{cut}");
        assert!(cut.ends_with("\né é\nquota exhausted"), "{cut}");
        // One of no kind loses its start as words do.
        assert_eq!(held("first line\nsecond line", 20), "…\nsecond line");
        let kindless = "é".repeat(40);
        for bound in 20..60 {
            for sentence in [short, &long, &kindless] {
                let cut = held(sentence, bound);
                assert!(cut.len() <= bound, "{bound}: {cut}");
            }
        }
    }

    /// Wherever the bound falls, what is left of a credential's value still
    /// follows its head.
    #[test]
    fn no_cut_keeps_a_credential_s_value_without_its_head() {
        for carrier in [
            "Cookie: ",
            "Authorization: ",
            "Authorization: Bearer\n  ",
            "Bearer ",
        ] {
            for bound in 30..160 {
                let words = format!("starting\n{carrier}SAMPLE-ONLY-123 {}", "x".repeat(60));
                let cut = reason("It failed", &words, bound);
                assert!(cut.len() <= bound, "{bound}: {cut}");
                if let Some(at) = cut.find("SAMPLE") {
                    let head = carrier.split_whitespace().next().unwrap_or_default();
                    assert!(cut[..at].contains(head), "{bound}: {cut}");
                }
            }
        }
    }
}
