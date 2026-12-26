// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The licence boundary from this side of it: what V2 is made of is
//! Apache-2.0, and none of it is, names or is built from the hosting
//! application, which is not. The headers are scripts/ci/license-boundary.py's.

use std::path::Path;

use toml::Value;

use crate::manifest::{Member, Workspace};

const APACHE: &str = "Apache-2.0";

/// Where the hosting application is.
const APART: [&str; 2] = ["enterprise/", "apps/enterprise/"];

/// All of V2 that is neither, but for this crate, which names both.
const OURS: [&str; 7] = [
    "Cargo.toml",
    "Dockerfile.cyfrd",
    "contracts",
    "crates",
    "deploy/v2",
    "web/prism",
    "wit",
];
const THIS: &str = "crates/workspace-check";

/// What a build leaves, or fetches.
const MADE: [&str; 4] = ["target", "node_modules", "dist", "data"];

pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = Vec::new();
    for member in &workspace.members {
        let at = format!("{}/", member.folder);
        if APART.iter().any(|apart| at.starts_with(apart)) {
            broken.push(format!(
                "{} is of the hosting application, and no crate of this workspace",
                member.folder
            ));
        }
        let license = license(workspace, member);
        if license != Some(APACHE) {
            broken.push(format!(
                "{} is under {}, and every crate of this workspace under {APACHE}",
                member.name,
                license.unwrap_or("no licence")
            ));
        }
    }
    let root = workspace
        .root
        .canonicalize()
        .map_err(|why| format!("{}: {why}", workspace.root.display()))?;
    let mut read = 0;
    for path in OURS {
        naming(&root, path, &mut read, &mut broken)?;
    }
    if read == 0 {
        return Err("no file of V2 was found, so none was read".to_owned());
    }
    Ok(broken)
}

fn license<'a>(workspace: &'a Workspace, member: &'a Member) -> Option<&'a str> {
    let given = member.manifest.get("package")?.get("license")?;
    if given.get("workspace").and_then(Value::as_bool) == Some(true) {
        let shared = workspace.manifest.get("workspace")?.get("package")?;
        return shared.get("license")?.as_str();
    }
    given.as_str()
}

/// Reads each file at `path` or under it, but for prose, which may say what
/// is where, and says which names the hosting application's folder.
fn naming(
    root: &Path,
    path: &str,
    read: &mut usize,
    broken: &mut Vec<String>,
) -> Result<(), String> {
    let at = root.join(path);
    if at.is_symlink() {
        match at.canonicalize() {
            Ok(target) => {
                let permitted = target.strip_prefix(root).is_ok_and(|target| {
                    !APART
                        .iter()
                        .map(Path::new)
                        .any(|zone| target.starts_with(zone) || zone.starts_with(target))
                });
                if !permitted {
                    broken.push(format!(
                        "{path}: symlink leaves the Apache-2.0 zone: {}",
                        target.display()
                    ));
                }
            }
            Err(why) => broken.push(format!("{path}: cannot resolve symlink: {why}")),
        }
        return Ok(());
    }
    if at.is_dir() {
        let wrong = |why| format!("{path}: {why}");
        for entry in std::fs::read_dir(&at).map_err(wrong)? {
            let entry = entry.map_err(wrong)?;
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !MADE.contains(&&*name) || entry.file_type().map_err(wrong)?.is_symlink() {
                naming(root, &format!("{path}/{name}"), read, broken)?;
            }
        }
        return Ok(());
    }
    if !at.is_file() || path.ends_with(".md") || Path::new(path).starts_with(THIS) {
        return Ok(());
    }
    let bytes = std::fs::read(&at).map_err(|why| format!("{path}: {why}"))?;
    *read += 1;
    let text = String::from_utf8_lossy(&bytes);
    for (line, said) in text.lines().enumerate() {
        if names(said) {
            broken.push(format!(
                "{path}:{} names the hosting application's folder",
                line + 1
            ));
        }
    }
    Ok(())
}

