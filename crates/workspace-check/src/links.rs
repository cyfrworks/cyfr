// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links of the documents that stand beside V2's code: each leads to a
//! file that is there, and to a heading that file has.

use std::collections::BTreeSet;
use std::path::Path;

/// Where they are. Those of the root are the released product's.
const FOLDERS: [&str; 4] = ["contracts", "crates", "deploy/v2", "web/prism"];

const MADE: [&str; 4] = ["target", "node_modules", "dist", "data"];

pub fn broken(root: &Path) -> Result<Vec<String>, String> {
    let mut documents = Vec::new();
    for folder in FOLDERS {
        found(root, folder, &mut documents)?;
    }
    if documents.is_empty() {
        return Err("no document was found, so no link was read".to_owned());
    }
    let mut broken = Vec::new();
    for path in documents {
        let text =
            std::fs::read_to_string(root.join(&path)).map_err(|why| format!("{path}: {why}"))?;
        for link in links(&text) {
            if let Some(why) = wrong(root, &path, &text, &link) {
                broken.push(format!("{path} links to {link}, {why}"));
            }
        }
        for name in undefined(&text) {
            broken.push(format!(
                "{path} links by [{name}], which it does not define"
            ));
        }
    }
    Ok(broken)
}

fn found(root: &Path, folder: &str, documents: &mut Vec<String>) -> Result<(), String> {
    let wrong = |why| format!("{folder}: {why}");
    let entries = match std::fs::read_dir(root.join(folder)) {
        Ok(entries) => entries,
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(why) => return Err(wrong(why)),
    };
    for entry in entries {
        let entry = entry.map_err(wrong)?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = format!("{folder}/{name}");
        let kind = entry.file_type().map_err(wrong)?;
        if kind.is_dir() && !MADE.contains(&&*name) {
            found(root, &path, documents)?;
        } else if kind.is_file() && name.ends_with(".md") {
            documents.push(path);
        }
    }
    Ok(())
}

/// The lines of `text` that are no code.
fn prose(text: &str) -> impl Iterator<Item = &str> {
    let mut fenced = false;
    text.lines().filter(move |line| {
        let fence = line.trim_start().starts_with("```");
        fenced ^= fence;
        !fenced && !fence
    })
}

/// `line` with an `x` for each byte of the code in it.
fn without_code(line: &str) -> String {
    let parts = line.split('`').enumerate();
    let parts = parts.map(|(at, part)| match at % 2 {
        0 => part.to_owned(),
        _ => "x".repeat(part.len()),
    });
    parts.collect::<Vec<_>>().join("`")
}

/// The target `text` begins with: to its closing bracket when it has some,
/// and otherwise to a space or to what closes the link.
fn target(text: &str) -> &str {
    if let Some(rest) = text.strip_prefix('<') {
        return rest.split('>').next().unwrap_or(rest);
    }
    text.split([')', ' ', '\t']).next().unwrap_or(text)
}

/// A name as links and definitions are matched by it.
fn named(text: &str) -> String {
    let words: Vec<&str> = text.split_whitespace().collect();
    words.join(" ").to_lowercase()
}

/// A line's own definition, `[name]: target`, which no footnote is.
fn definition(line: &str) -> Option<(String, &str)> {
    let start = line.trim_start();
    let bare = without_code(start);
    if line.len() - start.len() > 3 || !bare.starts_with('[') || bare.starts_with("[^") {
        return None;
    }
    let end = bare.find("]:")?;
    let target = target(start[end + 2..].trim_start());
    (!target.is_empty()).then(|| (named(&start[1..end]), target))
}

/// Where each link of `text` leads: `[words](target)`, and the target of
/// each `[name]: target`, which is where every `[words][name]`, `[name][]`
/// and `[name]` leads.
fn links(text: &str) -> Vec<String> {
    let mut links = Vec::new();
    for line in prose(text) {
        if let Some((_, target)) = definition(line) {
            links.push(target.to_owned());
            continue;
        }
        for (at, _) in without_code(line).match_indices("](") {
            links.push(target(&line[at + 2..]).to_owned());
        }
    }
    links
}

/// The names `text` links by, in `[words][name]` and `[name][]`, and nowhere
/// defines. `[name]` alone is a link only when it is defined, and words in
/// brackets otherwise.
fn undefined(text: &str) -> Vec<String> {
    let defined: BTreeSet<String> = prose(text)
        .filter_map(|line| Some(definition(line)?.0))
        .collect();
    let mut undefined = Vec::new();
    for line in prose(text).filter(|line| definition(line).is_none()) {
        let bare = without_code(line);
        for (at, _) in bare.match_indices("][") {
            let Some(end) = bare[at + 2..].find(']') else {
                continue;
            };
            let words = bare[..at].rfind('[').map(|from| &line[from + 1..at]);
            let name = match &line[at + 2..at + 2 + end] {
                "" => words.unwrap_or_default(),
                name => name,
            };
            if !defined.contains(&named(name)) {
                undefined.push(name.to_owned());
            }
        }
    }
    undefined
}

