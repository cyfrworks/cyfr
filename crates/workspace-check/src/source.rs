// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The source a release is built of: every file a crate's roots reach by
//! their `mod` items, without what is there for tests alone, and the words
//! that are in it.

use std::collections::BTreeSet;
use std::path::Path;

use syn::punctuated::Punctuated;
use syn::visit::{self, Visit};
use syn::{
    Attribute, Expr, Ident, ImplItem, Item, ItemMod, Lit, Macro, Meta, Stmt, Token, UseTree,
};

use crate::posture;

/// One file as a release has it.
#[derive(Debug)]
pub struct Source {
    /// From the workspace's root.
    pub path: String,
    pub words: BTreeSet<String>,
    /// The macros it runs, by the last name of each: `println`.
    pub macros: BTreeSet<String>,
    /// Each two names that stand beside each other in a path: `A::b`.
    pub pairs: BTreeSet<String>,
    /// Its lines, without those of its tests.
    pub lines: usize,
}

/// The files of the crate whose roots are `roots`.
pub fn of(root: &Path, roots: &BTreeSet<String>) -> Result<Vec<Source>, String> {
    // Each file, and the folder its modules are in.
    let mut left: Vec<(String, String)> = roots
        .iter()
        .map(|path| (path.clone(), folder(path).to_owned()))
        .collect();
    let mut seen = BTreeSet::new();
    let mut read = Vec::new();
    while let Some((path, within)) = left.pop() {
        if !seen.insert(path.clone()) {
            continue;
        }
        let text =
            std::fs::read_to_string(root.join(&path)).map_err(|why| format!("{path}: {why}"))?;
        let file = syn::parse_file(&text).map_err(|why| format!("{path}: {why}"))?;
        // A whole file may be for tests by its own word.
        if file.attrs.iter().any(is_for_tests) {
            continue;
        }
        let mut reader = Reader {
            within,
            beside: folder(&path).to_owned(),
            ..Reader::default()
        };
        reader.visit_file(&file);
        for places in reader.modules {
            let found = places.iter().find(|it| root.join(it).is_file());
            let found = found.ok_or_else(|| format!("{path}: no {}", places.join(" and no ")))?;
            // `x/mod.rs` and `x.rs` have the same folder for theirs.
            let stem = found.strip_suffix("/mod.rs");
            let stem = stem.or_else(|| found.strip_suffix(".rs")).unwrap_or(found);
            left.push((found.clone(), stem.to_owned()));
        }
        read.push(Source {
            path,
            words: reader.words,
            macros: reader.macros,
            pairs: reader.pairs,
            lines: lines(&text),
        });
    }
    read.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(read)
}

fn folder(path: &str) -> &str {
    path.rsplit_once('/').map_or("", |(folder, _)| folder)
}

/// The lines of `text` that are not of an item for tests. rustfmt puts a
/// file's own items, and what closes them, at the start of a line.
fn lines(text: &str) -> usize {
    let mut count = 0;
    let mut lines = text.lines();
    while let Some(line) = lines.next() {
        if line != "#[cfg(test)]" {
            count += 1;
            continue;
        }
        let mut opened = false;
        for line in lines.by_ref() {
            opened |= line.ends_with('{');
            let whole = !opened && line.ends_with(';');
            if whole || line == "}" {
                break;
            }
        }
    }
    count
}

/// Whether what `attribute` is on is in no build but a test's, or one with
/// test doubles, which no release is.
fn is_for_tests(attribute: &Attribute) -> bool {
    attribute.path().is_ident("cfg")
        && attribute
            .parse_args::<Meta>()
            .is_ok_and(|it| needs_tests(&it))
}

fn needs_tests(condition: &Meta) -> bool {
    let each = |list: &syn::MetaList| {
        list.parse_args_with(Punctuated::<Meta, Token![,]>::parse_terminated)
            .map(|metas| metas.into_iter().collect::<Vec<_>>())
            .unwrap_or_default()
    };
    match condition {
        Meta::Path(path) => path.is_ident("test"),
        Meta::NameValue(_) => posture::is_testkit(condition),
        Meta::List(list) if list.path.is_ident("all") => each(list).iter().any(needs_tests),
        Meta::List(list) if list.path.is_ident("any") => {
            let each = each(list);
            !each.is_empty() && each.iter().all(needs_tests)
        }
        Meta::List(_) => false,
    }
}

