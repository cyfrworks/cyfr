// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The source a release is built of: every file a crate's roots reach by
//! their `mod` items, without what is there for tests alone, and the words
//! that are in it.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use syn::buffer::{Cursor, TokenBuffer};
use syn::ext::IdentExt;
use syn::parse::{ParseStream, Parser};
use syn::punctuated::Punctuated;
use syn::visit::{self, Visit};
use syn::{
    Attribute, Expr, ExprPath, Ident, ImplItem, Item, ItemImpl, ItemMod, ItemType, Lit, Macro,
    Meta, Stmt, Token, Type, UseTree,
};

use crate::{manifest::joined, posture};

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
    let mut read = BTreeMap::new();
    let mut aliases = BTreeSet::new();
    let mut type_aliases = BTreeSet::new();
    while let Some((path, within)) = left.pop() {
        if !seen.insert((path.clone(), within.clone())) {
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
            path: &path,
            within,
            beside: folder(&path).to_owned(),
            ..Reader::default()
        };
        reader.visit_file(&file);
        if let Some(why) = reader.error {
            return Err(format!("{path}: {why}"));
        }
        aliases.extend(reader.aliases);
        type_aliases.extend(reader.type_aliases);
        for (places, within) in reader.modules {
            let found = places.iter().find(|it| root.join(it).is_file());
            let found = found.ok_or_else(|| format!("{path}: no {}", places.join(" and no ")))?;
            left.push((found.clone(), within));
        }
        read.insert(
            path.clone(),
            Source {
                words: reader.words,
                macros: reader.macros,
                pairs: reader.pairs,
                lines: lines(&text),
                path,
            },
        );
    }
    let includes = aliases_of(&aliases, "include");
    aliases.extend(type_aliases);
    let ingress = aliases_of(&aliases, "AcceptedIngress");
    for source in read.values_mut() {
        if let Some(alias) = source
            .macros
            .intersection(&includes)
            .find(|name| *name != "include")
        {
            return Err(format!(
                "{}: {alias}! is an alias for include! source that the static walker cannot read",
                source.path
            ));
        }
        if ingress
            .iter()
            .any(|name| source.pairs.contains(&format!("{name}::seal")))
        {
            source.pairs.insert("AcceptedIngress::seal".to_owned());
        }
    }
    Ok(read.into_values().collect())
}

/// Follow renames after the crate is walked, since an import can appear
/// after its use or be re-exported by another module.
fn aliases_of(aliases: &BTreeSet<(String, String)>, original: &str) -> BTreeSet<String> {
    let mut names = BTreeSet::from([original.to_owned()]);
    loop {
        let count = names.len();
        for (name, alias) in aliases {
            if names.contains(name) {
                names.insert(alias.clone());
            }
        }
        if names.len() == count {
            return names;
        }
    }
}

fn type_name(ty: &Type) -> Option<String> {
    match ty {
        Type::Path(ty) => ty
            .path
            .segments
            .last()
            .map(|it| it.ident.unraw().to_string()),
        Type::Group(ty) => type_name(&ty.elem),
        Type::Paren(ty) => type_name(&ty.elem),
        _ => None,
    }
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
struct Reader<'a> {
    path: &'a str,
    /// The folder of the modules declared here.
    within: String,
    /// The folder of the file itself, which `#[path]` is from.
    beside: String,
    /// The places each module's file may be at.
    modules: Vec<(Vec<String>, String)>,
    error: Option<String>,
    words: BTreeSet<String>,
    macros: BTreeSet<String>,
    pairs: BTreeSet<String>,
    aliases: BTreeSet<(String, String)>,
    type_aliases: BTreeSet<(String, String)>,
    self_type: Option<String>,
}

fn has_conditional_path(mut args: Cursor<'_>) -> bool {
    while let Some((_, rest)) = args.token_tree() {
        if args
            .punct()
            .is_some_and(|(punct, _)| punct.as_char() == ',')
            && let Some((name, after)) = rest.ident()
        {
            let name = name.unraw();
            if name == "path" {
                return true;
            }
            if name == "cfg_attr"
                && let Some((nested, _, _, _)) = after.any_group()
                && has_conditional_path(nested)
            {
                return true;
            }
        }
        args = rest;
    }
    false
}

