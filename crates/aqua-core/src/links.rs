// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links of a text, as a page draws each where it stands
//! (`contracts/vectors/prose_links.json`): the one reader of them here.
//!
//! A word is a run of the text between Unicode's white space. It loses the
//! punctuation that opens it, is cut at its first backslash, and loses the
//! punctuation that ends it. It is a link when what is left begins `http://`
//! or `https://`, names a host and names no user.

const OPENS: &[char] = &['(', '[', '<', '"', '\''];
const ENDS: &[char] = &['.', ',', ';', ':', '!', '?', ')', ']', '>', '"', '\''];

/// Every link of `text`, in order, as the text spells it.
pub fn links(text: &str) -> impl Iterator<Item = &str> {
    text.split_whitespace().filter_map(|word| {
        let word = word.trim_start_matches(OPENS);
        let word = word.split('\\').next().unwrap_or_default();
        let word = word.trim_end_matches(ENDS);
        is_link(word).then_some(word)
    })
}

fn is_link(word: &str) -> bool {
    let after = ["https://", "http://"].into_iter().find_map(|scheme| {
        let (begins, rest) = word.split_at_checked(scheme.len())?;
        begins.eq_ignore_ascii_case(scheme).then_some(rest)
    });
    let Some(after) = after else {
        return false;
    };
    let named = after.split(['/', '?', '#']).next().unwrap_or_default();
    let port = match named.strip_prefix('[') {
        // An address of IPv6, in its brackets.
        Some(address) => address.split_once(']').map(|(_, port)| port),
        None => {
            let end = named.find([':', '[', ']', '@']).unwrap_or(named.len());
            (end > 0).then(|| &named[end..])
        }
    };
    port.is_some_and(|port| {
        let digits = port.strip_prefix(':').unwrap_or(port);
        (port.is_empty() || port.starts_with(':')) && digits.bytes().all(|b| b.is_ascii_digit())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use prima::json::{MAX_VALUES, Value, read_carried};

    #[test]
    fn every_text_has_the_links_a_page_finds_in_it() {
        let texts = include_bytes!("../../../contracts/vectors/prose_links.json");
        let read = read_carried(texts, MAX_VALUES);
        let read = read.unwrap();
        let texts = read.get("texts").and_then(Value::as_list).unwrap();
        assert!(!texts.is_empty());
        for row in texts {
            let of = |name| row.get(name).and_then(Value::as_text);
            let text = of("text").unwrap();
            let expected = row.get("links").and_then(Value::as_list).unwrap();
            // Each at its place, which is counted in UTF-16.
            let units: Vec<u16> = text.encode_utf16().collect();
            let expected: Vec<String> = expected
                .iter()
                .map(|link| {
                    let at = |name| link.get(name).and_then(Value::as_integer).unwrap() as usize;
                    let url = link.get("url").and_then(Value::as_text).unwrap();
                    let there = String::from_utf16(&units[at("start")..at("end")]).unwrap();
                    assert_eq!(url, there);
                    there
                })
                .collect();
            let found: Vec<&str> = links(text).collect();
            assert_eq!(found, expected, "{}", of("why").unwrap());
        }
    }

    #[test]
    fn a_host_is_a_name_or_an_address_and_no_user() {
        for link in [
            "http://[::1]:80/a",
            "https://a:443",
            "https://a:?b",
            "http://a#b",
        ] {
            assert_eq!(links(link).collect::<Vec<_>>(), [link]);
        }
        for none in [
            "https://a:b",
            "https://[::1",
            "https://[::1]x",
            "https://u@a",
            "https://:80",
        ] {
            assert_eq!(links(none).count(), 0, "{none}");
        }
    }
}