#[derive(Default)]
struct Reader {
    /// The folder of the modules declared here.
    within: String,
    /// The folder of the file itself, which `#[path]` is from.
    beside: String,
    /// The places each module's file may be at.
    modules: Vec<Vec<String>>,
    words: BTreeSet<String>,
    macros: BTreeSet<String>,
    pairs: BTreeSet<String>,
}

fn joined(folder: &str, path: &str) -> String {
    let mut parts: Vec<&str> = folder.split('/').filter(|it| !it.is_empty()).collect();
    for part in path.split('/') {
        if part == ".." {
            parts.pop();
        } else {
            parts.push(part);
        }
    }
    parts.join("/")
}

impl Reader {
    /// What a macro is given is no syntax to `syn`, and its words are words
    /// all the same.
    fn tokens(&mut self, text: &str) {
        let letter = |it: char| it.is_alphanumeric() || it == '_';
        let words = text.split(|it| !letter(it)).filter(|it| !it.is_empty());
        self.words.extend(words.map(str::to_owned));
        for (at, _) in text.match_indices('!') {
            // `a != b` runs nothing.
            let before = text[..at].trim_end();
            let name = before.rsplit(|it| !letter(it)).next().unwrap_or_default();
            if !name.is_empty() && !text[at + 1..].starts_with('=') {
                self.macros.insert(name.to_owned());
            }
        }
        let closed: String = text.split_whitespace().collect();
        let mut names = closed.split("::").peekable();
        while let Some(before) = names.next() {
            let last = before.rsplit(|it| !letter(it)).next().unwrap_or_default();
            if let Some(after) = names.peek() {
                let first = after.split(|it| !letter(it)).next().unwrap_or_default();
                self.pairs.insert(format!("{last}::{first}"));
            }
        }
    }

    /// The pairs of what is used, after the name `before`.
    fn used(&mut self, before: Option<&Ident>, tree: &UseTree) {
        let name = match tree {
            UseTree::Path(it) => &it.ident,
            UseTree::Name(it) => &it.ident,
            UseTree::Rename(it) => &it.ident,
            UseTree::Glob(_) => return,
            UseTree::Group(group) => {
                return group.items.iter().for_each(|tree| self.used(before, tree));
            }
        };
        if let Some(before) = before {
            self.pairs.insert(format!("{before}::{name}"));
        }
        if let UseTree::Path(path) = tree {
            self.used(Some(name), &path.tree);
        }
    }

    fn module(&mut self, item: &ItemMod) {
        let name = item.ident.to_string();
        let name = name.trim_start_matches("r#");
        if let Some((_, items)) = &item.content {
            let within = joined(&self.within, name);
            let outer = std::mem::replace(&mut self.within, within);
            items.iter().for_each(|item| self.visit_item(item));
            self.within = outer;
            return;
        }
        let given = item
            .attrs
            .iter()
            .find_map(|attribute| match &attribute.meta {
                Meta::NameValue(pair) if pair.path.is_ident("path") => match &pair.value {
                    Expr::Lit(value) => match &value.lit {
                        Lit::Str(path) => Some(path.value()),
                        _ => None,
                    },
                    _ => None,
                },
                _ => None,
            });
        self.modules.push(match given {
            Some(path) => vec![joined(&self.beside, &path)],
            None => ["{}.rs", "{}/mod.rs"]
                .map(|form| joined(&self.within, &form.replace("{}", name)))
                .into(),
        });
    }
}