/// Why the `link` of the document at `path`, whose text is `text`, is broken.
fn wrong(root: &Path, path: &str, text: &str, link: &str) -> Option<String> {
    // Another machine's is not asked for here.
    if link.contains("://") || link.starts_with("mailto:") {
        return None;
    }
    let (target, heading) = link.split_once('#').unwrap_or((link, ""));
    let folder = path.rsplit_once('/').map_or("", |(folder, _)| folder);
    let at = root.join(folder).join(target);
    if !target.is_empty() && !at.exists() {
        return Some("which is not there".to_owned());
    }
    if heading.is_empty() {
        return None;
    }
    let there = if target.is_empty() {
        headings(text)
    } else {
        headings(&std::fs::read_to_string(&at).unwrap_or_default())
    };
    (!there.contains(heading)).then(|| "a heading it does not have".to_owned())
}

/// The headings of `text`, as GitHub names them in an address.
fn headings(text: &str) -> BTreeSet<String> {
    let mut named = BTreeSet::new();
    for line in prose(text) {
        let words = line.trim_start_matches('#');
        if words.len() == line.len() || !words.starts_with(' ') {
            continue;
        }
        let kept = |it: char| it.is_alphanumeric() || " -_".contains(it);
        let name: String = words
            .trim()
            .to_lowercase()
            .chars()
            .filter(|it| kept(*it))
            .collect();
        let name = name.replace(' ', "-");
        let again = (1..).map(|count| format!("{name}-{count}"));
        let free = std::iter::once(name.clone()).chain(again);
        let free = free.into_iter().find(|it| !named.contains(it));
        named.extend(free);
    }
    named
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    fn of(text: &str) -> Vec<String> {
        let scratch = Scratch::new("links");
        scratch.write("crates/arca/README.md", text);
        scratch.write("crates/arca/src/lib.rs", "");
        scratch.write(
            "web/prism/README.md",
            "# Prism\n## What it *is*, `now`\n## Twice\n## Twice\n```\n# Not one\n```\n",
        );
        broken(&scratch.0).unwrap()
    }

    #[test]
    fn a_link_leads_to_what_is_there() {
        for text in [
            "[a](src/lib.rs) and [b](../../web/prism/README.md#prism)",
            "[a](../../web/prism/README.md#what-it-is-now)",
            "[a](../../web/prism/README.md#twice-1)",
            "# Here\n[a](#here)",
            "[a](https://example.org/x#y)",
            "`[a](gone)`",
            "```\n[a](gone)\n```",
            "[a][L], [l][] and [l]\n\n[l]: src/lib.rs",
            "[a][the  Kernel]\n\n  [The kernel]: <../../web/prism/README.md#prism> \"Prism\"",
            "[`a`][]\n\n[`a`]: src/lib.rs",
            "[a]: https://example.org/x",
            "- [ ] to do, and [these words]",
            "Said[^1].\n\n[^1]: gone",
            "`[a][gone]`",
            "```\n[a][gone]\n[b]: gone\n```",
        ] {
            assert_eq!(of(text), [] as [String; 0], "{text}");
        }
    }

    #[test]
    fn a_link_to_nothing_is_refused() {
        for (link, why) in [
            ("gone.md", "which is not there"),
            (
                "../../web/prism/README.md#gone",
                "a heading it does not have",
            ),
            (
                "../../web/prism/README.md#not-one",
                "a heading it does not have",
            ),
            (
                "../../web/prism/README.md#twice-2",
                "a heading it does not have",
            ),
            ("#gone", "a heading it does not have"),
        ] {
            assert_eq!(
                of(&format!("See [`this`]({link}).")),
                [format!("crates/arca/README.md links to {link}, {why}")]
            );
        }
    }

    #[test]
    fn a_link_by_a_name_is_followed_too() {
        for (text, link) in [
            ("[a][b]\n\n[b]: gone.md", "gone.md"),
            ("[b][]\n\n[b]: gone.md \"A title\"", "gone.md"),
            ("[b]\n\n[b]: <gone away.md>", "gone away.md"),
            ("[`b`]\n\n   [`b`]:   gone.md", "gone.md"),
            ("[a](<gone away.md>)", "gone away.md"),
        ] {
            let said = format!("crates/arca/README.md links to {link}, which is not there");
            assert_eq!(of(text), [said], "{text}");
        }
        assert_eq!(
            of("[a][b]\n\n[b]: #gone"),
            ["crates/arca/README.md links to #gone, a heading it does not have"]
        );
        for (text, name) in [
            ("See [a][gone].", "gone"),
            ("See [Gone][].", "Gone"),
            ("See [a][`gone`].\n\n[other]: src/lib.rs", "`gone`"),
        ] {
            let said = format!("crates/arca/README.md links by [{name}], which it does not define");
            assert_eq!(of(text), [said], "{text}");
        }
    }

    #[test]
    fn no_document_at_all_is_an_error() {
        let scratch = Scratch::new("no-links");
        assert!(broken(&scratch.0).unwrap_err().contains("no document"));
    }
}
