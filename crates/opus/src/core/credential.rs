// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Credentials in another's words, found by how they are written and not by
//! what they are: a program's sentence of why something failed can quote the
//! request it made. Whoever shows or keeps such words passes them through
//! `masked` first, and cuts them to their bound after: a cut before could
//! leave half of one nobody knows any more.
//!
//! It misses what has no such spelling. A vendor's own key that stands bare
//! in a sentence passes as it was written, unless it was disclosed here and
//! `Custody::mask` knows it.

use prima::mask::MASK;
use prima::net::is_credential;

use crate::locus::brain::reason::CUT;

/// The credentials a value alone tells: what each begins with, and how many
/// characters of base64url follow, no more and no fewer.
const SHAPES: [(&str, usize); 3] = [("cyfr_sk_", 32), ("whsec_", 32), ("cnf_", 43)];
/// A signed token: this, its payload, a dot and its signature.
const SIGNED: &str = "SFMyNTY.";
const MAX_PAYLOAD: usize = 1_024;
const SIGNATURE: usize = 43;

/// The headers whose value is a credential, whatever stands before their name and
/// before a dash, beside those that Teller lets nobody else set
/// (`prima::net::is_credential`).
const HEADERS: [&str; 3] = ["authorization", "set-cookie", "cookie"];
/// The words a credential stands after.
const SCHEMES: [&str; 2] = ["bearer", "basic"];

/// `text` with every credential masked that its spelling tells: one of a
/// shape of its own; the value of a header that carries one, with every line
/// it is folded over; the word after `Bearer` or `Basic`, whatever it is; and
/// of an address, who signs in there and each value of its query. It goes
/// through the text once for each, and what comes out is masked no further.
pub(crate) fn masked(text: &str) -> String {
    let text = shapes(text);
    let text = headers(&text);
    let text = schemes(&text);
    addresses(&text)
}

/// `text` with every mail address in it masked: a program that says why it did not
/// do something may say who is signed in to it. What only looks like one goes with
/// them, and so does one whose end was cut off. A name is a word like any other, and
/// is not known for one.
pub(crate) fn nameless(text: &str) -> String {
    let in_name = |c: char| c.is_alphanumeric() || "._%+-'".contains(c);
    let in_host = |c: char| c.is_alphanumeric() || matches!(c, '.' | '-');
    let mut out = String::with_capacity(text.len());
    let mut kept = 0;
    for (at, _) in text.match_indices('@') {
        // Of one that holds two, the first took the second with it.
        let Some(before) = text.get(kept..at) else {
            continue;
        };
        let name = before.len() - before.trim_end_matches(in_name).len();
        let after = &text[at + 1..];
        let host = after.len() - after.trim_start_matches(in_host).len();
        let is_cut = after[host..].starts_with(CUT);
        let host = after[..host].trim_end_matches(['.', '-']);
        let ends = host.rsplit_once('.').map(|(_, last)| last);
        let is_end = |last: &str| {
            last.chars().all(char::is_alphabetic) || last.to_ascii_lowercase().starts_with("xn--")
        };
        if name > 0 && (is_cut || ends.is_some_and(is_end)) {
            out.push_str(&before[..before.len() - name]);
            out.push_str(MASK);
            kept = at + 1 + host.len();
        }
    }
    out.push_str(&text[kept..]);
    out
}

const fn is_base64url(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')
}

/// Whether a word begins at `at`: the one before is over, or there is none.
fn begins_word(bytes: &[u8], at: usize) -> bool {
    let before = at.checked_sub(1).and_then(|before| bytes.get(before));
    before.is_none_or(|byte| !(byte.is_ascii_alphanumeric() || *byte == b'_'))
}

/// How many of the bytes from `at` on, `most` at the most, pass `held`.
fn run(bytes: &[u8], at: usize, most: usize, held: impl Fn(u8) -> bool) -> usize {
    let bytes = bytes.get(at..).unwrap_or_default();
    bytes.iter().take(most).take_while(|b| held(**b)).count()
}

