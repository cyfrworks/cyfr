// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lane a change runs in (VERIFICATION §6.1 and §6.3).
//!
//! The fast lane is for what cannot mint authority. A change is fast when
//! every path of it is, and nothing in it says otherwise: a path no rule
//! names, a change of authority, a new dependency and a new use of what
//! authority is made of are each the fortress lane's.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::path::Path;
use std::process::Command;

use serde_yaml_ng::Value;

use crate::changes::Changes;
use crate::manifest;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Lane {
    Fast,
    Fortress,
}

impl fmt::Display for Lane {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(match self {
            Self::Fast => "fast",
            Self::Fortress => "fortress",
        })
    }
}

/// Each thing that was judged, its lane and why.
#[derive(Debug, Default)]
pub struct Verdict(Vec<(String, Lane, String)>);

impl Verdict {
    fn add(&mut self, what: impl Into<String>, lane: Lane, why: impl Into<String>) {
        self.0.push((what.into(), lane, why.into()));
    }

    pub fn lane(&self) -> Lane {
        self.0
            .iter()
            .map(|(_, lane, _)| *lane)
            .max()
            .unwrap_or(Lane::Fortress)
    }

    pub fn reasons(&self) -> String {
        self.0
            .iter()
            .map(|(what, lane, why)| {
                let lane = lane.to_string();
                format!("{lane:<8}  {what}: {why}\n")
            })
            .collect()
    }
}

/// Whose families' files are the fast lane's.
const FAST_OWNERS: [&str; 2] = ["aqua", "aqua-memory"];

const FAST: [&str; 7] = [
    "crates/aqua-core/",
    "crates/aqua/",
    "crates/aqua-memory/",
    "crates/bridges/",
    "web/prism/app/",
    "web/prism/sdk/",
    "seed/",
];

const CATALOG: &str = "contracts/catalog/";
const CONTRACTS: &str = "contracts/";

/// Where the command line's table is generated while V1's own is beside
/// it, and where once it is not.
const COEXISTING: &str = "apps/codex/internal/ops/v2/";
const ALONE: &str = "apps/codex/internal/ops/";

/// The types that authority is made of (VERIFICATION §6.3).
const GUARDED: [&str; 3] = ["expose_secret", "SeatCheck", "CardKind"];

/// The families of the catalog, before the change and after it, and every
/// crate each has belonged to.
type Families = BTreeMap<String, BTreeSet<String>>;

/// What is known of the tree a path is in.
struct Tree {
    families: Families,
    /// Whether V1's command line is still there, and V2's table beside it.
    coexists: bool,
}

/// A generated file: the family it is of, and the crate it is in when it is
/// a crate's own types.
struct Fragment<'a> {
    family: &'a str,
    owner: Option<&'a str>,
}

impl Tree {
    /// `path` as one of the generator's seven outputs. A file in one of
    /// their folders that the generator would not write there is none.
    fn fragment<'a>(&self, path: &'a str) -> Option<Fragment<'a>> {
        let table = if self.coexists { COEXISTING } else { ALONE };
        let shared = [
            ("crates/cyfrd/src/gen/roster/", ".rs"),
            ("web/prism/app/src/gen/", ".ts"),
            ("web/prism/kernel/src/gen/allow/", ".ts"),
            (table, "_gen.go"),
            ("contracts/generated/mcp/", ".json"),
            ("contracts/generated/conformance/", ".json"),
        ];
        let named = |rest: &'a str, suffix: &str| {
            let family = rest.strip_suffix(suffix)?;
            let letter = |byte: u8| byte.is_ascii_lowercase() || byte == b'_';
            (!family.is_empty() && family.bytes().all(letter)).then_some(family)
        };
        for (folder, suffix) in shared {
            if let Some(rest) = path.strip_prefix(folder) {
                let family = named(rest, suffix)?;
                return Some(Fragment {
                    family,
                    owner: None,
                });
            }
        }
        let (owner, rest) = path.strip_prefix("crates/")?.split_once('/')?;
        let family = named(rest.strip_prefix("src/gen/")?, ".rs")?;
        Some(Fragment {
            family,
            owner: Some(owner),
        })
    }

    /// The lane of `path` for where it is.
    fn place(&self, path: &str) -> (Lane, String) {
        if let Some(Fragment { family, owner }) = self.fragment(path) {
            let (lane, why) = self.family(family);
            return match owner {
                Some(folder) if !self.belongs(family, folder) => (
                    Lane::Fortress,
                    format!("{family} is no family of {folder}'s, so this is not generated"),
                ),
                _ => (lane, format!("generated, {why}")),
            };
        }
        if let Some(family) = path
            .strip_prefix(CATALOG)
            .and_then(|file| file.strip_suffix(".yaml"))
        {
            return self.family(family);
        }
        if FAST.iter().any(|folder| path.starts_with(folder)) {
            return (Lane::Fast, "a fast path".to_owned());
        }
        if is_prose(path) {
            return (Lane::Fast, "prose".to_owned());
        }
        (Lane::Fortress, "not a fast path".to_owned())
    }

    fn belongs(&self, family: &str, owner: &str) -> bool {
        self.families
            .get(family)
            .is_some_and(|owners| owners.contains(owner))
    }

    fn family(&self, family: &str) -> (Lane, String) {
        let Some(owners) = self.families.get(family) else {
            return (
                Lane::Fortress,
                format!("{family} is no family of the catalog"),
            );
        };
        let fast = owners.iter().all(|owner| FAST_OWNERS.contains(&&**owner));
        let lane = if fast { Lane::Fast } else { Lane::Fortress };
        let owners: Vec<&str> = owners.iter().map(String::as_str).collect();
        (
            lane,
            format!("the {family} family, {}'s", owners.join("'s and ")),
        )
    }
}

