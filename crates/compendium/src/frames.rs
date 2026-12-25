// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a tincture's frame is served, and under which rules.

use std::sync::Arc;

use prima::digest::Digest;
use prima::{Class, EntryRef, FrameId, Reason, Refusal};
use sanctum::Sanctum;

use crate::entries::Shelf;
use crate::rows;
use crate::tables::CompendiumTables;

/// What a frame is told of a file it does not have, of a frame that ended
/// and of one that never was.
const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);

/// The content type a file of this name is served as, or none for a file no
/// frame is served. The list is fixed, and a manifest adds nothing to it.
pub(crate) fn content_type(path: &str) -> Option<&'static str> {
    let (_, extension) = path.rsplit_once('.')?;
    Some(match extension {
        "html" => "text/html; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "json" => "application/json",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "ico" => "image/x-icon",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        _ => return None,
    })
}

/// The rules of one tincture's frame. They are derived from its manifest,
/// never declared by it, and nothing outside this crate makes one:
///
/// ```compile_fail,E0451
/// fn wider(policy: compendium::FramePolicy) -> compendium::FramePolicy {
///     compendium::FramePolicy { sandbox: "allow-same-origin", ..policy }
/// }
/// ```
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FramePolicy {
    /// At its version.
    entry: EntryRef,
    manifest: Digest,
    /// The page a frame opens with.
    page: String,
    title: String,
    sandbox: &'static str,
    invokes: Vec<EntryRef>,
}

/// What every tincture's frame is held to by the browser.
const SANDBOX: &str = "allow-scripts";

impl FramePolicy {
    pub(crate) fn derived(
        entry: EntryRef,
        manifest: Digest,
        page: String,
        title: String,
        invokes: Vec<EntryRef>,
    ) -> Self {
        Self {
            entry,
            manifest,
            page,
            title,
            sandbox: SANDBOX,
            invokes,
        }
    }

    pub fn entry(&self) -> &EntryRef {
        &self.entry
    }

    pub fn manifest(&self) -> Digest {
        self.manifest
    }

    pub fn page(&self) -> &str {
        &self.page
    }

    pub fn title(&self) -> &str {
        &self.title
    }

    /// The iframe's `sandbox`.
    pub fn sandbox(&self) -> &'static str {
        self.sandbox
    }

    /// The reagents it may invoke, each at a version.
    pub fn invokes(&self) -> &[EntryRef] {
        &self.invokes
    }

    /// Whether a frame may ask for a run of `reagent`: only of a version
    /// its manifest names.
    pub fn may_invoke(&self, reagent: &EntryRef) -> bool {
        self.invokes.contains(reagent)
    }

    /// The `Content-Security-Policy` its files are served under, for the
    /// frame at `origin`.
    ///
    /// A frame loads from its own path and the one script that is the
    /// kernel's SDK, and connects to nothing: whatever it reads or does
    /// goes over its one port.
    pub fn content_security_policy(&self, origin: &str, frame: FrameId, sdk: &SdkScript) -> String {
        let own = format!("{origin}/_t/{frame}/");
        let sdk = format!("{origin}{}", sdk.0);
        [
            "default-src 'none'".to_owned(),
            format!("script-src {own} {sdk}"),
            format!("style-src {own}"),
            format!("img-src {own} data: blob:"),
            format!("font-src {own}"),
            "connect-src 'none'".to_owned(),
            "frame-src 'none'".to_owned(),
            "form-action 'none'".to_owned(),
            "base-uri 'none'".to_owned(),
            format!("sandbox {}", self.sandbox),
        ]
        .join("; ")
    }
}

/// The path the home serves this release's SDK script at: `/_k/<hash>.js`,
/// named by what the script hashes to. A frame's policy allows that one
/// script and nothing else below `/_k/`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SdkScript(String);

impl SdkScript {
    /// The path `path` spells, or none when it is not one script's.
    pub fn parse(path: &str) -> Option<Self> {
        let hash = path.strip_prefix("/_k/")?.strip_suffix(".js")?;
        let named = (1..=128).contains(&hash.len())
            && hash
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
        named.then(|| Self(path.to_owned()))
    }
}

/// One file of a frame.
#[derive(Clone, PartialEq, Eq)]
pub struct FrameFile {
    pub content_type: &'static str,
    pub bytes: Vec<u8>,
    pub policy: FramePolicy,
}

pub struct Frames<'c> {
    pub(crate) shelf: &'c Shelf,
    pub(crate) sanctum: &'c Arc<Sanctum>,
}

impl Frames<'_> {
    /// The file at `path` of an open frame's version. An ended frame, one
    /// that never was and a file it does not have are refused alike.
    pub async fn file(&self, frame: FrameId, path: &str) -> Result<FrameFile, Refusal> {
        if !matches!(self.shelf, Shelf::Stored) {
            // A test's list holds no file.
            return Err(NOT_FOUND);
        }
        let (sanctum, path) = (self.sanctum.clone(), path.to_owned());
        let read = self.sanctum.store().read(move |tx| {
            // The frame's own row names the version, and the path reads
            // nothing else of the home.
            let open = sanctum.frames().enter(tx, frame).map_err(|_| NOT_FOUND)?;
            let home = tx.home::<CompendiumTables>();
            let found = rows::file(&home, open.entry(), open.manifest(), &path)?;
            let (manifest, stored_as, bytes) = found.ok_or(NOT_FOUND)?;
            let served = content_type(&path).filter(|served| *served == stored_as);
            Ok(FrameFile {
                content_type: served.ok_or(NOT_FOUND)?,
                bytes,
                policy: manifest.frame_policy().ok_or(NOT_FOUND)?,
            })
        });
        read.await
    }
}