/// The credential of a shape that begins at `at`, by its length. It is one
/// only whole: something else follows it, or another one does.
fn shape_at(text: &str, at: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let rest = &bytes[at..];
    let starts = |at: usize| {
        let rest = bytes.get(at..).unwrap_or_default();
        let shaped = SHAPES.iter().map(|(prefix, _)| *prefix);
        shaped
            .chain([SIGNED])
            .any(|prefix| rest.starts_with(prefix.as_bytes()))
    };
    let ends = |at: usize| bytes.get(at).is_none_or(|b| !is_base64url(*b)) || starts(at);
    let drawn = |at: usize, length: usize| {
        (run(bytes, at, length, is_base64url) == length && ends(at + length)).then_some(at + length)
    };
    let shaped = SHAPES.iter().find(|it| rest.starts_with(it.0.as_bytes()));
    let end = if let Some((prefix, length)) = shaped {
        drawn(at + prefix.len(), *length)?
    } else if rest.starts_with(SIGNED.as_bytes()) {
        let payload = at + SIGNED.len();
        let length = run(bytes, payload, MAX_PAYLOAD + 1, is_base64url);
        let dot = payload + length;
        let stands = (1..=MAX_PAYLOAD).contains(&length) && bytes.get(dot) == Some(&b'.');
        drawn(stands.then_some(dot + 1)?, SIGNATURE)?
    } else {
        return None;
    };
    Some(end - at)
}

fn shapes(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let (mut kept, mut at) = (0, 0);
    while at < text.len() {
        // Each begins with one of these letters, so little else is looked at.
        let may_begin = matches!(text.as_bytes()[at], b'c' | b'w' | b'S');
        match may_begin.then(|| shape_at(text, at)).flatten() {
            Some(length) => {
                out.push_str(&text[kept..at]);
                out.push_str(MASK);
                at += length;
                kept = at;
            }
            None => at += 1,
        }
    }
    out.push_str(&text[kept..]);
    out
}

/// Where the unit that goes on at `at` ends: its line, and each line after
/// it that begins with a space or a tab.
fn unit_end(bytes: &[u8], mut at: usize) -> usize {
    loop {
        at += run(bytes, at, usize::MAX, |b| !matches!(b, b'\r' | b'\n'));
        let fold = at + usize::from(bytes.get(at) == Some(&b'\r'));
        let goes_on =
            bytes.get(fold) == Some(&b'\n') && matches!(bytes.get(fold + 1), Some(b' ' | b'\t'));
        if !goes_on {
            return at;
        }
        at = fold + 1;
    }
}

fn headers(text: &str) -> String {
    let low = text.to_ascii_lowercase();
    let bytes = low.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut kept = 0;
    for (colon, _) in low.match_indices(':') {
        if colon < kept {
            continue;
        }
        // It is quoted where a request is told as JSON, which has any blank and any
        // line break around the colon.
        let before = &low[kept..colon];
        let quoted = before.trim_end().strip_suffix(['"', '\'']);
        let name = quoted.unwrap_or_else(|| before.trim_end_matches([' ', '\t']));
        let is_one = HEADERS.iter().any(|header| {
            let begins = name.strip_suffix(header).map(|before| kept + before.len());
            begins.is_some_and(|begins| begins_word(bytes, begins))
        });
        let in_name = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_');
        let word = &name[name.trim_end_matches(in_name).len()..];
        if !is_one && !is_credential(word) {
            continue;
        }
        let blank = |b: u8| b.is_ascii_whitespace() && quoted.is_some();
        let value = colon + 1 + run(bytes, colon + 1, usize::MAX, blank);
        let end = unit_end(bytes, value);
        if end > value {
            out.push_str(&text[kept..=colon]);
            out.push(' ');
            out.push_str(MASK);
            kept = end;
        }
    }
    out.push_str(&text[kept..]);
    out
}