/// A document at the root, or a crate's or a part's own README.
fn is_prose(path: &str) -> bool {
    match path.split('/').collect::<Vec<_>>()[..] {
        [file] => file.ends_with(".md"),
        ["crates", _, "README.md"]
        | ["crates", "bridges", _, "README.md"]
        | ["web", "prism", _, "README.md"] => true,
        ["docs", ..] => true,
        _ => false,
    }
}

pub fn judge(
    root: &Path,
    changes: &Changes,
    contracts_gen: Option<&Path>,
) -> Result<Verdict, String> {
    let generator = Generator {
        root,
        contracts_gen,
    };
    // First, so that a file made to look generated is judged as nothing.
    generator.run(&["check"])?;
    let tree = Tree {
        families: families(root, changes)?,
        coexists: root.join(COEXISTING).is_dir(),
    };
    let mut verdict = Verdict::default();
    for path in &changes.paths {
        let (lane, why) = tree.place(path);
        verdict.add(path, lane, why);
        if lane == Lane::Fast && tree.fragment(path).is_none() {
            by_content(changes, path, &mut verdict)?;
        }
    }
    let contracts = |path: &String| path.starts_with(CONTRACTS) || tree.fragment(path).is_some();
    match &changes.base {
        Some(base) => authority(&generator.run(&["diff", base])?, &mut verdict)?,
        None if changes.paths.iter().any(contracts) => verdict.add(
            "contracts",
            Lane::Fortress,
            "no base to compare the catalog with",
        ),
        None => {}
    }
    Ok(verdict)
}

/// What `contracts-gen diff` says is of authority. Each of its lines begins
/// with the word that decides, and one that begins with another is not
/// passed over.
fn authority(said: &str, verdict: &mut Verdict) -> Result<(), String> {
    for line in said.lines() {
        let (word, rest) = line.split_once(' ').unwrap_or((line, ""));
        match word {
            "authority" => verdict.add("contracts", Lane::Fortress, rest.trim()),
            "other" => verdict.add("contracts", Lane::Fast, rest.trim()),
            "no" => {}
            _ => return Err(format!("contracts-gen diff said what is not read: {line}")),
        }
    }
    Ok(())
}

/// What a file on a fast path holds that is not fast.
fn by_content(changes: &Changes, path: &str, verdict: &mut Verdict) -> Result<(), String> {
    let is_manifest = path.ends_with("/Cargo.toml") && path.starts_with("crates/");
    if !is_manifest && !path.ends_with(".rs") {
        return Ok(());
    }
    let Some(now) = changes.now(path)? else {
        return Ok(());
    };
    let then = changes.then(path)?.unwrap_or_default();
    if is_manifest {
        let (then, now) = (
            manifest::parsed(path, &then)?,
            manifest::parsed(path, &now)?,
        );
        let before = manifest::declared(&then);
        for (kind, name, given) in manifest::declared(&now) {
            if !before.contains(&(kind, name, given)) {
                verdict.add(path, Lane::Fortress, format!("{name} is a new dependency"));
            }
        }
        return Ok(());
    }
    for name in GUARDED {
        if uses(&now, name) > uses(&then, name) {
            verdict.add(path, Lane::Fortress, format!("a new use of {name}"));
        }
    }
    Ok(())
}

