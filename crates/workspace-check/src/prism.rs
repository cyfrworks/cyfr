// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The native client's own workspace, `apps/prism/` (VERIFICATION §5). It
//! stands apart because what it is built of has no place in `cyfrd`'s
//! lockfile, and is held to a contract of its own: one way into the home's
//! workspace, the lints and the compiler the home's has, and its rules of what
//! others' code may be, to the letter but for six crates. A tree without the
//! folder has nothing to hold.

use std::collections::BTreeSet;

use toml::{Table, Value};

use crate::manifest::{self, Member, Workspace};
use crate::posture;

pub const PRISM: &str = "apps/prism/";

/// The one way in: `prism-host` reads the codecs both ends of a device's
/// channel read.
const HOST: &str = "prism-host";
const INTO: (&str, &str) = ("prima", "crates/prima");

/// The one crate with unsafe code, which calls what a system has no safe way
/// to, and the lints it says in the place of the workspace's: unsafe code is
/// denied, so that each place that has some says so and why.
const PLATFORM: &str = "prism-platform";
const ITS_LINTS: [(&str, &str); 4] = [
    ("rust", "unsafe_code"),
    ("rust", "unsafe_op_in_unsafe_fn"),
    ("clippy", "multiple_unsafe_ops_per_block"),
    ("clippy", "undocumented_unsafe_blocks"),
];

/// The crates that Tauri 2 is built of, on every platform or on Linux, and
/// that are under a license the home admits nothing by: each by its name, for
/// the one license it has. A list that is any longer is a decision, and one
/// that a pull request states (prism.md §5.5).
const EXCEPTIONS: [(&str, &str); 6] = [
    ("cssparser", "MPL-2.0"),
    ("cssparser-macros", "MPL-2.0"),
    ("dtoa-short", "MPL-2.0"),
    ("option-ext", "MPL-2.0"),
    ("selectors", "MPL-2.0"),
    ("target-lexicon", "Apache-2.0 WITH LLVM-exception"),
];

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
    for member in &prism.members {
        let (is_held, says) = if member.name == PLATFORM {
            (
                denies_unsafe(member),
                "deny unsafe code by its own `[lints]`",
            )
        } else {
            (
                posture::inherits_lints(member),
                "say `[lints] workspace = true`",
            )
        };
        if !is_held {
            broken.push(format!("{} does not {says}", member.name));
        }
    }
    if !home.root.join(PRISM).join("Cargo.lock").is_file() {
        broken.push(format!("{PRISM}Cargo.lock is not there"));
    }
    let (theirs, own) = (
        manifest::table(&home.root, "deny.toml")?,
        manifest::table(&home.root, &format!("{PRISM}deny.toml"))?,
    );
    let other = other_rules(&theirs, &own).into_iter();
    broken.extend(other.map(|why| format!("{PRISM}deny.toml {why}")));
    Ok(broken)
}

