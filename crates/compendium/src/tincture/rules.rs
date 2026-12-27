// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of a tincture's frame: which files it is served, what the
//! browser holds it to, and what it may ask.
//!
//! They are derived from its manifest and never declared by it, so nothing a
//! manifest says widens its sandbox or lets it connect anywhere. What is
//! within them is not permitted by them: Sanctum's Gate and its cards decide
//! that. `contracts/vectors/frame_policy.json` is what they come to for each
//! tincture CYFR ships.

use prima::digest::Digest;
use prima::{EntryRef, FrameId, OpName};

use crate::manifest::{Canvas, Manifest, Window};

/// Every kind of file a frame is served, by its extension. A manifest adds
/// nothing to it.
pub(crate) const SERVED: [(&str, &str); 14] = [
    ("css", "text/css; charset=utf-8"),
    ("gif", "image/gif"),
    ("html", "text/html; charset=utf-8"),
    ("ico", "image/x-icon"),
    ("jpeg", "image/jpeg"),
    ("jpg", "image/jpeg"),
    ("js", "text/javascript; charset=utf-8"),
    ("json", "application/json"),
    ("mjs", "text/javascript; charset=utf-8"),
    ("png", "image/png"),
    ("svg", "image/svg+xml"),
    ("webp", "image/webp"),
    ("woff", "font/woff"),
    ("woff2", "font/woff2"),
];

/// The content type a file of this name is served as, or none for a file no
/// frame is served.
pub fn content_type(path: &str) -> Option<&'static str> {
    let (_, extension) = path.rsplit_once('.')?;
    let served = SERVED.iter().find(|(served, _)| *served == extension);
    served.map(|(_, content_type)| *content_type)
}

/// What every tincture's frame is held to by the browser: scripts, and
/// nothing else a sandbox can allow. Its origin is opaque, so it has no
/// cookie and no storage.
const SANDBOX: &str = "allow-scripts";
/// `Connection-Allowlist`, for the engines that hold a page to it: the
/// origin its own files come from.
const CONNECTIONS: &str = "(response-origin)";

/// The streams every frame may read: what it and the other frames of its
/// binding keep, and what they tell one another.
const OWN_STREAMS: [&str; 2] = ["frame.state", "frame.told"];
/// What a frame may be opened on.
const SUBJECTS: [&str; 5] = ["entry", "file", "run", "schedule", "thread"];
const MAX_TITLE_CHARS: usize = 200;

/// The rules of one tincture's frame. Only this module makes one:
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
    window: Window,
    sandbox: &'static str,
    connections: &'static str,
    invokes: Vec<EntryRef>,
    actions: Vec<String>,
    requests: Vec<OpName>,
    canvas: Option<Canvas>,
}

