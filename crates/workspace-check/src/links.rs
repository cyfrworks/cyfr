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

/// Where each link of `text` leads, in the form `[words](target)`.
fn links(text: &str) -> Vec<String> {
    let mut links = Vec::new();
    for line in prose(text) {
        // What is between backquotes is code.
        let said: String = line.split('`').step_by(2).collect::<Vec<_>>().join("_");
        for (at, _) in said.match_indices("](") {
            let rest = &said[at + 2..];
            let end = rest.find([')', ' ']).unwrap_or(rest.len());
            links.push(rest[..end].to_owned());
        }
    }
    links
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
    fn no_document_at_all_is_an_error() {
        let scratch = Scratch::new("no-links");
        assert!(broken(&scratch.0).unwrap_err().contains("no document"));
    }
}