fn attributes(item: &Item) -> &[Attribute] {
    match item {
        Item::Const(it) => &it.attrs,
        Item::Enum(it) => &it.attrs,
        Item::ExternCrate(it) => &it.attrs,
        Item::Fn(it) => &it.attrs,
        Item::ForeignMod(it) => &it.attrs,
        Item::Impl(it) => &it.attrs,
        Item::Macro(it) => &it.attrs,
        Item::Mod(it) => &it.attrs,
        Item::Static(it) => &it.attrs,
        Item::Struct(it) => &it.attrs,
        Item::Trait(it) => &it.attrs,
        Item::TraitAlias(it) => &it.attrs,
        Item::Type(it) => &it.attrs,
        Item::Union(it) => &it.attrs,
        Item::Use(it) => &it.attrs,
        _ => &[],
    }
}

impl<'a> Visit<'a> for Reader {
    fn visit_item(&mut self, item: &'a Item) {
        if attributes(item).iter().any(is_for_tests) {
            return;
        }
        match item {
            Item::Mod(module) => self.module(module),
            Item::Use(uses) => {
                self.used(None, &uses.tree);
                visit::visit_item(self, item);
            }
            _ => visit::visit_item(self, item),
        }
    }

    fn visit_impl_item(&mut self, item: &'a ImplItem) {
        let attributes = match item {
            ImplItem::Const(it) => &it.attrs[..],
            ImplItem::Fn(it) => &it.attrs,
            ImplItem::Type(it) => &it.attrs,
            _ => &[],
        };
        if !attributes.iter().any(is_for_tests) {
            visit::visit_impl_item(self, item);
        }
    }

    fn visit_stmt(&mut self, statement: &'a Stmt) {
        let attributes = match statement {
            Stmt::Local(it) => &it.attrs[..],
            Stmt::Macro(it) => &it.attrs,
            _ => &[],
        };
        if !attributes.iter().any(is_for_tests) {
            visit::visit_stmt(self, statement);
        }
    }

    fn visit_path(&mut self, path: &'a syn::Path) {
        let names: Vec<String> = path
            .segments
            .iter()
            .map(|it| it.ident.to_string())
            .collect();
        let pairs = names.windows(2).map(|pair| pair.join("::"));
        self.pairs.extend(pairs);
        visit::visit_path(self, path);
    }

    fn visit_ident(&mut self, ident: &'a Ident) {
        self.words.insert(ident.to_string());
    }

    fn visit_macro(&mut self, item: &'a Macro) {
        let name = item.path.segments.last();
        self.macros.extend(name.map(|it| it.ident.to_string()));
        self.tokens(&item.tokens.to_string());
        visit::visit_macro(self, item);
    }

    // What an attribute says is no code of the file's: a comment is one too.
    fn visit_attribute(&mut self, _: &'a Attribute) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    fn read(name: &str, files: &[(&str, &str)]) -> Result<Vec<Source>, String> {
        let scratch = Scratch::new(name);
        for (path, text) in files {
            scratch.write(path, text);
        }
        of(&scratch.0, &["src/lib.rs".to_owned()].into())
    }

    #[test]
    fn a_file_is_reached_by_its_modules_and_not_by_its_tests() {
        let read = read(
            "modules",
            &[
                (
                    "src/lib.rs",
                    "mod a;\nmod b { mod c; }\n#[path = \"far/d.rs\"]\nmod e;\n\
                     #[cfg(test)]\nmod t;\n#[cfg(any(test, feature = \"testkit\"))]\nmod kit;\n",
                ),
                ("src/a.rs", "mod deep;"),
                ("src/a/deep/mod.rs", "mod deeper;"),
                ("src/a/deep/deeper.rs", ""),
                ("src/b/c.rs", ""),
                ("src/far/d.rs", "mod near;"),
                ("src/far/d/near.rs", "#![cfg(test)]\nfn t() { spawn() }"),
                ("src/t.rs", ""),
                ("src/kit.rs", ""),
                ("src/stray.rs", ""),
            ],
        );
        let paths: Vec<String> = read.unwrap().into_iter().map(|it| it.path).collect();
        assert_eq!(
            paths,
            [
                "src/a.rs",
                "src/a/deep/deeper.rs",
                "src/a/deep/mod.rs",
                "src/b/c.rs",
                "src/far/d.rs",
                "src/lib.rs"
            ]
        );
    }

