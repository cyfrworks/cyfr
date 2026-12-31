// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each crate says of itself: that it has no unsafe code, but one place
//! of the runner's, and that no release has its test doubles.

use std::collections::BTreeSet;
use std::path::Path;

use proc_macro2::{TokenStream, TokenTree};
use syn::punctuated::Punctuated;
use syn::{Attribute, Expr, Item, Lit, Meta, Token};
use toml::Value;

use crate::graph;
use crate::manifest::{Kind, Member, Workspace, joined};

const TESTKIT: &str = "testkit";
/// Its whole purpose is other crates' test doubles, and no image has it.
const FIXTURE: &str = "cyfr-fixture";

/// The one crate that takes up unsafe code, and the root it does it in, once:
/// the runner adopts the two sockets its keeper hands it by their descriptors.
/// Nothing safe takes an inherited socket where it runs: `pidfd_getfd`, by which
/// `cyfrd` does, is refused by the seccomp profile of the runner's container.
/// The crate's own lints deny unsafe code in all it is built from and tested by,
/// so each that stands says why, and its library and its build script forbid it.
/// The root is one file: it takes in no other, which could allow itself some.
const ADOPTS: (&str, &str) = (graph::RUNNER, "src/main.rs");

/// A line for each crate that does not say what it must.
pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = armed(&workspace.manifest, true);
    for path in [".cargo/config", ".cargo/config.toml"] {
        if workspace
            .root
            .join(path)
            .try_exists()
            .map_err(|why| format!("{path}: {why}"))?
        {
            let config = crate::manifest::table(&workspace.root, path)?;
            broken.extend(
                armed(&config, false)
                    .into_iter()
                    .map(|why| format!("{path}: {why}")),
            );
        }
    }
    if !forbids_everywhere(workspace) {
        broken.push(
            "Cargo.toml does not say `unsafe_code = \"forbid\"` in [workspace.lints.rust]"
                .to_owned(),
        );
    }
    for member in &workspace.members {
        let doubles = member.features().any(|(name, _)| name == TESTKIT);
        let adopts = (member.name == ADOPTS.0).then(|| format!("{}/{}", member.folder, ADOPTS.1));
        if adopts.is_some() {
            if lint_level(&member.manifest) != Some("deny") {
                broken.push(format!(
                    "{}/Cargo.toml does not say `unsafe_code = \"deny\"` in [lints.rust]",
                    member.folder
                ));
            }
            if let Some(path) = build_script(&workspace.root, member)? {
                let (_, file) = source(&workspace.root, &path)?;
                if !file.attrs.iter().any(forbids_unsafe) {
                    broken.push(format!("{path} does not say #![forbid(unsafe_code)]"));
                }
            }
        } else if !inherits_lints(member) {
            broken.push(format!(
                "{}/Cargo.toml does not say `[lints] workspace = true`",
                member.folder
            ));
        }
        for path in roots(&workspace.root, member)? {
            let (text, file) = source(&workspace.root, &path)?;
            if adopts.as_ref() == Some(&path) {
                for (word, may) in [("unsafe", 1), ("mod", 0), ("include", 0)] {
                    let said = says(&text, word).map_err(|why| format!("{path}: {why}"))?;
                    if said != may {
                        broken.push(format!("{path} says `{word}` {said} times, and may {may}"));
                    }
                }
            } else if !file.attrs.iter().any(forbids_unsafe) {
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
        if member.name != FIXTURE {
            broken.extend(ordinary_testkit(member));
        }
    }
    Ok(broken)
}

/// Whether what every crate inherits forbids unsafe code. rustc then holds
/// each target of theirs to it, a build script and a test as a library.
fn forbids_everywhere(workspace: &Workspace) -> bool {
    let shared = workspace.manifest.get("workspace");
    shared.and_then(Value::as_table).and_then(lint_level) == Some("forbid")
}

/// The level `holder`, a workspace or a package, has unsafe code at.
fn lint_level(holder: &toml::Table) -> Option<&str> {
    let lint = holder.get("lints")?.get("rust")?.get("unsafe_code")?;
    // Its level alone, or in a table beside its priority.
    lint.get("level").unwrap_or(lint).as_str()
}

/// The text of the file at `path`, and what it reads as.
fn source(root: &Path, path: &str) -> Result<(String, syn::File), String> {
    let text = std::fs::read_to_string(root.join(path)).map_err(|why| format!("{path}: {why}"))?;
    let file = syn::parse_file(&text).map_err(|why| format!("{path}: {why}"))?;
    Ok((text, file))
}

/// How many times `text`, a file's source, says `word` in its code, in a macro's
/// too: `unsafe` once for each block, function, implementation and trait, and
/// `mod` once for each module, wherever it is.
fn says(text: &str, word: &str) -> Result<usize, String> {
    fn within(tokens: TokenStream, word: &str) -> usize {
        let each = tokens.into_iter().map(|token| match token {
            TokenTree::Ident(said) => usize::from(said == word),
            TokenTree::Group(group) => within(group.stream(), word),
            TokenTree::Punct(_) | TokenTree::Literal(_) => 0,
        });
        each.sum()
    }
    let tokens = text.parse().map_err(|why| format!("{why}"))?;
    Ok(within(tokens, word))
}

pub fn inherits_lints(member: &Member) -> bool {
    let lints = member.manifest.get("lints");
    lints
        .and_then(|lints| lints.get("workspace"))
        .and_then(Value::as_bool)
        == Some(true)
}

/// The roots of the library and the programs of `member`: what a release
/// has, and where each says for itself what it forbids and refuses.
pub fn roots(root: &Path, member: &Member) -> Result<BTreeSet<String>, String> {
    let folder = &member.folder;
    let given = |target: &Value| {
        let path = target.get("path").and_then(Value::as_str)?;
        Some(format!("{folder}/{path}"))
    };
    let library = member.manifest.get("lib").and_then(given);
    let programs = member.manifest.get("bin").and_then(Value::as_array);
    let mut roots: BTreeSet<String> = programs
        .into_iter()
        .flatten()
        .filter_map(given)
        .chain(library)
        .collect();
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
            found.push(if name.ends_with(".rs") {
                format!("{folder}/src/bin/{name}")
            } else {
                format!("{folder}/src/bin/{name}/main.rs")
            });
        }
    }
    roots.extend(found.into_iter().filter(|path| root.join(path).is_file()));
    if roots.is_empty() {
        return Err(format!("{folder}: no crate root found, so none was read"));
    }
    Ok(roots)
}

