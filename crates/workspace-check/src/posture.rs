// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each crate says of itself: that it has no unsafe code, and that no
//! release has its test doubles.

use std::path::Path;

use syn::punctuated::Punctuated;
use syn::{Attribute, Expr, Item, Lit, Meta, Token};
use toml::Value;

use crate::manifest::{Kind, Member, Workspace};

const TESTKIT: &str = "testkit";
/// Its whole purpose is other crates' test doubles, and no image has it.
const FIXTURE: &str = "cyfr-fixture";

/// A line for each crate that does not say what it must.
pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = armed(workspace);
    for member in &workspace.members {
        let roots = roots(&workspace.root, member)?;
        let mut guarded = false;
        for path in &roots {
            let text = std::fs::read_to_string(workspace.root.join(path))
                .map_err(|why| format!("{path}: {why}"))?;
            let file = syn::parse_file(&text).map_err(|why| format!("{path}: {why}"))?;
            if !file.attrs.iter().any(forbids_unsafe) {
                broken.push(format!("{path} does not say #![forbid(unsafe_code)]"));
            }
            guarded |= file.items.iter().any(refuses_release);
        }
        if member.features().any(|(name, _)| name == TESTKIT) && !guarded {
            broken.push(format!(
                "{} has a `{TESTKIT}` feature, and no compile_error! under \
                 #[cfg(all(feature = \"{TESTKIT}\", not(debug_assertions)))] at its root",
                member.name
            ));
        }
        if member.name != FIXTURE {
            broken.extend(ordinary_testkit(member));
        }
    }
    Ok(broken)
}

/// The roots of the libraries and programs of `member`: the files a
/// crate-wide attribute is written in.
fn roots(root: &Path, member: &Member) -> Result<Vec<String>, String> {
    let folder = &member.folder;
    let given = |target: &Value| {
        let path = target.get("path").and_then(Value::as_str)?;
        Some(format!("{folder}/{path}"))
    };
    let mut roots: Vec<String> = member
        .manifest
        .get("lib")
        .and_then(given)
        .into_iter()
        .collect();
    let programs = member.manifest.get("bin").and_then(Value::as_array);
    roots.extend(programs.into_iter().flatten().filter_map(given));
    // What Cargo takes for one without being told.
    let mut found = vec![
        format!("{folder}/src/lib.rs"),
        format!("{folder}/src/main.rs"),
    ];
    if let Ok(entries) = std::fs::read_dir(root.join(folder).join("src/bin")) {
        for entry in entries {
            let entry = entry.map_err(|why| format!("{folder}/src/bin: {why}"))?;
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.ends_with(".rs") {
                found.push(format!("{folder}/src/bin/{name}"));
            } else {
                found.push(format!("{folder}/src/bin/{name}/main.rs"));
            }
        }
    }
    roots.extend(found.into_iter().filter(|path| root.join(path).is_file()));
    roots.sort();
    roots.dedup();
    if roots.is_empty() {
        return Err(format!("{folder}: no crate root found, so none was read"));
    }
    Ok(roots)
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
        let said = of("programs", ROOT, &manifest, &files);
        for path in ["bin/one.rs", "bin/two/main.rs", "main.rs", "x.rs"] {
            let line = format!("crates/arca/src/{path} does not say #![forbid(unsafe_code)]");
            assert!(said.contains(&line), "{said:?}");
        }
        assert_eq!(said.len(), 4, "{said:?}");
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
            assert!(
                said.len() == 1 && said[0].starts_with("arca has a `testkit` feature, and no"),
                "{name}: {said:?}"
            );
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
