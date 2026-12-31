// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app may become, and whether what came is that release's
//! app for this system.
//!
//! The newest release is the one that `cyfr update` and the install script
//! take (`release_manifest.json`, `selection`). What it is made of is checked
//! by the key in the program first (the updater of the framework), and by
//! what the signature says of itself then: it names the file it is of, and so
//! the version and the system. An older release, or the app of another system,
//! has a good signature too.

use std::cmp::Ordering;

use prima::b64;
use semver::Version;
use serde::Deserialize;

use crate::release::is_one;

const RELEASES: &str = "https://api.github.com/repos/cyfrworks/cyfr/releases";
const DOWNLOADS: &str = "https://github.com/cyfrworks/cyfr/releases/download";

/// What GitHub gives of its list at once.
const ON_A_PAGE: usize = 100;
/// The most pages that are read.
const PAGES: usize = 10;

/// This system, as a release names the files it has for it, and how the name
/// of the one that an update is ends.
const SYSTEM: (&str, &str) = if cfg!(target_os = "macos") {
    ("macos-arm64", ".app.tar.gz")
} else if cfg!(windows) {
    if cfg!(target_arch = "aarch64") {
        ("windows-arm64", ".exe")
    } else {
        ("windows-x64", ".exe")
    }
} else if cfg!(target_arch = "aarch64") {
    ("linux-arm64", ".deb")
} else {
    ("linux-amd64", ".deb")
};

/// A release as GitHub lists it.
#[derive(Deserialize)]
struct Listed {
    tag_name: String,
    draft: bool,
    prerelease: bool,
}

/// There is a release that the list was not read as far as, or may be.
#[derive(Debug, PartialEq, Eq)]
pub struct NotWhole;

/// The releases, read page by page to the last.
#[derive(Default)]
pub struct Listing {
    pages: usize,
    is_whole: bool,
    listed: Vec<Listed>,
}

impl Listing {
    /// Where the next page is. None once there is none.
    pub fn next(&self) -> Option<String> {
        let at = self.pages + 1;
        (!self.is_whole).then(|| format!("{RELEASES}?per_page={ON_A_PAGE}&page={at}"))
    }

    pub fn add(&mut self, page: &[u8]) -> Result<(), NotWhole> {
        let listed: Vec<Listed> = serde_json::from_slice(page).map_err(|_| NotWhole)?;
        self.pages += 1;
        self.is_whole = listed.len() < ON_A_PAGE;
        self.listed.extend(listed);
        if self.is_whole || self.pages < PAGES {
            Ok(())
        } else {
            Err(NotWhole)
        }
    }

    /// The newest release that is no pre-release and, while there is none,
    /// the newest pre-release.
    pub fn newest(&self) -> Option<Version> {
        let of = |it: &Listed| {
            let version = Version::parse(&it.tag_name).ok();
            let version = version.filter(|version| is_one(version) && !it.draft)?;
            Some((!it.prerelease && version.pre.is_empty(), version))
        };
        let newest = self.listed.iter().filter_map(of).max_by(|one, two| {
            let by_kind = one.0.cmp(&two.0);
            by_kind.then_with(|| one.1.cmp_precedence(&two.1))
        });
        newest.map(|(_, version)| version)
    }
}

/// Whether a program of `own` is older than `version`.
pub fn is_newer(version: &Version, own: &Version) -> bool {
    is_one(own) && version.cmp_precedence(own) == Ordering::Greater
}

/// Where a release says what an update to it is, and who signed that.
pub fn manifest(version: &Version) -> String {
    format!("{DOWNLOADS}/{version}/latest.json")
}

/// Whether a signature is of `version`'s app for this system. It is asked of
/// one that the updater has verified, with all it says of itself.
pub fn is_ours(signature: &str, version: &Version) -> bool {
    let (system, ending) = SYSTEM;
    let named = format!("file:CYFR-{version}-{system}{ending}");
    let text = b64::decode(signature).and_then(|text| String::from_utf8(text).ok());
    let said = text.as_deref().and_then(|text| {
        let line = text.lines().nth(2)?;
        line.strip_prefix("trusted comment: ")
    });
    said.is_some_and(|said| said.split('\t').any(|it| it == named))
}

/// What a person types on Linux, where the system installs the app and not
/// the app itself: with `apt`, or else with `dnf`.
pub fn command(version: &Version, by_apt: bool) -> String {
    let (system, _) = SYSTEM;
    let of = |ending| format!("CYFR-{version}-{system}{ending}");
    if by_apt {
        let file = of(".deb");
        format!("curl -fLO {DOWNLOADS}/{version}/{file} && sudo apt install ./{file}")
    } else {
        format!("sudo dnf install {DOWNLOADS}/{version}/{}", of(".rpm"))
    }
}

/// Why the app is still the one it was.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotUpdated {
    /// The release or the network gave no whole file.
    NotFetched,
    /// The signature is not of the key in this program, or is of another
    /// version or another app.
    NotOurs,
    /// The system did not let it be put in this one's place.
    NotInstalled,
}

impl NotUpdated {
    pub fn why(self) -> &'static str {
        match self {
            Self::NotFetched => "It could not be fetched. Nothing was changed.",
            Self::NotOurs => {
                "What came is not signed as this version of CYFR. It was thrown away, and nothing was changed."
            }
            Self::NotInstalled => {
                "It could not be put in the place of this app. On a Mac, move CYFR to Applications first."
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn signed(comment: &str) -> String {
        let text =
            format!("untrusted comment: a signature\nRUR=\ntrusted comment: {comment}\nAAAA\n");
        b64::encode(text.as_bytes())
    }

    #[test]
    fn a_signature_is_of_one_version_of_one_system() {
        let (system, ending) = SYSTEM;
        let version = Version::parse("1.2.3-alpha.4").unwrap();
        let named = format!("file:CYFR-1.2.3-alpha.4-{system}{ending}\tversion:1.2.3-alpha.4");
        assert!(is_ours(&signed(&named), &version));
        for other in [
            format!("file:CYFR-1.2.3-alpha.3-{system}{ending}\tversion:1.2.3-alpha.4"),
            format!("file:CYFR-1.2.3-alpha.4-plan9-mips{ending}\tversion:1.2.3-alpha.4"),
            format!("file:Other-1.2.3-alpha.4-{system}{ending}\tversion:1.2.3-alpha.4"),
            "version:1.2.3-alpha.4".to_owned(),
            String::new(),
        ] {
            assert!(!is_ours(&signed(&other), &version), "{other}");
        }
        // What is said where nobody signed for it.
        let moved = format!("untrusted comment: {named}\nRUR=\ntrusted comment: \nAAAA\n");
        assert!(!is_ours(&b64::encode(moved.as_bytes()), &version));
        assert!(!is_ours("not base64", &version));
    }

    #[test]
    fn only_a_release_is_older_and_only_than_a_later_one() {
        let of = |text| Version::parse(text).unwrap();
        assert!(is_newer(&of("0.5.0-alpha.10"), &of("0.5.0-alpha.9")));
        assert!(is_newer(&of("0.5.0"), &of("0.5.0-alpha.9")));
        assert!(!is_newer(&of("0.5.0"), &of("0.5.0")));
        assert!(!is_newer(&of("0.4.9"), &of("0.5.0-alpha.1")));
        // A build of no release.
        assert!(!is_newer(&of("0.5.0"), &of("0.0.0")));
    }
}
