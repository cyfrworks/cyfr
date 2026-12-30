// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The screen's own files, as Prism's build leaves them in one folder
//! (`web/prism/build.mjs`): the kernel document, the kernel's script at a path
//! that names what it hashes to, and the application.

use std::collections::BTreeMap;
use std::fmt;
use std::path::Path;

use hyper::body::Bytes;
use prima::digest::Digest;
use serde::Deserialize;

/// The most one file of the screen spans.
const MAX_FILE_BYTES: u64 = 8 * 1024 * 1024;

/// Why a folder is no build of Prism's, naming what is wrong with it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidBundle(String);

impl fmt::Display for InvalidBundle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for InvalidBundle {}

/// `manifest.json`, as far as a home reads it.
#[derive(Deserialize)]
struct Manifest {
    kernel: Kernel,
    app: App,
}

#[derive(Deserialize)]
struct Kernel {
    document: String,
    /// What stands in the document for the account directory's address.
    account_directory: String,
    script: String,
}

#[derive(Deserialize)]
struct App {
    hash: String,
    root: String,
    files: Vec<String>,
}

/// Every kind of file the application is made of, by its extension.
const SERVED: [(&str, &str); 5] = [
    ("css", "text/css; charset=utf-8"),
    ("html", "text/html; charset=utf-8"),
    ("js", "text/javascript; charset=utf-8"),
    ("json", "application/json"),
    ("woff2", "font/woff2"),
];

/// What a file of this name is served as, or none for one no page of the
/// application's is.
fn content_type(name: &str) -> Option<&'static str> {
    let (_, extension) = name.rsplit_once('.')?;
    let served = SERVED.iter().find(|(served, _)| *served == extension);
    served.map(|(_, content_type)| *content_type)
}

/// One file of the application.
pub(crate) struct AppFile {
    pub(crate) content_type: &'static str,
    pub(crate) bytes: Bytes,
}

pub struct ShellBundle {
    /// The kernel document, before the directory's address and after it.
    document: (String, String),
    /// The kernel's script, and the path it is at.
    script: (String, Bytes),
    app_hash: String,
    app: BTreeMap<String, AppFile>,
}

/// A name of one file in the folder it is in.
fn is_file_name(name: &str) -> bool {
    let named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    !name.is_empty() && !name.starts_with('.') && name.bytes().all(named)
}

/// The short SHA-256 names written by Prism's builder.
fn is_build_hash(hash: &str) -> bool {
    hash.len() == 16
        && hash
            .bytes()
            .all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
}

fn matches_build_hash(hash: &str, digest: Digest) -> bool {
    hash == &digest.hex()[..16]
}

/// `text` where an attribute's value goes.
fn escaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

impl ShellBundle {
    /// The build in the folder `dist`, read whole. Nothing is read of it
    /// afterwards.
    pub fn read(dist: &Path) -> Result<Self, InvalidBundle> {
        let file = |name: &str| -> Result<Vec<u8>, InvalidBundle> {
            let path = dist.join(name);
            let unread = |_| InvalidBundle(format!("{} cannot be read", path.display()));
            let about = std::fs::metadata(&path).map_err(unread)?;
            if !about.is_file() || about.len() > MAX_FILE_BYTES {
                return Err(InvalidBundle(format!(
                    "{} is no file of the screen",
                    path.display()
                )));
            }
            std::fs::read(&path).map_err(unread)
        };
        let wrong = |what: &str| InvalidBundle(format!("{}: {what}", dist.display()));
        let manifest: Manifest = serde_json::from_slice(&file("manifest.json")?)
            .map_err(|_| wrong("manifest.json is not one of Prism's"))?;
        let Manifest { kernel, app } = manifest;

        if !is_file_name(&kernel.document) {
            return Err(wrong("the kernel document has no plain name"));
        }
        let document = String::from_utf8(file(&kernel.document)?)
            .map_err(|_| wrong("the kernel document is not text"))?;
        let halves = document.split_once(&kernel.account_directory);
        let (before, after) = halves
            .filter(|(_, after)| {
                !kernel.account_directory.is_empty() && !after.contains(&kernel.account_directory)
            })
            .ok_or_else(|| wrong("the kernel document names its account directory not once"))?;

        let hash = kernel
            .script
            .strip_prefix("_k/")
            .and_then(|name| name.strip_suffix(".js"))
            .filter(|hash| is_build_hash(hash))
            .ok_or_else(|| wrong("the kernel's script is not at a path of its own hash"))?;
        let script_bytes = file(&kernel.script)?;
        if !matches_build_hash(hash, Digest::of(&script_bytes)) {
            return Err(wrong("the kernel's script does not match its hash"));
        }
        let script = (format!("/{}", kernel.script), script_bytes.into());

        if !is_build_hash(&app.hash) || app.root != format!("_app/{}/", app.hash) {
            return Err(wrong("the application is not below its own hash"));
        }
        let mut files = BTreeMap::new();
        for name in app.files {
            let served = is_file_name(&name).then(|| content_type(&name)).flatten();
            let content_type =
                served.ok_or_else(|| wrong("the application has a file no page is served"))?;
            let bytes = file(&format!("{}{name}", app.root))?.into();
            let served = AppFile {
                content_type,
                bytes,
            };
            if files.insert(name, served).is_some() {
                return Err(wrong("the application lists a file twice"));
            }
        }
        // The builder hashes each name and its bytes, in name order.
        let parts = files
            .iter()
            .flat_map(|(name, file)| [name.as_bytes(), file.bytes.as_ref()]);
        if !matches_build_hash(&app.hash, Digest::of_parts(parts)) {
            return Err(wrong("the application's files do not match their hash"));
        }
        Ok(Self {
            document: (before.to_owned(), after.to_owned()),
            script,
            app_hash: app.hash,
            app: files,
        })
    }

