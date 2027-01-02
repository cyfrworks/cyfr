// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The links of the documents that stand in the repository: each leads to a
//! file that is there, and to a heading that file has.

use std::collections::BTreeSet;
use std::path::Path;

/// Where they are, and those that stand by themselves.
const FOLDERS: [&str; 4] = ["architecture", "contracts", "crates", "web/prism"];
const PAPERS: [&str; 3] = ["CONTRIBUTING.md", "FAIR_SOURCE.md", "README.md"];
/// Where each version of the scroll that says how CYFR is used is, and the guide
/// in it that links to what stands here.
const SCROLL: &str = "seed/entries/local/s/cyfr";
const GUIDE: &str = "skills/builder/references/reagent-guide.md";

const MADE: [&str; 4] = ["target", "node_modules", "dist", "data"];

pub fn broken(root: &Path) -> Result<Vec<String>, String> {
    let mut documents = Vec::new();
    for folder in FOLDERS {
        found(root, folder, &mut documents)?;
    }
    if documents.is_empty() {
        return Err("no document was found, so no link was read".to_owned());
    }
    documents.extend(PAPERS.map(str::to_owned));
    documents.extend(guides(root)?);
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

/// The guide of each version of the scroll that is there.
fn guides(root: &Path) -> Result<Vec<String>, String> {
    let wrong = |why| format!("{SCROLL}: {why}");
    let versions = std::fs::read_dir(root.join(SCROLL)).map_err(wrong)?;
    let guides = versions.map(|version| {
        let version = version.map_err(wrong)?.file_name();
        Ok(format!("{SCROLL}/{}/{GUIDE}", version.to_string_lossy()))
    });
    let guides: Vec<String> = guides.collect::<Result<_, String>>()?;
    if guides.is_empty() {
        return Err(format!(
            "{SCROLL} has no version, so its guide was not read"
        ));
    }
    Ok(guides)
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

/// The blocks of `text` that are no fenced code: the lines between two empty
/// ones, a heading, or an item of a list, whose mark is not part of it, nor
/// is a quotation's.
fn blocks(text: &str) -> Vec<String> {
    let mut blocks = vec![String::new()];
    let next = |blocks: &mut Vec<String>| {
        if blocks.last().is_some_and(|block| !block.is_empty()) {
            blocks.push(String::new());
        }
    };
    for line in prose(text) {
        let mut line = line;
        while let Some(quoted) = line.trim_start().strip_prefix('>') {
            line = quoted.strip_prefix(' ').unwrap_or(quoted);
        }
        while let Some(item) = item(line) {
            next(&mut blocks);
            line = item;
        }
        let heading = line.starts_with('#');
        if line.trim().is_empty() || heading {
            next(&mut blocks);
        }
        if !line.trim().is_empty() {
            let block = blocks.last_mut().expect("there is always one");
            block.push_str(line);
            block.push('\n');
        }
        if heading {
            next(&mut blocks);
        }
    }
    blocks
}

/// What follows the mark of a list's item.
fn item(line: &str) -> Option<&str> {
    let start = line.trim_start();
    let digits = start.trim_start_matches(|it: char| it.is_ascii_digit());
    let mark = if digits.len() < start.len() {
        digits.strip_prefix(['.', ')'])
    } else {
        start.strip_prefix(['-', '*', '+'])
    };
    mark?.strip_prefix([' ', '\t'])
}

/// `text` with an `x` for each byte of the code in it, which is between two
/// runs of as many backquotes.
fn without_code(text: &str) -> String {
    let run = |from: usize| {
        let at = from + text[from..].find('`')?;
        let long = text[at..].len() - text[at..].trim_start_matches('`').len();
        Some((at, long))
    };
    let mut bare = String::new();
    while let Some((at, long)) = run(bare.len()) {
        let begins = at + long;
        let mut from = begins;
        let end = loop {
            match run(from) {
                Some((at, other)) if other == long => break Some(at),
                Some((at, other)) => from = at + other,
                None => break None,
            }
        };
        bare.push_str(&text[bare.len()..begins]);
        if let Some(end) = end {
            bare.push_str(&"x".repeat(end - begins));
            bare.push_str(&text[end..end + long]);
        }
    }
    bare.push_str(&text[bare.len()..]);
    bare
}

/// The target `text` begins with, and what is behind it: to its closing
/// bracket when it has some, and otherwise to a space or to what closes the
/// link, which no bracket of its own does.
fn target(text: &str) -> (&str, &str) {
    if let Some(rest) = text.strip_prefix('<')
        && let Some((target, behind)) = rest.split_once('>')
    {
        return (target, behind);
    }
    let mut open = 0;
    let end = text.find(|it: char| {
        match it {
            '(' => open += 1,
            ')' => open -= 1,
            _ => {}
        }
        it.is_whitespace() || open < 0
    });
    text.split_at(end.unwrap_or(text.len()))
}

/// A name as links and definitions are matched by it.
fn named(text: &str) -> String {
    let words: Vec<&str> = text.split_whitespace().collect();
    words.join(" ").to_lowercase()
}

/// `text` from its next word on, when at most one line ends before it.
fn within_a_line(text: &str) -> Option<&str> {
    let start = text.trim_start();
    let between = &text[..text.len() - start.len()];
    (!start.is_empty() && between.matches('\n').count() < 2).then_some(start)
}

/// What is behind the title `text` begins with, when it begins with one and
/// nothing else is on the line it ends on.
fn title(text: &str) -> Option<&str> {
    let close = match text.chars().next()? {
        '(' => ')',
        quote @ ('"' | '\'') => quote,
        _ => return None,
    };
    let (_, behind) = text[1..].split_once(close)?;
    ended(behind)
}

/// What is on the lines after the one `text` begins on, which has no more.
fn ended(text: &str) -> Option<&str> {
    let (line, rest) = text.split_once('\n').unwrap_or((text, ""));
    line.trim().is_empty().then_some(rest)
}

/// The definition a block begins with, `[name]: target "title"`, and what is
/// behind it. The target and the title may each be on a line of its own. A
/// footnote is none.
fn definition(block: &str) -> Option<(String, &str, &str)> {
    let start = block.trim_start_matches(' ');
    if block.len() - start.len() > 3 || !start.starts_with('[') || start.starts_with("[^") {
        return None;
    }
    let end = without_code(start)[1..].find(['[', ']'])? + 1;
    let name = named(&start[1..end]);
    let rest = within_a_line(start[end..].strip_prefix("]:")?)?;
    let (target, behind) = target(rest);
    // A title that is none on the target's own line spoils it, and on the
    // next is the text that follows.
    let titled = within_a_line(behind)
        .filter(|title| title.len() < behind.len())
        .and_then(title);
    let rest = titled.or_else(|| ended(behind))?;
    let is_one = !name.is_empty() && !target.is_empty();
    is_one.then_some((name, target, rest))
}

/// The targets a text's definitions give, each by its name, and what of its
/// blocks is none. A paragraph is interrupted by no definition.
fn defined(text: &str) -> (Vec<(String, String)>, Vec<String>) {
    let mut defined = Vec::new();
    let mut left = Vec::new();
    for block in blocks(text) {
        let mut rest = &block[..];
        while let Some((name, target, behind)) = definition(rest) {
            defined.push((name, target.to_owned()));
            rest = behind;
        }
        left.push(rest.to_owned());
    }
    (defined, left)
}

/// Where each link of `text` leads: `[words](target)`, and the target of
/// each `[name]: target`, which is where every `[words][name]`, `[name][]`
/// and `[name]` leads.
fn links(text: &str) -> Vec<String> {
    let (defined, left) = defined(text);
    let mut links: Vec<String> = defined.into_iter().map(|(_, target)| target).collect();
    for block in left {
        for (at, _) in without_code(&block).match_indices("](") {
            links.push(target(block[at + 2..].trim_start()).0.to_owned());
        }
    }
    links
}

/// The names `text` links by, in `[words][name]` and `[name][]`, and nowhere
/// defines. `[name]` alone is a link only when it is defined, and words in
/// brackets otherwise.
fn undefined(text: &str) -> Vec<String> {
    let (defined, left) = defined(text);
    let mut undefined = Vec::new();
    for block in left {
        let bare = without_code(&block);
        for (at, _) in bare.match_indices("][") {
            let Some(end) = bare[at + 2..].find(']') else {
                continue;
            };
            let words = bare[..at].rfind('[').map(|from| &block[from + 1..at]);
            let name = match &block[at + 2..at + 2 + end] {
                "" => words.unwrap_or_default(),
                name => name,
            };
            if !defined.iter().any(|(it, _)| *it == named(name)) {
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

    /// A tree with each document that has to be there.
    fn whole() -> Scratch {
        let scratch = Scratch::new("links");
        for paper in PAPERS {
            scratch.write(paper, "");
        }
        scratch.write(&format!("{SCROLL}/2.0.0/{GUIDE}"), "");
        scratch
    }

    #[test]
    fn a_document_that_is_not_there_is_not_passed_over() {
        let scratch = whole();
        scratch.write("crates/arca/README.md", "");
        assert_eq!(broken(&scratch.0), Ok(Vec::new()));
        for gone in ["README.md".to_owned(), format!("{SCROLL}/2.0.0/{GUIDE}")] {
            std::fs::remove_file(scratch.0.join(&gone)).unwrap();
            let why = broken(&scratch.0).unwrap_err();
            assert!(why.starts_with(&gone), "{why}");
            scratch.write(&gone, "[a](gone.md)");
            let said = broken(&scratch.0).unwrap();
            assert_eq!(
                said,
                [format!("{gone} links to gone.md, which is not there")]
            );
            scratch.write(&gone, "");
        }
    }

    fn of(text: &str) -> Vec<String> {
        let scratch = whole();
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
            // A definition's target and title may be on lines of their own.
            "[a][readme]\n\n[readme]:\n  src/lib.rs",
            "[readme][]\n\n   [readme]: \n      src/lib.rs  \n           'the title'  \n",
            "[a][l]\n\n[l]: src/lib.rs '\ntitle\nline1\n'\n",
            "[a][l] [a][m]\n\n[l]: src/lib.rs\n[m]:\nsrc/lib.rs\n\"M\"",
            "[a][l]\n\n[l]: src/lib.rs\n\"not a title\" at all",
            "[a][the\nkernel]\n\n[the\nkernel]: src/lib.rs",
            "# [L]\n[l]: src/lib.rs\n\n[a][l]",
            "- [a][l]\n\n> [l]: src/lib.rs",
            "1. [l]: src/lib.rs\n2. [a][l]",
            "``[a](gone) ` [a][gone]`` and [a](src/lib.rs)",
            "[a](\nsrc/lib.rs \"a title\")",
            "[a]:\n\nsrc/gone.rs",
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
            ("[b]:\n  gone.md", "gone.md"),
            ("[b]:\n  gone.md\n  \"title\"", "gone.md"),
            ("[c]: src/lib.rs\n[b]:\ngone.md", "gone.md"),
            ("[a](gone_(1).md)", "gone_(1).md"),
            ("[a `x](gone.md)", "gone.md"),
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
            // Neither is a definition: one interrupts a paragraph, one has
            // no target, and one has more behind its title.
            ("See [a][gone].\n[gone]: src/lib.rs", "gone"),
            ("See [a][gone].\n\n[gone]:\n\nsrc/lib.rs", "gone"),
            ("See [a][gone].\n\n[gone]: src/lib.rs \"title\" ok", "gone"),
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