impl Reader<'_> {
    fn pair(&mut self, first: &str, second: &str) {
        let first = if first == "Self" {
            self.self_type.as_deref().unwrap_or(first)
        } else {
            first
        };
        self.pairs.insert(format!("{first}::{second}"));
    }

    /// Keep the words and adjacent path names in a macro's input.
    fn tokens(&mut self, text: &str) {
        let letter = |it: char| it.is_alphanumeric() || it == '_';
        let words = text.split(|it| !letter(it)).filter(|it| !it.is_empty());
        self.words.extend(words.map(str::to_owned));
        let closed: String = text.split_whitespace().collect();
        let mut names = closed.split("::").peekable();
        while let Some(before) = names.next() {
            let last = before.rsplit(|it| !letter(it)).next().unwrap_or_default();
            if let Some(after) = names.peek() {
                let after = after.strip_prefix("r#").unwrap_or(after);
                let first = after.split(|it| !letter(it)).next().unwrap_or_default();
                self.pair(last, first);
            }
        }
    }

    /// Macro input may mix Rust paths with other tokens. Parse candidate
    /// paths so generic arguments and qualified types follow Rust's syntax.
    fn token_paths(&mut self, tokens: Cursor<'_>) {
        let scan = |input: ParseStream<'_>| {
            while !input.is_empty() {
                if (input.peek(Token![<]) || input.peek(Ident::peek_any) && input.peek2(Token![::]))
                    && let Ok(path) = input.fork().parse::<ExprPath>()
                {
                    self.visit_expr_path(&path);
                }
                input.parse::<proc_macro2::TokenTree>()?;
            }
            Ok(())
        };
        if let Err(why) = scan.parse2(tokens.token_stream()) {
            self.error.get_or_insert_with(|| why.to_string());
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
            self.pair(&before.unraw().to_string(), &name.unraw().to_string());
        }
        if let UseTree::Rename(rename) = tree {
            let original = if name == "self" {
                before.unwrap_or(name)
            } else {
                name
            };
            self.aliases.insert((
                original.unraw().to_string(),
                rename.rename.unraw().to_string(),
            ));
        }
        if let UseTree::Path(path) = tree {
            self.used(Some(name), &path.tree);
        }
    }

    fn module(&mut self, item: &ItemMod) -> Result<(), String> {
        let name = item.ident.unraw().to_string();
        let mut given = None;
        for attr in &item.attrs {
            self.visit_attribute(attr);
            if attr
                .path()
                .get_ident()
                .is_some_and(|it| it.unraw() == "path")
            {
                let Meta::NameValue(syn::MetaNameValue {
                    value:
                        Expr::Lit(syn::ExprLit {
                            lit: Lit::Str(path),
                            ..
                        }),
                    ..
                }) = &attr.meta
                else {
                    return Err("a module's #[path] must name a literal path".to_owned());
                };
                if given.is_some() {
                    return Err("a module must have at most one #[path]".to_owned());
                }
                given = Some(joined(&self.beside, &path.value())?);
            }
        }
        if let Some((_, items)) = &item.content {
            let within = given.unwrap_or(joined(&self.within, &name)?);
            let outer = std::mem::replace(&mut self.within, within.clone());
            let beside = std::mem::replace(&mut self.beside, within);
            items.iter().for_each(|item| self.visit_item(item));
            self.within = outer;
            self.beside = beside;
        } else if let Some(path) = given {
            let within = folder(&path).to_owned();
            self.modules.push((vec![path], within));
        } else {
            let within = joined(&self.within, &name)?;
            self.modules.push((
                vec![format!("{within}.rs"), format!("{within}/mod.rs")],
                within,
            ));
        }
        Ok(())
    }

    /// The build index generates these catalog wrappers and Arca's SQL
    /// literals. The exception is for each existing call, by file and
    /// arguments; it does not admit other Rust files through the same caller.
    fn include(&mut self, args: Cursor<'_>) {
        let output = match self.path {
            "crates/aqua/src/gen.rs"
            | "crates/aqua-memory/src/gen.rs"
            | "crates/canvas/src/gen.rs"
            | "crates/compendium/src/gen.rs"
            | "crates/opus/src/gen.rs"
            | "crates/sanctum/src/gen.rs" => Some("/gen.rs"),
            "crates/cyfrd/src/gen/roster.rs" => Some("/roster.rs"),
            "crates/arca/src/domain.rs" => Some("/migrations.rs"),
            _ => None,
        };
        if !output.is_some_and(|output| {
            let expected: Macro =
                syn::parse_str(&format!("include!(concat!(env!(\"OUT_DIR\"), {output:?}))"))
                    .expect("the build index call parses");
            args.token_stream().to_string() == expected.tokens.to_string()
        }) {
            self.error.get_or_insert_with(|| {
                "include! source is not known to the static walker".to_owned()
            });
        }
    }

    /// A use item emitted by a macro can rename another source macro.
    fn token_use(&mut self, mut cursor: Cursor<'_>) {
        let mut statement = proc_macro2::TokenStream::new();
        while let Some((token, after)) = cursor.token_tree() {
            let ended = matches!(&token, proc_macro2::TokenTree::Punct(p) if p.as_char() == ';');
            statement.extend([token]);
            if ended {
                if let Ok(item) = syn::parse2::<syn::ItemUse>(statement) {
                    self.used(None, &item.tree);
                }
                break;
            }
            cursor = after;
        }
    }

    /// Macros can hold source syntax that the AST visitor cannot see.
    fn token_forms(&mut self, mut tokens: Cursor<'_>, in_macro_rules: bool) {
        self.token_paths(tokens);
        while let Some((_, rest)) = tokens.token_tree() {
            if in_macro_rules
                && let Some((dollar, tail)) = tokens.punct()
                && dollar.as_char() == '$'
                && let Some((name, tail)) = tail.ident()
                && let Some((bang, after)) = tail.punct()
                && bang.as_char() == '!'
                && !(bang.spacing() == proc_macro2::Spacing::Joint
                    && after.punct().is_some_and(|(next, _)| next.as_char() == '='))
            {
                self.error.get_or_insert_with(|| {
                    format!("a macro-name metavariable ${name}! is not known to the static walker")
                });
            }
            if let Some((ident, tail)) = tokens.ident()
                && let Some((punct, tail)) = tail.punct()
                && punct.as_char() == '!'
                && let Some((args, _, _, _)) = tail.any_group()
            {
                let name = ident.unraw().to_string();
                if name == "include" {
                    self.include(args);
                }
                self.macros.insert(name);
            }
            if tokens.ident().is_some_and(|(word, _)| word == "use") {
                self.token_use(tokens);
            }
            if let Some((name, after)) = tokens.ident()
                && name == "mod"
                && let Some(tail) = module_name(after)
                && tail
                    .punct()
                    .is_some_and(|(punct, _)| punct.as_char() == ';')
            {
                self.error.get_or_insert_with(|| {
                    "a macro's external module is not known to the static walker".to_owned()
                });
            }
            if let Some((punct, mut tail)) = tokens.punct()
                && punct.as_char() == '#'
            {
                if let Some((punct, after)) = tail.punct()
                    && punct.as_char() == '!'
                {
                    tail = after;
                }
                if let Some((args, _, _, _)) = tail.any_group()
                    && let Some((name, after)) = args.ident()
                {
                    let name = name.unraw();
                    if name == "cfg_attr"
                        && let Some((args, _, _, _)) = after.any_group()
                    {
                        self.conditional_path(args);
                    }
                    if name == "path"
                        && after
                            .punct()
                            .is_some_and(|(punct, _)| punct.as_char() == '=')
                    {
                        self.error.get_or_insert_with(|| {
                            "a macro's #[path] is not known to the static walker".to_owned()
                        });
                    }
                }
            }
            if let Some((group, _, _, _)) = tokens.any_group() {
                self.token_forms(group, in_macro_rules);
            }
            tokens = rest;
        }
    }

    fn conditional_path(&mut self, args: Cursor<'_>) {
        if has_conditional_path(args) {
            self.error.get_or_insert_with(|| {
                "cfg_attr with #[path] is not known to the static walker".to_owned()
            });
        }
    }
}