    /// The kernel document of a home whose accounts are at `directory`.
    pub(crate) fn document(&self, directory: &str) -> Bytes {
        let (before, after) = &self.document;
        format!("{before}{}{after}", escaped(directory)).into()
    }

    /// The kernel's script, if `path` is where it is.
    pub(crate) fn script(&self, path: &str) -> Option<Bytes> {
        let (at, script) = &self.script;
        (path == at).then(|| script.clone())
    }

    /// What the application is called by: another build has another.
    pub(crate) fn app_hash(&self) -> &str {
        &self.app_hash
    }

    /// The application's file at `path` below `/_app/<hash>/`.
    pub(crate) fn app_file(&self, hash: &str, path: &str) -> Option<&AppFile> {
        (hash == self.app_hash).then(|| self.app.get(path))?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::prism;

    #[test]
    fn a_build_is_read_whole_and_names_its_accounts_once() {
        let folder = prism();
        let bundle = ShellBundle::read(folder.path()).unwrap();
        let document = bundle.document("https://accounts.example/?a=1&b=\"'<>");
        let document = std::str::from_utf8(&document).unwrap();
        assert!(document.contains(
            "data-account-directory=\"https://accounts.example/?a=1&amp;b=&quot;&#39;&lt;&gt;\""
        ));
        assert!(!document.contains("{{"));
        assert!(bundle.script("/_k/404fabe7b6d099cf.js").is_some());
        assert!(bundle.script("/_k/0000000000000000.js").is_none());
        assert_eq!(bundle.app_hash(), "cbda3d0c2aa0939b");
        let page = bundle.app_file("cbda3d0c2aa0939b", "index.html").unwrap();
        assert_eq!(page.content_type, "text/html; charset=utf-8");
        assert!(bundle.app_file("another", "index.html").is_none());
        assert!(
            bundle
                .app_file("cbda3d0c2aa0939b", "manifest.json")
                .is_none()
        );
    }

    #[test]
    fn changed_bytes_are_refused_under_the_original_browser_hash() {
        for path in ["_k/404fabe7b6d099cf.js", "_app/cbda3d0c2aa0939b/app.js"] {
            let folder = prism();
            std::fs::write(folder.path().join(path), "changed").unwrap();
            let why = ShellBundle::read(folder.path()).map(drop).unwrap_err();
            assert!(why.to_string().contains("hash"), "{path}: {why}");
        }
    }

    #[test]
    fn a_folder_that_is_no_build_is_refused_by_name() {
        let nowhere = Path::new("/nowhere/at/all");
        let why = ShellBundle::read(nowhere).map(drop).unwrap_err();
        assert_eq!(
            why.to_string(),
            "/nowhere/at/all/manifest.json cannot be read"
        );
        for (from, to) in [
            ("_k/404fabe7b6d099cf.js", "_k/../manifest.json"),
            ("\"app.js\"", "\"../manifest.json\""),
            ("\"app.js\"", "\"app.exe\""),
            ("_app/cbda3d0c2aa0939b/", "_app/"),
            ("{{account_directory}}", "{{nothing}}"),
            ("{{account_directory}}", ""),
            ("_k/404fabe7b6d099cf.js", "_k/kernel.min.js"),
        ] {
            let folder = prism();
            let manifest = folder.path().join("manifest.json");
            let text = std::fs::read_to_string(&manifest).unwrap();
            assert!(text.contains(from), "{from}");
            std::fs::write(&manifest, text.replace(from, to)).unwrap();
            assert!(ShellBundle::read(folder.path()).is_err(), "{from} as {to}");
        }
    }
}
