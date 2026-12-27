// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app is. A home that does not agree with it says its
//! own, and the two say which of them is to be updated.

use semver::Version;

/// The version a tree declares in its `mix.exs`, which is the one a release
/// is tagged by. None where it declares no release.
pub fn declared(mix: &str) -> Option<Version> {
    let (_, after) = mix.split_once("version: \"")?;
    let (version, _) = after.split_once('"')?;
    Version::parse(version).ok().filter(is_one)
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
        let mix = |version: &str| format!("  [\n      version: \"{version}\",\n      deps: []");
        let read = |version: &str| declared(&mix(version)).map(|it| it.to_string());
        assert_eq!(read("0.6.0-alpha.25").as_deref(), Some("0.6.0-alpha.25"));
        assert_eq!(
            (read("0.0.0"), read("next"), declared("")),
            (None, None, None)
        );
    }
}
