// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app is. A home that does not agree with it says its
//! own, and the two say which of them is to be updated.

use semver::Version;

/// The release that `version` names. None where it is no release's.
pub fn named(version: &str) -> Option<Version> {
    Version::parse(version).ok().filter(is_one)
}

/// Whether `version` is a release's: no build metadata, and not a crate's `0.0.0`.
pub(crate) fn is_one(version: &Version) -> bool {
    version.build.is_empty() && *version != Version::new(0, 0, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_release_has_a_version_of_its_own() {
        for version in ["0.6.0-alpha.25", "1.0.0"] {
            assert_eq!(named(version).unwrap().to_string(), version);
        }
        for version in ["0.0.0", "0.0.0+local", "0.6.0-alpha.25+local", "next", ""] {
            assert_eq!(named(version), None, "{version}");
        }
    }
}