/// One thing a frame asks, by the member of the SDK it asks it with. What
/// else has to be so of it is said beside each, and is whoever answers it to
/// hold it to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ask<'a> {
    /// A run, as the frame's person.
    Invoke(&'a EntryRef),
    Action(&'a str),
    Stream(&'a str),
    /// At the revision the page read.
    Put,
    Tell,
    /// On a card its thread published.
    Card(&'a str),
    /// At the revision the canvas holds.
    Prefs,
    /// By a frame that is shown. An approved one is made once.
    Request {
        operation: &'a OpName,
        shown: bool,
    },
    /// Another entry, on a subject of this kind if on one.
    Open(Option<&'a str>),
    /// A link the card's stored text has, at that revision.
    OpenLink,
    Settings,
    /// A file of its own thread.
    Show,
    /// By a frame that is shown. It learns whether something was saved.
    Credential {
        shown: bool,
    },
    Ready,
    Title(&'a str),
    Close,
    On,
}

impl FramePolicy {
    /// The rules of a frame of `manifest`'s, or none for a reagent, which
    /// has no page.
    pub(crate) fn of(manifest: &Manifest) -> Option<Self> {
        let page = manifest.page.as_ref()?;
        let named = |ask: &String| OpName::parse(ask);
        let is_canvas = page.canvas.is_some();
        // A canvas asks for no operation: what it may do it does.
        let requests = manifest
            .asks
            .iter()
            .filter_map(named)
            .filter(|_| !is_canvas);
        let actions = manifest.asks.iter().filter(|ask| named(ask).is_none());
        Some(Self {
            entry: manifest.entry.clone(),
            manifest: manifest.digest,
            page: page.entry.clone(),
            title: manifest.entry.name().to_owned(),
            window: page.window,
            sandbox: SANDBOX,
            connections: CONNECTIONS,
            invokes: manifest.invokes.clone(),
            actions: actions.cloned().collect(),
            requests: requests.collect(),
            canvas: page.canvas.clone(),
        })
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

    pub fn window(&self) -> Window {
        self.window
    }

    pub fn canvas(&self) -> Option<&Canvas> {
        self.canvas.as_ref()
    }

    /// The iframe's `sandbox`.
    pub fn sandbox(&self) -> &'static str {
        self.sandbox
    }

    /// The `Connection-Allowlist` its files are served under.
    pub fn connection_allowlist(&self) -> &'static str {
        self.connections
    }

    /// The reagents it may invoke, each at a version.
    pub fn invokes(&self) -> &[EntryRef] {
        &self.invokes
    }

    /// The operations it may ask its person for, as far as its release says.
    /// The catalog says which of them a frame may ask for at all.
    pub fn requests(&self) -> &[OpName] {
        &self.requests
    }

    /// Whether what a frame asks is within its policy.
    pub fn allows(&self, ask: &Ask<'_>) -> bool {
        let canvas = self.canvas.as_ref();
        let listed = |items: &[String], item: &str| items.iter().any(|it| it == item);
        match *ask {
            Ask::Invoke(reagent) => self.invokes.contains(reagent),
            Ask::Action(name) => listed(&self.actions, name),
            Ask::Stream(name) => {
                OWN_STREAMS.contains(&name) || canvas.is_some_and(|it| listed(&it.data, name))
            }
            Ask::Card(act) => canvas.is_some_and(|it| listed(&it.acts, act)),
            Ask::Prefs => canvas.is_some_and(|it| it.prefs.is_some()),
            Ask::Request { operation, shown } => shown && self.requests.contains(operation),
            Ask::Open(subject) => subject.is_none_or(|kind| SUBJECTS.contains(&kind)),
            Ask::Credential { shown } => shown,
            Ask::Title(title) => title.chars().count() <= MAX_TITLE_CHARS,
            Ask::Put
            | Ask::Tell
            | Ask::OpenLink
            | Ask::Settings
            | Ask::Show
            | Ask::Ready
            | Ask::Close
            | Ask::On => true,
        }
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

#[cfg(test)]
mod tests {
    use std::path::Path;

    use serde_json::{Value, json};

    use super::*;
    use crate::manifest::{ACTS, MANIFEST};

    const VECTOR: &str = "contracts/vectors/frame_policy.json";
    /// The five tinctures the vector is of. Their versions are the seed
    /// folder's own.
    const TINCTURES: [&str; 5] = ["canvas", "kanban", "overview", "village", "weather-lookup"];
    const ORIGIN: &str = "https://home.example";
    const FRAME: &str = "frm_01a09fee-045b-770b-b745-a62792bb8798";
    const SDK: &str = "/_k/3f9a0c.js";

    fn root() -> &'static Path {
        Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
    }

    fn policy(text: &str) -> FramePolicy {
        let named = EntryRef::parse("t:local.a:1.0.0").unwrap();
        FramePolicy::of(&Manifest::read(&named, text.as_bytes()).unwrap()).unwrap()
    }

    /// The policy of the newest version of `name` that ships.
    fn shipped(name: &str) -> FramePolicy {
        let folder = root().join("seed/entries/local/t").join(name);
        let versions = std::fs::read_dir(&folder).unwrap();
        let versions = versions.map(|it| it.unwrap().file_name().into_string().unwrap());
        let newest = versions.max_by(|a, b| prima::entry::compare_versions(a, b));
        let newest = newest.unwrap();
        let entry = EntryRef::parse(&format!("t:local.{name}:{newest}")).unwrap();
        let manifest = std::fs::read(folder.join(newest).join(MANIFEST)).unwrap();
        FramePolicy::of(&Manifest::read(&entry, &manifest).unwrap()).unwrap()
    }

    /// Asks of a frame of `policy`, each by its member and what it names:
    /// those within the policy, and those refused.
    fn asks(policy: &FramePolicy) -> [Vec<Value>; 2] {
        let (mut within, mut refused) = (Vec::new(), Vec::new());
        let mut asked = |member: &str, names: Option<&str>, ask: &Ask<'_>| {
            let mut case = json!({ "member": member });
            if let Some(name) = names {
                case["names"] = name.into();
            }
            let side = match policy.allows(ask) {
                true => &mut within,
                false => &mut refused,
            };
            side.push(case);
        };
        for reagent in [
            "r:local.http:2.0.4",
            "r:local.http:2.0.5",
            "r:local.http",
            "r:local.openai:2.0.3",
        ] {
            asked(
                "invoke",
                Some(reagent),
                &Ask::Invoke(&EntryRef::parse(reagent).unwrap()),
            );
        }
        asked("action", Some("refresh"), &Ask::Action("refresh"));
        for stream in [
            "frame.state",
            "frame.told",
            "cards.changes",
            "attention.changes",
            "runs.changes",
            "schedules.changes",
            "schedule_runs.changes",
            "system.cards",
        ] {
            asked("stream", Some(stream), &Ask::Stream(stream));
        }
        asked("put", None, &Ask::Put);
        asked("tell", None, &Ask::Tell);
        for act in ACTS.into_iter().chain(["erase"]) {
            asked("card", Some(act), &Ask::Card(act));
        }
        asked("prefs", None, &Ask::Prefs);
        for operation in ["schedule.create", "system.settle", "vault.put"] {
            let named = OpName::declared(operation);
            let ask = Ask::Request {
                operation: &named,
                shown: true,
            };
            asked("request", Some(operation), &ask);
        }
        asked("open", Some("thread"), &Ask::Open(Some("thread")));
        asked("open", Some("url"), &Ask::Open(Some("url")));
        asked("openLink", None, &Ask::OpenLink);
        asked("settings", None, &Ask::Settings);
        asked("show", None, &Ask::Show);
        asked("credential", None, &Ask::Credential { shown: true });
        for (member, ask) in [
            ("ready", Ask::Ready),
            ("title", Ask::Title("Lisbon")),
            ("close", Ask::Close),
            ("on", Ask::On),
        ] {
            asked(member, None, &ask);
        }
        [within, refused]
    }

    fn vector() -> Value {
        let (frame, sdk) = (
            FrameId::parse(FRAME).unwrap(),
            SdkScript::parse(SDK).unwrap(),
        );
        let tinctures = TINCTURES.map(|name| {
            let policy = shipped(name);
            let [within, refused] = asks(&policy);
            json!({
                "entry": policy.entry().to_string(),
                "manifest": policy.manifest().to_string(),
                "page": policy.page(),
                "canvas": policy.canvas().is_some(),
                "sandbox": policy.sandbox(),
                "content_security_policy": policy.content_security_policy(ORIGIN, frame, &sdk),
                "connection_allowlist": policy.connection_allowlist(),
                "asks": within,
                "refused": refused,
            })
        });
        let served: serde_json::Map<_, _> = SERVED
            .into_iter()
            .map(|(extension, content_type)| (extension.to_owned(), content_type.into()))
            .collect();
        json!({
            "comment": "What a tincture's frame is held to and what it may ask, for each tincture CYFR ships, as Compendium's rules derive it from the tincture's own manifest (crates/compendium/src/tincture/rules.rs, whose test writes this file: FRAME_POLICY=write cargo test -p compendium --lib frame_policy). Read by Compendium's rules, by Emissary's frame router and by Prism's kernel. served is every kind of file a frame is served, by its extension, with its content type: any other file is none. at is where the frame of each policy is: the home's origin, the frame's id and the path of the SDK's script. tinctures are each one's policy at that place: entry and manifest name the version, page is the file its frame opens with, canvas whether it draws a thread, sandbox the iframe's attribute, content_security_policy and connection_allowlist the two headers its files are served under, and asks are things its page may ask and refused some it may not, each by the member of the SDK it asks with and, where it names something, what it names. Every one is of a frame that is shown. What is within it is not permitted by it: the Gate and the cards decide that.",
            "served": served,
            "at": { "origin": ORIGIN, "frame": FRAME, "sdk": SDK },
            "tinctures": tinctures,
        })
    }

    #[test]
    fn frame_policy_is_what_these_rules_derive_for_each_shipped_tincture() {
        let path = root().join(VECTOR);
        let text = serde_json::to_string_pretty(&vector()).unwrap() + "\n";
        if std::env::var("FRAME_POLICY").is_ok_and(|it| it == "write") {
            std::fs::write(&path, &text).unwrap();
        }
        let held = std::fs::read_to_string(&path).unwrap_or_default();
        assert!(
            held == text,
            "{VECTOR} is not what the rules derive: FRAME_POLICY=write"
        );
    }

    #[test]
    fn a_frame_asks_within_what_its_manifest_declares_and_no_further() {
        let app = policy(
            r#"{"name":"a","publisher":"local","version":"1.0.0","asks":["refresh","schedule.create"],
                "tincture":{"entry":"index.html"}}"#,
        );
        let (listed, other) = (
            OpName::declared("schedule.create"),
            OpName::declared("vault.put"),
        );
        let request = |operation, shown| Ask::Request { operation, shown };
        assert!(app.allows(&request(&listed, true)));
        // Behind the screen, or for what its release does not name.
        assert!(!app.allows(&request(&listed, false)) && !app.allows(&request(&other, true)));
        assert!(
            app.allows(&Ask::Action("refresh")) && !app.allows(&Ask::Action("schedule.create"))
        );
        assert!(!app.allows(&Ask::Credential { shown: false }));
        assert!(!app.allows(&Ask::Stream("cards.changes")) && !app.allows(&Ask::Prefs));
        assert!(!app.allows(&Ask::Title(&"x".repeat(MAX_TITLE_CHARS + 1))));
        assert_eq!(app.requests(), std::slice::from_ref(&listed));

        // A canvas asks for no operation, whatever its manifest says.
        let canvas = policy(
            r#"{"name":"a","publisher":"local","version":"1.0.0","asks":["schedule.create"],
                "tincture":{"entry":"index.html","canvas":{"data":["runs.changes"]}}}"#,
        );
        assert!(canvas.requests().is_empty() && !canvas.allows(&request(&listed, true)));
        assert!(
            canvas.allows(&Ask::Stream("runs.changes")) && !canvas.allows(&Ask::Card("dismiss"))
        );
    }

    #[test]
    fn nothing_a_manifest_can_say_widens_the_browsers_hold() {
        for more in [
            r#""sandbox":"allow-same-origin""#,
            r#""connect":["https://a.example"]"#,
            r#""csp":"connect-src *""#,
        ] {
            let text = format!(
                r#"{{"name":"a","publisher":"local","version":"1.0.0","tincture":{{"entry":"index.html",{more}}}}}"#
            );
            let named = EntryRef::parse("t:local.a:1.0.0").unwrap();
            assert!(Manifest::read(&named, text.as_bytes()).is_err(), "{more}");
        }
        assert_eq!(
            content_type("a/b.js"),
            Some("text/javascript; charset=utf-8")
        );
        for unserved in ["a.ts", "wasm", "a.wasm", "cyfr", "a.htm", ".env"] {
            assert_eq!(content_type(unserved), None, "{unserved}");
        }
        assert!(SERVED.is_sorted());
    }
}
