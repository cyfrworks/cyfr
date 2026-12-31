// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may depend on whom: ARCHITECTURE §2.2's table, and the crates of
//! others that one of ours has alone.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::Command;

use crate::manifest::{self, Dependency, Kind, Member, Workspace};

/// The bridges, one crate a chat platform, share a row.
const BRIDGES: &str = "crates/bridges/";
const BRIDGE: &str = "bridge-";

struct Row {
    /// A package's name, or `BRIDGE` for them all.
    name: &'static str,
    folder: &'static str,
    /// The rows it may depend on.
    may: &'static [&'static str],
}

const fn row(name: &'static str, folder: &'static str, may: &'static [&'static str]) -> Row {
    Row { name, folder, may }
}

const ALL_OF_CYFRD: &[&str] = &[
    "prima",
    "arca",
    "sanctum",
    "compendium",
    "opus",
    "canvas",
    "aqua-core",
    "aqua",
    "aqua-memory",
    "emissary",
    BRIDGE,
];

/// What runs a reagent, in a process of its own and in none of a home's.
pub const RUNNER: &str = "cyfr-runner";
const RUNNER_FOLDER: &str = "apps/locus/runner";

/// The last row, which seeds a home for the proofs. The workspace may be
/// without it, and without no other.
const FIXTURE: &str = "cyfr-fixture";

#[rustfmt::skip]
const TABLE: &[Row] = &[
    row("prima", "crates/prima", &[]),
    row("arca", "crates/arca", &["prima"]),
    row("sanctum", "crates/sanctum", &["arca", "prima"]),
    row("compendium", "crates/compendium", &["sanctum", "arca", "prima"]),
    row("opus", "crates/opus", &["compendium", "sanctum", "arca", "prima"]),
    row("canvas", "crates/canvas", &["sanctum", "arca", "prima"]),
    row("aqua-core", "crates/aqua-core", &["prima"]),
    row("aqua", "crates/aqua", &["aqua-core", "canvas", "opus", "compendium", "sanctum", "arca", "prima"]),
    row("aqua-memory", "crates/aqua-memory", &["aqua-core", "opus", "sanctum", "arca", "prima"]),
    row("emissary", "crates/emissary", &["opus", "sanctum", "arca", "prima"]),
    row(BRIDGE, BRIDGES, &["prima"]),
    row("cyfrd", "crates/cyfrd", ALL_OF_CYFRD),
    row("teller", "crates/teller", &["prima"]),
    row(RUNNER, RUNNER_FOLDER, &["prima"]),
    row("contracts-gen", "contracts/gen", &[]),
    row("workspace-check", "crates/workspace-check", &[]),
    row(FIXTURE, "crates/cyfr-fixture", ALL_OF_CYFRD),
];

/// VERIFICATION §2.1 and arca.md §2: a crate that is slow to build, or that
/// opens files or sockets, is behind one owner, or is no crate's: a home has no
/// key to object storage, and reaches it by whoever started it (arca.md §4.10).
/// `cyfrd` holds the pinned HTTP client, which speaks TLS as the teller does.
/// The engine a reagent runs in, and the filter it runs under, are the runner's:
/// no program of a home's can load one.
const ALONE: &[(&str, &[&str])] = &[
    ("rusqlite", &["arca"]),
    ("libsqlite3-sys", &["arca"]),
    ("object_store", &[]),
    ("rustls", &["teller", "cyfrd"]),
    ("tokio-rustls", &["teller", "cyfrd"]),
    ("seccompiler", &[RUNNER]),
    ("wasmtime", &[RUNNER]),
    ("wasmtime-wasi", &[RUNNER]),
];

/// A feature that changes what a crate answers, by whose it is: Cargo gives it
/// to all that is built together, so its owner is built by itself
/// (`affected::APART`) and nobody else asks for it. The runner carries a guest's
/// numbers as they were written.
const FEATURE_ALONE: (&str, &str, &str) = ("serde_json", "arbitrary_precision", RUNNER);

/// The crates of others that the runner is built of two versions of. Cranelift
/// is of sha2 0.10 and what that is made of, beside the 0.11 of everybody
/// else's; gimli, under it, of hashbrown 0.16; and two macros of syn 2, beside
/// the others' syn 3. Of every other it has one.
const TWICE: [&str; 7] = [
    "block-buffer",
    "cpufeatures",
    "crypto-common",
    "digest",
    "hashbrown",
    "sha2",
    "syn",
];

/// What the runner is shipped for.
const RUNNER_TARGETS: [&str; 2] = ["x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu"];

const HYPER_SERVER_OWNER: &str = "emissary";

/// Rules are tested with no runtime under them (VERIFICATION §4.1).
const WITHOUT_RUNTIME: [&str; 2] = ["prima", "aqua-core"];
const RUNTIMES: [&str; 9] = [
    "async-executor",
    "async-global-executor",
    "async-std",
    "compio",
    "futures-executor",
    "mio",
    "monoio",
    "smol",
    "tokio",
];

