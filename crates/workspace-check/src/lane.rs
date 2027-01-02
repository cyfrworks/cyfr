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

use proc_macro2::{TokenStream, TokenTree};
use serde_yaml_ng::Value;
use syn::ext::IdentExt;

use crate::changes::Changes;
use crate::prism::PRISM;
use crate::{manifest, posture};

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
const FAST_OWNERS: [&str; 3] = ["aqua", "aqua-memory", "canvas"];

const FAST: [&str; 7] = [
    "crates/aqua-core/",
    "crates/aqua/",
    "crates/aqua-memory/",
    "crates/bridges/",
    "crates/canvas/",
    "web/prism/app/",
    "seed/",
];

/// Outputs generated from all families together, including the digest, native
/// host catalog, and Prism test argument schemas.
/// Each is what `contracts-gen check` found it to be, so it changes with a
/// family or with the schema, and each of those is judged as itself.
const OF_EVERY_FAMILY: [&str; 5] = [
    "apps/prism/host/src/gen/catalog.rs",
    "crates/cyfrd/src/gen/catalog_digest.rs",
    "web/prism/app/src/gen/catalog_digest.ts",
    "web/prism/kernel/src/gen/catalog_digest.ts",
    "web/prism/test/generated/call-arguments.json",
];

const CATALOG: &str = "contracts/catalog/";
const CONTRACTS: &str = "contracts/";

/// The names that authority is made of (VERIFICATION §6.3).
const GUARDED: [&str; 6] = [
    "expose_secret",
    "SeatCheck",
    "CardKind",
    "LineKind",
    "seat",
    "seat_execution",
];

/// The families of the catalog, before the change and after it, and every
/// crate each has belonged to.
type Families = BTreeMap<String, BTreeSet<String>>;

/// What is known of the tree a path is in.
struct Tree {
    families: Families,
}

/// A generated file: the family it is of, and the crate it is in when it is
/// a crate's own types.
struct Fragment<'a> {
    family: &'a str,
    owner: Option<&'a str>,
}

impl Tree {
    fn read(root: &Path, changes: &Changes) -> Result<Self, String> {
        let families = families(root, changes)?;
        Ok(Self { families })
    }

