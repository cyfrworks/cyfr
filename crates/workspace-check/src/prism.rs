// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The native client's own workspace, `apps/prism/` (VERIFICATION §5). It
//! stands apart because what it is built of has no place in `cyfrd`'s
//! lockfile, and is held to a contract of its own: one way into the home's
//! workspace, and the lints, the compiler, the sources and the licenses the
//! home's has. A tree without the folder has nothing to hold.

use std::collections::BTreeSet;

use toml::{Table, Value};

use crate::manifest::{self, Workspace};
use crate::posture;

pub const PRISM: &str = "apps/prism/";

/// The one way in: `prism-host` reads the codecs both ends of a device's
/// channel read.
const HOST: &str = "prism-host";
const INTO: (&str, &str) = ("prima", "crates/prima");

/// A line for each thing that is not as it has to be.
pub fn broken(home: &Workspace) -> Result<Vec<String>, String> {
    let place = PRISM.trim_end_matches('/');
    if !home.root.join(place).exists() {
        return Ok(Vec::new());
    }
    let prism = Workspace::within(&home.root, place)?;
    let mut broken = edges(home, &prism);
    for (what, at) in [
        ("lints", &["workspace", "lints"][..]),
        ("rust-version", &["workspace", "package", "rust-version"]),
    ] {
        let of = |manifest| held(manifest, at);
        if of(&home.manifest).is_none() || of(&prism.manifest) != of(&home.manifest) {
            broken.push(format!(
                "{PRISM}Cargo.toml has other {what} than the home's"
            ));
        }
    }
    let host = prism.members.iter().find(|member| member.name == HOST);
    if !host.is_some_and(posture::inherits_lints) {
        broken.push(format!("{HOST} does not say `[lints] workspace = true`"));
    }
    if !home.root.join(PRISM).join("Cargo.lock").is_file() {
        broken.push(format!("{PRISM}Cargo.lock is not there"));
    }
    let (theirs, own) = (
        manifest::table(&home.root, "deny.toml")?,
        manifest::table(&home.root, &format!("{PRISM}deny.toml"))?,
    );
    let wider = admits_more(&theirs, &own).into_iter();
    broken.extend(wider.map(|why| format!("{PRISM}deny.toml {why}")));
    Ok(broken)
}

/// Every dependency of theirs on a crate of the home's but the one there is.
fn edges(home: &Workspace, prism: &Workspace) -> Vec<String> {
    let ours: BTreeSet<&str> = home.members.iter().map(|it| &*it.name).collect();
    let mut broken = Vec::new();
    for member in &prism.members {
        for dependency in &member.dependencies {
            let name = &*dependency.package;
            let may = match dependency.folder.as_deref() {
                // By a path: to one of its own, or by the one way in.
                Some(folder) => {
                    prism.at(folder).is_some() || member.name == HOST && (name, folder) == INTO
                }
                None => !ours.contains(name),
            };
            if !may {
                let from = dependency.folder.as_deref().unwrap_or("elsewhere");
                broken.push(format!(
                    "{} depends on {name} from {from}: {HOST} on {} is the one way into the \
                     home's workspace",
                    member.name, INTO.0
                ));
            }
        }
    }
    broken
}

fn held<'v>(manifest: &'v Table, at: &[&str]) -> Option<&'v Value> {
    let (first, rest) = at.split_first()?;
    rest.iter()
        .try_fold(manifest.get(*first)?, |held, name| held.get(name))
}

