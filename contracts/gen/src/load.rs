// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading the catalog, and refusing one that does not say enough.

use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::authority::Authority;
use crate::model::Family;
use crate::refuse;

/// The shape of a catalog file, from the workspace's root.
pub const SCHEMA: &str = "contracts/schema/catalog.schema.json";
/// The catalog's folder.
pub const CATALOG: &str = "contracts/catalog";
/// How a request may be answered before the Gate.
pub const ADMISSION: &str = "contracts/admission.json";
/// Who may do what: the tables the catalog is held to.
pub const AUTHORITY: &str = "contracts/authority.json";
/// That file, as this was built with it. A catalog is held to the tables
/// its generator was built with, wherever it is read from, as a home is to
/// those it was built with.
pub const TABLES: &str = include_str!("../../authority.json");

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

/// The one YAML document `text` spells. A member given twice is refused.
pub fn yaml(name: &str, text: &str) -> Result<Value, String> {
    let read: serde_yaml_ng::Value =
        serde_yaml_ng::from_str(text).map_err(|why| format!("{name}: {why}"))?;
    serde_json::to_value(read).map_err(|why| format!("{name}: {why}"))
}

/// Every family of the catalog, in the order of their names.
pub fn catalog(root: &Path) -> Result<Vec<Family>, String> {
    let schema: Value = serde_json::from_str(&text(&root.join(SCHEMA))?)
        .map_err(|why| format!("{SCHEMA}: {why}"))?;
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
    let authority: Value =
        serde_json::from_str(TABLES).map_err(|why| format!("{AUTHORITY}: {why}"))?;
    let families = read(&schema, &authority, &files)?;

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