    /// `path` as one of the generator's five outputs of a family. A file in one of
    /// their folders that the generator would not write there is none.
    fn fragment<'a>(path: &'a str) -> Option<Fragment<'a>> {
        let shared = [
            ("crates/cyfrd/src/gen/roster/", ".rs"),
            ("web/prism/app/src/gen/", ".ts"),
            ("web/prism/kernel/src/gen/allow/", ".ts"),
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
        if OF_EVERY_FAMILY.contains(&path) {
            return (Lane::Fast, "generated, of every family".to_owned());
        }
        if path.starts_with(PRISM) {
            return (Lane::Fortress, "the native client's workspace".to_owned());
        }
        if let Some(Fragment { family, owner }) = Self::fragment(path) {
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
            if path.ends_with("/build.rs") {
                return (Lane::Fortress, "a build script".to_owned());
            }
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

/// The document that a test of the hosting daemon reads: what a home that was
/// restored is, by its table.
const READ_BY_A_TEST: &str = "architecture/modules/enterprise.md";

/// A document at the root or of the architecture that no test reads, or a
/// crate's or a part's own README.
fn is_prose(path: &str) -> bool {
    if path == READ_BY_A_TEST {
        return false;
    }
    match path.split('/').collect::<Vec<_>>()[..] {
        [file] => file.ends_with(".md"),
        ["crates", _, "README.md"]
        | ["crates", "bridges", _, "README.md"]
        | ["web", "prism", _, "README.md"] => true,
        ["architecture", .., file] => file.ends_with(".md"),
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
    let tree = Tree::read(root, changes)?;
    let mut build_scripts = BTreeSet::new();
    for member in &manifest::Workspace::read(root)?.members {
        build_scripts.extend(posture::build_script_path(member)?);
    }
    let mut verdict = Verdict::default();
    if changes.paths.is_empty() {
        verdict.add("the change", Lane::Fast, "it leaves every file as it was");
    }
    for path in &changes.paths {
        if build_scripts.contains(path) {
            verdict.add(path, Lane::Fortress, "a build script");
            continue;
        }
        let (lane, why) = tree.place(path);
        verdict.add(path, lane, why);
        if lane == Lane::Fast && Tree::fragment(path).is_none() {
            by_content(changes, path, &mut verdict)?;
        }
    }
    let contracts = |path: &String| {
        path.starts_with(CONTRACTS)
            || OF_EVERY_FAMILY.contains(&&**path)
            || Tree::fragment(path).is_some()
    };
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

/// Whether the change is of a contract and the fortress lane's: a file of
/// `contracts/` that no family of the fast lane owns, or a change of
/// authority in one that does.
pub fn of_a_contract(
    root: &Path,
    changes: &Changes,
    contracts_gen: Option<&Path>,
) -> Result<bool, String> {
    let of = |folder: &'static str| {
        changes
            .paths
            .iter()
            .filter(move |it| it.starts_with(folder))
    };
    if of(CONTRACTS).next().is_none() {
        return Ok(false);
    }
    let tree = Tree::read(root, changes)?;
    if of(CONTRACTS).any(|path| tree.place(path).0 == Lane::Fortress) {
        return Ok(true);
    }
    if of(CATALOG).next().is_none() {
        return Ok(false);
    }
    let Some(base) = &changes.base else {
        return Ok(true);
    };
    let mut verdict = Verdict::default();
    let generator = Generator {
        root,
        contracts_gen,
    };
    authority(&generator.run(&["diff", base])?, &mut verdict)?;
    Ok(verdict.0.iter().any(|(_, lane, _)| *lane == Lane::Fortress))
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
    if is_manifest {
        let then = manifest::parsed(path, &changes.then(path)?.unwrap_or_default())?;
        let now = manifest::parsed(path, &now)?;
        if then.get("features") != now.get("features") {
            verdict.add(path, Lane::Fortress, "the Cargo features changed");
        }
        if posture::build_option(&then) != posture::build_option(&now) {
            verdict.add(path, Lane::Fortress, "the Cargo build script changed");
        }
        let before = manifest::declared(&then);
        for declared in manifest::declared(&now) {
            if !before.contains(&declared) {
                let why = format!("{} is a new dependency", declared.name);
                verdict.add(path, Lane::Fortress, why);
            }
        }
        return Ok(());
    }
    let added = changes.added(path, &now)?;
    let Ok(tokens) = now.parse::<TokenStream>() else {
        verdict.add(path, Lane::Fortress, "the Rust tokens could not be read");
        return Ok(());
    };
    let mut found = BTreeSet::new();
    guarded(tokens, &added, &mut found);
    for name in found {
        verdict.add(path, Lane::Fortress, format!("a new use of {name}"));
    }
    Ok(())
}

fn guarded(tokens: TokenStream, added: &BTreeSet<usize>, found: &mut BTreeSet<&'static str>) {
    let mut qualifier_changed = false;
    let mut previous_ident_changed = false;
    for token in tokens {
        let changed = added.contains(&token.span().start().line);
        match token {
            TokenTree::Group(ref group) => guarded(group.stream(), added, found),
            TokenTree::Ident(ref ident) => {
                let name = ident.unraw();
                if changed {
                    found.extend(GUARDED.into_iter().filter(|guarded| name == *guarded));
                } else if qualifier_changed && name == "seat" {
                    found.insert("seat");
                }
            }
            _ => {}
        }
        qualifier_changed = matches!(&token, TokenTree::Punct(p) if matches!(p.as_char(), '.' | ':'))
            && (qualifier_changed || previous_ident_changed || changed);
        previous_ident_changed = changed && matches!(token, TokenTree::Ident(_));
    }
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

    fn tree() -> Tree {
        let of = |family: &str, owners: &[&str]| {
            let owners = owners.iter().map(|it| (*it).to_owned()).collect();
            (family.to_owned(), owners)
        };
        Tree {
            families: [
                of("message", &["aqua"]),
                of("memory", &["aqua-memory"]),
                of("canvas", &["canvas"]),
                of("vault", &["sanctum"]),
                // It changes hands in this change.
                of("note", &["aqua", "sanctum"]),
            ]
            .into(),
        }
    }

    fn outputs(owner: &str, family: &str) -> [String; 5] {
        [
            format!("crates/{owner}/src/gen/{family}.rs"),
            format!("crates/cyfrd/src/gen/roster/{family}.rs"),
            format!("web/prism/app/src/gen/{family}.ts"),
            format!("web/prism/kernel/src/gen/allow/{family}.ts"),
            format!("contracts/generated/conformance/{family}.json"),
        ]
    }

    #[test]
    fn a_fragment_has_its_familys_lane_in_all_five_places() {
        for (owner, family, lane) in [
            ("aqua", "message", Lane::Fast),
            ("aqua-memory", "memory", Lane::Fast),
            ("canvas", "canvas", Lane::Fast),
            ("sanctum", "vault", Lane::Fortress),
            ("aqua", "note", Lane::Fortress),
            ("aqua", "stranger", Lane::Fortress),
        ] {
            for path in outputs(owner, family) {
                assert_eq!(tree().place(&path).0, lane, "{path}");
            }
            let catalog = format!("contracts/catalog/{family}.yaml");
            assert_eq!(tree().place(&catalog).0, lane);
        }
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
            // The generator writes one file into the native client, and none
            // of a family's.
            "apps/prism/host/src/gen/message.rs",
            "apps/prism/host/src/gen/catalog_digest.rs",
            "apps/prism/host/src/gen/mod.rs",
            "apps/prism/host/src/catalog.rs",
            "apps/prism/host/src/gen/catalog.rs.bak",
            "apps/prism/shell/src/gen/catalog.rs",
            "crates/aqua/src/gen/catalog_digest.rs",
            "web/prism/kernel/src/gen/allow/catalog_digest.ts",
            "web/prism/kernel/src/gen/allow/Message.ts",
            "web/prism/kernel/src/gen/allow/message.js",
            // The generator writes nothing for the command line.
            "apps/codex/internal/ops/message_gen.go",
            "contracts/generated/other/message.json",
        ] {
            assert_eq!(tree().place(path).0, Lane::Fortress, "{path}");
        }
    }

    /// It says nothing of its own: the family whose change moved it is in the
    /// same change, and has its lane.
    #[test]
    fn what_is_of_every_family_adds_no_lane() {
        for path in OF_EVERY_FAMILY {
            assert_eq!(tree().place(path).0, Lane::Fast, "{path}");
        }
    }

    #[test]
    fn a_path_no_rule_names_is_the_fortress_lanes() {
        for (path, lane) in [
            ("crates/aqua-core/src/turn.rs", Lane::Fast),
            ("crates/aqua/src/lib.rs", Lane::Fast),
            ("crates/aqua/build.rs", Lane::Fortress),
            ("crates/bridges/telegram/build.rs", Lane::Fortress),
            ("crates/aqua-memory/src/lib.rs", Lane::Fast),
            ("crates/canvas/src/scene/batch.rs", Lane::Fast),
            ("crates/canvas/build.rs", Lane::Fortress),
            ("crates/bridges/telegram/src/lib.rs", Lane::Fast),
            ("web/prism/app/src/thread.ts", Lane::Fast),
            ("seed/aqua/aqua.md", Lane::Fast),
            ("README.md", Lane::Fast),
            ("crates/sanctum/README.md", Lane::Fast),
            ("architecture/SECURITY.md", Lane::Fast),
            ("architecture/modules/prism.md", Lane::Fast),
            ("architecture/modules/enterprise.md", Lane::Fortress),
            ("architecture/drawing.json", Lane::Fortress),
            ("docs/plan.md", Lane::Fortress),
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
            (".github/workflows/fast-product.yml", Lane::Fortress),
            ("scripts/stage.sh", Lane::Fortress),
            ("apps/locus/keeper/main.go", Lane::Fortress),
            // The native client holds a session, and a README beside it is
            // no crate's.
            ("apps/prism/Cargo.lock", Lane::Fortress),
            ("apps/prism/README.md", Lane::Fortress),
            ("apps/prism/host/src/lib.rs", Lane::Fortress),
            ("apps/prism/shell/capabilities/main.json", Lane::Fortress),
            ("apps/prisma/src/lib.rs", Lane::Fortress),
            ("somewhere/new", Lane::Fortress),
        ] {
            assert_eq!(tree().place(path).0, lane, "{path}");
        }
    }

    /// The tests that the fast lane runs none of are Go's.
    #[test]
    fn the_documents_that_gos_tests_read_are_no_prose() {
        let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");
        let found = std::process::Command::new("git")
            .args(["-C", root, "grep", "-hoE", r"architecture/[A-Za-z/_-]+\.md"])
            .args(["--", "*_test.go"])
            .output()
            .unwrap();
        let read = String::from_utf8(found.stdout).unwrap();
        let read: BTreeSet<&str> = read.lines().collect();
        assert_eq!(read, BTreeSet::from([READ_BY_A_TEST]));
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
}
