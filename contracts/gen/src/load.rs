// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the catalog, and refusing one that does not say enough.

use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::authority::Authority;
use crate::model::Family;
use crate::{digest, refuse};

/// The shape of a catalog file, from the workspace's root.
pub const SCHEMA: &str = "contracts/schema/catalog.schema.json";
/// The catalog's folder.
pub const CATALOG: &str = "contracts/catalog";
/// How a request may be answered before the Gate.
pub const ADMISSION: &str = "contracts/admission.json";
/// Who may do what: the tables the catalog is held to.
pub const AUTHORITY: &str = "contracts/authority.json";

/// The workspace this is run in: the nearest folder up that holds the
/// catalog's schema.
pub fn root() -> Result<PathBuf, String> {
    let here = std::env::current_dir().map_err(|why| format!("no working folder: {why}"))?;
    here.ancestors()
        .find(|folder| folder.join(SCHEMA).is_file())
        .map(PathBuf::from)
        .ok_or_else(|| format!("no {SCHEMA} in {} or above it", here.display()))
}

fn text(path: &Path) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|why| format!("{}: {why}", path.display()))
}

/// The tables of authority as the tree under `root` has them now. A catalog
/// is held to the tables beside it, and `diff` compares the same file: what
/// one judges by is what the other says changed.
pub fn tables(root: &Path) -> Result<String, String> {
    std::fs::read_to_string(root.join(AUTHORITY)).map_err(|why| format!("{AUTHORITY}: {why}"))
}

/// The same tables, as they are judged by.
pub fn judged(root: &Path) -> Result<Authority, String> {
    let value: Value =
        serde_json::from_str(&tables(root)?).map_err(|why| format!("{AUTHORITY}: {why}"))?;
    authority(&schema(root)?, &value)
}

/// The one YAML document `text` spells. A member given twice is refused.
pub fn yaml(name: &str, text: &str) -> Result<Value, String> {
    let read: serde_yaml_ng::Value =
        serde_yaml_ng::from_str(text).map_err(|why| format!("{name}: {why}"))?;
    serde_json::to_value(read).map_err(|why| format!("{name}: {why}"))
}

fn schema(root: &Path) -> Result<Value, String> {
    serde_json::from_str(&text(&root.join(SCHEMA))?).map_err(|why| format!("{SCHEMA}: {why}"))
}

/// Every family's file, by its family, in the order of their names.
fn files(root: &Path) -> Result<Vec<(String, Value)>, String> {
    let folder = root.join(CATALOG);
    let entries = std::fs::read_dir(&folder).map_err(|why| format!("{CATALOG}: {why}"))?;
    let mut names = Vec::new();
    for entry in entries {
        let name = entry
            .map_err(|why| format!("{CATALOG}: {why}"))?
            .file_name();
        names.push(name.to_string_lossy().into_owned());
    }
    names.sort_unstable();

    let mut files = Vec::new();
    for name in &names {
        let family = name
            .strip_suffix(".yaml")
            .ok_or_else(|| format!("{CATALOG}/{name}: not a family's file"))?;
        files.push((family.to_owned(), yaml(name, &text(&folder.join(name))?)?));
    }
    Ok(files)
}

/// The digest of a catalog that `catalog` passes.
pub fn digest(root: &Path) -> Result<String, String> {
    digest::of(&schema(root)?, &files(root)?).map_err(|why| format!("{CATALOG}: {why}"))
}

/// Every family of the catalog, in the order of their names.
pub fn catalog(root: &Path) -> Result<Vec<Family>, String> {
    let schema = schema(root)?;
    let authority: Value =
        serde_json::from_str(&tables(root)?).map_err(|why| format!("{AUTHORITY}: {why}"))?;
    let families = read(&schema, &authority, &files(root)?)?;

    let admission: Value = serde_json::from_str(&text(&root.join(ADMISSION))?)
        .map_err(|why| format!("{ADMISSION}: {why}"))?;
    let mut problems = against(&schema, "Admission", ADMISSION, &admission)?;
    problems.extend(refuse::admission(&admission));
    refused(problems)?;
    Ok(families)
}

/// The tables `value` spells, if it is what the schema says and says
/// nothing twice.
pub fn authority(schema: &Value, value: &Value) -> Result<Authority, String> {
    refused(against(schema, "Authority", AUTHORITY, value)?)?;
    let authority = Authority::read(value).map_err(|why| format!("{AUTHORITY}: {why}"))?;
    let rows = schema["$defs"]["Fresh"]["enum"].as_array();
    let rows: Vec<&str> = rows
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    refused(refuse::authority(&authority, &rows))?;
    Ok(authority)
}