/// The build script is hosted by Cargo. It inherits the workspace's lints
/// and is checked for restricted uses alongside the release's Rust code.
pub fn build_script(root: &Path, member: &Member) -> Result<Option<String>, String> {
    let build = build_option(&member.manifest);
    let Some(path) = build_script_path(member)? else {
        return Ok(None);
    };
    match root.join(&path).symlink_metadata() {
        Ok(_) => Ok(Some(path)),
        Err(why) if why.kind() == std::io::ErrorKind::NotFound && build.is_none() => Ok(None),
        Err(why) => Err(format!("{path}: {why}")),
    }
}

/// The path Cargo takes, including an explicitly named script that is gone.
pub fn build_script_path(member: &Member) -> Result<Option<String>, String> {
    let build = build_option(&member.manifest);
    if build.and_then(Value::as_bool) == Some(false) {
        return Ok(None);
    }
    let file = build.and_then(Value::as_str).unwrap_or("build.rs");
    joined(&member.folder, file).map(Some)
}

pub fn build_option(manifest: &toml::Table) -> Option<&Value> {
    manifest
        .get("package")
        .and_then(|package| package.get("build"))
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

pub fn is_testkit(meta: &Meta) -> bool {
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
fn armed(manifest: &toml::Table, check_inheritance: bool) -> Vec<String> {
    let Some(profiles) = manifest.get("profile").and_then(Value::as_table) else {
        return Vec::new();
    };
    let mut broken = Vec::new();
    for (name, profile) in profiles {
        if ["dev", "test"].contains(&name.as_str()) {
            continue;
        }
        if debug_assertions(profile) == Some(true)
            || check_inheritance && inherited_assertions(profiles, name)
        {
            broken.push(format!(
                "the {name} profile has debug assertions, so no guard refuses `{TESTKIT}`"
            ));
        }
        for (package, options) in profile
            .get("package")
            .and_then(Value::as_table)
            .into_iter()
            .flatten()
        {
            if debug_assertions(options) == Some(true) {
                broken.push(format!(
                    "the {name} profile enables debug assertions for {package}, so its guard cannot refuse `{TESTKIT}`"
                ));
            }
        }
    }
    broken
}

fn debug_assertions(options: &Value) -> Option<bool> {
    options.get("debug-assertions").and_then(Value::as_bool)
}

fn inherited_assertions<'a>(profiles: &'a toml::Table, mut name: &'a str) -> bool {
    let mut seen = BTreeSet::new();
    while seen.insert(name) {
        let profile = profiles.get(name);
        if let Some(enabled) = profile.and_then(debug_assertions) {
            return enabled;
        }
        match profile
            .and_then(|profile| profile.get("inherits"))
            .and_then(Value::as_str)
        {
            Some(parent) => name = parent,
            None => return ["dev", "test"].contains(&name),
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    const ROOT: &str = "[workspace]\nmembers = ['crates/arca']\n\
        [workspace.lints.rust]\nunsafe_code = 'forbid'\n";
    const MANIFEST: &str = "[package]\nname = 'arca'\n\
        [lints]\nworkspace = true\n[features]\ntestkit = []\n";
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
    fn the_runner_takes_up_unsafe_code_once_and_nowhere_else() {
        const RUNNER: &str = "[package]\nname = 'cyfr-runner'\n";
        const LINTS: &str = "[lints.rust]\nunsafe_code = 'deny'\n";
        const FORBIDS: &str = "#![forbid(unsafe_code)]\n";
        const ADOPTS: &str = "/// Not unsafe.\nfn adopt() { let of = unsafe { f() }; }\n";
        let of = |name: &str, lints: &str, lib: &str, main: &str| {
            let files = [("src/lib.rs", lib), ("src/main.rs", main)];
            of(name, ROOT, &format!("{RUNNER}{lints}"), &files)
        };
        assert!(of("adopts", LINTS, FORBIDS, ADOPTS).is_empty());
        let main = "crates/arca/src/main.rs says `unsafe`";
        assert_eq!(
            of("twice", LINTS, FORBIDS, &ADOPTS.repeat(2)),
            [format!("{main} 2 times, and may 1")]
        );
        assert_eq!(
            of("none", LINTS, FORBIDS, "fn main() {}"),
            [format!("{main} 0 times, and may 1")]
        );
        assert_eq!(
            of("library", LINTS, "", ADOPTS),
            ["crates/arca/src/lib.rs does not say #![forbid(unsafe_code)]"]
        );
        let lints =
            ["crates/arca/Cargo.toml does not say `unsafe_code = \"deny\"` in [lints.rust]"];
        for (name, instead) in [
            ("nothing-said", ""),
            ("warned", "[lints.rust]\nunsafe_code = 'warn'\n"),
            ("elsewhere", "[lints.clippy]\nunsafe_code = 'deny'\n"),
        ] {
            assert_eq!(of(name, instead, FORBIDS, ADOPTS), lints);
        }
        // Another file it takes in could allow itself some.
        for (word, takes) in [
            ("mod", "mod helper;\n"),
            ("mod", "fn f() { #[path = \"helper.rs\"] mod helper; }\n"),
            ("mod", "mod helper { fn f() {} }\n"),
            ("include", "include!(\"helper.rs\");\n"),
        ] {
            assert_eq!(
                of("takes-in", LINTS, FORBIDS, &format!("{takes}{ADOPTS}")),
                [format!(
                    "crates/arca/src/main.rs says `{word}` 1 times, and may 0"
                )],
                "{takes}"
            );
        }
        // So could a build script, which `deny` alone does not stop.
        let built = |name: &str, more: &str, script: (&str, &str)| {
            let files = [("src/lib.rs", FORBIDS), ("src/main.rs", ADOPTS), script];
            self::of(name, ROOT, &format!("{RUNNER}{more}{LINTS}"), &files)
        };
        let script = "fn main() {}\n";
        let forbids = format!("{FORBIDS}{script}");
        for (name, more, path) in [
            ("script", "", "build.rs"),
            ("script-named", "build = 'other.rs'\n", "other.rs"),
        ] {
            assert_eq!(
                built(name, more, (path, script)),
                [format!(
                    "crates/arca/{path} does not say #![forbid(unsafe_code)]"
                )]
            );
            assert!(built(name, more, (path, &forbids)).is_empty(), "{path}");
        }
        // It is the runner's alone.
        let teller = "[package]\nname = 'teller'\n[lints]\nworkspace = true\n";
        let said = self::of(
            "teller-adopts",
            ROOT,
            teller,
            &[("src/lib.rs", FORBIDS), ("src/main.rs", ADOPTS)],
        );
        assert_eq!(
            said,
            ["crates/arca/src/main.rs does not say #![forbid(unsafe_code)]"]
        );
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
    fn a_crate_that_does_not_inherit_the_lints_is_refused() {
        let missing = ["crates/arca/Cargo.toml does not say `[lints] workspace = true`"];
        for (name, instead) in [
            ("no-lints", ""),
            ("not-inherited", "[lints]\nworkspace = false\n"),
            ("its-own", "[lints.rust]\nunsafe_code = 'forbid'\n"),
        ] {
            let manifest = MANIFEST.replace("[lints]\nworkspace = true\n", instead);
            assert_ne!(manifest, MANIFEST);
            // The library's own word covers no build script and no test.
            let said = of(name, ROOT, &manifest, &[("src/lib.rs", LIB)]);
            assert_eq!(said, missing, "{name}");
        }
    }

    #[test]
    fn a_workspace_whose_lints_do_not_forbid_it_is_refused() {
        let with = |name: &str, lints: &str| {
            let root = ROOT.replace("[workspace.lints.rust]\nunsafe_code = 'forbid'\n", lints);
            of(name, &root, MANIFEST, &[("src/lib.rs", LIB)])
        };
        let table = "[workspace.lints.rust]\nunsafe_code = { level = 'forbid', priority = 1 }\n";
        assert!(with("table", table).is_empty());
        for (name, lints) in [
            ("none", ""),
            ("denied", "[workspace.lints.rust]\nunsafe_code = 'deny'\n"),
            (
                "other-tool",
                "[workspace.lints.clippy]\nunsafe_code = 'forbid'\n",
            ),
            ("other-lint", "[workspace.lints.rust]\nunused = 'forbid'\n"),
        ] {
            assert_eq!(
                with(name, lints),
                ["Cargo.toml does not say `unsafe_code = \"forbid\"` in [workspace.lints.rust]"],
                "{name}"
            );
        }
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

    #[test]
    fn release_package_overrides_cannot_enable_debug_assertions() {
        let profile = format!(
            "{ROOT}[profile.release]\ndebug-assertions = false\n\
            [profile.release.package.arca]\ndebug-assertions = true\n\
            [profile.release.package.'*']\ndebug-assertions = true\n\
            [profile.dev.package.arca]\ndebug-assertions = true\n\
            [profile.test.package.arca]\ndebug-assertions = true\n"
        );
        assert_eq!(
            of("package-profile", &profile, MANIFEST, &[("src/lib.rs", LIB)]),
            ["*", "arca"].map(|package| format!(
                "the release profile enables debug assertions for {package}, so its guard cannot refuse `testkit`"
            ))
        );
    }
    #[test]
    fn a_custom_profile_cannot_inherit_dev_assertions() {
        let profile = format!(
            "{ROOT}[profile.derived]\ninherits = 'dev'\n\
             [profile.preview]\ninherits = 'derived'\n\
             [profile.disabled]\ninherits = 'dev'\ndebug-assertions = false\n"
        );
        assert_eq!(
            of(
                "inherited-profile",
                &profile,
                MANIFEST,
                &[("src/lib.rs", LIB)]
            ),
            ["derived", "preview"].map(|name| format!(
                "the {name} profile has debug assertions, so no guard refuses `testkit`"
            ))
        );
    }

    #[test]
    fn cargo_configuration_cannot_enable_release_assertions() {
        let scratch = Scratch::new("cargo-profile-config");
        scratch.write("Cargo.toml", ROOT);
        scratch.write("crates/arca/Cargo.toml", MANIFEST);
        scratch.write("crates/arca/src/lib.rs", LIB);
        scratch.write(
            ".cargo/config.toml",
            "[profile.release]\ndebug-assertions = true\n",
        );
        let workspace = Workspace::read(&scratch.0).unwrap();
        assert_eq!(
            broken(&workspace).unwrap(),
            [
                ".cargo/config.toml: the release profile has debug assertions, so no guard refuses `testkit`"
            ]
        );
    }
}