/// Whether `member` says `ITS_LINTS`, each as denied, and nothing beside them.
fn denies_unsafe(member: &Member) -> bool {
    let lints = member.manifest.get("lints").and_then(Value::as_table);
    let said: BTreeSet<(&str, &str, Option<&str>)> = lints
        .into_iter()
        .flatten()
        .flat_map(|(tool, of)| {
            let of = of.as_table().into_iter().flatten();
            of.map(move |(lint, level)| (&**tool, &**lint, level.as_str()))
        })
        .collect();
    said == ITS_LINTS
        .iter()
        .map(|(tool, lint)| (*tool, *lint, Some("deny")))
        .collect()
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

/// Where `own` is not `theirs`, the home's rules: whatever they say of it, a
/// rule that is other is one that was not decided here. The exceptions are the
/// one thing there may be beside them, and each has its own: the home's are of
/// what its runner is built of.
fn other_rules(theirs: &Table, own: &Table) -> Vec<String> {
    let mut other = Vec::new();
    let nothing = Table::new();
    let part = |rules: &'_ Table, name: &str| -> Table {
        let part = rules.get(name).and_then(Value::as_table);
        part.unwrap_or(&nothing).clone()
    };
    let names = |one: &Table, two: &Table| -> BTreeSet<String> {
        one.keys().chain(two.keys()).cloned().collect()
    };
    for section in names(theirs, own) {
        let (their_part, own_part) = (part(theirs, &section), part(own, &section));
        for rule in names(&their_part, &own_part) {
            let is_exceptions = (&*section, &*rule) == ("licenses", "exceptions");
            if !is_exceptions && their_part.get(&rule) != own_part.get(&rule) {
                other.push(format!(
                    "has another `{rule}` in [{section}] than the home's"
                ));
            }
        }
    }
    let exceptions = held(own, &["licenses", "exceptions"]).and_then(Value::as_array);
    for exception in exceptions.into_iter().flatten() {
        if !is_one_of_six(exception) {
            other.push(format!(
                "admits an exception that is none of the six: {exception:?}"
            ));
        }
    }
    other
}