/// Where the word after the scheme that ends at `at` begins: past spaces, on
/// its line or across one fold.
fn past_gap(bytes: &[u8], at: usize) -> Option<usize> {
    let is_blank = |b: u8| matches!(b, b' ' | b'\t');
    let blank = at + run(bytes, at, usize::MAX, is_blank);
    let fold = blank + usize::from(bytes.get(blank) == Some(&b'\r'));
    if bytes.get(fold) == Some(&b'\n') {
        let next = run(bytes, fold + 1, usize::MAX, is_blank);
        return (next > 0).then_some(fold + 1 + next);
    }
    (blank > at).then_some(blank)
}

fn schemes(text: &str) -> String {
    let low = text.to_ascii_lowercase();
    let bytes = low.as_bytes();
    let mut out = String::with_capacity(text.len());
    let (mut kept, mut at) = (0, 0);
    while at < bytes.len() {
        let scheme = SCHEMES
            .iter()
            .find(|it| bytes[at..].starts_with(it.as_bytes()) && begins_word(bytes, at));
        let word = scheme.and_then(|it| past_gap(bytes, at + it.len()));
        let length = word.map_or(0, |word| {
            run(bytes, word, usize::MAX, |b| !b.is_ascii_whitespace())
        });
        match word.filter(|_| length > 0) {
            Some(word) => {
                out.push_str(&text[kept..word]);
                out.push_str(MASK);
                at = word + length;
                kept = at;
            }
            None => at += 1,
        }
    }
    out.push_str(&text[kept..]);
    out
}

fn addresses(text: &str) -> String {
    const SLASHES: &str = "://";
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut kept = 0;
    for (slashes, _) in text.match_indices(SLASHES) {
        if slashes < kept {
            continue;
        }
        let in_scheme = |b: &&u8| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-');
        let scheme = &bytes[kept..slashes];
        let from = slashes - scheme.iter().rev().take_while(in_scheme).count();
        let begins = |at: &usize| bytes[*at].is_ascii_alphabetic() && begins_word(bytes, *at);
        let Some(begins) = (from..slashes).find(begins) else {
            continue;
        };
        let from = slashes + SLASHES.len();
        let length = run(bytes, from, usize::MAX, |b| {
            !b.is_ascii_whitespace() && !matches!(b, b'"' | b'<' | b'>')
        });
        out.push_str(&text[kept..begins]);
        address(&text[begins..from], &text[from..from + length], &mut out);
        kept = from + length;
    }
    out.push_str(&text[kept..]);
    out
}

