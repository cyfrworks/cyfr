// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which release this app may become, and whether what came is that release's
//! app for this system.
//!
//! The newest release is the one that `cyfr update` and the install script
//! take (`release_manifest.json`, `selection`), and its files are named as
//! `app_packages.json` has them. The app makes each address itself: a release
//! says of an update only who signed it. That is checked by the key in the
//! program first (the updater of the framework), and by what the signature
//! says of itself then: it names the file it is of, and so the version and the
//! system. An older release, or the app of another system, has a good
//! signature too.

use std::cmp::Ordering;
use std::collections::BTreeMap;

use prima::b64;
use semver::Version;
use serde::Deserialize;
use serde_json::{Value, json};

use crate::links::RELEASES;
use crate::release::{is_one, named};

const LISTING: &str = "https://api.github.com/repos/cyfrworks/cyfr/releases";
const MANIFEST: &str = "latest.json";

/// What GitHub gives of its list at once.
const ON_A_PAGE: usize = 100;
/// The most pages that are read.
const PAGES: usize = 10;

/// The most bytes that are taken of a page of the list, of what a release
/// says of its updates, and of an update.
pub const MAX_PAGE_BYTES: usize = 16 << 20;
pub const MAX_MANIFEST_BYTES: usize = 64 << 10;
pub const MAX_UPDATE_BYTES: usize = 256 << 20;

/// A system the app is for, as a release names its files.
struct System {
    name: &'static str,
    /// Each package that an app there becomes a newer one by: who installs
    /// it, how its name ends, and what the release calls it where it says who
    /// signed it.
    updates: &'static [(Installs, &'static str, &'static str)],
}

/// Who puts a newer release in this one's place: the app itself or, on Linux,
/// its person by the system's own command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Installs {
    App,
    Apt,
    Dnf,
}

impl Installs {
    /// What a package for Linux says of itself, in the file `SAYS` that it
    /// brings: which one renews it, whatever else is on the system.
    pub fn by_package(said: &str) -> Option<Self> {
        match said.trim_end() {
            "deb" => Some(Self::Apt),
            "rpm" => Some(Self::Dnf),
            _ => None,
        }
    }
}

/// Where a package for Linux says which one it is.
pub const SAYS: &str = "/usr/share/cyfr/package";

const SYSTEMS: [System; 5] = [
    System {
        name: "macos-arm64",
        updates: &[(Installs::App, ".app.tar.gz", "darwin-aarch64")],
    },
    System {
        name: "windows-x64",
        updates: &[(Installs::App, ".exe", "windows-x86_64")],
    },
    System {
        name: "windows-arm64",
        updates: &[(Installs::App, ".exe", "windows-aarch64")],
    },
    System {
        name: "linux-amd64",
        updates: &[
            (Installs::Apt, ".deb", "linux-x86_64-deb"),
            (Installs::Dnf, ".rpm", "linux-x86_64-rpm"),
        ],
    },
    System {
        name: "linux-arm64",
        updates: &[
            (Installs::Apt, ".deb", "linux-aarch64-deb"),
            (Installs::Dnf, ".rpm", "linux-aarch64-rpm"),
        ],
    },
];

/// The one this program was built for.
const HERE: &System = {
    let arm = cfg!(target_arch = "aarch64");
    &SYSTEMS[if cfg!(target_os = "macos") {
        0
    } else if cfg!(windows) {
        1 + arm as usize
    } else {
        3 + arm as usize
    }]
};

impl System {
    /// The file that is installed so, and what the release calls it.
    fn update(&self, version: &Version, by: Installs) -> Option<(String, &'static str)> {
        let (_, ending, target) = self.updates.iter().find(|(it, ..)| *it == by)?;
        Some((format!("CYFR-{version}-{}{ending}", self.name), *target))
    }
}

fn address(version: &Version, file: &str) -> String {
    format!("https://{RELEASES}/download/{version}/{file}")
}

