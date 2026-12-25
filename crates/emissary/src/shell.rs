// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The screen's own files, as Prism's build leaves them in one folder
//! (`web/prism/build.mjs`): the kernel document, the two scripts at paths
//! that name what they hash to, and the application.

use std::collections::BTreeMap;
use std::fmt;
use std::path::Path;

use compendium::{SdkScript, content_type};
use hyper::body::Bytes;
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
    sdk: Sdk,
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
struct Sdk {
    script: String,
}

#[derive(Deserialize)]
struct App {
    hash: String,
    root: String,
    files: Vec<String>,
}

/// One file of the application.
pub(crate) struct AppFile {
    pub(crate) content_type: &'static str,
    pub(crate) bytes: Bytes,
}

pub struct ShellBundle {
    /// The kernel document, before the directory's address and after it.
    document: (String, String),
    /// The two scripts by their paths.
    scripts: BTreeMap<String, Bytes>,
    sdk: SdkScript,
    /// The SDK's path, as a page names it.
    sdk_path: String,
    app_hash: String,
    app: BTreeMap<String, AppFile>,
}

/// A name of one file in the folder it is in.
fn is_file_name(name: &str) -> bool {
    let named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    !name.is_empty() && !name.starts_with('.') && name.bytes().all(named)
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
        let Manifest { kernel, sdk, app } = manifest;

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

        let mut scripts = BTreeMap::new();
        for script in [&kernel.script, &sdk.script] {
            let path = format!("/{script}");
            if SdkScript::parse(&path).is_none() {
                return Err(wrong("a script is not at a path of its own hash"));
            }
            scripts.insert(path, file(script)?.into());
        }
        let sdk_path = format!("/{}", sdk.script);
        let sdk = SdkScript::parse(&sdk_path).ok_or_else(|| wrong("the SDK has no path"))?;

        if !is_file_name(&app.hash) || app.root != format!("_app/{}/", app.hash) {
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
            files.insert(name, served);
        }
        Ok(Self {
            document: (before.to_owned(), after.to_owned()),
            scripts,
            sdk,
            sdk_path,
            app_hash: app.hash,
            app: files,
        })
    }

    /// The kernel document of a home whose accounts are at `directory`.
    pub(crate) fn document(&self, directory: &str) -> Bytes {
        let (before, after) = &self.document;
        format!("{before}{}{after}", escaped(directory)).into()
    }

    /// The script at `path`, the kernel's or the SDK's.
    pub(crate) fn script(&self, path: &str) -> Option<Bytes> {
        self.scripts.get(path).cloned()
    }

    pub(crate) fn sdk(&self) -> &SdkScript {
        &self.sdk
    }

    /// What the application is called by: another build has another.
    pub(crate) fn app_hash(&self) -> &str {
        &self.app_hash
    }

    /// The application's file at `path` below `/_app/<hash>/`.
    pub(crate) fn app_file(&self, hash: &str, path: &str) -> Option<&AppFile> {
        (hash == self.app_hash).then(|| self.app.get(path))?
    }

    /// `page` with the SDK's script before the page's own: first in its
    /// head, or in what a browser makes its head where it names none.
    /// Nothing else of the page changes.
    pub(crate) fn with_sdk(&self, page: &[u8]) -> Vec<u8> {
        let at = after(page, b"<head").or_else(|| after(page, b"<!doctype"));
        let (before, rest) = page.split_at(at.unwrap_or(0));
        let script = format!("\n  <script src=\"{}\"></script>", self.sdk_path);
        [before, script.as_bytes(), rest].concat()
    }
}

/// Where the first `tag` of `page` ends.
fn after(page: &[u8], tag: &[u8]) -> Option<usize> {
    let ends = |b: &u8| matches!(b, b'>' | b'/') || b.is_ascii_whitespace();
    let start = page.windows(tag.len() + 1).position(|text| {
        text[..tag.len()].eq_ignore_ascii_case(tag) && text.last().is_some_and(ends)
    })?;
    let end = page[start..].iter().position(|b| *b == b'>')?;
    Some(start + end + 1)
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
        assert!(bundle.script("/_k/0123456789abcdef.js").is_some());
        assert!(bundle.script("/_k/fedcba9876543210.js").is_some());
        assert!(bundle.script("/_k/0000000000000000.js").is_none());
        assert_eq!(bundle.app_hash(), "a1b2c3d4e5f60718");
        let page = bundle.app_file("a1b2c3d4e5f60718", "index.html").unwrap();
        assert_eq!(page.content_type, "text/html; charset=utf-8");
        assert!(bundle.app_file("another", "index.html").is_none());
        assert!(
            bundle
                .app_file("a1b2c3d4e5f60718", "manifest.json")
                .is_none()
        );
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
            ("_k/0123456789abcdef.js", "_k/../manifest.json"),
            ("\"app.js\"", "\"../manifest.json\""),
            ("\"app.js\"", "\"app.exe\""),
            ("_app/a1b2c3d4e5f60718/", "_app/"),
            ("{{account_directory}}", "{{nothing}}"),
            ("{{account_directory}}", ""),
            ("\"sdk\"", "\"skd\""),
        ] {
            let folder = prism();
            let manifest = folder.path().join("manifest.json");
            let text = std::fs::read_to_string(&manifest).unwrap();
            assert!(text.contains(from), "{from}");
            std::fs::write(&manifest, text.replace(from, to)).unwrap();
            assert!(ShellBundle::read(folder.path()).is_err(), "{from} as {to}");
        }
    }

    #[test]
    fn the_sdk_runs_before_the_pages_own_scripts() {
        let bundle = ShellBundle::read(prism().path()).unwrap();
        let sdk = "<script src=\"/_k/fedcba9876543210.js\"></script>";
        for (page, with) in [
            (
                "<html><head>\n  <script src=\"a.js\">",
                format!("<html><head>\n  {sdk}\n  <script src=\"a.js\">"),
            ),
            (
                "<HEAD lang=\"en\"><title>",
                format!("<HEAD lang=\"en\">\n  {sdk}<title>"),
            ),
            (
                "<header>x</header><head><b>",
                format!("<header>x</header><head>\n  {sdk}<b>"),
            ),
            // Before its doctype it would be another kind of page.
            (
                "<!DOCTYPE html>\n<p>no head",
                format!("<!DOCTYPE html>\n  {sdk}\n<p>no head"),
            ),
            ("<p>neither", format!("\n  {sdk}<p>neither")),
            ("<head", format!("\n  {sdk}<head")),
            ("", format!("\n  {sdk}")),
        ] {
            let made = String::from_utf8(bundle.with_sdk(page.as_bytes())).unwrap();
            assert_eq!(made, with, "{page}");
        }
    }
}