    #[test]
    fn a_module_whose_file_is_not_there_is_an_error() {
        let why = read("gone", &[("src/lib.rs", "mod gone;")]).unwrap_err();
        assert_eq!(why, "src/lib.rs: no src/gone.rs and no src/gone/mod.rs");
    }

    fn one(name: &str, text: &str) -> Source {
        read(name, &[("src/lib.rs", text)]).unwrap().remove(0)
    }

    #[test]
    fn a_word_is_found_in_a_call_a_use_and_a_macro_and_in_no_comment() {
        for (name, text) in [
            ("call", "fn f() { tokio::spawn(x) }"),
            ("method", "fn f() { on.spawn(x) }"),
            ("use", "use tokio::spawn as harmless;"),
            (
                "macro",
                "fn f() { select! { _ = async { tokio::spawn(x) } => {} } }",
            ),
            ("not", "#[cfg(not(test))]\nfn f() { spawn() }"),
            ("either", "#[cfg(any(test, unix))]\nfn f() { spawn() }"),
        ] {
            assert!(one(name, text).words.contains("spawn"), "{text}");
        }
        for (name, text) in [
            ("comment", "// spawn\n/// spawn\nfn f() {}"),
            ("quoted", "const A: &str = \"spawn\";"),
            ("longer", "fn respawn() {}"),
            ("test", "#[cfg(test)]\nmod tests { fn f() { spawn() } }"),
            ("both", "#[cfg(all(test, unix))]\nfn f() { spawn() }"),
            ("method-test", "impl A { #[cfg(test)]\nfn f() { spawn() } }"),
            ("local-test", "fn f() { #[cfg(test)]\nlet x = spawn(); }"),
        ] {
            assert!(!one(name, text).words.contains("spawn"), "{text}");
        }
    }

    #[test]
    fn a_macro_is_known_wherever_it_is_run() {
        for (name, text) in [
            ("statement", "fn f() { println!(); }"),
            ("path", "fn f() { std::println!(\"x\"); }"),
            ("argument", "fn f() { g(println!()) }"),
            (
                "within",
                "fn f() { select! { _ = x => { println!(\"x\") } } }",
            ),
            ("item", "println! {}"),
        ] {
            assert!(one(name, text).macros.contains("println"), "{text}");
        }
        for (name, text) in [
            ("function", "fn println() { println() }"),
            ("unequal", "fn f() { assert!(println != 1) }"),
            ("test", "#[cfg(test)]\nfn f() { println!() }"),
        ] {
            assert!(!one(name, text).macros.contains("println"), "{text}");
        }
    }

    #[test]
    fn two_names_beside_each_other_are_a_pair() {
        for text in [
            "fn f() { prima::AcceptedIngress::seal(x) }",
            "fn f() { AcceptedIngress::<C>::seal(x) }",
            "fn f() { try_it!(AcceptedIngress :: seal(x)) }",
            "use prima::{Peer, AcceptedIngress::{self, seal as harmless}};",
        ] {
            let pairs = one("pairs", text).pairs;
            assert!(pairs.contains("AcceptedIngress::seal"), "{text}: {pairs:?}");
        }
        let apart = one("apart", "fn f(a: AcceptedIngress) { key.seal(a) }");
        assert!(!apart.pairs.contains("AcceptedIngress::seal"));
    }

    #[test]
    fn a_line_of_a_test_is_not_counted() {
        for (text, count) in [
            ("", 0),
            ("fn f() {\n}\n\n// Said.\n", 4),
            (
                "fn f() {}\n#[cfg(test)]\nmod tests {\n    fn t() {\n    }\n}\nfn g() {}\n",
                2,
            ),
            ("#[cfg(test)]\nmod tests;\nfn g() {}\n", 1),
            ("#[cfg(test)]\n#[path = \"x.rs\"]\nmod x;\nfn g() {}\n", 1),
            ("fn f() {\n    #[cfg(test)]\n    let x = 1;\n}\n", 4),
        ] {
            assert_eq!(lines(text), count, "{text}");
        }
    }
}