/// A release as GitHub lists it.
#[derive(Deserialize)]
struct Listed {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    #[serde(default)]
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    state: String,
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
        (!self.is_whole).then(|| format!("{LISTING}?per_page={ON_A_PAGE}&page={at}"))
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

    /// Each release that is out, with whether it is no pre-release.
    fn releases(&self) -> impl Iterator<Item = (bool, Version, &Listed)> {
        self.listed.iter().filter_map(|it| {
            let version = named(&it.tag_name)?;
            let is_whole = !it.prerelease && version.pre.is_empty();
            (!it.draft).then_some((is_whole, version, it))
        })
    }

    /// The newest release that is no pre-release and, while there is none,
    /// the newest pre-release.
    pub fn newest(&self) -> Option<Version> {
        newest(self.releases()).map(|(_, version)| version)
    }

    /// The same of those that have the app for this system: a release may
    /// have it for some alone, and its files come after it. Nobody is led to
    /// a pre-release because the release itself has no app for them.
    pub fn offered(&self, by: Installs) -> Option<Version> {
        let (is_whole, _) = newest(self.releases())?;
        let has = |(_, version, listed): &(bool, Version, &Listed)| {
            let there = |file: &str| {
                let mut assets = listed.assets.iter();
                assets.any(|it| it.name == file && it.state == "uploaded")
            };
            let file = HERE.update(version, by);
            file.is_some_and(|(file, _)| there(&file) && there(MANIFEST))
        };
        newest(self.releases().filter(has).filter(|it| it.0 == is_whole))
            .map(|(_, version)| version)
    }
}

fn newest<'a>(of: impl Iterator<Item = (bool, Version, &'a Listed)>) -> Option<(bool, Version)> {
    let newest = of.max_by(|(one_is, one, _), (two_is, two, _)| {
        one_is.cmp(two_is).then_with(|| one.cmp_precedence(two))
    });
    newest.map(|(is_whole, version, _)| (is_whole, version))
}

/// Whether a program of `own` is older than `version`.
pub fn is_newer(version: &Version, own: &Version) -> bool {
    is_one(own) && version.cmp_precedence(own) == Ordering::Greater
}

/// Where a release says who signed its updates.
pub fn manifest(version: &Version) -> String {
    address(version, MANIFEST)
}

/// An update that a release has for this system, and nothing of it is
/// verified yet.
pub struct Update {
    /// Where it is.
    pub address: String,
    /// What the framework's updater is told of it.
    pub announced: Value,
    /// What it is called.
    pub file: String,
    signature: String,
}

impl Update {
    /// The one of `version`, by what that release says. None where it says
    /// nothing of this system, or its signature is of another file: that is
    /// read before anything is fetched, and once more when it is verified.
    pub fn of(version: &Version, by: Installs, manifest: &[u8]) -> Option<Self> {
        #[derive(Deserialize)]
        struct Manifest {
            platforms: BTreeMap<String, Signed>,
        }
        #[derive(Deserialize)]
        struct Signed {
            signature: String,
        }
        let (file, target) = HERE.update(version, by)?;
        let mut manifest: Manifest = serde_json::from_slice(manifest).ok()?;
        let signature = manifest.platforms.remove(target)?.signature;
        let address = address(version, &file);
        let announced = json!({
            "version": version.to_string(), "url": address, "signature": signature,
        });
        let update = Self {
            address,
            announced,
            file,
            signature,
        };
        update.is_ours().then_some(update)
    }

    /// Whether the signature says that it is of this very file. It is so
    /// only of one that the updater has verified.
    pub fn is_ours(&self) -> bool {
        names(&self.signature, &self.file)
    }
}

/// Whether what a signature says of itself names `file`.
fn names(signature: &str, file: &str) -> bool {
    let text = b64::decode(signature).and_then(|text| String::from_utf8(text).ok());
    let said = text.as_deref().and_then(|text| {
        let line = text.lines().nth(2)?;
        line.strip_prefix("trusted comment: ")
    });
    said.is_some_and(|said| {
        said.split('\t')
            .any(|it| it.strip_prefix("file:") == Some(file))
    })
}

