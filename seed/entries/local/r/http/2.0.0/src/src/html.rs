// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading a page's HTML: its links, title, metadata and text.
//!
//! Every position is a byte offset into the page. The ASCII-lowercased
//! copy a search runs on has the same byte offsets as the page, and each
//! slice starts or ends at an ASCII byte (`<`, `>`, `=`, a quote), so
//! every slice falls on a character boundary.

/// The `<base href>` the page names, resolved against `url`, or `url`.
pub fn base_url(html: &str, url: &str) -> String {
    let lower = html.to_ascii_lowercase();
    if let Some(pos) = lower.find("<base")
        && let Some(end) = lower[pos..].find('>')
        && let Some(href) = attribute(&html[pos..=pos + end], "href")
    {
        let href = href.trim();
        if !href.is_empty() {
            return resolve_url(url, href);
        }
    }
    url.to_string()
}

/// The page's links in page order, at most `max`, without `javascript:`,
/// `mailto:`, `tel:`, fragment-only and empty ones.
pub fn links(html: &str, base: &str, max: usize) -> Vec<(String, String)> {
    let lower = html.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut links = Vec::new();
    let mut i = 0;
    while i < bytes.len() && links.len() < max {
        let opens_a = bytes[i] == b'<'
            && bytes.get(i + 1) == Some(&b'a')
            && bytes
                .get(i + 2)
                .is_some_and(|b| b.is_ascii_whitespace() || *b == b'>');
        let Some(end) = opens_a.then(|| lower[i + 1..].find('>')).flatten() else {
            i += 1;
            continue;
        };
        let tag_end = i + 1 + end;
        if let Some(href) = attribute(&html[i..=tag_end], "href") {
            let text_start = tag_end + 1;
            let inner = match lower[text_start..].find("</a") {
                Some(close) => strip_tags(&html[text_start..text_start + close])
                    .trim()
                    .to_string(),
                None => String::new(),
            };
            let href = href.trim();
            let href_lower = href.to_ascii_lowercase();
            let skipped = ["javascript:", "mailto:", "tel:"]
                .iter()
                .any(|scheme| href_lower.starts_with(scheme))
                || href.starts_with('#')
                || href.is_empty();
            if !skipped {
                links.push((
                    resolve_url(base, href),
                    collapse_spaces(&decode_text(&inner)),
                ));
            }
        }
        i = tag_end + 1;
    }
    links
}

/// The value of an attribute in a tag, matched where whitespace precedes
/// its name, so `data-href` is not `href`.
pub fn attribute(tag: &str, name: &str) -> Option<String> {
    let lower = tag.to_ascii_lowercase();
    let search = format!("{name}=");
    let mut from = 0;
    while let Some(rel) = lower[from..].find(&search) {
        let pos = from + rel;
        if pos == 0 || lower.as_bytes()[pos - 1].is_ascii_whitespace() {
            let rest = &tag[pos + search.len()..];
            return match rest.chars().next()? {
                quote @ ('"' | '\'') => {
                    let end = rest[1..].find(quote)?;
                    Some(rest[1..1 + end].to_string())
                }
                _ => {
                    let end = rest
                        .find(|c: char| c.is_whitespace() || c == '>')
                        .unwrap_or(rest.len());
                    Some(rest[..end].to_string())
                }
            };
        }
        from = pos + 1;
    }
    None
}

