// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The workspace as its manifests say it is.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use toml::{Table, Value};

/// The tables a dependency is declared in, and what it is there for.
pub const TABLES: [(&str, Kind); 3] = [
    ("dependencies", Kind::Ordinary),
    ("dev-dependencies", Kind::Development),
    ("build-dependencies", Kind::Build),
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Ordinary,
    Development,
    Build,
}

#[derive(Debug)]
pub struct Workspace {
    pub root: PathBuf,
    /// The root manifest.
    pub manifest: Table,
    pub members: Vec<Member>,
}

#[derive(Debug)]
pub struct Member {
    pub name: String,
    /// From the workspace's root: `crates/arca`.
    pub folder: String,
    pub manifest: Table,
    pub dependencies: Vec<Dependency>,
}

#[derive(Debug)]
pub struct Dependency {
    pub kind: Kind,
    /// What the manifest calls it, as its features do.
    pub name: String,
    /// The package's own name, whatever the manifest calls it.
    pub package: String,
    /// The folder of a dependency given by its path.
    pub folder: Option<String>,
    /// The member's and the workspace's together.
    pub features: BTreeSet<String>,
    /// Whether it has its own default features, as it does unless whoever
    /// gives its version says otherwise.
    pub defaults: bool,
}

impl Workspace {
    pub fn read(root: &Path) -> Result<Self, String> {
        Self::within(root, "")
    }

    /// The workspace whose manifest is in `place`, a folder under `root`. Each
    /// of its folders is named from `root`, so that one of another workspace
    /// beside it is known for what it is.
    pub fn within(root: &Path, place: &str) -> Result<Self, String> {
        let manifest = table(root, &joined(place, "Cargo.toml")?)?;
        let listed = |name: &str| strings(manifest.get("workspace").and_then(|it| it.get(name)));
        let folders = listed("members");
        if folders.is_empty() {
            return Err("the workspace lists no member, so nothing was read".to_owned());
        }
        let shared = manifest
            .get("workspace")
            .and_then(|it| it.get("dependencies"))
            .and_then(Value::as_table)
            .cloned()
            .unwrap_or_default();
        let mut members = Vec::new();
        for folder in folders {
            if folder.contains(['*', '?', '[']) {
                return Err(format!("{folder}: a member is listed by its whole path"));
            }
            let shared = Shared {
                from: place,
                dependencies: &shared,
            };
            members.push(Member::read(root, joined(place, &folder)?, &shared)?);
        }
        Ok(Self {
            root: root.to_owned(),
            manifest,
            members,
        })
    }

    pub fn at(&self, folder: &str) -> Option<&Member> {
        self.members.iter().find(|member| member.folder == folder)
    }

    /// The member `path` is a file of.
    pub fn holding(&self, path: &str) -> Option<&Member> {
        self.members
            .iter()
            .filter(|member| {
                path.strip_prefix(&member.folder)
                    .is_some_and(|rest| rest.starts_with('/'))
            })
            .max_by_key(|member| member.folder.len())
    }
}

/// What a workspace has its members' dependencies from: its own, whose paths
/// are from its folder.
struct Shared<'a> {
    from: &'a str,
    dependencies: &'a Table,
}

impl Member {
    fn read(root: &Path, folder: String, shared: &Shared<'_>) -> Result<Self, String> {
        let at = format!("{folder}/Cargo.toml");
        let manifest = table(root, &at)?;
        let name = manifest
            .get("package")
            .and_then(|it| it.get("name"))
            .and_then(Value::as_str)
            .ok_or_else(|| format!("{at}: no package name"))?
            .to_owned();
        let mut dependencies = Vec::new();
        for Declared {
            kind, name, given, ..
        } in declared(&manifest)
        {
            dependencies.push(
                Dependency::read(kind, name, given, &folder, shared)
                    .map_err(|why| format!("{at}: {name}: {why}"))?,
            );
        }
        Ok(Self {
            name,
            folder,
            manifest,
            dependencies,
        })
    }

    pub fn features(&self) -> impl Iterator<Item = (&String, Vec<String>)> {
        self.manifest
            .get("features")
            .and_then(Value::as_table)
            .into_iter()
            .flatten()
            .map(|(name, enables)| (name, strings(Some(enables))))
    }
}

/// A dependency as a manifest declares it.
#[derive(Debug, PartialEq)]
pub struct Declared<'a> {
    pub kind: Kind,
    /// The platform it is for, or none when it is for all.
    pub platform: Option<&'a str>,
    pub name: &'a str,
    pub given: &'a Value,
}

pub fn declared(manifest: &Table) -> Vec<Declared<'_>> {
    let platforms = manifest
        .get("target")
        .and_then(Value::as_table)
        .into_iter()
        .flatten()
        .filter_map(|(platform, holder)| Some((Some(platform.as_str()), holder.as_table()?)));
    std::iter::once((None, manifest))
        .chain(platforms)
        .flat_map(|(platform, holder)| {
            TABLES.into_iter().flat_map(move |(table, kind)| {
                holder
                    .get(table)
                    .and_then(Value::as_table)
                    .into_iter()
                    .flatten()
                    .map(move |(name, given)| Declared {
                        kind,
                        platform,
                        name,
                        given,
                    })
            })
        })
        .collect()
}

