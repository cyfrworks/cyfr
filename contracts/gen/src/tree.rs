// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The generated files as they are on disk.

use std::collections::BTreeMap;
use std::path::Path;

use crate::digest;
use crate::emit::{DESTINATIONS, MARK, cards, native, schema, words};

/// Each fragment's path from the workspace's root, and its bytes.
pub type Fragments = BTreeMap<String, String>;

/// The generated files under each destination, whether or not the catalog
/// still has their family.
fn found(root: &Path) -> Result<Fragments, String> {
    let mut found = Fragments::new();
    for (folder, suffix) in DESTINATIONS
        .iter()
        .flat_map(|destination| destination.folders())
    {
        let Ok(entries) = std::fs::read_dir(root.join(&folder)) else {
            continue;
        };
        for entry in entries {
            let name = entry.map_err(|why| format!("{folder}: {why}"))?.file_name();
            let name = name.to_string_lossy();
            let path = format!("{folder}/{name}");
            if !name.ends_with(suffix) || !root.join(&path).is_file() {
                continue;
            }
            let text = std::fs::read_to_string(root.join(&path))
                .map_err(|why| format!("{path}: {why}"))?;
            found.insert(path, text);
        }
    }
    for path in digest::PLACES
        .into_iter()
        .chain([native::PLACE, schema::TEST_CALLS, words::PLACE])
        .chain(cards::PLACES)
    {
        if let Ok(text) = std::fs::read_to_string(root.join(path)) {
            found.insert(path.to_owned(), text);
        }
    }
    Ok(found)
}

/// Writes what differs and removes the fragments of families that are gone.
/// It removes no file that does not say it was generated.
pub fn write(root: &Path, fragments: &Fragments) -> Result<usize, String> {
    let found = found(root)?;
    let mut changed = 0;
    for (path, text) in fragments {
        if found.get(path) == Some(text) {
            continue;
        }
        let at = root.join(path);
        if let Some(folder) = at.parent() {
            std::fs::create_dir_all(folder).map_err(|why| format!("{path}: {why}"))?;
        }
        std::fs::write(&at, text).map_err(|why| format!("{path}: {why}"))?;
        changed += 1;
    }
    for (path, text) in &found {
        if fragments.contains_key(path) {
            continue;
        }
        if !text.contains(MARK) {
            return Err(format!(
                "{path}: a file written by hand is among the generated ones"
            ));
        }
        std::fs::remove_file(root.join(path)).map_err(|why| format!("{path}: {why}"))?;
        changed += 1;
    }
    Ok(changed)
}

/// A line for each file that is not what the catalog says, naming the
/// operation where it first differs.
pub fn drift(root: &Path, fragments: &Fragments) -> Result<Vec<String>, String> {
    let found = found(root)?;
    let mut drift = Vec::new();
    for (path, text) in fragments {
        match found.get(path) {
            None => drift.push(format!("  missing  {path}")),
            Some(held) if held != text => {
                let near = operation_near(text, held)
                    .map(|name| format!(", at {name}"))
                    .unwrap_or_default();
                drift.push(format!("  differs  {path}{near}"));
            }
            Some(_) => {}
        }
    }
    for path in found.keys().filter(|path| !fragments.contains_key(*path)) {
        drift.push(format!(
            "  left     {path}, of a family the catalog does not have"
        ));
    }
    Ok(drift)
}

/// The last operation or stream named before the first line that differs,
/// or on it.
fn operation_near(expected: &str, held: &str) -> Option<String> {
    let first = expected
        .lines()
        .zip(held.lines())
        .position(|(expected, held)| expected != held)
        .unwrap_or(usize::MAX - 1);
    expected
        .lines()
        .take(first + 1)
        .filter_map(quoted_name)
        .last()
}

/// A catalog name in quotes on `line`: `"message.send"`.
fn quoted_name(line: &str) -> Option<String> {
    let word =
        |part: &str| !part.is_empty() && part.bytes().all(|b| b.is_ascii_lowercase() || b == b'_');
    line.split('"')
        .skip(1)
        .step_by(2)
        .find(|text| {
            text.split_once('.')
                .is_some_and(|(a, b)| word(a) && word(b))
        })
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A folder of this test's own, removed when it ends.
    struct Folder(std::path::PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let folder =
                std::env::temp_dir().join(format!("contracts-gen-{}-{name}", std::process::id()));
            std::fs::create_dir_all(&folder).unwrap();
            Self(folder)
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const PATH: &str = "contracts/generated/conformance/message.json";

    #[test]
    fn write_and_drift_agree() {
        let folder = Folder::new("agree");
        let root = &folder.0;
        let text = format!("{MARK}\n\"message.send\": 1\n\"message.list\": 2\n");
        let fragments = Fragments::from([(PATH.to_owned(), text.clone())]);
        assert_eq!(
            drift(root, &fragments).unwrap(),
            [format!("  missing  {PATH}")]
        );
        assert_eq!(write(root, &fragments), Ok(1));
        assert_eq!(write(root, &fragments), Ok(0));
        assert!(drift(root, &fragments).unwrap().is_empty());

        // An edit by hand is found, and named by its operation.
        std::fs::write(root.join(PATH), text.replace("list\": 2", "list\": 3")).unwrap();
        let expected = [format!("  differs  {PATH}, at message.list")];
        assert_eq!(drift(root, &fragments).unwrap(), expected);

        // A family that is gone leaves nothing behind.
        let none = Fragments::new();
        assert_eq!(drift(root, &none).unwrap().len(), 1);
        assert_eq!(write(root, &none), Ok(1));
        assert!(!root.join(PATH).exists());
    }

    #[test]
    fn a_file_written_by_hand_is_not_removed() {
        let folder = Folder::new("by-hand");
        let at = folder.0.join(PATH);
        std::fs::create_dir_all(at.parent().unwrap()).unwrap();
        std::fs::write(&at, "{}").unwrap();
        assert!(write(&folder.0, &Fragments::new()).is_err());
        assert!(at.exists());
    }
}