/// Whether `exception` is of one crate of `EXCEPTIONS`, at whichever version,
/// for its one license, and says nothing else.
fn is_one_of_six(exception: &Value) -> bool {
    let Some(said) = exception.as_table() else {
        return false;
    };
    let named = said.get("crate").and_then(Value::as_str);
    let licenses = said.get("allow").and_then(Value::as_array);
    let licenses: Option<Vec<&str>> =
        licenses.and_then(|all| all.iter().map(Value::as_str).collect());
    said.len() == 2
        && EXCEPTIONS
            .iter()
            .any(|(name, license)| named == Some(name) && licenses.as_deref() == Some(&[license]))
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
        let members = "[workspace]\nmembers = ['host', 'platform', 'shell']\n";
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
        let platform = "[lints.rust]\nunsafe_code = 'deny'\nunsafe_op_in_unsafe_fn = 'deny'\n\
                        [lints.clippy]\nmultiple_unsafe_ops_per_block = 'deny'\n\
                        undocumented_unsafe_blocks = 'deny'\n";
        scratch.write(
            "apps/prism/platform/Cargo.toml",
            &(package("prism-platform") + platform),
        );
        let shell = "[lints]\nworkspace = true\n[dependencies]\n\
                     prism-host.workspace = true\ntauri = '=2.9.0'\n";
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
        assert_eq!(
            with(
                "apps/prism/shell/Cargo.toml",
                "[lints]\nworkspace = true",
                "[lints.rust]\nunsafe_code = 'deny'"
            ),
            ["prism does not say `[lints] workspace = true`"]
        );
        let platform = "apps/prism/platform/Cargo.toml";
        for (from, to) in [
            ("unsafe_code = 'deny'", "unsafe_code = 'allow'"),
            ("unsafe_code = 'deny'\n", ""),
            ("undocumented_unsafe_blocks = 'deny'\n", ""),
            (
                "[lints.clippy]\n",
                "[lints.clippy]\nmissing_safety_doc = 'allow'\n",
            ),
        ] {
            assert_eq!(
                with(platform, from, to),
                ["prism-platform does not deny unsafe code by its own `[lints]`"],
                "{to}"
            );
        }
        let scratch = tree();
        std::fs::remove_file(scratch.0.join("apps/prism/Cargo.lock")).unwrap();
        assert_eq!(of(&scratch), ["apps/prism/Cargo.lock is not there"]);
    }

    #[test]
    fn its_rules_of_others_code_are_the_homes() {
        let with = |from, to| with("apps/prism/deny.toml", from, to);
        let other = |rule: &str, section: &str| {
            format!("apps/prism/deny.toml has another `{rule}` in [{section}] than the home's")
        };
        for (from, to, rule, section) in [
            ("'Zlib'", "'Zlib', 'MPL-2.0'", "allow", "licenses"),
            ("'Zlib'", "'GPL-3.0-or-later'", "allow", "licenses"),
            (", 'Zlib'", "", "allow", "licenses"),
            // What says of a crate that it has another license than it has.
            (
                "[licenses]\n",
                "[licenses]\nclarify = [{ crate = 'x', expression = 'MIT' }]\n",
                "clarify",
                "licenses",
            ),
            (
                "[licenses]\n",
                "[licenses]\nconfidence-threshold = 0.1\n",
                "confidence-threshold",
                "licenses",
            ),
            (
                "unknown-git = 'deny'",
                "unknown-git = 'warn'",
                "unknown-git",
                "sources",
            ),
            (
                "unknown-registry = 'deny'\n",
                "",
                "unknown-registry",
                "sources",
            ),
            (
                "unknown-git = 'deny'",
                "unknown-git = 'deny'\nallow-git = ['https://example.com/a']",
                "allow-git",
                "sources",
            ),
            (
                "yanked = 'deny'",
                "yanked = 'deny'\nignore = ['RUSTSEC-2026-0001']",
                "ignore",
                "advisories",
            ),
            (
                "[advisories]\n",
                "[graph]\nexclude = ['x']\n[advisories]\n",
                "exclude",
                "graph",
            ),
        ] {
            assert_eq!(with(from, to), [other(rule, section)], "{to}");
        }
    }

    #[test]
    fn six_crates_have_a_license_of_their_own_and_no_seventh() {
        let with = |exceptions: &[(&str, &str)]| {
            let listed = exceptions.iter();
            let listed: Vec<String> = listed
                .map(|(name, license)| format!("{{ crate = '{name}', allow = ['{license}'] }}"))
                .collect();
            let to = format!("[licenses]\nexceptions = [{}]\n", listed.join(", "));
            with("apps/prism/deny.toml", "[licenses]\n", &to)
        };
        assert_eq!(with(&EXCEPTIONS), [""; 0]);
        assert_eq!(with(&EXCEPTIONS[..2]), [""; 0]);
        for none in [
            // A seventh, and one of the six under another's license.
            ("servo_arc", "MPL-2.0"),
            ("cssparser", "Apache-2.0 WITH LLVM-exception"),
            ("target-lexicon", "MPL-2.0"),
            ("cssparser", "GPL-3.0-or-later"),
            ("*", "MPL-2.0"),
        ] {
            let said = with(&[&EXCEPTIONS[..], &[none]].concat());
            assert_eq!(said.len(), 1, "{none:?}: {said:?}");
            assert!(said[0].contains("none of the six"), "{said:?}");
        }
        for whole in [
            "'MPL-2.0'",
            "{ allow = ['MPL-2.0'] }",
            "{ crate = 'cssparser', allow = ['MPL-2.0', 'GPL-3.0-only'] }",
            "{ crate = 'cssparser', allow = [] }",
            "{ crate = 'cssparser', name = 'servo_arc', allow = ['MPL-2.0'] }",
        ] {
            let to = format!("[licenses]\nexceptions = [{whole}]\n");
            let said = self::with("apps/prism/deny.toml", "[licenses]\n", &to);
            assert_eq!(said.len(), 1, "{whole}: {said:?}");
        }
    }

    #[test]
    fn what_the_home_excepts_is_not_excepted_here() {
        const WASMTIME: &str = "{ crate = 'wasmtime', allow = ['Apache-2.0 WITH LLVM-exception'] }";
        let excepts = DENY.replace(
            "[licenses]\n",
            &format!("[licenses]\nexceptions = [{WASMTIME}]\n"),
        );
        let scratch = tree();
        scratch.write("deny.toml", &excepts);
        assert_eq!(of(&scratch), [""; 0]);
        scratch.write("apps/prism/deny.toml", &excepts);
        let said = of(&scratch);
        assert_eq!(said.len(), 1, "{said:?}");
        assert!(said[0].contains("none of the six"), "{said:?}");
    }
}
