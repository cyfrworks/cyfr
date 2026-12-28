// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app is. A home that does not agree with it says its
//! own, and the two say which of them is to be updated.

use semver::Version;

/// The version a tree declares in its root `Cargo.toml` (`[workspace.package]`),
/// which is the one a release is tagged by. None where it declares no release.
pub fn declared(cargo_toml: &str) -> Option<Version> {
    let mut in_workspace_package = false;
    for raw in cargo_toml.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix('[') {
            if let Some(table) = rest
                .split('#')
                .next()
                .and_then(|it| it.trim().strip_suffix(']'))
            {
                in_workspace_package = table.trim() == "workspace.package";
            }
            continue;
        }
        if !in_workspace_package {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key.trim() != "version" {
            continue;
        }
        let quoted = value.trim().strip_prefix('"')?;
        let (version, after) = quoted.split_once('"')?;
        let tail = after.trim();
        if !tail.is_empty() && !tail.starts_with('#') {
            return None;
        }
        return Version::parse(version).ok().filter(is_one);
    }
    None
}

/// Whether `version` is a release's: a crate that is of none says 0.0.0.
pub(crate) fn is_one(version: &Version) -> bool {
    *version != Version::new(0, 0, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_release_is_what_the_tree_declares() {
        let manifest = |version: &str| {
            format!(
                "[workspace]\nresolver = \"3\"\n\n[workspace.package]\nversion = \"{version}\"\nedition = \"2024\"\n"
            )
        };
        let read = |version: &str| declared(&manifest(version)).map(|it| it.to_string());
        assert_eq!(read("0.6.0-alpha.25").as_deref(), Some("0.6.0-alpha.25"));
        assert_eq!(
            declared("[workspace.package]\nversion = \"0.6.0-alpha.25\" # release\n")
                .map(|it| it.to_string())
                .as_deref(),
            Some("0.6.0-alpha.25")
        );
        assert_eq!(
            (
                read("0.0.0"),
                read("next"),
                declared(""),
                declared("[package]\nversion = \"0.6.0-alpha.25\"\n"),
                declared("[workspace.package]\nversion = 1\n"),
                declared(
                    "[workspace.package]\nedition = \"2024\"\n[package]\nversion = \"0.6.0-alpha.25\"\n"
                ),
            ),
            (None, None, None, None, None, None)
        );
    }
}