/// The families `files` declare, each a name and its document, held to what
/// `authority` says of their operations and streams.
pub fn read(
    schema: &Value,
    authority: &Value,
    files: &[(String, Value)],
) -> Result<Vec<Family>, String> {
    if files.is_empty() {
        return Err(format!("{CATALOG} holds no family"));
    }
    let authority = self::authority(schema, authority)?;
    let mut problems = Vec::new();
    for (family, value) in files {
        let file = format!("{family}.yaml");
        problems.extend(against(schema, "", &file, value)?);
        problems.extend(refuse::written(&file, value));
        if value["family"] != **family {
            problems.push(format!(
                "{family}.yaml: declares another family, {}",
                value["family"]
            ));
        }
    }
    refused(problems)?;
    let families: Vec<Family> = files.iter().map(|(_, value)| Family::read(value)).collect();
    refused(refuse::catalog(&families, &authority))?;
    Ok(families)
}

fn refused(problems: Vec<String>) -> Result<(), String> {
    if problems.is_empty() {
        return Ok(());
    }
    Err(format!("the catalog is refused\n{}", problems.join("\n")))
}

/// Where `value` is not what the schema, or one of its `$defs`, says.
fn against(schema: &Value, def: &str, name: &str, value: &Value) -> Result<Vec<String>, String> {
    let mut schema = schema.clone();
    if !def.is_empty() {
        let defs = schema["$defs"].clone();
        schema = defs[def].clone();
        schema["$defs"] = defs;
    }
    let validator =
        jsonschema::draft202012::new(&schema).map_err(|why| format!("{SCHEMA}: {why}"))?;
    Ok(validator
        .iter_errors(value)
        .map(|error| {
            let at = error.instance_path().to_string();
            format!(
                "{name}{}{at}: {error}",
                if at.is_empty() { "" } else { " at " }
            )
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tree of this test's own with the catalog of this one, removed when
    /// it ends.
    struct Tree(PathBuf);

    impl Tree {
        fn new(name: &str) -> Self {
            let name = format!("contracts-gen-load-{}-{name}", std::process::id());
            let this = Self(std::env::temp_dir().join(name));
            let here = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
            std::fs::create_dir_all(this.0.join(CATALOG)).unwrap();
            std::fs::create_dir_all(this.0.join(SCHEMA).parent().unwrap()).unwrap();
            for path in [SCHEMA, ADMISSION, AUTHORITY] {
                std::fs::copy(here.join(path), this.0.join(path)).unwrap();
            }
            for name in ["share.yaml", "thread.yaml"] {
                let path = format!("{CATALOG}/{name}");
                std::fs::copy(here.join(&path), this.0.join(&path)).unwrap();
            }
            this
        }
    }

    impl Drop for Tree {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The tables are read from the tree each time a catalog is: a change of
    /// the file is a change of what the next catalog is held to, in the same
    /// run of the same program.
    #[test]
    fn a_catalog_is_held_to_the_tables_its_tree_has_now() {
        let tree = Tree::new("tables");
        let names = |families: Vec<Family>| -> Vec<String> {
            families.into_iter().map(|family| family.name).collect()
        };
        assert_eq!(names(catalog(&tree.0).unwrap()), ["share", "thread"]);

        // The tree no longer signs `share.create` for: its `fresh` names a
        // row that the tables sign it for under none.
        let written = tables(&tree.0).unwrap();
        let mut without: Value = serde_json::from_str(&written).unwrap();
        let mut unsigned = 0;
        for row in without["fresh"].as_array_mut().unwrap() {
            let signed = row["operations"].as_array_mut().unwrap();
            let before = signed.len();
            signed.retain(|signed| signed["name"] != "share.create");
            unsigned += before - signed.len();
        }
        assert_eq!(unsigned, 1);
        std::fs::write(tree.0.join(AUTHORITY), without.to_string()).unwrap();
        let refused = catalog(&tree.0).unwrap_err();
        let why = "share.yaml: share.create: fresh names a row, \
                   and contracts/authority.json signs this for under none";
        assert!(refused.lines().any(|line| line == why), "{refused}");

        std::fs::write(tree.0.join(AUTHORITY), &written).unwrap();
        assert_eq!(names(catalog(&tree.0).unwrap()), ["share", "thread"]);

        // A tree without the file has no tables, and no catalog.
        std::fs::remove_file(tree.0.join(AUTHORITY)).unwrap();
        let refused = catalog(&tree.0).unwrap_err();
        assert!(
            refused.starts_with("contracts/authority.json: "),
            "{refused}"
        );
    }
}