/// Whether `line` has `enterprise/` as a folder, or the end of `apps/enterprise`.
fn names(line: &str) -> bool {
    line.contains("apps/enterprise")
        || line.match_indices(APART[0]).any(|(at, _)| {
            let before = line[..at].chars().next_back();
            !before.is_some_and(|it| it.is_alphanumeric() || "-_".contains(it))
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    const ROOT: &str = "[workspace]\nmembers = ['crates/arca']\n\
        [workspace.package]\nlicense = 'Apache-2.0'\n";
    const MANIFEST: &str = "[package]\nname = 'arca'\nlicense.workspace = true\n";

    fn of(root: &str, files: &[(&str, &str)]) -> Vec<String> {
        let scratch = Scratch::new("apart");
        scratch.write("Cargo.toml", root);
        scratch.write("crates/arca/Cargo.toml", MANIFEST);
        for (path, text) in files {
            scratch.write(path, text);
        }
        broken(&Workspace::read(&scratch.0).unwrap()).unwrap()
    }

    #[test]
    fn every_crate_is_under_the_one_licence() {
        assert_eq!(of(ROOT, &[]), [] as [String; 0]);
        for (license, said) in [
            ("license = 'FSL-1.1-Apache-2.0'", "FSL-1.1-Apache-2.0"),
            ("license = 'MIT'", "MIT"),
            ("", "no licence"),
        ] {
            let manifest = MANIFEST.replace("license.workspace = true", license);
            assert_eq!(
                of(ROOT, &[("crates/arca/Cargo.toml", &manifest)]),
                [format!(
                    "arca is under {said}, and every crate of this workspace under Apache-2.0"
                )]
            );
        }
        let shared = ROOT.replace("Apache-2.0", "MIT");
        assert_eq!(of(&shared, &[]).len(), 1);
    }

    #[test]
    fn no_crate_is_the_hosting_applications() {
        for folder in ["enterprise/hostd", "apps/enterprise/x"] {
            let root = ROOT.replace("crates/arca", folder);
            let manifest = format!("{folder}/Cargo.toml");
            let said = of(&root, &[(&manifest, MANIFEST)]);
            let word =
                format!("{folder} is of the hosting application, and no crate of this workspace");
            assert!(said.contains(&word), "{said:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn an_apache_symlink_must_resolve_inside_its_zone() {
        use std::os::unix::fs::symlink;

        let scratch = Scratch::new("license-links");
        let outside = Scratch::new("outside");
        scratch.write("Cargo.toml", ROOT);
        scratch.write("crates/arca/Cargo.toml", MANIFEST);
        scratch.write("enterprise/secret.txt", "");
        scratch.write("apps/enterprise/private.txt", "");
        scratch.write("crates/workspace-check/src/lib.rs", "");
        outside.write("external.txt", "");
        let workspace = Workspace::read(&scratch.0).unwrap();
        let link = |path: &str, target: &Path| symlink(target, scratch.0.join(path)).unwrap();
        link("crates/arca/manifest", Path::new("Cargo.toml"));
        assert!(broken(&workspace).unwrap().is_empty());

        link("crates/arca/other.md", &scratch.0.join("enterprise"));
        link(
            "crates/workspace-check/src/private.txt",
            &scratch.0.join("apps/enterprise/private.txt"),
        );
        link("crates/arca/external", &outside.0.join("external.txt"));
        link("crates/arca/missing", Path::new("missing.txt"));
        let errors = broken(&workspace).unwrap();
        assert_eq!(errors.len(), 4, "{errors:?}");
        for path in [
            "crates/arca/other.md",
            "crates/workspace-check/src/private.txt",
            "crates/arca/external",
        ] {
            assert!(
                errors.iter().any(|error| {
                    error.starts_with(&format!("{path}: symlink leaves the Apache-2.0 zone:"))
                }),
                "{errors:?}"
            );
        }
        assert!(
            errors
                .iter()
                .any(|error| { error.starts_with("crates/arca/missing: cannot resolve symlink:") }),
            "{errors:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_symlink_cannot_reach_a_licence_zone_through_its_parent_or_an_ignored_name() {
        use std::os::unix::fs::symlink;

        let scratch = Scratch::new("license-parent-links");
        scratch.write("Cargo.toml", ROOT);
        scratch.write("crates/arca/Cargo.toml", MANIFEST);
        scratch.write("apps/enterprise/private.txt", "");
        scratch.write("enterprise/secret.txt", "");
        let workspace = Workspace::read(&scratch.0).unwrap();
        for (name, target) in [
            ("checkout", ""),
            ("apps", "apps"),
            ("data", "enterprise"),
            ("target", "apps/enterprise"),
            ("dist", "apps"),
            ("node_modules", ""),
        ] {
            symlink(
                scratch.0.join(target),
                scratch.0.join("crates/arca").join(name),
            )
            .unwrap();
        }
        let mut links: Vec<_> = broken(&workspace)
            .unwrap()
            .into_iter()
            .map(|error| {
                let (path, _) = error
                    .split_once(": symlink leaves the Apache-2.0 zone: ")
                    .unwrap();
                path.to_owned()
            })
            .collect();
        links.sort();
        assert_eq!(
            links,
            [
                "crates/arca/apps",
                "crates/arca/checkout",
                "crates/arca/data",
                "crates/arca/dist",
                "crates/arca/node_modules",
                "crates/arca/target",
            ]
        );
    }

    #[test]
    fn nothing_names_its_folder() {
        for (path, text) in [
            (
                "crates/arca/src/lib.rs",
                "include!(\"../../../enterprise/a.rs\");",
            ),
            ("crates/arca/src/lib.rs", "#[path = \"enterprise/a.rs\"]"),
            (
                "web/prism/app/src/main.ts",
                "import \"../../../../apps/enterprise/a\";",
            ),
            ("contracts/catalog/a.yaml", "x: enterprise/a.yaml"),
            ("deploy/v2/files", "apps/enterprise"),
            ("Dockerfile.cyfrd", "COPY enterprise/ enterprise/"),
        ] {
            assert_eq!(
                of(ROOT, &[(path, text)]),
                [format!("{path}:1 names the hosting application's folder")]
            );
        }
        for (path, text) in [
            ("crates/arca/README.md", "Not enterprise/."),
            (
                "crates/arca/src/lib.rs",
                "// An enterprise. free-enterprise/x",
            ),
            ("web/prism/node_modules/x/a.js", "enterprise/"),
            ("crates/workspace-check/src/apart.rs", "enterprise/"),
            ("apps/enterprise/x.ex", "enterprise/"),
        ] {
            assert!(of(ROOT, &[(path, text)]).is_empty(), "{path}");
        }
    }
}