fn module_name(tokens: Cursor<'_>) -> Option<Cursor<'_>> {
    // A macro may substitute a name in an external module declaration.
    let tokens = match tokens.punct() {
        Some((punct, after)) if punct.as_char() == '$' => after,
        _ => tokens,
    };
    tokens.ident().map(|(_, after)| after)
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

impl<'a> Visit<'a> for Reader<'_> {
    fn visit_item(&mut self, item: &'a Item) {
        if attributes(item).iter().any(is_for_tests) {
            return;
        }
        match item {
            Item::Mod(module) => {
                if let Err(why) = self.module(module) {
                    self.error.get_or_insert(why);
                }
            }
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
            .map(|it| it.ident.unraw().to_string())
            .collect();
        for pair in names.windows(2) {
            self.pair(&pair[0], &pair[1]);
        }
        visit::visit_path(self, path);
    }

    fn visit_expr_path(&mut self, expr: &'a ExprPath) {
        if let Some(qualified) = &expr.qself
            && let Some(ty) = type_name(&qualified.ty)
            && let Some(member) = expr.path.segments.iter().nth(qualified.position)
        {
            self.pair(&ty, &member.ident.unraw().to_string());
        }
        visit::visit_expr_path(self, expr);
    }

    fn visit_item_type(&mut self, item: &'a ItemType) {
        if let Some(ty) = type_name(&item.ty) {
            self.type_aliases
                .insert((ty, item.ident.unraw().to_string()));
        }
        visit::visit_item_type(self, item);
    }

    fn visit_item_impl(&mut self, item: &'a ItemImpl) {
        let outer = std::mem::replace(&mut self.self_type, type_name(&item.self_ty));
        visit::visit_item_impl(self, item);
        self.self_type = outer;
    }

    fn visit_ident(&mut self, ident: &'a Ident) {
        self.words.insert(ident.unraw().to_string());
    }

    fn visit_macro(&mut self, item: &'a Macro) {
        let name = item.path.segments.last();
        self.macros
            .extend(name.map(|it| it.ident.unraw().to_string()));
        let buffer = TokenBuffer::new2(item.tokens.clone());
        if name.is_some_and(|it| it.ident.unraw() == "include") {
            self.include(buffer.begin());
        }
        self.token_forms(buffer.begin(), item.path.is_ident("macro_rules"));
        self.tokens(&item.tokens.to_string());
        visit::visit_macro(self, item);
    }

    fn visit_attribute(&mut self, attribute: &'a Attribute) {
        if let Meta::List(list) = &attribute.meta
            && list
                .path
                .get_ident()
                .is_some_and(|it| it.unraw() == "cfg_attr")
        {
            self.conditional_path(TokenBuffer::new2(list.tokens.clone()).begin());
        }
    }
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
                ("src/far/near.rs", "#![cfg(test)]\nfn t() { spawn() }"),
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

    #[test]
    fn paths_inside_inline_and_external_modules_follow_rusts_directories() {
        let read = read(
            "inside-modules",
            &[
                ("src/lib.rs", "mod outer;"),
                (
                    "src/outer.rs",
                    "
                    #[path = \"beside.rs\"] mod beside;
                    mod inner { #[path = \"here.rs\"] mod here; }
                    #[path = \"elsewhere\"] mod elsewhere { mod child; }
                ",
                ),
                ("src/beside.rs", "mod sibling;"),
                ("src/sibling.rs", ""),
                ("src/outer/inner/here.rs", ""),
                ("src/elsewhere/child.rs", ""),
            ],
        )
        .unwrap();
        let paths: Vec<_> = read.into_iter().map(|file| file.path).collect();
        assert_eq!(
            paths,
            [
                "src/beside.rs",
                "src/elsewhere/child.rs",
                "src/lib.rs",
                "src/outer.rs",
                "src/outer/inner/here.rs",
                "src/sibling.rs",
            ]
        );
    }

    #[test]
    fn a_conditional_path_is_refused() {
        for text in [
            "#[cfg_attr(unix, path = \"hidden.rs\")] mod hidden;",
            "#[cfg_attr(unix, cfg_attr(not(test), path = \"hidden.rs\"))] mod hidden;",
            "mod outer { #[cfg_attr(unix, path = \"hidden.rs\")] mod hidden; }",
            "macro_rules! make { ($cond:meta) => { #[cfg_attr($cond, path = \"hidden.rs\")] mod hidden; } }",
        ] {
            let why = read("conditional-path", &[("src/lib.rs", text)]).unwrap_err();
            assert!(why.contains("cfg_attr with #[path]"), "{text}: {why}");
        }
        assert!(
            read(
                "conditional-test",
                &[(
                    "src/lib.rs",
                    "#[cfg(test)] #[cfg_attr(unix, path = \"hidden.rs\")] mod hidden;",
                )]
            )
            .is_ok()
        );
    }

    #[test]
    fn only_the_build_indexs_includes_are_allowed() {
        for text in [
            "include!(\"other.rs\");",
            "fn read() { let _ = std::r#include!(\"other.rs\"); }",
            "macro_rules! hidden { () => { include!(\"other.rs\"); } }",
            "include!(concat!(env!(\"OUT_DIR\"), \"/gen.rs\"));",
        ] {
            let why = read("include", &[("src/lib.rs", text)]).unwrap_err();
            assert!(why.contains("include! source"), "{text}: {why}");
        }
        one(
            "include-in-text",
            r#"fn f() { println!("include!(\"other.rs\")"); }"#,
        );
        one("include-test", r#"#[cfg(test)] include!("other.rs");"#);
        one(
            "include-data",
            r#"const DATA: &str = include_str!("words.txt");"#,
        );

        let scratch = Scratch::new("build-index-caller");
        let path = "crates/aqua/src/gen.rs";
        let roots = [path.to_owned()].into();
        scratch.write(path, r#"include!(concat!(env!("OUT_DIR"), "/gen.rs"));"#);
        assert!(of(&scratch.0, &roots).is_ok());
        scratch.write(path, r#"include!(concat!(env!("OUT_DIR"), "/other.rs"));"#);
        assert!(
            of(&scratch.0, &roots)
                .unwrap_err()
                .contains("include! source")
        );
    }

    #[test]
    fn aliases_of_source_includes_are_refused() {
        for (text, alias) in [
            ("use std::include as embed; embed!(\"other.rs\");", "embed"),
            (
                "use core::{r#include as r#include_str}; r#include_str!(\"other.rs\");",
                "include_str",
            ),
            (
                "macro_rules! body { () => { embed!(\"other.rs\"); } } use std::include as embed;",
                "embed",
            ),
            (
                "macro_rules! body { () => { use std::include as embed; embed!(\"other.rs\"); } }",
                "embed",
            ),
        ] {
            let why = read("include-alias", &[("src/lib.rs", text)]).unwrap_err();
            assert!(
                why.contains(&format!("{alias}! is an alias for include!")),
                "{why}"
            );
        }
        let why = read(
            "include-reexport",
            &[
                ("src/lib.rs", "pub use std::include as embed; mod sub;"),
                (
                    "src/sub.rs",
                    "use crate::embed as body; body!(\"other.rs\");",
                ),
            ],
        )
        .unwrap_err();
        assert!(why.starts_with("src/sub.rs: body!"), "{why}");
        one(
            "include-data-alias",
            "use std::include_bytes as bytes; const B: &[u8] = bytes!(\"data\");",
        );
    }

    #[test]
    fn macros_cannot_emit_unwalked_module_files() {
        for (text, expected) in [
            (
                "macro_rules! source { () => { mod hidden; } }",
                "a macro's external module",
            ),
            (
                "macro_rules! source { ($m:ident) => { mod $m; } }",
                "a macro's external module",
            ),
            (
                "macro_rules! source { ($p:literal) => { #[path = $p] mod hidden; } }",
                "a macro's #[path]",
            ),
        ] {
            let why = read("source-macro", &[("src/lib.rs", text)]).unwrap_err();
            assert!(why.contains(expected), "{text}: {why}");
        }
        one(
            "inline-module-macro",
            "macro_rules! source { () => { mod inside {} } }",
        );
    }

    #[test]
    fn macro_rules_cannot_substitute_the_name_of_a_macro_call() {
        let why = read(
            "macro-name-metavariable",
            &[
                (
                    "src/lib.rs",
                    r#"macro_rules! w { ($m:ident) => { $m!("hidden.rs"); } } w!(include);"#,
                ),
                ("src/hidden.rs", "fn hidden() {}"),
            ],
        )
        .unwrap_err();
        assert_eq!(
            why,
            "src/lib.rs: a macro-name metavariable $m! is not known to the static walker"
        );
        one(
            "macro-metavariable-comparison",
            "macro_rules! different { ($a:expr, $b:expr) => { $a != $b } }",
        );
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
            "fn f() { prima::r#AcceptedIngress::<C>::r#seal(x) }",
            "fn f() { try_it!(r#AcceptedIngress :: r#seal(x)) }",
            "use r#prima::{Peer, r#AcceptedIngress::{self, r#seal as harmless}};",
        ] {
            let pairs = one("pairs", text).pairs;
            assert!(pairs.contains("AcceptedIngress::seal"), "{text}: {pairs:?}");
        }
        let apart = one("apart", "fn f(a: AcceptedIngress) { key.seal(a) }");
        assert!(!apart.pairs.contains("AcceptedIngress::seal"));
    }

    #[test]
    fn macro_arguments_keep_qualified_and_generic_path_pairs() {
        for text in [
            "fn f() { vec![<prima::AcceptedIngress<()>>::seal(way, peer, ())] }",
            "fn f() { vec![<prima::AcceptedIngress::<Vec<()>>>::seal(way, peer, ())] }",
            "fn f() { vec![prima::AcceptedIngress::<Vec<()>>::seal(way, peer, ())] }",
            "use prima::AcceptedIngress as A; fn f() { vec![<A<()>>::seal(way, peer, ())] }",
            "type A<T> = prima::AcceptedIngress<T>; fn f() { outer!(vec![<A<()> as Maker>::seal(x)]) }",
        ] {
            let pairs = one("macro-path-pairs", text).pairs;
            assert!(pairs.contains("AcceptedIngress::seal"), "{text}: {pairs:?}");
        }
        let apart = one(
            "macro-unrelated-type",
            "fn f() { vec![<Other<prima::AcceptedIngress<()>>>::seal(x)] }",
        );
        assert!(apart.pairs.contains("Other::seal"));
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