/// Writes the address `scheme` and `rest` spell, without who signs in there
/// and without the values of its query.
fn address(scheme: &str, rest: &str, out: &mut String) {
    let host = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let signs_in = rest[..host].rfind('@');
    out.push_str(scheme);
    if signs_in.is_some() {
        out.push_str(MASK);
    }
    let rest = &rest[signs_in.unwrap_or(0)..];
    let Some((base, query)) = rest.split_once('?') else {
        return out.push_str(rest);
    };
    out.push_str(base);
    out.push('?');
    for (at, part) in query.split('&').enumerate() {
        if at > 0 {
            out.push('&');
        }
        let fragment = part.find('#').unwrap_or(part.len());
        match part[..fragment].split_once('=') {
            Some((name, value)) if !value.is_empty() => {
                out.push_str(name);
                out.push('=');
                out.push_str(MASK);
                out.push_str(&part[fragment..]);
            }
            _ => out.push_str(part),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};

    use prima::net::CREDENTIAL_HEADERS;
    use prima::placement::{Place, Placement};

    use super::*;

    fn sample(letter: char, length: usize) -> String {
        letter.to_string().repeat(length)
    }

    #[test]
    fn a_credential_of_a_shape_is_masked_whole_and_no_other_run_is() {
        let key = format!("cyfr_sk_{}", sample('a', 32));
        let hook = format!("whsec_{}", sample('b', 32));
        let confirms = format!("cnf_{}", sample('-', 43));
        let token = format!("SFMyNTY.{}.{}", sample('p', 200), sample('s', 43));
        for one in [&key, &hook, &confirms, &token] {
            assert_eq!(masked(one), MASK);
            assert_eq!(
                masked(&format!("it was {one}, or so")),
                "it was [REDACTED], or so"
            );
            // Two run together, and one inside a longer word before it.
            assert_eq!(masked(&format!("{one}{one}")), "[REDACTED][REDACTED]");
        }
        for not_one in [
            &key[..key.len() - 1],
            &format!("{key}a"),
            &format!("whsec_{}!{}", sample('b', 16), sample('b', 15)),
            &format!("SFMyNTY..{}", sample('s', 43)),
            &format!(
                "SFMyNTY.{}.{}",
                sample('p', MAX_PAYLOAD + 1),
                sample('s', 43)
            ),
            "cyfr_sk_",
        ] {
            assert_eq!(masked(not_one), *not_one);
        }
    }

    #[test]
    fn nobody_is_named_by_their_mail_address() {
        for (said, shown) in [
            ("as bob@example.com.", "as [REDACTED]."),
            ("<o'b.x+y@a-b.example.co.uk>, c", "<[REDACTED]>, c"),
            ("a@b.com,c@d.org", "[REDACTED],[REDACTED]"),
            ("é@bücher.example's", "[REDACTED]'s"),
            ("bob@example.XN--P1AI.", "[REDACTED]."),
            ("It is bob@exam…", "It is [REDACTED]…"),
            ("It is bob@…", "It is [REDACTED]…"),
            // None of these is one: a version, a handle and a place.
            ("sonnet@20250101", "sonnet@20250101"),
            ("x@1.2", "x@1.2"),
            ("@bob at home.example", "@bob at home.example"),
            (
                "https://[REDACTED]@a.example/",
                "https://[REDACTED]@a.example/",
            ),
            ("a @ b.com @", "a @ b.com @"),
        ] {
            assert_eq!(nameless(said), shown, "{said:?}");
        }
    }

    /// Wherever a key is put in a request by what ships here, and in the other headers
    /// that commonly carry one: a line that tells of it tells nobody the key.
    #[test]
    fn a_header_that_carries_a_key_tells_nobody_its_value() {
        use crate::ops::program::Provider;
        let mut names: Vec<String> = ["api-key", "x-goog-api-key", "proxy-authorization"]
            .into_iter()
            .chain(CREDENTIAL_HEADERS)
            .map(str::to_owned)
            .collect();
        let header_of = |placement: &Placement| match placement.place() {
            Place::Header { name, .. } => name.to_owned(),
            Place::Query { .. } | Place::Path { .. } => panic!("a provider reads it in a header"),
        };
        for provider in [Provider::Anthropic, Provider::Openai, Provider::Xai] {
            // Another one is another line here.
            match provider {
                Provider::Anthropic | Provider::Openai | Provider::Xai => {}
            }
            names.push(header_of(&provider.placed()));
        }
        // Of each reagent that ships, as its manifest has it.
        let seed = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed/entries/local/r");
        let folders = |of: &Path| -> Vec<PathBuf> {
            let all = std::fs::read_dir(of).unwrap();
            all.map(|it| it.unwrap().path()).collect()
        };
        let mut shipped = 0;
        for version in folders(&seed).iter().flat_map(|entry| folders(entry)) {
            let manifest = std::fs::read(version.join("cyfr-manifest.json")).unwrap();
            let manifest: serde_json::Value = serde_json::from_slice(&manifest).unwrap();
            for need in manifest["needs"]
                .as_object()
                .into_iter()
                .flat_map(|it| it.values())
            {
                if need["attach"]["in"] == "header" {
                    shipped += 1;
                    names.push(need["attach"]["name"].as_str().unwrap().to_owned());
                }
            }
        }
        assert!(shipped >= 3, "{names:?}");
        for name in names {
            for line in [
                format!("{name}: fixture-only"),
                format!("{}:fixture-only", name.to_ascii_uppercase()),
                format!("It sent {name}: fixture-only and failed"),
                format!("curl -H '{name}: fixture-only'"),
                format!(r#"{{"{name}": "fixture-only"}}"#),
                format!("{{\n\"{name}\":\n\"fixture-only\"\n}}"),
                format!("{{\r\n\"{name}\"\r\n :\r\n\r\n\t\"fixture-only\",\r\n\"model\": \"m\"}}"),
                format!("'{name}' :\n\n'fixture-only'"),
                format!("{name}:\n  fixture-only"),
            ] {
                let masked = masked(&line);
                assert!(!masked.contains("fixture"), "{line:?}: {masked}");
                assert!(masked.contains(MASK), "{line:?}: {masked}");
            }
        }
    }

    #[test]
    fn a_header_s_value_goes_with_all_it_is_folded_over() {
        for (said, shown) in [
            ("Authorization: Bearer abc", "Authorization: [REDACTED]"),
            (
                "proxy-authorization : x y z\nnext",
                "proxy-authorization : [REDACTED]\nnext",
            ),
            (
                "SET-COOKIE:\ta=b; c\r\n more\r\n\tand\r\nHost: h",
                "SET-COOKIE: [REDACTED]\r\nHost: h",
            ),
            ("said: cookie: a\n\nb", "said: cookie: [REDACTED]\n\nb"),
            // None of these is such a header.
            ("My_authorization: x", "My_authorization: x"),
            ("Cookies: 3", "Cookies: 3"),
            ("Cookie:", "Cookie:"),
            ("Cookie:\nx", "Cookie:\nx"),
        ] {
            assert_eq!(masked(said), shown, "{said:?}");
        }
    }

    #[test]
    fn the_word_after_a_scheme_goes_whatever_it_is() {
        for (said, shown) in [
            ("used Bearer é-1/2+3= twice", "used Bearer [REDACTED] twice"),
            ("BASIC\tdXNlcg==", "BASIC\t[REDACTED]"),
            ("bearer\r\n  abc def", "bearer\r\n  [REDACTED] def"),
            ("Basic authentication", "Basic [REDACTED]"),
            ("a forbearer said", "a forbearer said"),
            ("bearer\nabc", "bearer\nabc"),
            ("bearer ", "bearer "),
        ] {
            assert_eq!(masked(said), shown, "{said:?}");
        }
    }

    #[test]
    fn an_address_shows_where_it_goes_and_not_with_what() {
        for (said, shown) in [
            (
                "GET https://me:pw@a.example/x?key=1&empty=&flag#at failed",
                "GET https://[REDACTED]@a.example/x?key=[REDACTED]&empty=&flag#at failed",
            ),
            (
                "at \"wss://a@b@c.example\"",
                "at \"wss://[REDACTED]@c.example\"",
            ),
            (
                "(http://a.example/@x?a=b=c)",
                "(http://a.example/@x?a=[REDACTED]",
            ),
            ("1http://a?b=c", "1http://a?b=c"),
            ("://nowhere?a=b", "://nowhere?a=b"),
        ] {
            assert_eq!(masked(said), shown, "{said:?}");
        }
    }

    /// What was masked is masked no further, and a long text of nothing but
    /// beginnings costs no more than its length.
    #[test]
    fn what_is_masked_stays_as_it_is() {
        for text in [
            "Cookie: a\nBearer b https://c@d?e=f",
            "Authorization: x",
            "é ü \u{2028} plain",
        ] {
            let once = masked(text);
            assert_eq!(masked(&once), once);
        }
        for piece in [
            "cyfr_sk_",
            "SFMyNTY.a",
            "bearer ",
            "a:",
            "a://",
            "cookie",
            " \t",
        ] {
            let long = piece.repeat((1 << 20) / piece.len());
            assert!(masked(&long).len() <= long.len() * 4, "{piece}");
        }
    }
}
