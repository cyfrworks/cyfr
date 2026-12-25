// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each crate says of itself: that it has no unsafe code, and that no
//! release has its test doubles.

use std::collections::BTreeSet;
use std::path::Path;

use syn::punctuated::Punctuated;
use syn::{Attribute, Expr, Item, Lit, Meta, Token};
use toml::Value;

use crate::changes::names;
use crate::manifest::{Kind, Member, Workspace, joined};

const TESTKIT: &str = "testkit";
/// Its whole purpose is other crates' test doubles, and no image has it.
const FIXTURE: &str = "cyfr-fixture";

/// A line for each crate that does not say what it must.
pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = armed(workspace);
    for member in &workspace.members {
        let doubles = member.features().any(|(name, _)| name == TESTKIT);
        let roots = Roots::of(&workspace.root, member)?;
        for path in &roots.shipped {
            let file = parsed(path, &read(&workspace.root, path)?)?;
            if !file.attrs.iter().any(forbids_unsafe) {
                broken.push(format!("{path} does not say #![forbid(unsafe_code)]"));
            }
            if doubles && !file.items.iter().any(refuses_release) {
                broken.push(format!(
                    "{path} has no compile_error! under #[cfg(all(feature = \"{TESTKIT}\", \
                     not(debug_assertions)))], and {} has a `{TESTKIT}` feature",
                    member.name
                ));
            }
        }
        for path in &roots.others {
            let file = parsed(path, &read(&workspace.root, path)?)?;
            if !file.attrs.iter().any(forbids_unsafe) {
                broken.extend(unsafe_in(&workspace.root, path)?);
            }
        }
        if member.name != FIXTURE {
            broken.extend(ordinary_testkit(member));
        }
    }
    Ok(broken)
}

/// The root files of a crate's targets, which a crate-wide attribute is
/// written in.
struct Roots {
    /// Its library and its programs.
    shipped: BTreeSet<String>,
    /// What builds it and what tests it. No release has them, so they need
    /// say nothing of unsafe code as long as they hold none.
    others: BTreeSet<String>,
}

impl Roots {
    fn of(root: &Path, member: &Member) -> Result<Self, String> {
        let targets =
            |table: &str, known: &[&str], folder: &str| targets(root, member, table, known, folder);
        let mut shipped = targets("lib", &["src/lib.rs"], "")?;
        shipped.extend(targets("bin", &["src/main.rs"], "src/bin")?);
        let mut others = targets("test", &[], "tests")?;
        others.extend(targets("example", &[], "examples")?);
        others.extend(targets("bench", &[], "benches")?);
        let package = member.manifest.get("package");
        let script = package.and_then(|it| it.get("build"));
        if script.and_then(Value::as_bool) != Some(false) {
            let script = script.and_then(Value::as_str);
            let path = format!("{}/{}", member.folder, script.unwrap_or("build.rs"));
            if script.is_some() || root.join(&path).is_file() {
                others.insert(path);
            }
        }
        if shipped.is_empty() {
            let folder = &member.folder;
            return Err(format!("{folder}: no crate root found, so none was read"));
        }
        Ok(Self { shipped, others })
    }
}

/// The roots of one kind of target: those the manifest gives a path in
/// `table`, and those Cargo finds with no word of it.
fn targets(
    root: &Path,
    member: &Member,
    table: &str,
    known: &[&str],
    folder: &str,
) -> Result<BTreeSet<String>, String> {
    let at = &member.folder;
    // `[lib]` is one table, and the others are lists of them.
    let given = member.manifest.get(table).map(|table| match table {
        Value::Array(each) => each.as_slice(),
        one => std::slice::from_ref(one),
    });
    let mut paths: BTreeSet<String> = given
        .into_iter()
        .flatten()
        .filter_map(|target| Some(format!("{at}/{}", target.get("path")?.as_str()?)))
        .collect();
    let mut found: Vec<String> = known.iter().map(|path| format!("{at}/{path}")).collect();
    if !folder.is_empty()
        && let Ok(entries) = std::fs::read_dir(root.join(at).join(folder))
    {
        for entry in entries {
            let entry = entry.map_err(|why| format!("{at}/{folder}: {why}"))?;
            let name = entry.file_name();
            let name = name.to_string_lossy();
            found.push(if name.ends_with(".rs") {
                format!("{at}/{folder}/{name}")
            } else {
                format!("{at}/{folder}/{name}/main.rs")
            });
        }
    }
    paths.extend(found.into_iter().filter(|path| root.join(path).is_file()));
    Ok(paths)
}

fn read(root: &Path, path: &str) -> Result<String, String> {
    std::fs::read_to_string(root.join(path)).map_err(|why| format!("{path}: {why}"))
}