/// How many times `text` has `name` as a whole word.
fn uses(text: &str, name: &str) -> usize {
    let word = |byte: Option<char>| byte.is_some_and(|it| it.is_alphanumeric() || it == '_');
    text.match_indices(name)
        .filter(|(at, _)| {
            !word(text[..*at].chars().next_back()) && !word(text[at + name.len()..].chars().next())
        })
        .count()
}

fn families(root: &Path, changes: &Changes) -> Result<Families, String> {
    let mut files: BTreeSet<String> = changes.listed_then(CATALOG)?.into_iter().collect();
    let entries =
        std::fs::read_dir(root.join(CATALOG)).map_err(|why| format!("{CATALOG}: {why}"))?;
    for entry in entries {
        let name = entry
            .map_err(|why| format!("{CATALOG}: {why}"))?
            .file_name();
        files.insert(format!("{CATALOG}{}", name.to_string_lossy()));
    }
    let mut families = Families::new();
    for path in files {
        for text in [changes.now(&path)?, changes.then(&path)?]
            .into_iter()
            .flatten()
        {
            let file: Value =
                serde_yaml_ng::from_str(&text).map_err(|why| format!("{path}: {why}"))?;
            let field = |name: &str| file.get(name).and_then(Value::as_str);
            let (Some(family), Some(owner)) = (field("family"), field("owner")) else {
                return Err(format!("{path}: no family and owner"));
            };
            families
                .entry(family.to_owned())
                .or_default()
                .insert(owner.to_owned());
        }
    }
    if families.is_empty() {
        return Err(format!("{CATALOG} holds no family, so none was read"));
    }
    Ok(families)
}

/// `contracts-gen`, a program and not a crate this one depends on.
struct Generator<'a> {
    root: &'a Path,
    contracts_gen: Option<&'a Path>,
}