pub fn strip_tags(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut in_tag = false;
    for c in html.chars() {
        match c {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

/// Resolve a link against a base URL: absolute, protocol-relative,
/// absolute-path and relative-path links, with dot segments removed.
pub fn resolve_url(base: &str, href: &str) -> String {
    if href.starts_with("http://") || href.starts_with("https://") {
        return href.to_string();
    }
    if href.starts_with("//") {
        let scheme = if base.starts_with("https") {
            "https:"
        } else {
            "http:"
        };
        return format!("{scheme}{href}");
    }
    let (origin, base_path) = split_url(base);
    let path = if href.starts_with('/') {
        href.to_string()
    } else {
        let parent = base_path
            .rfind('/')
            .map_or("/", |slash| &base_path[..=slash]);
        format!("{parent}{href}")
    };
    format!("{origin}{}", normalize_path(&path))
}

/// Remove dot segments from a path (RFC 3986 §5.2.4), keeping its query
/// or fragment as it is.
fn normalize_path(path: &str) -> String {
    let cut = path
        .find('?')
        .or_else(|| path.find('#'))
        .unwrap_or(path.len());
    let (path_part, suffix) = path.split_at(cut);
    let mut segments: Vec<&str> = Vec::new();
    for segment in path_part.split('/') {
        match segment {
            "." => {}
            ".." => {
                segments.pop();
            }
            s => segments.push(s),
        }
    }
    let joined = segments.join("/");
    if joined.starts_with('/') {
        format!("{joined}{suffix}")
    } else {
        format!("/{joined}{suffix}")
    }
}

/// A URL as its `scheme://host[:port]` and its path.
fn split_url(url: &str) -> (&str, &str) {
    match url.find("://") {
        Some(scheme_end) => match url[scheme_end + 3..].find('/') {
            Some(slash) => url.split_at(scheme_end + 3 + slash),
            None => (url, "/"),
        },
        None => (url, "/"),
    }
}

pub fn title(html: &str) -> String {
    let lower = html.to_ascii_lowercase();
    if let Some(start) = lower.find("<title")
        && let Some(open_end) = lower[start..].find('>')
    {
        let from = start + open_end + 1;
        if let Some(len) = lower[from..].find("</title") {
            return decode_text(&html[from..from + len]).trim().to_string();
        }
    }
    String::new()
}

/// Each tag named `name` (`meta`, `link`), as the tag and its lowercased
/// copy, in page order.
fn tags<'a>(html: &'a str, lower: &'a str, name: &str) -> Vec<(&'a str, &'a str)> {
    let open = format!("<{name}");
    let mut found = Vec::new();
    let mut from = 0;
    while let Some(rel) = lower[from..].find(&open) {
        let pos = from + rel;
        let Some(end) = lower[pos..].find('>') else {
            break;
        };
        found.push((&html[pos..=pos + end], &lower[pos..=pos + end]));
        from = pos + end + 1;
    }
    found
}

/// The content of the first `<meta name="description">`.
pub fn description(html: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    tags(html, &lower, "meta")
        .into_iter()
        .find_map(|(tag, tag_lower)| {
            (attribute(tag_lower, "name")? == "description")
                .then(|| attribute(tag, "content").map(|c| decode_text(&c)))
                .flatten()
        })
}

/// The href of the first `<link rel="canonical">`.
pub fn canonical(html: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    tags(html, &lower, "link")
        .into_iter()
        .find_map(|(tag, tag_lower)| {
            (attribute(tag_lower, "rel")? == "canonical")
                .then(|| attribute(tag, "href").map(|h| decode_text(&h)))
                .flatten()
        })
}

/// Every `<meta property="og:…" content>`, as its property's lowercased
/// name and its content, in page order.
pub fn open_graph(html: &str) -> Vec<(String, String)> {
    let lower = html.to_ascii_lowercase();
    tags(html, &lower, "meta")
        .into_iter()
        .filter_map(|(tag, tag_lower)| {
            let property = attribute(tag_lower, "property")?;
            if !property.starts_with("og:") {
                return None;
            }
            Some((property, decode_text(&attribute(tag, "content")?)))
        })
        .collect()
}

/// Decode the HTML entities in a text: numeric ones, and the named ones
/// of the table below.
pub fn decode_text(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp..];
        match decode_entity(rest) {
            Some((decoded, len)) => {
                out.push_str(&decoded);
                rest = &rest[len..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

/// The entity `text` starts with, its `;` within the 11 characters after
/// the `&`, and the bytes it takes.
fn decode_entity(text: &str) -> Option<(String, usize)> {
    let (semi, _) = text
        .char_indices()
        .skip(1)
        .take(11)
        .find(|(_, c)| *c == ';')?;
    let entity = &text[1..semi];
    if let Some(number) = entity.strip_prefix('#') {
        let code = match number.strip_prefix(['x', 'X']) {
            Some(hex) => u32::from_str_radix(hex, 16).ok()?,
            None => number.parse().ok()?,
        };
        return Some((char::from_u32(code)?.to_string(), semi + 1));
    }
    let decoded = match entity {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" => "\"",
        "apos" => "'",
        "nbsp" => " ",
        "ndash" => "\u{2013}",
        "mdash" => "\u{2014}",
        "lsquo" => "\u{2018}",
        "rsquo" => "\u{2019}",
        "ldquo" => "\u{201C}",
        "rdquo" => "\u{201D}",
        "bull" => "\u{2022}",
        "hellip" => "\u{2026}",
        "copy" => "\u{00A9}",
        "reg" => "\u{00AE}",
        "trade" => "\u{2122}",
        "deg" => "\u{00B0}",
        "plusmn" => "\u{00B1}",
        "times" => "\u{00D7}",
        "divide" => "\u{00F7}",
        "laquo" => "\u{00AB}",
        "raquo" => "\u{00BB}",
        "cent" => "\u{00A2}",
        "pound" => "\u{00A3}",
        "yen" => "\u{00A5}",
        "euro" => "\u{20AC}",
        "para" => "\u{00B6}",
        "sect" => "\u{00A7}",
        "rarr" => "\u{2192}",
        "larr" => "\u{2190}",
        _ => return None,
    };
    Some((decoded.to_string(), semi + 1))
}

/// Collapse runs of spaces, tabs and carriage returns to one space, with
/// none leading or trailing.
fn collapse_spaces(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut prev_space = false;
    for c in line.chars() {
        if matches!(c, ' ' | '\t' | '\r') {
            if !prev_space && !out.is_empty() {
                out.push(' ');
            }
            prev_space = true;
        } else {
            prev_space = false;
            out.push(c);
        }
    }
    out.truncate(out.trim_end().len());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pairs(list: &[(&str, &str)]) -> Vec<(String, String)> {
        list.iter()
            .map(|(a, b)| (a.to_string(), b.to_string()))
            .collect()
    }

    #[test]
    fn links_resolve_filter_and_stop_at_max() {
        let page = r##"<p>Grüße — ünïcödé</p>
            <a href="/abs">Abs</a>
            <A HREF='rel/../x/./y?q=1'>Rel  &amp;   <b>bold</b></A>
            <a data-href="no" href="//cdn.example/z">Proto</a>
            <a href="https://other.example/">Other</a>
            <a href="javascript:void(0)">J</a><a href="mailto:a@b">M</a>
            <a href="tel:1">T</a><a href="#top">F</a><a href="">E</a><a name="n">N</a>
            <abbr href="/not-a-link">no</abbr>"##;
        let base = base_url(page, "https://example.com/dir/page.html");
        assert_eq!(
            links(page, &base, 500),
            pairs(&[
                ("https://example.com/abs", "Abs"),
                ("https://example.com/dir/x/y?q=1", "Rel & bold"),
                ("https://cdn.example/z", "Proto"),
                ("https://other.example/", "Other"),
            ])
        );
        assert_eq!(links(page, &base, 2).len(), 2);
        assert!(links(page, &base, 0).is_empty());
    }

    #[test]
    fn base_href_moves_relative_links() {
        let page = r#"<head><base href="/root/sub/"></head><a href="a/../b">B</a>"#;
        let base = base_url(page, "http://h.example:8080/x/y");
        assert_eq!(base, "http://h.example:8080/root/sub/");
        assert_eq!(
            links(page, &base, 10),
            pairs(&[("http://h.example:8080/root/sub/b", "B")])
        );
        assert_eq!(
            resolve_url("https://h.example", "../../a"),
            "https://h.example/a"
        );
    }

    #[test]
    fn metadata_reads_past_non_ascii_text() {
        // Multi-byte text before each tag: a char index used as a byte
        // offset would land inside these tags.
        let page = r#"<html><head><title> Café &amp; Crème </title>
            <meta charset="utf-8"><p>日本語のテキスト日本語のテキスト</p>
            <meta name="Description" content="Ünïcode &quot;desc&quot;">
            <link rel="stylesheet" href="/s.css"><link rel="canonical" href="https://e.example/c?a=1&amp;b=2">
            <meta property="og:title" content="One"><meta property="og:image" content="/i.png">
            <meta property="og:title" content="Two"><meta property="twitter:card" content="x">"#;
        assert_eq!(title(page), "Café & Crème");
        assert_eq!(description(page).as_deref(), Some("Ünïcode \"desc\""));
        assert_eq!(
            canonical(page).as_deref(),
            Some("https://e.example/c?a=1&b=2")
        );
        assert_eq!(
            open_graph(page),
            pairs(&[
                ("og:title", "One"),
                ("og:image", "/i.png"),
                ("og:title", "Two")
            ])
        );
        assert_eq!(description("<p>none</p>"), None);
        assert_eq!(canonical("<link rel=icon href=/f>"), None);
        assert_eq!(title("<p>no title</p>"), "");
    }

    #[test]
    fn entities_decode_and_unknown_ones_stay() {
        assert_eq!(
            decode_text("a &lt;b&gt; &#65;&#x42;&#X43; &euro;"),
            "a <b> ABC €"
        );
        assert_eq!(
            decode_text("&unknown; & &amp &#xD800; é&amp;"),
            "&unknown; & &amp &#xD800; é&"
        );
        assert_eq!(decode_text("&verylongentityname;"), "&verylongentityname;");
    }

    #[test]
    fn attributes_match_whole_names_and_quotes() {
        assert_eq!(
            attribute(r#"<a data-href="x" href='y'>"#, "href").as_deref(),
            Some("y")
        );
        assert_eq!(
            attribute("<a href=plain>", "href").as_deref(),
            Some("plain")
        );
        assert_eq!(attribute(r#"<a href="open>"#, "href"), None);
        assert_eq!(attribute("<a>", "href"), None);
    }
}