fn parsed(path: &str, text: &str) -> Result<syn::File, String> {
    syn::parse_file(text).map_err(|why| format!("{path}: {why}"))
}

/// A line for each file of the target at `path` that has the word `unsafe`:
/// the root, its modules and what they include by a path. The word is
/// enough, in a comment too, so that nothing has to be understood to be
/// refused.
fn unsafe_in(root: &Path, path: &str) -> Result<Vec<String>, String> {
    let mut broken = Vec::new();
    let mut read_already = BTreeSet::new();
    // Each file with the folder its own modules are in.
    let mut left = vec![(path.to_owned(), parent(path).to_owned())];
    while let Some((path, folder)) = left.pop() {
        if !read_already.insert(path.clone()) {
            continue;
        }
        let text = read(root, &path)?;
        if names(&text, "unsafe") {
            broken.push(format!("{path} holds `unsafe`, and its crate allows it"));
        }
        for included in text.split("include!(\"").skip(1) {
            let name = included.split('"').next().unwrap_or_default();
            let at = joined(parent(&path), name)?;
            left.push((at.clone(), parent(&at).to_owned()));
        }
        modules(
            root,
            &path,
            &folder,
            &parsed(&path, &text)?.items,
            &mut left,
        )?;
    }
    Ok(broken)
}

/// Adds the files of the modules `items` declare to `left`.
fn modules(
    root: &Path,
    path: &str,
    folder: &str,
    items: &[Item],
    left: &mut Vec<(String, String)>,
) -> Result<(), String> {
    for item in items {
        let Item::Mod(module) = item else { continue };
        let name = module.ident.to_string();
        let inside = format!("{folder}/{name}");
        if let Some((_, items)) = &module.content {
            modules(root, path, &inside, items, left)?;
            continue;
        }
        let given = module.attrs.iter().find_map(|attribute| {
            let Meta::NameValue(pair) = &attribute.meta else {
                return None;
            };
            let Expr::Lit(value) = &pair.value else {
                return None;
            };
            let Lit::Str(given) = &value.lit else {
                return None;
            };
            pair.path.is_ident("path").then(|| given.value())
        });
        // A file at a given path has its modules beside it.
        let (at, inside) = match given {
            Some(given) => {
                let at = joined(parent(path), &given)?;
                let beside = parent(&at).to_owned();
                (at, beside)
            }
            None if root.join(format!("{inside}.rs")).is_file() => (format!("{inside}.rs"), inside),
            None => (format!("{inside}/mod.rs"), inside),
        };
        left.push((at, inside));
    }
    Ok(())
}

fn parent(path: &str) -> &str {
    path.rsplit_once('/').map_or("", |(folder, _)| folder)
}

fn listed(attribute: &Attribute) -> Vec<Meta> {
    attribute
        .parse_args_with(Punctuated::<Meta, Token![,]>::parse_terminated)
        .map(|metas| metas.into_iter().collect())
        .unwrap_or_default()
}

fn forbids_unsafe(attribute: &Attribute) -> bool {
    attribute.path().is_ident("forbid")
        && listed(attribute)
            .iter()
            .any(|meta| meta.path().is_ident("unsafe_code"))
}

/// `compile_error!` under exactly the condition a release build with the
/// doubles meets. One more predicate would be a build it lets by.
fn refuses_release(item: &Item) -> bool {
    let Item::Macro(item) = item else {
        return false;
    };
    let conditions: Vec<Meta> = item
        .attrs
        .iter()
        .filter(|attribute| attribute.path().is_ident("cfg"))
        .flat_map(listed)
        .collect();
    let [Meta::List(all)] = &conditions[..] else {
        return false;
    };
    let parse = Punctuated::<Meta, Token![,]>::parse_terminated;
    let Ok(each) = all.parse_args_with(parse) else {
        return false;
    };
    item.mac.path.is_ident("compile_error")
        && all.path.is_ident("all")
        && each.len() == 2
        && each.iter().any(is_testkit)
        && each.iter().any(is_release)
}

fn is_testkit(meta: &Meta) -> bool {
    let Meta::NameValue(pair) = meta else {
        return false;
    };
    let Expr::Lit(value) = &pair.value else {
        return false;
    };
    pair.path.is_ident("feature") && matches!(&value.lit, Lit::Str(name) if name.value() == TESTKIT)
}

fn is_release(meta: &Meta) -> bool {
    matches!(meta, Meta::List(not) if not.path.is_ident("not")
        && not.parse_args::<Meta>().is_ok_and(|it| it.path().is_ident("debug_assertions")))
}