/// What a person types to have the system install the package `at` that path,
/// which was fetched and verified.
pub fn command(at: &str, by: Installs) -> Option<String> {
    let is_plain = |it: char| it.is_ascii_alphanumeric() || "/._-+~".contains(it);
    let at = if at.chars().all(is_plain) {
        at.to_owned()
    } else {
        // One word to a shell, whatever is in it.
        format!("'{}'", at.replace('\'', r"'\''"))
    };
    match by {
        Installs::App => None,
        Installs::Apt => Some(format!("sudo apt install {at}")),
        Installs::Dnf => Some(format!("sudo dnf install {at}")),
    }
}

/// Why the app is still the one it was.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotUpdated {
    /// The release or the network gave no whole file.
    NotFetched,
    /// The signature is not of the key in this program, or is of another
    /// version or another app.
    NotOurs,
    NoRoom,
    /// The system did not let it be put in this one's place.
    NotInstalled,
    /// Where the app lies it cannot be replaced in one step, and cut off between
    /// two it would be gone. Only a Mac has such places.
    NotHere,
}

impl NotUpdated {
    /// What its person reads under the title that says that it wasn’t updated.
    pub fn why(&self) -> String {
        match self {
            Self::NotFetched => "Couldn’t download it. Check that this computer is online, then try again.".to_owned(),
            Self::NotOurs => "Couldn’t verify the download, so it wasn’t installed. Try again later.".to_owned(),
            Self::NotHere => "CYFR can’t be updated where it is now. Quit it, copy it to a folder of your own, such as Applications in your home folder, then open and update it there.".to_owned(),
            Self::NoRoom => "Not enough room on this disk. Free some space, then try again.".to_owned(),
            Self::NotInstalled if cfg!(target_os = "macos") => "Your Mac didn’t allow the update. Open CYFR from Applications and allow it if asked.".to_owned(),
            Self::NotInstalled if cfg!(target_os = "linux") => "Couldn’t save the download. Try again later.".to_owned(),
            Self::NotInstalled => "Windows didn’t start the installer. Try again later.".to_owned(),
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

    /// What a release says of each system, and signs each file as `named`.
    fn manifest_of(named: impl Fn(&str) -> String) -> Vec<u8> {
        let version = Version::new(1, 2, 3);
        let of = |it: &System, by| {
            let (file, target) = it.update(&version, by)?;
            let url = "https://elsewhere.example/other";
            let signed = json!({"url": url, "signature": signed(&named(&file))});
            Some((target.to_owned(), signed))
        };
        let each = SYSTEMS
            .iter()
            .flat_map(|it| ALL.into_iter().filter_map(move |by| of(it, by)));
        let platforms: serde_json::Map<_, _> = each.collect();
        json!({"version": "9.9.9", "platforms": platforms})
            .to_string()
            .into_bytes()
    }

    const ALL: [Installs; 3] = [Installs::App, Installs::Apt, Installs::Dnf];

    #[test]
    fn an_update_is_of_one_version_of_one_system_wherever_it_is_said_to_be() {
        let version = Version::new(1, 2, 3);
        for (by, ending, _) in HERE.updates {
            let of =
                |named: &dyn Fn(&str) -> String| Update::of(&version, *by, &manifest_of(named));
            let ours = of(&|file| format!("file:{file}\tversion:1.2.3")).unwrap();
            let own = format!(
                "https://{RELEASES}/download/1.2.3/CYFR-1.2.3-{}{ending}",
                HERE.name
            );
            assert_eq!((&ours.address, &ours.announced["url"]), (&own, &json!(own)));
            assert_eq!(ours.announced["version"], "1.2.3");
            assert!(ours.is_ours());
            let others: [&dyn Fn(&str) -> String; 6] = [
                &|file| format!("file:{}", file.replace("1.2.3", "1.2.2")),
                &|file| format!("file:{}", file.replace(HERE.name, "plan9-mips")),
                &|file| format!("file:{}", file.replace("CYFR", "Other")),
                &|file| format!("file:{file}.sig"),
                &|file| file.to_owned(),
                &|_| "version:1.2.3".to_owned(),
            ];
            for (at, other) in others.into_iter().enumerate() {
                assert!(of(other).is_none(), "{at}");
            }
            assert!(Update::of(&version, *by, br#"{"platforms": {}}"#).is_none());
            assert!(Update::of(&version, *by, b"<html>").is_none());
        }
        let not_here = ALL
            .into_iter()
            .filter(|by| HERE.update(&version, *by).is_none());
        for by in not_here {
            assert!(Update::of(&version, by, &manifest_of(str::to_owned)).is_none());
        }
    }

    #[test]
    fn a_command_is_of_one_file_whatever_the_folder_is_called() {
        let of = |at| command(at, Installs::Apt).unwrap();
        assert_eq!(of("/home/a/it.deb"), "sudo apt install /home/a/it.deb");
        assert_eq!(
            of("/home/a b/it.deb"),
            "sudo apt install '/home/a b/it.deb'"
        );
        assert_eq!(of("/home/$(a)/it"), "sudo apt install '/home/$(a)/it'");
        assert_eq!(of("/home/o'b/it"), r"sudo apt install '/home/o'\''b/it'");
        assert_eq!(command("/it", Installs::App), None);
    }

    #[test]
    fn a_signature_names_a_file_only_where_somebody_signed_for_it() {
        assert!(names(&signed("file:a\tversion:1"), "a"));
        assert!(!names(&signed("file:ab"), "a"));
        assert!(!names(&signed(""), "a"));
        // The line that no signature covers.
        let moved = "untrusted comment: file:a\nRUR=\ntrusted comment: \nAAAA\n";
        assert!(!names(&b64::encode(moved.as_bytes()), "a"));
        assert!(!names("not base64", "a"));
    }

    fn listing(releases: &[(&str, Vec<Value>)]) -> Listing {
        let of = |(version, assets): &(&str, Vec<Value>)| {
            let prerelease = version.contains('-');
            json!({"tag_name": version, "draft": false, "prerelease": prerelease, "assets": assets})
        };
        let listed: Vec<_> = releases.iter().map(of).collect();
        let mut listing = Listing::default();
        listing.add(json!(listed).to_string().as_bytes()).unwrap();
        listing
    }

    fn asset(name: &str, state: &str) -> Value {
        json!({"name": name, "state": state})
    }

    /// What a release has that has the app for this system.
    fn whole(version: &str) -> Vec<Value> {
        let (by, ..) = HERE.updates[0];
        let (file, _) = HERE.update(&Version::parse(version).unwrap(), by).unwrap();
        vec![asset(MANIFEST, "uploaded"), asset(&file, "uploaded")]
    }

    #[test]
    fn a_release_is_offered_once_it_has_the_app_for_this_system() {
        let (by, ..) = HERE.updates[0];
        let version = Version::new(1, 2, 3);
        let of = |assets: Vec<Value>| {
            let listing = listing(&[("1.2.3", assets)]);
            assert_eq!(listing.newest(), Some(version.clone()));
            listing.offered(by)
        };
        let (manifest, app) = (whole("1.2.3")[0].clone(), whole("1.2.3")[1].clone());
        assert_eq!(of(whole("1.2.3")), Some(version.clone()));
        assert_eq!(of(vec![manifest.clone()]), None);
        let begun = asset(app["name"].as_str().unwrap(), "starter");
        assert_eq!(of(vec![manifest, begun]), None);
        assert_eq!(of(vec![app]), None);
    }

    #[test]
    fn a_newer_release_without_the_app_for_this_system_hides_none_that_has_it() {
        let (by, ..) = HERE.updates[0];
        let without = || {
            vec![
                asset(MANIFEST, "uploaded"),
                asset("cyfr_linux_amd64.tar.gz", "uploaded"),
            ]
        };
        let of = |releases: &[(&str, Vec<Value>)]| {
            let offered = listing(releases).offered(by);
            offered.map(|version| version.to_string())
        };
        let older = [("0.5.0", whole("0.5.0")), ("0.5.1", whole("0.5.1"))];
        let with = |more: &[(&'static str, Vec<Value>)]| of(&[more, &older].concat());
        assert_eq!(with(&[("0.5.2", without())]).as_deref(), Some("0.5.1"));
        // A pre-release is for whoever has no release to go to, and not for
        // whom the release has nothing.
        let pre = ("0.6.0-alpha.1", whole("0.6.0-alpha.1"));
        assert_eq!(with(std::slice::from_ref(&pre)).as_deref(), Some("0.5.1"));
        assert_eq!(of(&[("0.5.2", without()), pre.clone()]), None);
        let later = ("0.6.0-alpha.2", without());
        assert_eq!(of(&[later, pre]).as_deref(), Some("0.6.0-alpha.1"));
    }

    #[test]
    fn the_package_says_what_renews_it() {
        assert_eq!(Installs::by_package("deb\n"), Some(Installs::Apt));
        assert_eq!(Installs::by_package("rpm\n"), Some(Installs::Dnf));
        for other in ["", "apt", "deb rpm", "app"] {
            assert_eq!(Installs::by_package(other), None, "{other}");
        }
        // Each package is made with the word of its own.
        let made = include_str!("../../package/linux/package.sh");
        for word in ["says rpm", "says deb"] {
            let said = made.lines().filter(|line| *line == word);
            assert_eq!(said.count(), 1, "{word}");
        }
        assert!(made.contains(SAYS));
    }

    #[test]
    fn the_files_of_a_release_are_named_as_the_release_names_them() {
        let vectors = prima::testkit::own_vectors("app_packages");
        let version = Version::parse(prima::testkit::text(vectors.section("version"))).unwrap();
        assert_eq!(
            vectors.section("downloads"),
            &format!("https://{RELEASES}/download")
        );
        let cases = vectors.cases("systems");
        assert_eq!(cases.len(), SYSTEMS.len());
        for (system, case) in SYSTEMS.iter().zip(cases) {
            assert_eq!(case["system"], system.name);
            let update = |by| system.update(&version, by);
            let updates = ALL.into_iter().filter_map(update);
            let updates: BTreeMap<_, _> = updates.map(|(file, target)| (target, file)).collect();
            assert_eq!(case["updates"], json!(updates));
        }
    }

    #[test]
    fn a_file_by_another_name_is_no_package_of_the_release() {
        let vectors = prima::testkit::own_vectors("app_packages");
        let version = Version::parse(prima::testkit::text(vectors.section("version"))).unwrap();
        for case in vectors.cases("refused") {
            let (name, why) = (prima::testkit::text(&case["name"]), &case["why"]);
            let targets = SYSTEMS.iter().flat_map(|it| it.updates);
            let of = |(_, _, target): &(_, _, &str)| {
                let said = signed(&format!("file:{name}\tversion:{version}"));
                ((*target).to_owned(), json!({"signature": said}))
            };
            let platforms: serde_json::Map<_, _> = targets.map(of).collect();
            let manifest = json!({ "platforms": platforms }).to_string();
            for (by, ..) in HERE.updates {
                let update = Update::of(&version, *by, manifest.as_bytes());
                assert!(update.is_none(), "{name}: {why}");
            }
            for by in ALL {
                let mut made = SYSTEMS.iter().filter_map(|it| it.update(&version, by));
                assert!(made.all(|(file, _)| file != name), "{name}: {why}");
            }
        }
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