impl Dependency {
    fn read(
        kind: Kind,
        name: &str,
        given: &Value,
        folder: &str,
        shared: &Shared<'_>,
    ) -> Result<Self, String> {
        let inherits = given.get("workspace").and_then(Value::as_bool) == Some(true);
        // A path is from the manifest that gives it.
        let (source, from) = if inherits {
            let given = shared
                .dependencies
                .get(name)
                .ok_or("the workspace's dependencies do not have it")?;
            (given, shared.from)
        } else {
            (given, folder)
        };
        let text = |field: &str| source.get(field).and_then(Value::as_str);
        let mut features: BTreeSet<String> = strings(source.get("features")).into_iter().collect();
        features.extend(strings(given.get("features")));
        let defaults = |from: &Value| from.get("default-features").and_then(Value::as_bool);
        Ok(Self {
            kind,
            name: name.to_owned(),
            // A member turns the workspace's on, and does not turn them off.
            defaults: defaults(source).unwrap_or(true) || defaults(given) == Some(true),
            package: text("package").unwrap_or(name).to_owned(),
            folder: text("path").map(|path| joined(from, path)).transpose()?,
            features,
        })
    }
}

/// `path` from `folder`, both from the workspace's root, with no `..` left.
pub fn joined(folder: &str, path: &str) -> Result<String, String> {
    if Path::new(path).is_absolute() {
        return Err(format!("{path} is outside the workspace"));
    }
    let mut parts: Vec<&str> = folder.split('/').filter(|part| !part.is_empty()).collect();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts
                    .pop()
                    .ok_or_else(|| format!("{path} is outside the workspace"))?;
            }
            part => parts.push(part),
        }
    }
    Ok(parts.join("/"))
}

pub fn table(root: &Path, path: &str) -> Result<Table, String> {
    let text = std::fs::read_to_string(root.join(path)).map_err(|why| format!("{path}: {why}"))?;
    parsed(path, &text)
}

pub fn parsed(path: &str, text: &str) -> Result<Table, String> {
    text.parse().map_err(|why| format!("{path}: {why}"))
}

pub fn strings(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    fn dependency<'a>(member: &'a Member, package: &str) -> &'a Dependency {
        member
            .dependencies
            .iter()
            .find(|dependency| dependency.package == package)
            .unwrap()
    }

    #[test]
    fn a_dependency_is_found_wherever_and_however_it_is_declared() {
        let scratch = Scratch::new("declared");
        scratch.write(
            "Cargo.toml",
            "[workspace]\nmembers = ['crates/arca', 'crates/prima']\n\
             [workspace.dependencies]\nprima = { path = 'crates/prima', features = ['a'] }\n",
        );
        scratch.write("crates/prima/Cargo.toml", "[package]\nname = 'prima'\n");
        scratch.write(
            "crates/arca/Cargo.toml",
            "[package]\nname = 'arca'\n\
             [dependencies]\nprima = { workspace = true, features = ['b'] }\n\
             [dev-dependencies]\nother = { package = 'real', version = '1' }\n\
             [target.'cfg(unix)'.build-dependencies]\nsibling = { path = '../prima' }\n",
        );
        let workspace = Workspace::read(&scratch.0).unwrap();
        let arca = workspace.at("crates/arca").unwrap();
        let prima = dependency(arca, "prima");
        assert_eq!(prima.folder.as_deref(), Some("crates/prima"));
        assert_eq!(prima.features, ["a", "b"].map(str::to_owned).into());
        assert_eq!(dependency(arca, "real").kind, Kind::Development);
        assert_eq!(dependency(arca, "real").name, "other");
        let sibling = dependency(arca, "sibling");
        assert_eq!(sibling.folder.as_deref(), Some("crates/prima"));
        assert_eq!(sibling.kind, Kind::Build);
        assert_eq!(
            workspace.holding("crates/arca/src/lib.rs").unwrap().name,
            "arca"
        );
        assert!(workspace.holding("crates/arcade/src/lib.rs").is_none());
    }

    #[test]
    fn default_features_are_had_unless_they_are_turned_off_where_the_version_is() {
        let has = |shared: &str, own: &str| {
            let scratch = Scratch::new("defaults");
            let root = "[workspace]\nmembers = ['a']\n[workspace.dependencies]\n";
            scratch.write("Cargo.toml", &format!("{root}{shared}\n"));
            let member = format!("[package]\nname = 'a'\n[dependencies]\n{own}\n");
            scratch.write("a/Cargo.toml", &member);
            Workspace::read(&scratch.0).unwrap().members[0].dependencies[0].defaults
        };
        let off = "x = { version = '1', default-features = false }";
        assert!(has("", "x = '1'"));
        assert!(!has("", off));
        assert!(has("x = '1'", "x.workspace = true"));
        assert!(!has(off, "x.workspace = true"));
        assert!(has(
            "x = '1'",
            "x = { workspace = true, default-features = false }"
        ));
        assert!(has(
            off,
            "x = { workspace = true, default-features = true }"
        ));
    }

    #[test]
    fn a_workspace_of_nothing_is_an_error() {
        let scratch = Scratch::new("no-members");
        scratch.write("Cargo.toml", "[workspace]\nmembers = []\n");
        let why = Workspace::read(&scratch.0).unwrap_err();
        assert!(why.contains("nothing was read"), "{why}");
        scratch.write("Cargo.toml", "[workspace]\nmembers = ['crates/*']\n");
        let why = Workspace::read(&scratch.0).unwrap_err();
        assert!(why.contains("whole path"), "{why}");
    }
}