/// The ways `member` turns test doubles on outside of tests.
fn ordinary_testkit(member: &Member) -> Vec<String> {
    let name = &member.name;
    let mut broken = Vec::new();
    for dependency in &member.dependencies {
        if dependency.kind != Kind::Development && dependency.features.contains(TESTKIT) {
            broken.push(format!(
                "{name} has {}'s test doubles outside of its tests",
                dependency.package
            ));
        }
    }
    for (feature, enables) in member.features() {
        let on = enables
            .iter()
            .find(|it| *it == TESTKIT || it.ends_with(&format!("/{TESTKIT}")));
        if let Some(on) = on.filter(|_| feature != TESTKIT) {
            broken.push(format!("{name}'s `{feature}` feature turns on {on}"));
        }
    }
    broken
}

/// The profiles of a release that have debug assertions on, under which no
/// guard refuses anything.
fn armed(workspace: &Workspace) -> Vec<String> {
    workspace
        .manifest
        .get("profile")
        .and_then(Value::as_table)
        .into_iter()
        .flatten()
        .filter(|(name, profile)| {
            !["dev", "test"].contains(&name.as_str())
                && profile.get("debug-assertions").and_then(Value::as_bool) == Some(true)
        })
        .map(|(name, _)| {
            format!("the {name} profile has debug assertions, so no guard refuses `{TESTKIT}`")
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    const ROOT: &str = "[workspace]\nmembers = ['crates/arca']\n";
    const MANIFEST: &str = "[package]\nname = 'arca'\n[features]\ntestkit = []\n";
    const LIB: &str = "//! Arca.\n#![forbid(unsafe_code)]\n\
        #[cfg(all(feature = \"testkit\", not(debug_assertions)))]\n\
        compile_error!(\"no\");\n";

    const UNGUARDED: &str = "crates/arca/src/lib.rs has no compile_error! under \
        #[cfg(all(feature = \"testkit\", not(debug_assertions)))], and arca has a `testkit` feature";

    fn of(name: &str, root: &str, manifest: &str, files: &[(&str, &str)]) -> Vec<String> {
        let scratch = Scratch::new(name);
        scratch.write("Cargo.toml", root);
        scratch.write("crates/arca/Cargo.toml", manifest);
        for (path, text) in files {
            scratch.write(&format!("crates/arca/{path}"), text);
        }
        match broken(&Workspace::read(&scratch.0).unwrap()) {
            Ok(broken) => broken,
            Err(why) => vec![format!("error: {why}")],
        }
    }

    fn lib(name: &str, text: &str) -> Vec<String> {
        of(name, ROOT, MANIFEST, &[("src/lib.rs", text)])
    }

    #[test]
    fn a_crate_that_says_both_is_whole() {
        assert_eq!(lib("whole", LIB), [] as [String; 0]);
        let other_way = LIB.replace(
            "feature = \"testkit\", not(debug_assertions)",
            "not(debug_assertions), feature = \"testkit\"",
        );
        assert_eq!(lib("other-way", &other_way), [] as [String; 0]);
    }

    #[test]
    fn a_root_that_allows_unsafe_code_is_refused() {
        let missing = ["crates/arca/src/lib.rs does not say #![forbid(unsafe_code)]"];
        for (name, instead) in [
            ("nothing", ""),
            ("comment", "// #![forbid(unsafe_code)]"),
            ("deny", "#![deny(unsafe_code)]"),
            ("another", "#![forbid(unused)]"),
            ("only-if", "#![cfg_attr(test, forbid(unsafe_code))]"),
        ] {
            let text = LIB.replace("#![forbid(unsafe_code)]", instead);
            assert_eq!(lib(name, &text), missing, "{instead}");
        }
    }

    #[test]
    fn every_program_is_a_root() {
        let manifest = format!("{MANIFEST}[[bin]]\nname = 'x'\npath = 'src/x.rs'\n");
        let files = [
            ("src/lib.rs", LIB),
            ("src/main.rs", "fn main() {}"),
            ("src/x.rs", "fn main() {}"),
            ("src/bin/one.rs", "fn main() {}"),
            ("src/bin/two/main.rs", "fn main() {}"),
        ];
        // The library's guard and its word are its own alone.
        let said = of("programs", ROOT, &manifest, &files);
        for path in ["bin/one.rs", "bin/two/main.rs", "main.rs", "x.rs"] {
            let path = format!("crates/arca/src/{path}");
            let word = format!("{path} does not say #![forbid(unsafe_code)]");
            let guard = UNGUARDED.replace("crates/arca/src/lib.rs", &path);
            assert!(said.contains(&word) && said.contains(&guard), "{said:?}");
        }
        assert_eq!(said.len(), 8, "{said:?}");
    }

    #[test]
    fn what_builds_and_tests_a_crate_says_so_or_holds_none() {
        let with = |name: &str, more: &str, files: &[(&str, &str)]| {
            let mut all = vec![("src/lib.rs", LIB)];
            all.extend(files);
            of(name, ROOT, &format!("{MANIFEST}{more}"), &all)
        };
        let bad = "fn x() { unsafe {} }";
        for path in [
            "build.rs",
            "tests/one.rs",
            "tests/two/main.rs",
            "examples/one.rs",
            "benches/one.rs",
        ] {
            assert!(with("harmless", "", &[(path, "fn main() {}")]).is_empty());
            assert!(
                with(
                    "said",
                    "",
                    &[(path, "#![forbid(unsafe_code)]\nfn main() {}")]
                )
                .is_empty()
            );
            let line = format!("crates/arca/{path} holds `unsafe`, and its crate allows it");
            assert_eq!(with("bad", "", &[(path, bad)]), [line]);
        }
        let elsewhere = "[[test]]\nname = 'x'\npath = 'checks/x.rs'\n";
        assert_eq!(
            with("elsewhere", elsewhere, &[("checks/x.rs", bad)]).len(),
            1
        );

        // In a module, wherever it is, and in what a file includes.
        for (root, module) in [
            (
                "#[path = \"../build/index.rs\"]\nmod index;",
                "../build/index.rs",
            ),
            ("mod one;", "one.rs"),
            ("mod one;", "one/mod.rs"),
            ("mod one { mod two; }", "one/two.rs"),
            ("fn x() { include!(\"y.rs\"); }", "y.rs"),
        ] {
            let said = with("module", "", &[("build.rs", root), (module, bad)]);
            assert_eq!(said.len(), 1, "{root}: {said:?}");
            assert!(said[0].contains("holds `unsafe`"), "{said:?}");
        }
        let deeper = [
            ("build.rs", "mod one;"),
            ("one.rs", "mod two;"),
            ("one/two.rs", bad),
        ];
        assert_eq!(with("deeper", "", &deeper).len(), 1);
        let gone = with("gone", "", &[("build.rs", "mod one;")]);
        assert!(
            gone[0].starts_with("error: crates/arca/one/mod.rs"),
            "{gone:?}"
        );
        let named = MANIFEST.replace("[features]", "build = 'make.rs'\n[features]");
        let files = [("src/lib.rs", LIB), ("make.rs", bad)];
        assert_eq!(of("named", ROOT, &named, &files).len(), 1);
    }

    #[test]
    fn a_crate_with_no_root_is_an_error() {
        let said = of("no-root", ROOT, MANIFEST, &[]);
        assert_eq!(
            said,
            ["error: crates/arca: no crate root found, so none was read"]
        );
    }

    #[test]
    fn doubles_a_release_could_have_are_refused() {
        for (name, from, to) in [
            ("no-guard", "compile_error!(\"no\");", "mod x {}"),
            ("no-error", "compile_error!", "println!"),
            (
                "narrower",
                "not(debug_assertions)",
                "not(debug_assertions), unix",
            ),
            ("any", "all(", "any("),
            ("tests", "not(debug_assertions)", "debug_assertions"),
            ("another", "\"testkit\"", "\"other\""),
        ] {
            let said = lib(name, &LIB.replace(from, to));
            assert_eq!(said, [UNGUARDED], "{name}");
        }
    }

    #[test]
    fn doubles_turned_on_outside_of_tests_are_refused() {
        let with = |name: &str, root: &str, more: &str| {
            let manifest = format!("{MANIFEST}{more}");
            of(name, root, &manifest, &[("src/lib.rs", LIB)])
        };
        assert_eq!(
            with("default", ROOT, "default = ['testkit']\n"),
            ["arca's `default` feature turns on testkit"]
        );
        assert_eq!(
            with("through", ROOT, "extra = ['prima/testkit']\n"),
            ["arca's `extra` feature turns on prima/testkit"]
        );
        let depends = |table: &str| {
            format!("[{table}]\nprima = {{ path = '../prima', features = ['testkit'] }}\n")
        };
        assert_eq!(
            with("ordinary", ROOT, &depends("dependencies")),
            ["arca has prima's test doubles outside of its tests"]
        );
        assert!(with("in-tests", ROOT, &depends("dev-dependencies")).is_empty());
        let profile = format!("{ROOT}[profile.release]\ndebug-assertions = true\n");
        assert_eq!(
            with("profile", &profile, ""),
            ["the release profile has debug assertions, so no guard refuses `testkit`"]
        );
    }
}