/// What `own` lets in that the home's rules, `theirs`, do not.
fn admits_more(theirs: &Table, own: &Table) -> Vec<String> {
    let mut wider = Vec::new();
    for at in [
        ["sources", "unknown-registry"],
        ["sources", "unknown-git"],
        ["advisories", "yanked"],
    ] {
        if held(own, &at).and_then(Value::as_str) != Some("deny") {
            wider.push(format!("does not deny {} in [{}]", at[1], at[0]));
        }
    }
    let listed = |rules: &Table, at: [&str; 2]| -> BTreeSet<String> {
        let list = held(rules, &at).and_then(Value::as_array);
        let items = list.into_iter().flatten();
        // A git source and an advisory may be tables that say more.
        items
            .map(|item| {
                item.as_str()
                    .map_or_else(|| format!("{item:?}"), str::to_owned)
            })
            .collect()
    };
    for (at, admits) in [
        (["licenses", "allow"], "the license"),
        (["licenses", "exceptions"], "the exception"),
        (["sources", "allow-registry"], "the registry"),
        (["sources", "allow-git"], "the git source"),
        (["advisories", "ignore"], "the open advisory"),
    ] {
        // crates.io is the registry there is where none is named.
        let index = "https://github.com/rust-lang/crates.io-index";
        let more = listed(own, at);
        let more = more
            .difference(&listed(theirs, at))
            .cloned()
            .collect::<Vec<_>>();
        let more = more.into_iter().filter(|it| it != index);
        wider.extend(more.map(|it| format!("admits {admits} {it}, and the home's does not")));
    }
    wider
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    const SHARED: &str = "[workspace.package]\nrust-version = '1.100'\n\
                          [workspace.lints.rust]\nunsafe_code = 'forbid'\n";
    const DENY: &str = "[advisories]\nyanked = 'deny'\n[licenses]\nallow = ['MIT', 'Zlib']\n\
                        [sources]\nunknown-registry = 'deny'\nunknown-git = 'deny'\n";

    /// A home beside a Prism that is as it has to be.
    fn tree() -> Scratch {
        let scratch = Scratch::new("prism");
        let package = |name: &str| format!("[package]\nname = '{name}'\n");
        let members = "[workspace]\nmembers = ['crates/arca', 'crates/prima']\n";
        scratch.write("Cargo.toml", &format!("{members}{SHARED}"));
        scratch.write("deny.toml", DENY);
        for name in ["arca", "prima"] {
            scratch.write(&format!("crates/{name}/Cargo.toml"), &package(name));
        }
        let members = "[workspace]\nmembers = ['host', 'shell']\n";
        let shared = "[workspace.dependencies]\nprima = { path = '../../crates/prima' }\n\
                      prism-host = { path = 'host' }\n";
        scratch.write(
            "apps/prism/Cargo.toml",
            &format!("{members}{shared}{SHARED}"),
        );
        scratch.write("apps/prism/Cargo.lock", "");
        scratch.write("apps/prism/deny.toml", DENY);
        let host =
            "[lints]\nworkspace = true\n[dependencies]\nprima.workspace = true\nserde = '1'\n";
        scratch.write(
            "apps/prism/host/Cargo.toml",
            &(package("prism-host") + host),
        );
        let shell = "[dependencies]\nprism-host.workspace = true\ntauri = '=2.9.0'\n";
        scratch.write("apps/prism/shell/Cargo.toml", &(package("prism") + shell));
        scratch
    }

    fn of(scratch: &Scratch) -> Vec<String> {
        broken(&Workspace::read(&scratch.0).unwrap()).unwrap()
    }

    /// What is said once `to` is written in the place of `from` in `path`.
    fn with(path: &str, from: &str, to: &str) -> Vec<String> {
        let scratch = tree();
        let text = std::fs::read_to_string(scratch.0.join(path)).unwrap();
        assert!(text.contains(from), "{path}: {text}");
        scratch.write(path, &text.replace(from, to));
        of(&scratch)
    }

    #[test]
    fn a_tree_without_it_and_one_with_it_whole_are_as_they_have_to_be() {
        let scratch = tree();
        assert_eq!(of(&scratch), [""; 0]);
        std::fs::remove_dir_all(scratch.0.join("apps")).unwrap();
        assert_eq!(of(&scratch), [""; 0]);
        // A folder that is there and says nothing of itself is not passed.
        scratch.write("apps/prism/README.md", "");
        assert!(broken(&Workspace::read(&scratch.0).unwrap()).is_err());
    }

    #[test]
    fn one_crate_of_it_depends_on_one_of_the_homes() {
        let way = "prism-host on prima is the one way into the home's workspace";
        let (host, shell) = ("apps/prism/host/Cargo.toml", "apps/prism/shell/Cargo.toml");
        for (path, from, to, said) in [
            (
                shell,
                "tauri = '=2.9.0'",
                "prima.workspace = true",
                "prism depends on prima from crates/prima",
            ),
            (
                host,
                "serde = '1'",
                "arca = { path = '../../../crates/arca' }",
                "prism-host depends on arca from crates/arca",
            ),
            (
                host,
                "serde = '1'",
                "arca = '1'",
                "prism-host depends on arca from elsewhere",
            ),
            (
                host,
                "serde = '1'",
                "[dev-dependencies]\nx = { path = '../../../crates/arca', package = 'arca' }",
                "prism-host depends on arca from crates/arca",
            ),
            (
                host,
                "serde = '1'",
                "locus = { path = '../../locus/runner' }",
                "prism-host depends on locus from apps/locus/runner",
            ),
        ] {
            assert_eq!(with(path, from, to), [format!("{said}: {way}")]);
        }
    }

    #[test]
    fn it_is_held_to_no_less_than_the_home() {
        let manifest = "apps/prism/Cargo.toml";
        assert_eq!(
            with(manifest, "'forbid'", "'warn'"),
            ["apps/prism/Cargo.toml has other lints than the home's"]
        );
        assert_eq!(
            with(manifest, "1.100", "1.99"),
            ["apps/prism/Cargo.toml has other rust-version than the home's"]
        );
        assert_eq!(
            with(
                "apps/prism/host/Cargo.toml",
                "workspace = true\n[dep",
                "[dep"
            ),
            ["prism-host does not say `[lints] workspace = true`"]
        );
        let scratch = tree();
        std::fs::remove_file(scratch.0.join("apps/prism/Cargo.lock")).unwrap();
        assert_eq!(of(&scratch), ["apps/prism/Cargo.lock is not there"]);
    }

    #[test]
    fn it_lets_in_nothing_the_home_does_not() {
        let with = |from, to| with("apps/prism/deny.toml", from, to);
        for (from, to, said) in [
            (
                "'Zlib'",
                "'GPL-3.0-or-later'",
                "admits the license GPL-3.0-or-later, and the home's does not",
            ),
            (
                "unknown-git = 'deny'",
                "unknown-git = 'warn'",
                "does not deny unknown-git in [sources]",
            ),
            (
                "unknown-registry = 'deny'\n",
                "",
                "does not deny unknown-registry in [sources]",
            ),
            (
                "yanked = 'deny'",
                "yanked = 'deny'\nignore = ['RUSTSEC-2026-0001']",
                "admits the open advisory RUSTSEC-2026-0001, and the home's does not",
            ),
            (
                "unknown-git = 'deny'",
                "unknown-git = 'deny'\nallow-git = ['https://example.com/a']",
                "admits the git source https://example.com/a, and the home's does not",
            ),
        ] {
            assert_eq!(with(from, to), [format!("apps/prism/deny.toml {said}")]);
        }
        // Fewer licenses than the home's are no more than the home's.
        assert_eq!(with(", 'Zlib'", ""), [""; 0]);
        let named = "unknown-git = 'deny'\nallow-registry = \
                     ['https://github.com/rust-lang/crates.io-index']";
        assert_eq!(with("unknown-git = 'deny'", named), [""; 0]);
    }
}