impl Generator<'_> {
    fn run(&self, args: &[&str]) -> Result<String, String> {
        let mut command = match self.contracts_gen {
            // From the folder this is run in, whichever it runs in.
            Some(program) => Command::new(
                std::path::absolute(program)
                    .map_err(|why| format!("{}: {why}", program.display()))?,
            ),
            None => {
                let mut cargo = Command::new("cargo");
                cargo.args(["run", "--quiet", "--package", "contracts-gen", "--"]);
                cargo
            }
        };
        let ran = command
            .args(args)
            .current_dir(self.root)
            .output()
            .map_err(|why| format!("contracts-gen: {why}"))?;
        if !ran.status.success() {
            let why = String::from_utf8_lossy(&ran.stderr);
            return Err(format!("contracts-gen {}: {}", args[0], why.trim()));
        }
        String::from_utf8(ran.stdout).map_err(|_| "contracts-gen: not UTF-8".to_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tree(coexists: bool) -> Tree {
        let of = |family: &str, owners: &[&str]| {
            let owners = owners.iter().map(|it| (*it).to_owned()).collect();
            (family.to_owned(), owners)
        };
        Tree {
            families: [
                of("message", &["aqua"]),
                of("memory", &["aqua-memory"]),
                of("vault", &["sanctum"]),
                // It changes hands in this change.
                of("note", &["aqua", "sanctum"]),
            ]
            .into(),
            coexists,
        }
    }

    fn seven(owner: &str, family: &str, table: &str) -> [String; 7] {
        [
            format!("crates/{owner}/src/gen/{family}.rs"),
            format!("crates/cyfrd/src/gen/roster/{family}.rs"),
            format!("web/prism/app/src/gen/{family}.ts"),
            format!("web/prism/kernel/src/gen/allow/{family}.ts"),
            format!("{table}{family}_gen.go"),
            format!("contracts/generated/mcp/{family}.json"),
            format!("contracts/generated/conformance/{family}.json"),
        ]
    }

    #[test]
    fn a_fragment_has_its_familys_lane_in_all_seven_places() {
        for (coexists, table) in [
            (true, "apps/codex/internal/ops/v2/"),
            (false, "apps/codex/internal/ops/"),
        ] {
            let tree = tree(coexists);
            for (owner, family, lane) in [
                ("aqua", "message", Lane::Fast),
                ("aqua-memory", "memory", Lane::Fast),
                ("sanctum", "vault", Lane::Fortress),
                ("aqua", "note", Lane::Fortress),
                ("aqua", "stranger", Lane::Fortress),
            ] {
                for path in seven(owner, family, table) {
                    assert_eq!(tree.place(&path).0, lane, "{path}");
                }
                assert_eq!(
                    tree.place(&format!("contracts/catalog/{family}.yaml")).0,
                    lane
                );
            }
        }
    }

    /// `contracts-gen check` reads the one folder the table is written to,
    /// so a file in the other is nobody's word but its author's.
    #[test]
    fn the_command_lines_table_is_generated_in_one_place_at_a_time() {
        let (before, after) = (
            "apps/codex/internal/ops/v2/message_gen.go",
            "apps/codex/internal/ops/message_gen.go",
        );
        assert_eq!(tree(true).place(after).0, Lane::Fortress);
        assert_eq!(tree(false).place(before).0, Lane::Fortress);
    }

    #[test]
    fn a_file_that_only_looks_generated_is_not() {
        for path in [
            // Another crate's folder.
            "crates/sanctum/src/gen/message.rs",
            "crates/cyfrd/src/gen/message.rs",
            "crates/cyfrd/src/gen/roster.rs",
            "crates/cyfrd/src/gen/roster/message.rs.bak",
            "crates/cyfrd/src/gen/roster/deeper/message.rs",
            "web/prism/kernel/src/gen/message.ts",
            "web/prism/kernel/src/gen/allow/Message.ts",
            "web/prism/kernel/src/gen/allow/message.js",
            "apps/codex/internal/ops/v2/ops.go",
            "apps/codex/internal/ops/catalog_gen.go",
            "contracts/generated/other/message.json",
        ] {
            assert_eq!(tree(true).place(path).0, Lane::Fortress, "{path}");
        }
    }

    #[test]
    fn a_path_no_rule_names_is_the_fortress_lanes() {
        for (path, lane) in [
            ("crates/aqua-core/src/turn.rs", Lane::Fast),
            ("crates/aqua/src/lib.rs", Lane::Fast),
            ("crates/aqua-memory/src/lib.rs", Lane::Fast),
            ("crates/bridges/telegram/src/lib.rs", Lane::Fast),
            ("web/prism/app/src/thread.ts", Lane::Fast),
            ("web/prism/sdk/src/index.ts", Lane::Fast),
            ("seed/aqua/aqua.md", Lane::Fast),
            ("README.md", Lane::Fast),
            ("crates/sanctum/README.md", Lane::Fast),
            ("docs/plan.md", Lane::Fast),
            ("crates/aquarium/src/lib.rs", Lane::Fortress),
            ("crates/sanctum/src/gate.rs", Lane::Fortress),
            ("crates/sanctum/src/words.md", Lane::Fortress),
            ("web/prism/kernel/src/main.ts", Lane::Fortress),
            ("web/prism/package.json", Lane::Fortress),
            ("contracts/admission.json", Lane::Fortress),
            ("contracts/catalog/README", Lane::Fortress),
            ("contracts/vectors/rejection.json", Lane::Fortress),
            ("contracts/notes.md", Lane::Fortress),
            ("wit/host.wit", Lane::Fortress),
            ("Cargo.toml", Lane::Fortress),
            ("Cargo.lock", Lane::Fortress),
            (".github/workflows/v2-fast-product.yml", Lane::Fortress),
            ("scripts/v2/stage.sh", Lane::Fortress),
            ("apps/locus/keeper/main.go", Lane::Fortress),
            ("somewhere/new", Lane::Fortress),
        ] {
            assert_eq!(tree(true).place(path).0, lane, "{path}");
        }
    }

    #[test]
    fn a_change_is_as_slow_as_its_slowest_part() {
        let mut verdict = Verdict::default();
        // Nothing judged is nothing shown to be fast.
        assert_eq!(verdict.lane(), Lane::Fortress);
        verdict.add("a", Lane::Fast, "");
        assert_eq!(verdict.lane(), Lane::Fast);
        verdict.add("b", Lane::Fortress, "");
        verdict.add("c", Lane::Fast, "");
        assert_eq!(verdict.lane(), Lane::Fortress);
    }

    #[test]
    fn what_the_diff_says_is_read_by_its_first_word() {
        let of = |said: &str| {
            let mut verdict = Verdict::default();
            authority(said, &mut verdict).map(|()| verdict.0.len())
        };
        assert_eq!(
            of("no operation, stream, admission entry or door changed\n"),
            Ok(0)
        );
        assert_eq!(of("authority  changed  x\nother      changed  x\n"), Ok(2));
        assert!(of("perhaps    changed  x\n").is_err());
    }

    #[test]
    fn a_use_is_a_whole_word() {
        let text = "SeatCheck, my_SeatCheck SeatChecks (SeatCheck)";
        assert_eq!(uses(text, "SeatCheck"), 2);
    }
}