/// A package of others that a crate of rules may have, whether with its
/// default features, and each other feature it may have it with.
struct Given {
    package: &'static str,
    defaults: bool,
    features: &'static [&'static str],
}

const fn given(package: &'static str, features: &'static [&'static str]) -> Given {
    Given {
        package,
        defaults: false,
        features,
    }
}

/// serde's own defaults are the standard library's types and no more.
const fn whole(package: &'static str, features: &'static [&'static str]) -> Given {
    Given {
        package,
        defaults: true,
        features,
    }
}

/// All of others' that a crate of rules is built from (prima §2, aqua §2):
/// neither asks for entropy or the time, writes a trace or reaches a disk or
/// a network, so whatever does is not here, and neither is what nobody has
/// looked at. A feature is looked at like a package: it is how one of these
/// draws after all. Their tests may have more.
const RULES_HAVE: [(&str, &[Given]); 2] = [
    (
        "prima",
        &[
            given("aes-gcm", &["aes", "alloc", "zeroize"]),
            given("base64", &["alloc"]),
            given("hkdf", &[]),
            given("hmac", &["zeroize"]),
            given("ipnet", &["std"]),
            whole("serde", &["derive"]),
            whole("serde_json", &["raw_value", "unbounded_depth"]),
            // What RFC 6455 has both ends of a WebSocket say, and nothing else.
            given("sha1", &[]),
            given("sha2", &[]),
            given("subtle", &[]),
            given("uuid", &["std"]),
            given("zeroize", &["alloc"]),
        ],
    ),
    ("aqua-core", &[whole("serde", &["derive"])]),
];

/// Every crate waits for the two lowest, and for each macro that is run on
/// them (VERIFICATION §2.1). serde's are the ones they have.
const WITHOUT_MACROS: [&str; 2] = ["prima", "arca"];
const MACRO_ENDINGS: [&str; 5] = ["-derive", "_derive", "-macro", "-macros", "_macros"];
const MACROS: [&str; 7] = [
    "async-trait",
    "clap",
    "darling",
    "derive_more",
    "strum",
    "thiserror",
    "tracing",
];
/// The features by which a crate brings its macros.
const MACRO_FEATURES: [&str; 2] = ["derive", "macros"];

fn row_of(member: &Member) -> Option<&'static Row> {
    TABLE.iter().find(|row| {
        if row.name == BRIDGE {
            let platform = member.folder.strip_prefix(BRIDGES);
            return platform.is_some() && platform == member.name.strip_prefix(BRIDGE);
        }
        row.name == member.name && row.folder == member.folder
    })
}

/// A line for each thing that is not as the table says.
pub fn broken(workspace: &Workspace) -> Vec<String> {
    let mut broken = Vec::new();
    for row in TABLE {
        let there = |member: &Member| row_of(member).is_some_and(|it| it.name == row.name);
        if ![FIXTURE, BRIDGE].contains(&row.name) && !workspace.members.iter().any(there) {
            broken.push(format!(
                "{} is in the table and not in {}",
                row.name, row.folder
            ));
        }
    }
    for member in &workspace.members {
        let Some(row) = row_of(member) else {
            broken.push(format!(
                "{} in {} is not in the table",
                member.name, member.folder
            ));
            continue;
        };
        for dependency in &member.dependencies {
            broken.extend(
                edge(workspace, member, row, dependency)
                    .into_iter()
                    .chain(alone(member, dependency))
                    .map(|why| format!("{} {why}", member.name)),
            );
        }
    }
    broken
}

/// What is wrong with a dependency on a crate of the workspace.
fn edge(
    workspace: &Workspace,
    member: &Member,
    row: &Row,
    dependency: &Dependency,
) -> Option<String> {
    let name = &dependency.package;
    let Some(folder) = &dependency.folder else {
        let ours = |member: &Member| member.name == *name;
        return workspace
            .members
            .iter()
            .any(ours)
            .then(|| format!("takes {name} from elsewhere, and it is a crate of the workspace"));
    };
    let Some(target) = workspace.at(folder) else {
        return Some(format!(
            "depends on {folder}, which is no crate of the workspace"
        ));
    };
    // With its own test doubles.
    if target.folder == member.folder && dependency.kind == Kind::Development {
        return None;
    }
    let allowed = row_of(target).is_some_and(|target| row.may.contains(&target.name));
    (!allowed).then(|| format!("may not depend on {}", target.name))
}

/// What is wrong with a dependency on a crate of others.
fn alone(member: &Member, dependency: &Dependency) -> Option<String> {
    let package = &*dependency.package;
    if RUNTIMES.contains(&package) && WITHOUT_RUNTIME.contains(&&*member.name) {
        return Some(format!("may not depend on {package}: it has no runtime"));
    }
    if WITHOUT_MACROS.contains(&&*member.name) && brings_macros(dependency) {
        return Some(format!(
            "may not depend on {package}'s macros: every crate waits for them"
        ));
    }
    if let Some(why) = ungiven(member, dependency) {
        return Some(why);
    }
    let (of, feature, owner) = FEATURE_ALONE;
    if package == of && member.name != owner && has_feature(member, dependency, feature) {
        return Some(format!(
            "may not have {of}'s `{feature}`: {owner} alone may, which is built by itself"
        ));
    }
    let (package, owners) = ALONE
        .iter()
        .find(|(package, _)| dependency.package == *package)?;
    if owners.contains(&&*member.name) {
        return None;
    }
    let may = match owners {
        [] => "no crate may".to_owned(),
        owners => format!("{} alone may", owners.join(" and ")),
    };
    Some(format!("may not depend on {package}: {may}"))
}

/// The first workspace crate on each path that activates Hyper's server
/// owns that request. Cargo's inverse feature tree shows what enables it,
/// including requests made through other packages or forwarded features.
pub fn server_ownership(workspace: &Workspace) -> Result<Vec<String>, String> {
    let lock = manifest::table(&workspace.root, "Cargo.lock")?;
    let versions: BTreeSet<_> = lock
        .get("package")
        .and_then(toml::Value::as_array)
        .into_iter()
        .flatten()
        .filter(|package| package.get("name").and_then(toml::Value::as_str) == Some("hyper"))
        .filter_map(|package| package.get("version").and_then(toml::Value::as_str))
        .collect();
    let root = workspace
        .root
        .canonicalize()
        .map_err(|why| why.to_string())?;
    let members: BTreeMap<_, _> = workspace
        .members
        .iter()
        .map(|member| {
            let path = root.join(&member.folder);
            (member.name.as_str(), format!(" ({})", path.display()))
        })
        .collect();
    let mut owners = BTreeSet::new();
    for version in versions {
        let package = format!("hyper@{version}");
        let tree = cargo(
            &root,
            &[
                "tree",
                "--locked",
                "--workspace",
                "--all-features",
                "--edges",
                "features",
                "--target",
                "all",
                "--invert",
                &package,
                "--prefix",
                "depth",
                "--no-dedupe",
                "--color",
                "never",
            ],
        )?;
        collect_server_owners(&tree, &members, &mut owners)?;
    }
    owners.remove(HYPER_SERVER_OWNER);
    Ok(owners
        .into_iter()
        .map(|name| {
            format!("{name} may not depend on hyper's server: {HYPER_SERVER_OWNER} alone may")
        })
        .collect())
}

fn cargo(root: &Path, args: &[&str]) -> Result<String, String> {
    let cargo = std::env::var_os("CARGO").unwrap_or_else(|| "cargo".into());
    let output = Command::new(cargo)
        .args(args)
        .current_dir(root)
        .output()
        .map_err(|why| format!("could not run cargo {}: {why}", args[0]))?;
    if !output.status.success() {
        return Err(format!(
            "cargo {} failed: {}",
            args[0],
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    String::from_utf8(output.stdout).map_err(|why| format!("cargo {}: {why}", args[0]))
}

fn collect_server_owners<'a>(
    tree: &str,
    members: &BTreeMap<&'a str, String>,
    owners: &mut BTreeSet<&'a str>,
) -> Result<(), String> {
    let mut server = false;
    let mut owner_depth = None;
    for line in tree.lines().filter(|line| !line.is_empty()) {
        let label = line.trim_start_matches(|c: char| c.is_ascii_digit());
        let depth = line[..line.len() - label.len()]
            .parse::<usize>()
            .map_err(|_| format!("cargo tree did not give a depth for {line}"))?;
        let label = label.strip_suffix(" (*)").unwrap_or(label);
        if depth <= 1 {
            server = depth == 1 && label == r#"hyper feature "server""#;
            owner_depth = None;
            continue;
        }
        if !server || owner_depth.is_some_and(|owner| depth > owner) {
            continue;
        }
        owner_depth = None;
        let Some((name, detail)) = label.split_once(' ') else {
            continue;
        };
        let Some((&member, package_path)) = members.get_key_value(name) else {
            continue;
        };
        // --all-features selects every workspace feature on the command line.
        // Cargo's feature nodes have no package path, unlike its package nodes.
        let workspace_feature =
            detail.starts_with("feature ") && detail.ends_with(" (command-line)");
        if label.ends_with(package_path) || workspace_feature {
            owners.insert(member);
            owner_depth = Some(depth);
        }
    }
    Ok(())
}

/// Whether `member` has `dependency` with `feature`: by the dependency itself,
/// or by a feature of its own.
fn has_feature(member: &Member, dependency: &Dependency, feature: &str) -> bool {
    dependency.features.contains(feature)
        || member.features().any(|(_, enables)| {
            enables
                .iter()
                .any(|it| forwarded(dependency, it) == Some(feature))
        })
}

/// Where what a command that names no package is of is not every member but the
/// runner, which such a command would build beside the others.
pub fn by_default(workspace: &Workspace) -> Vec<String> {
    let root = workspace.manifest.get("workspace");
    let listed = |list: &str| manifest::strings(root.and_then(|root| root.get(list)));
    let mut expected = listed("members");
    expected.retain(|folder| *folder != RUNNER_FOLDER);
    if listed("default-members") == expected {
        return Vec::new();
    }
    vec![format!(
        "Cargo.toml's `default-members` is not its `members` but for {RUNNER_FOLDER}, \
         which is built by itself"
    )]
}

/// What the runner is built of at two versions and may have at one, and what
/// `TWICE` lists that it has at one.
pub fn runner_versions(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut held: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for target in RUNNER_TARGETS {
        let tree = cargo(
            &workspace.root,
            &[
                "tree",
                "--locked",
                "--package",
                RUNNER,
                "--edges",
                "normal,build",
                "--target",
                target,
                "--prefix",
                "none",
                "--color",
                "never",
            ],
        )?;
        for line in tree.lines().filter(|line| !line.is_empty()) {
            let mut words = line.split(' ');
            let (Some(name), Some(version)) = (words.next(), words.next()) else {
                return Err(format!("cargo tree did not give a version for {line}"));
            };
            let versions = held.entry(name.to_owned()).or_default();
            versions.insert(version.to_owned());
        }
    }
    let twice = held.iter().filter(|(_, versions)| versions.len() > 1);
    let twice: BTreeSet<&str> = twice.map(|(name, _)| &**name).collect();
    let may = BTreeSet::from(TWICE);
    let more = twice.difference(&may).map(|name| {
        let versions: Vec<&str> = held[*name].iter().map(|it| &**it).collect();
        format!(
            "{RUNNER} is built of {name} {}, and may be of one version",
            versions.join(" and ")
        )
    });
    let less = may
        .difference(&twice)
        .map(|name| format!("{RUNNER} is built of one {name}, and `TWICE` lists two"));
    Ok(more.chain(less).collect())
}

/// The dependency feature a member forwards, by its name in that manifest.
fn forwarded<'a>(dependency: &Dependency, enabled: &'a str) -> Option<&'a str> {
    let (alias, feature) = enabled.split_once('/')?;
    (alias.trim_end_matches('?') == dependency.name).then_some(feature)
}

/// What is wrong with a dependency of a crate of rules, or with the features
/// it has it with: by the dependency itself, the workspace's or its own, or
/// by a feature of the crate's, which may be on by default.
fn ungiven(member: &Member, dependency: &Dependency) -> Option<String> {
    let (_, has) = RULES_HAVE.iter().find(|(name, _)| *name == member.name)?;
    // One of the workspace's own is the table's to allow.
    if dependency.kind == Kind::Development || dependency.folder.is_some() {
        return None;
    }
    let package = &*dependency.package;
    let Some(given) = has.iter().find(|given| given.package == package) else {
        let has: Vec<&str> = has.iter().map(|given| given.package).collect();
        return Some(format!(
            "may not depend on {package}: it has rules alone, and is built from {}",
            has.join(", ")
        ));
    };
    let may = |feature: &str| match feature {
        "default" => given.defaults,
        feature => given.features.contains(&feature),
    };
    if dependency.defaults && !given.defaults {
        return Some(format!(
            "has {package} with its default features, and nobody has looked at what they draw"
        ));
    }
    if let Some(feature) = dependency.features.iter().find(|it| !may(it)) {
        return Some(format!(
            "may not have {package}'s `{feature}`: it draws nothing itself"
        ));
    }
    member.features().find_map(|(own, enables)| {
        let turned_on = enables.iter().find_map(|it| {
            forwarded(dependency, it).filter(|feature| !may(feature))
        })?;
        Some(format!(
            "may not have {package}'s `{turned_on}`, which its `{own}` turns on: it draws nothing itself"
        ))
    })
}

/// Whether a build of the crate runs macros of `dependency`'s, beside serde's.
fn brings_macros(dependency: &Dependency) -> bool {
    let package = &*dependency.package;
    dependency.kind != Kind::Development
        && !package.starts_with("serde")
        && (MACROS.contains(&package)
            || MACRO_ENDINGS.iter().any(|end| package.ends_with(end))
            || MACRO_FEATURES
                .iter()
                .any(|feature| dependency.features.contains(*feature)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    /// Where a line is planted in the workspace's own dependencies.
    const WORKSPACE: &str = "the workspace";

    /// The table's own workspace: every crate depending on all it may, and
    /// on itself for its tests. `plant` is added to the manifest of the
    /// crate it names.
    fn with(name: &str, plant: &[(&str, &str)]) -> Vec<String> {
        let scratch = Scratch::new(name);
        broken(&laid_out(&scratch, TABLE, plant))
    }

    fn laid_out(scratch: &Scratch, rows: &[Row], plant: &[(&str, &str)]) -> Workspace {
        let real = |name: &str| {
            if name == BRIDGE {
                "bridge-telegram".to_owned()
            } else {
                name.to_owned()
            }
        };
        let place = |row: &Row| {
            if row.name == BRIDGE {
                "crates/bridges/telegram".to_owned()
            } else {
                row.folder.to_owned()
            }
        };
        let mut root = "[workspace]\nmembers = [\n".to_owned();
        for row in rows {
            root += &format!("  '{}',\n", place(row));
        }
        root += "]\n[workspace.dependencies]\nhyper = '1'\nrustls = '0.23'\n";
        for row in rows {
            root += &format!("{} = {{ path = '{}' }}\n", real(row.name), place(row));
        }
        for (_, line) in plant.iter().filter(|(at, _)| *at == WORKSPACE) {
            root += line;
            root.push('\n');
        }
        scratch.write("Cargo.toml", &root);
        for row in rows {
            let name = real(row.name);
            let mut manifest = format!("[package]\nname = '{name}'\n[dependencies]\n");
            for may in row.may {
                manifest += &format!("{}.workspace = true\n", real(may));
            }
            manifest += &format!("[dev-dependencies]\n{name}.workspace = true\n");
            for (_, line) in plant.iter().filter(|(at, _)| *at == name) {
                manifest += line;
                manifest.push('\n');
            }
            scratch.write(&format!("{}/Cargo.toml", place(row)), &manifest);
        }
        Workspace::read(&scratch.0).unwrap()
    }

    #[test]
    fn the_table_allows_what_it_says() {
        assert_eq!(with("table", &[]), [] as [String; 0]);
    }

    /// Every edge the table does not have, in each kind of table.
    #[test]
    fn an_edge_the_table_does_not_have_is_refused() {
        let scratch = Scratch::new("edges");
        let mut planted = 0;
        for (from, to) in TABLE
            .iter()
            .flat_map(|from| TABLE.iter().map(move |to| (from, to)))
        {
            if from.name == to.name || from.may.contains(&to.name) || to.name == BRIDGE {
                continue;
            }
            let name = from.name.replace(BRIDGE, "bridge-telegram");
            for (at, table) in ["dependencies", "dev-dependencies", "build-dependencies"]
                .into_iter()
                .enumerate()
            {
                // A platform's table, so that no table is written twice.
                let line = format!("[target.x{at}.{table}]\n{}.workspace = true", to.name);
                let workspace = laid_out(&scratch, TABLE, &[(&name, &line)]);
                assert_eq!(
                    broken(&workspace),
                    [format!("{name} may not depend on {}", to.name)]
                );
                planted += 1;
            }
        }
        assert!(planted > 300, "{planted}");
    }

    #[test]
    fn a_bridge_depends_on_no_bridge_and_a_lower_crate_on_none() {
        for name in ["arca", "teller", "emissary", "aqua"] {
            let line = "[build-dependencies]\nbridge-telegram.workspace = true";
            assert_eq!(
                with(&format!("bridge-{name}"), &[(name, line)]),
                [format!("{name} may not depend on bridge-telegram")]
            );
        }
    }

    #[test]
    fn another_name_or_a_path_hides_no_edge() {
        let renamed = "[build-dependencies]\nharmless = { package = 'aqua', path = '../aqua' }";
        assert_eq!(
            with("renamed", &[("emissary", renamed)]),
            ["emissary may not depend on aqua"]
        );
        let outside = "[build-dependencies]\nprima2 = { path = '../../apps/other' }";
        assert_eq!(
            with("outside", &[("arca", outside)]),
            ["arca depends on apps/other, which is no crate of the workspace"]
        );
        let registry = "[build-dependencies]\nmine = { package = 'prima', version = '1' }";
        assert_eq!(
            with("registry", &[("teller", registry)]),
            ["teller takes prima from elsewhere, and it is a crate of the workspace"]
        );
    }

    #[test]
    fn a_crate_of_others_has_the_owner_it_is_given() {
        let has = |name: &str, line: &str| {
            let line = format!("[build-dependencies]\n{line}");
            with(&format!("alone-{name}"), &[(name, &line)])
        };
        assert!(has("arca", "rusqlite = '0.44'").is_empty());
        assert_eq!(
            has(
                "sanctum",
                "sql = { package = 'rusqlite', version = '0.44' }"
            ),
            ["sanctum may not depend on rusqlite: arca alone may"]
        );
        assert_eq!(
            has("opus", "object_store = '0.12'"),
            ["opus may not depend on object_store: no crate may"]
        );
        assert_eq!(
            has("arca", "object_store = '0.12'"),
            ["arca may not depend on object_store: no crate may"]
        );
        assert!(has(RUNNER, "wasmtime = '51'").is_empty());
        for (name, package) in [("cyfrd", "wasmtime"), ("opus", "wasmtime-wasi")] {
            assert_eq!(
                has(name, &format!("{package} = '51'")),
                [format!(
                    "{name} may not depend on {package}: {RUNNER} alone may"
                )]
            );
        }
        assert!(has("teller", "rustls.workspace = true").is_empty());
        assert!(has("cyfrd", "rustls.workspace = true").is_empty());
        assert_eq!(
            has("emissary", "rustls.workspace = true"),
            ["emissary may not depend on rustls: teller and cyfrd alone may"]
        );
    }

    #[test]
    fn a_feature_that_changes_what_a_crate_answers_has_one_owner() {
        let has = |name: &str, line: &str| with("feature", &[(name, line)]);
        let itself = "[build-dependencies]\nserde_json = { version = '1', features = ['arbitrary_precision'] }";
        let forwards = "[build-dependencies]\njson = { package = 'serde_json', version = '1' }\n\
                        [features]\nexact = ['json/arbitrary_precision']";
        let why = |name: &str| {
            [format!(
                "{name} may not have serde_json's `arbitrary_precision`: {RUNNER} alone may, \
                 which is built by itself"
            )]
        };
        for line in [itself, forwards] {
            assert!(has(RUNNER, line).is_empty(), "{line}");
            for name in ["cyfrd", "teller", "opus"] {
                assert_eq!(has(name, line), why(name), "{line}");
            }
        }
        let plain =
            "[build-dependencies]\nserde_json = { version = '1', features = ['raw_value'] }";
        assert!(has("opus", plain).is_empty());
    }

    #[test]
    fn a_command_that_names_no_package_is_of_every_member_but_the_runner() {
        let of = |more: &str| {
            let scratch = Scratch::new("default-members");
            for (folder, name) in [
                ("apps/locus/runner", RUNNER),
                ("crates/arca", "arca"),
                ("crates/prima", "prima"),
            ] {
                let manifest = format!("[package]\nname = '{name}'\n");
                scratch.write(&format!("{folder}/Cargo.toml"), &manifest);
            }
            let members =
                "[workspace]\nmembers = ['apps/locus/runner', 'crates/arca', 'crates/prima']\n";
            scratch.write("Cargo.toml", &format!("{members}{more}"));
            by_default(&Workspace::read(&scratch.0).unwrap())
        };
        assert!(of("default-members = ['crates/arca', 'crates/prima']\n").is_empty());
        for other in [
            "",
            "default-members = ['crates/arca']\n",
            "default-members = ['apps/locus/runner', 'crates/arca', 'crates/prima']\n",
        ] {
            assert_eq!(
                of(other),
                [
                    "Cargo.toml's `default-members` is not its `members` but for \
                  apps/locus/runner, which is built by itself"
                ],
                "{other}"
            );
        }
    }

    #[test]
    fn the_runner_is_built_of_one_version_of_each_crate_but_those_it_is_known_to_have_two_of() {
        let scratch = Scratch::new("versions");
        let package = |folder: &str, name: &str, version: u8, rest: &str| {
            scratch.write(
                &format!("{folder}/Cargo.toml"),
                &format!("[package]\nname = '{name}'\nversion = '{version}.0.0'\nedition = '2024'\n{rest}"),
            );
            scratch.write(&format!("{folder}/src/lib.rs"), "");
        };
        let twice = |names: &[&str]| {
            let mut manifest = "[dependencies]\n".to_owned();
            for name in names {
                for version in [1, 2] {
                    let folder = format!("others/{name}-{version}");
                    package(&folder, name, version, "");
                    manifest += &format!(
                        "{name}-{version} = {{ package = '{name}', path = '../{folder}' }}\n"
                    );
                }
            }
            package("runner", RUNNER, 1, &manifest);
            scratch.write(
                "Cargo.toml",
                "[workspace]\nresolver = '3'\nmembers = ['runner']\nexclude = ['others']\n",
            );
            cargo(&scratch.0, &["generate-lockfile", "--offline"]).unwrap();
            runner_versions(&Workspace::read(&scratch.0).unwrap()).unwrap()
        };
        assert_eq!(twice(&TWICE), [] as [String; 0]);
        let more: Vec<&str> = TWICE.into_iter().chain(["rustix"]).collect();
        assert_eq!(
            twice(&more),
            ["cyfr-runner is built of rustix v1.0.0 and v2.0.0, and may be of one version"]
        );
        assert_eq!(
            twice(&TWICE[1..]),
            ["cyfr-runner is built of one block-buffer, and `TWICE` lists two"]
        );
    }

    #[test]
    fn only_the_workspace_crate_that_enables_hyper_server_owns_the_edge() {
        let scratch = Scratch::new("hyper-server");
        scratch.write(
            "Cargo.toml",
            "[workspace]\nresolver = '3'\nmembers = ['teller', 'emissary', 'cyfrd']\n\
             exclude = ['hyper', 'hyper-util']\n\
             [workspace.dependencies]\nhyper = { path = 'hyper', features = ['client'] }\n",
        );
        let package = |name: &str, rest: &str| {
            scratch.write(
                &format!("{name}/Cargo.toml"),
                &format!("[package]\nname = '{name}'\nversion = '1.0.0'\nedition = '2024'\n{rest}"),
            );
            scratch.write(&format!("{name}/src/lib.rs"), "");
        };
        package(
            "hyper",
            "[features]\nclient = []\nserver = []\nfull = ['client', 'server']\n",
        );
        package(
            "hyper-util",
            "[dependencies]\nhyper = { path = '../hyper' }\n\
             [features]\nhttp1 = []\nserver = ['hyper/server']\n",
        );
        package(
            "emissary",
            "[dependencies]\nhyper = { workspace = true, features = ['server'] }\n",
        );
        package(
            "cyfrd",
            "[dependencies]\nemissary = { path = '../emissary' }\nhyper.workspace = true\n",
        );
        let check = |declaration| {
            package("teller", declaration);
            cargo(&scratch.0, &["generate-lockfile", "--offline"]).unwrap();
            server_ownership(&Workspace::read(&scratch.0).unwrap()).unwrap()
        };
        assert!(check("[dependencies]\nhyper.workspace = true\n").is_empty());
        let why = ["teller may not depend on hyper's server: emissary alone may"];
        for declaration in [
            "[build-dependencies]\nhyper = { workspace = true, features = ['full'] }\n",
            "[dependencies]\nhyper-util = { path = '../hyper-util', features = ['server', 'http1'] }\n",
            "[target.'cfg(unix)'.dependencies]\n\
             http = { package = 'hyper-util', path = '../hyper-util', optional = true }\n\
             [features]\ndefault = ['extra']\nextra = ['dep:http', 'http?/server']\n",
            "[build-dependencies]\nhyper.workspace = true\n[features]\nextra = ['hyper/server']\n",
        ] {
            assert_eq!(check(declaration), why, "{declaration}");
        }
        let client =
            "[dependencies]\nhyper-util = { path = '../hyper-util', features = ['http1'] }\n";
        assert!(check(client).is_empty());
    }

    #[test]
    fn a_crate_of_rules_has_no_runtime() {
        for name in WITHOUT_RUNTIME {
            for runtime in RUNTIMES {
                // Not for its tests either.
                for table in ["build-dependencies", "target.x.dev-dependencies"] {
                    let line = format!("[{table}]\n{runtime} = '1'");
                    assert_eq!(
                        with("runtime", &[(name, &line)]),
                        [format!(
                            "{name} may not depend on {runtime}: it has no runtime"
                        )]
                    );
                }
            }
        }
    }

    #[test]
    fn a_crate_of_rules_is_built_from_what_it_is_given_alone() {
        for (name, has) in &RULES_HAVE {
            let with =
                |table: &str, line: &str| with("rules", &[(name, &format!("[{table}]\n{line}"))]);
            let all: Vec<&str> = has.iter().map(|given| given.package).collect();
            for package in [
                "getrandom",
                "tracing-core",
                "log",
                "rand",
                "rustix",
                "rusqlite",
                "chrono",
                "time",
                "nobody-knows",
            ] {
                let line = format!("{package} = '1'");
                let said = [format!(
                    "{name} may not depend on {package}: it has rules alone, and is built from {}",
                    all.join(", ")
                )];
                assert_eq!(with("build-dependencies", &line), said);
                let hidden = format!("harmless = {{ package = '{package}', version = '1' }}");
                assert_eq!(with("target.'cfg(unix)'.dependencies", &hidden), said);
            }
            // Its macros are said first.
            assert_eq!(with("build-dependencies", "tracing = '0.1'").len(), 1);
            assert!(with("target.x.dev-dependencies", "getrandom = '1'").is_empty());
            for Given {
                package,
                defaults,
                features,
            } in *has
            {
                let line = format!(
                    "{package} = {{ version = '1', default-features = {defaults}, features = {features:?} }}"
                );
                assert!(with("build-dependencies", &line).is_empty(), "{package}");
            }
        }
        let line = "[build-dependencies]\ngetrandom = '1'";
        assert!(with("rules", &[("sanctum", line)]).is_empty());
    }

    /// Every way there is to a feature that draws: the dependency's own, the
    /// workspace's, a default of either, and one of the crate's own.
    #[test]
    fn no_feature_lets_a_crate_of_rules_draw() {
        let uuid = "[build-dependencies]\nuuid = { version = '1', default-features = false";
        let drawn = |plant: &[(&str, &str)]| with("drawn", plant);
        assert!(drawn(&[("prima", &format!("{uuid}, features = ['std'] }}"))]).is_empty());
        for feature in ["v4", "v7", "fast-rng", "rng-getrandom", "js", "default"] {
            let why = [format!(
                "prima may not have uuid's `{feature}`: it draws nothing itself"
            )];
            let own = format!("{uuid}, features = ['{feature}'] }}");
            assert_eq!(drawn(&[("prima", &own)]), why);
            let shared = format!(
                "uuid = {{ version = '1', default-features = false, features = ['{feature}'] }}"
            );
            let inherits = "[build-dependencies]\nuuid.workspace = true";
            assert_eq!(drawn(&[(WORKSPACE, &shared), ("prima", inherits)]), why);
            for (own, enables) in [
                ("default", format!("uuid/{feature}")),
                ("extra", format!("uuid?/{feature}")),
            ] {
                let line = format!(
                    "{uuid}, optional = true }}\n[features]\n{own} = ['dep:uuid', '{enables}']"
                );
                assert_eq!(
                    drawn(&[("prima", &line)]),
                    [format!(
                        "prima may not have uuid's `{feature}`, which its `{own}` turns on: \
                         it draws nothing itself"
                    )]
                );
            }
        }
        // By the name the manifest gives it.
        let renamed = "[build-dependencies]\n\
            ids = { package = 'uuid', version = '1', default-features = false }\n\
            [features]\ndefault = ['ids/v4']";
        assert_eq!(drawn(&[("prima", renamed)]).len(), 1);
        // A name that only looks like it, and one of its tests'.
        let others = "[target.x.dev-dependencies]\nproptest = '1'\n\
            [features]\nextra = ['proptest/std', 'uuid']\nuuid = []";
        assert!(drawn(&[("prima", others)]).is_empty());

        let defaults = [
            "prima has aes-gcm with its default features, and nobody has looked at what they draw",
        ];
        let off = "aes-gcm = { version = '0.11', default-features = false, features = ['aes'] }";
        let inherits = "[build-dependencies]\naes-gcm.workspace = true";
        assert!(drawn(&[(WORKSPACE, off), ("prima", inherits)]).is_empty());
        for shared in [
            "aes-gcm = '0.11'",
            "aes-gcm = { version = '0.11', features = ['aes'] }",
            "aes-gcm = { version = '0.11', default-features = true }",
        ] {
            assert_eq!(
                drawn(&[(WORKSPACE, shared), ("prima", inherits)]),
                defaults,
                "{shared}"
            );
        }
        for own in [
            "aes-gcm = '0.11'",
            "aes-gcm = { workspace = true, default-features = true }",
        ] {
            let line = format!("[build-dependencies]\n{own}");
            assert_eq!(drawn(&[(WORKSPACE, off), ("prima", &line)]), defaults);
        }
        // What nobody of theirs takes is not theirs.
        let sanctum = "[build-dependencies]\naes-gcm.workspace = true\n\
            [features]\ndefault = ['aes-gcm/getrandom']";
        assert!(drawn(&[(WORKSPACE, "aes-gcm = '0.11'"), ("sanctum", sanctum)]).is_empty());
    }

    #[test]
    fn a_lowest_crate_runs_no_macros_but_serdes() {
        for name in WITHOUT_MACROS {
            let has =
                |table: &str, line: &str| with("macros", &[(name, &format!("[{table}]\n{line}"))]);
            for (line, package) in [
                ("thiserror = '2'", "thiserror"),
                (
                    "e = { package = 'zeroize_derive', version = '1' }",
                    "zeroize_derive",
                ),
                (
                    "zeroize = { version = '1', features = ['derive'] }",
                    "zeroize",
                ),
            ] {
                assert_eq!(
                    has("build-dependencies", line),
                    [format!(
                        "{name} may not depend on {package}'s macros: every crate waits for them"
                    )]
                );
                assert!(has("target.x.dev-dependencies", line).is_empty());
            }
            let serde = "serde = { version = '1', features = ['derive'] }";
            assert!(has("build-dependencies", serde).is_empty());
        }
        let line = "[build-dependencies]\nthiserror = '2'";
        assert!(with("macros", &[("sanctum", line)]).is_empty());
    }

    #[test]
    fn a_crate_the_table_does_not_have_is_refused_and_one_it_lacks_is_said() {
        let scratch = Scratch::new("rows");
        let stranger = row("stranger", "crates/stranger", &[]);
        let moved = row("arca", "crates/stranger", &[]);
        let less: Vec<Row> = TABLE
            .iter()
            .filter(|row| !["cyfr-fixture", "cyfrd"].contains(&row.name))
            .map(|it| row(it.name, it.folder, it.may))
            .collect();
        assert_eq!(
            broken(&laid_out(&scratch, &less, &[])),
            ["cyfrd is in the table and not in crates/cyfrd"]
        );
        let said = broken(&laid_out(&scratch, &[stranger], &[]));
        assert!(
            said.contains(&"stranger in crates/stranger is not in the table".to_owned()),
            "{said:?}"
        );
        let said = broken(&laid_out(&scratch, &[moved], &[]));
        assert!(
            said.contains(&"arca in crates/stranger is not in the table".to_owned()),
            "{said:?}"
        );
    }
}
