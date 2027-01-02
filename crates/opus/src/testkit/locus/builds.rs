// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The builds role of a Locus that builds nothing.
//!
//! ```ignore
//! let role = BuildsRole::start().await;
//! role.replies(Reply::built(files).saying("compiling", "Compiling made"));
//! let builds = role.client(store.home());
//! ```

use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use compendium::BuildRefusal;
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Integer, Value, object};
use prima::locus::envelope::AUTH_HEADER;
use prima::locus::worker::MAX_LIBRARIES;
use prima::mac::{Key, is_value};
use prima::{EntryRef, HomeId, b64};
use tokio::io::{AsyncReadExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Notify, mpsc};
use tokio::task::AbortHandle;

use super::homes::{Homes, Unheard, heard};
use super::http::{Chunked, read_head, write_answer};
use super::pool::Pool;
use super::runtime::Runtime;
use super::worker::SERVICE;
use crate::locus::builds::{
    BUILD, HEALTH, MAX_CHUNK_BYTES, MAX_INPUT_BYTES, MAX_REQUEST_BYTES, REQUEST, Unread, VERSION,
    bytes, entry, exact, pairing, path, positive, target, text, versioned, whole,
};
use crate::locus::http::{Broken, read_exactly};
use crate::locus::now_ms;
use crate::locus::pool::ROUTE;
use crate::ports::BuildClient;
use crate::{LocusClient, LocusEndpoint};

const CONTENT_TYPE: &str = "application/x-ndjson";
pub(crate) const MAX_SOURCE_FILES: usize = 512;
pub(crate) const MAX_LIBRARY_WIT_FILES: usize = 64;

/// The HTTP status a refusal is answered at when the build never began.
fn status(refusal: &BuildRefusal) -> u16 {
    match refusal {
        BuildRefusal::Malformed => 400,
        BuildRefusal::Unauthorized => 401,
        BuildRefusal::ProtocolMismatch => 409,
        BuildRefusal::Failed { .. } => 422,
        BuildRefusal::NoMemory => 423,
        BuildRefusal::Capacity => 429,
        BuildRefusal::Unavailable => 503,
        BuildRefusal::Timeout => 504,
        BuildRefusal::Memory => 507,
    }
}

/// Files, each by its path.
pub type Files = Vec<(String, Vec<u8>)>;

/// A library an order asks to have built in.
#[derive(Clone, PartialEq, Eq)]
pub struct Library {
    pub reference: EntryRef,
    pub digest: Digest,
    pub component: Vec<u8>,
    pub wit: Files,
}

/// An order the role let in.
#[derive(Clone, PartialEq, Eq)]
pub struct Ordered {
    /// The home that ordered it.
    pub home: HomeId,
    /// Whose it is, by the name that home knows them by.
    pub athanor: String,
    pub kind: EntryKind,
    /// When it is to be over, in Unix milliseconds, whatever its size.
    pub deadline: Integer,
    /// Whether what it depends on is to be resolved anew.
    pub resolve: bool,
    pub files: Files,
    pub libraries: Vec<Library>,
}

prima::lengths_only! {
    Library { component, wit }
    Ordered { files, libraries }
}

/// The files of a list, and what they add to `spans`.
fn files(
    listed: Option<&Value>,
    most: usize,
    named: impl Fn(&str) -> bool,
    spans: &mut usize,
) -> Result<Files, Unread> {
    let listed = listed.and_then(Value::as_list);
    let listed = listed.filter(|it| !it.is_empty());
    let listed = listed.ok_or(Unread::InvalidField)?;
    if listed.len() > most {
        return Err(Unread::TooMany);
    }
    // Every name is read before any file is.
    let (mut paths, mut encoded) = (Vec::new(), 0);
    for file in listed {
        let file = entry(file, &["path", "base64"])?;
        let path = path(file, "path")?;
        if paths.contains(&path) {
            return Err(Unread::DuplicatePath);
        }
        paths.push(path);
        encoded += text(file, "base64")?.len();
    }
    if !paths.iter().all(|path| named(path)) {
        return Err(Unread::InvalidField);
    }
    if encoded > MAX_INPUT_BYTES * 4 / 3 + 4 * most {
        return Err(Unread::TooLarge);
    }
    let mut files = Vec::new();
    for (path, file) in paths.into_iter().zip(listed) {
        let file = bytes(entry(file, &["path", "base64"])?, "base64")?;
        *spans += file.len();
        if *spans > MAX_INPUT_BYTES {
            return Err(Unread::TooLarge);
        }
        files.push((path.to_owned(), file));
    }
    Ok(files)
}

fn library(value: &Value, before: &[Library], spans: &mut usize) -> Result<Library, Unread> {
    let library = entry(value, &["reference", "digest", "wasm", "wit"])?;
    let reference = text(library, "reference")?;
    let read = EntryRef::parse(reference).ok().filter(|read| {
        let twice = before.iter().any(|it| it.reference == *read);
        let pinned = read.kind == EntryKind::Reagent && read.version().is_some();
        pinned && !twice && read.to_string() == reference
    });
    let reference = read.ok_or(Unread::InvalidField)?;
    let digest = Digest::parse(text(library, "digest")?).ok();
    let digest = digest.filter(|digest| before.iter().all(|it| it.digest != *digest));
    let digest = digest.ok_or(Unread::InvalidField)?;
    let component = bytes(library, "wasm")?;
    *spans += component.len();
    if *spans > MAX_INPUT_BYTES {
        return Err(Unread::TooLarge);
    }
    if Digest::of(&component) != digest {
        return Err(Unread::DigestMismatch);
    }
    let own = |path: &str| path.ends_with(".wit") && !path.contains('/');
    let wit = files(library.get("wit"), MAX_LIBRARY_WIT_FILES, own, spans)?;
    Ok(Library {
        reference,
        digest,
        component,
        wit,
    })
}

/// Reads the body of an order of `home`'s as strictly as the shipped role
/// does.
fn order(home: HomeId, body: &[u8]) -> Result<Ordered, Unread> {
    if body.len() > MAX_REQUEST_BYTES {
        return Err(Unread::TooLarge);
    }
    let mut members = versioned(body)?;
    let is_tincture = members.get("target_type").and_then(Value::as_text) == Some("tincture");
    // A tincture has none to have built in.
    let named = if is_tincture {
        None
    } else {
        members.remove("libraries")
    };
    exact(
        &members,
        &[
            "version",
            "athanor_id",
            "language",
            "target_type",
            "resolve",
            "deadline",
            "sources",
        ],
    )?;
    let athanor = text(&members, "athanor_id")?;
    if !is_value(athanor) {
        return Err(Unread::InvalidField);
    }
    let kind = pairing(&members)?;
    let resolve = members.get("resolve").and_then(Value::as_bool);
    let resolve = resolve.ok_or(Unread::InvalidField)?;
    let deadline = members.get("deadline").and_then(whole);
    let deadline = deadline.ok_or(Unread::InvalidField)?.clone();
    let mut spans = 0;
    let files = files(
        members.get("sources"),
        MAX_SOURCE_FILES,
        |_| true,
        &mut spans,
    )?;
    let mut libraries = Vec::new();
    if let Some(named) = named {
        let named = named.as_list().filter(|it| !it.is_empty());
        let named = named.ok_or(Unread::InvalidField)?;
        if named.len() as u64 > MAX_LIBRARIES {
            return Err(Unread::TooMany);
        }
        for value in named {
            let read = library(value, &libraries, &mut spans)?;
            libraries.push(read);
        }
    }
    Ok(Ordered {
        home,
        athanor: athanor.to_owned(),
        kind,
        deadline,
        resolve,
        files,
        libraries,
    })
}

/// What a header that verifies under the key `held` answers for its home says
/// beside the body it is over.
#[derive(Debug, PartialEq, Eq)]
struct Signed {
    home: HomeId,
    ts: u64,
    nonce: String,
}

fn verified(
    header: &str,
    now: u64,
    held: impl FnOnce(HomeId) -> Result<Key, Unheard>,
) -> Result<(Signed, Digest), Unheard> {
    let (home, read) = heard(&REQUEST, header, now, held)?;
    let (ts, nonce) = (read.integer(1)?, read.text(2)?.to_owned());
    Ok((Signed { home, ts, nonce }, read.body()))
}

/// What a request whose header is not taken is refused as, and why.
fn unheard(why: Unheard) -> (BuildRefusal, Value) {
    let why = match why {
        Unheard::Unverified(why) => why.name(),
        Unheard::UnknownHome => "unknown_home",
        Unheard::Unsaid => {
            let said = "nothing says what the home is known by";
            return (BuildRefusal::Unavailable, said.into());
        }
    };
    (BuildRefusal::Unauthorized, why.into())
}

/// What a request that does not read is refused as, and why.
fn unread(why: Unread, body: &[u8]) -> (BuildRefusal, Value) {
    if why != Unread::Version {
        let refused = BuildRefusal::Malformed;
        return (refused, "the request does not read".into());
    }
    // The version it was written at, where that is one.
    let read = json::read_carried(body, json::MAX_VALUES).ok();
    let client = read.as_ref().and_then(|it| it.get("version"));
    let client = client.filter(|it| positive(it).is_some());
    let client = client.cloned().unwrap_or(Value::Null);
    let versions = object([("builder", VERSION.into()), ("client", client)]);
    (BuildRefusal::ProtocolMismatch, versions)
}

/// A reason of the kind each refusal gives.
fn reason(refusal: &BuildRefusal) -> Value {
    match refusal {
        BuildRefusal::Failed { .. } => object([("status", 101.into())]),
        BuildRefusal::Malformed => "the request does not read".into(),
        BuildRefusal::Unauthorized => "bad_mac".into(),
        BuildRefusal::Capacity => object([("max", 2.into())]),
        BuildRefusal::Timeout => object([("budget_ms", 270_000.into())]),
        BuildRefusal::Memory => object([("limit_bytes", (1 << 30).into())]),
        BuildRefusal::NoMemory => object([
            ("free", 0.into()),
            ("mine", Value::List(Vec::new())),
            ("need", (800 << 20).into()),
            ("others_bytes", 0.into()),
        ]),
        BuildRefusal::Unavailable => "the toolchain is not installed in this image".into(),
        BuildRefusal::ProtocolMismatch => object([
            ("builder", (VERSION + 1).into()),
            ("client", VERSION.into()),
        ]),
    }
}

/// A line of an answer: `members` beside its version and its type.
fn line<const N: usize>(of: &str, members: [(&str, Value); N]) -> String {
    let Value::Object(mut line) = object(members) else {
        return String::new();
    };
    line.insert("type".to_owned(), of.into());
    line.insert("version".to_owned(), VERSION.into());
    json::write(&Value::Object(line))
}

fn refusal(refusal: &BuildRefusal, reason: Value) -> String {
    line(
        "refusal",
        [("class", refusal.word().into()), ("reason", reason)],
    )
}

fn said(stage: &str, message: &str) -> String {
    line(
        "progress",
        [("message", message.into()), ("stage", stage.into())],
    )
}

/// `files` as a build's lines carry them, the result that names them last.
fn made(kind: EntryKind, files: &[(String, Vec<u8>)]) -> Vec<String> {
    let mut lines = Vec::new();
    for (path, bytes) in files {
        for piece in bytes.chunks(MAX_CHUNK_BYTES) {
            let members = [
                ("bytes", b64::encode(piece).as_str().into()),
                ("path", path.as_str().into()),
                ("seq", (lines.len() as u64 + 1).into()),
            ];
            lines.push(line("output", members));
        }
    }
    let output = |(path, bytes): &(String, Vec<u8>)| {
        object([
            ("digest", Digest::of(bytes).to_string().as_str().into()),
            ("path", path.as_str().into()),
            ("size", (bytes.len() as u64).into()),
        ])
    };
    let (named, language) = target(kind).expect("the role builds it");
    let members = [
        ("language", language.into()),
        ("outputs", Value::List(files.iter().map(output).collect())),
        ("target_type", named.into()),
    ];
    lines.push(line("result", members));
    lines
}

enum End {
    Built(Files),
    Refused(BuildRefusal),
    Lines(Vec<String>),
    Cut,
    Silent,
}

/// How the role answers an order it let in.
pub struct Reply {
    said: Vec<String>,
    end: End,
}

impl Reply {
    const fn ends(end: End) -> Self {
        Self {
            said: Vec::new(),
            end,
        }
    }

    /// The build makes `files`.
    pub fn built(files: Files) -> Self {
        Self::ends(End::Built(files))
    }

    /// The build is refused, for a reason of that refusal's own kind. One
    /// that said something before had begun, and one that did not never did.
    pub fn refused(refusal: BuildRefusal) -> Self {
        Self::ends(End::Refused(refusal))
    }

    /// The answer is `lines`, whatever they are, and ends after them.
    pub fn lines(lines: Vec<String>) -> Self {
        Self::ends(End::Lines(lines))
    }

    /// The connection is gone within a line of a file.
    pub fn cut() -> Self {
        Self::ends(End::Cut)
    }

    /// Nothing more comes for as long as the home waits.
    pub fn silent() -> Self {
        Self::ends(End::Silent)
    }

    /// What the build says at `stage` before it ends so.
    pub fn saying(mut self, stage: &str, message: &str) -> Self {
        self.said.push(said(stage, message));
        self
    }
}

#[derive(Default)]
struct Script {
    replies: VecDeque<Reply>,
    /// What each header that verified presented, by its home.
    nonces: HashSet<(HomeId, String)>,
    lacks: Vec<&'static str>,
}

struct Shared {
    homes: Homes,
    pool: Pool,
    script: Mutex<Script>,
    ordered: mpsc::UnboundedSender<Ordered>,
    let_go: Notify,
}

impl Shared {
    fn script(&self) -> MutexGuard<'_, Script> {
        self.script.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Holds a request to build to what the role does, in its order: the
    /// header, that it is presented once, the body it is over, and then what
    /// that asks.
    fn admits(&self, header: Option<&str>, body: &[u8]) -> Result<Ordered, (BuildRefusal, Value)> {
        let unauthorized = |why: &str| (BuildRefusal::Unauthorized, why.into());
        let now = now_ms();
        let header = header.ok_or(unauthorized("malformed"))?;
        let held = |home| Ok(self.homes.known(home)?.root().builds_key());
        let (Signed { home, nonce, .. }, hash) = verified(header, now, held).map_err(unheard)?;
        if !self.script().nonces.insert((home, nonce)) {
            return Err(unauthorized("replayed"));
        }
        if hash != Digest::of(body) {
            return Err(unauthorized("bad_mac"));
        }
        let ordered = order(home, body).map_err(|why| unread(why, body))?;
        if ordered.deadline.as_u64().is_some_and(|it| it <= now) {
            let none_left = object([("budget_ms", 0.into())]);
            return Err((BuildRefusal::Timeout, none_left));
        }
        let is_lacking = |(_, language)| self.script().lacks.contains(&language);
        if target(ordered.kind).is_none_or(is_lacking) {
            let why = BuildRefusal::Unavailable;
            let reason = reason(&why);
            return Err((why, reason));
        }
        Ok(ordered)
    }

    /// What the role has to build with.
    fn health(&self) -> String {
        let lacks = &self.script().lacks;
        let toolchain = |language: &str, command: &str| {
            object([
                ("available", Value::Bool(!lacks.contains(&language))),
                ("command", command.into()),
                ("description", language.into()),
            ])
        };
        let toolchains = object([
            ("javascript", toolchain("javascript", "npm")),
            ("rust", toolchain("rust", "cargo")),
        ]);
        line("health", [("toolchains", toolchains)])
    }

    /// Answers the one request of a connection.
    async fn serve(&self, stream: TcpStream) -> Result<(), Broken> {
        let mut stream = BufReader::new(stream);
        let Some(head) = read_head(&mut stream).await? else {
            return Ok(());
        };
        let spans = head.body_bytes().filter(|it| *it <= MAX_REQUEST_BYTES);
        let body = read_exactly(&mut stream, spans.ok_or(Broken)?).await?;
        let refuse = |(why, reason): (BuildRefusal, Value)| (status(&why), refusal(&why, reason));
        let (status, line) = match (head.method.as_str(), head.path.as_str()) {
            ("POST", BUILD) => match self.admits(head.header(AUTH_HEADER), &body) {
                Ok(ordered) => return self.build(&mut stream, ordered).await,
                Err(refused) => refuse(refused),
            },
            ("POST", ROUTE) => {
                let (status, answer) = self.pool.answers(head.header(AUTH_HEADER), &body);
                let answer = answer.as_bytes();
                return write_answer(&mut stream, status, "application/json", answer).await;
            }
            ("POST", HEALTH) => {
                let read = versioned(&body).and_then(|it| exact(&it, &["version"]));
                match read {
                    Ok(()) => (200, self.health()),
                    Err(why) => refuse(unread(why, &body)),
                }
            }
            _ => refuse((BuildRefusal::Malformed, "no operation of the role".into())),
        };
        let line = format!("{line}\n");
        write_answer(&mut stream, status, CONTENT_TYPE, line.as_bytes()).await
    }

    /// Answers an order as the script says. One past it is refused, as by a
    /// role that has nothing to build with.
    async fn build(
        &self,
        stream: &mut BufReader<TcpStream>,
        ordered: Ordered,
    ) -> Result<(), Broken> {
        let kind = ordered.kind;
        let reply = self.script().replies.pop_front();
        let Reply { said, end } =
            reply.unwrap_or_else(|| Reply::refused(BuildRefusal::Unavailable));
        // Nobody may be waiting to hear of it.
        self.ordered.send(ordered).ok();
        if let (End::Refused(why), []) = (&end, said.as_slice()) {
            let line = format!("{}\n", refusal(why, reason(why)));
            return write_answer(stream, status(why), CONTENT_TYPE, line.as_bytes()).await;
        }
        let mut lines = Chunked::begin(stream, CONTENT_TYPE).await?;
        for line in &said {
            lines.piece(format!("{line}\n").as_bytes()).await?;
        }
        let rest = match end {
            End::Built(files) => made(kind, &files),
            End::Refused(why) => vec![refusal(&why, reason(&why))],
            End::Lines(lines) => lines,
            End::Cut => return lines.piece(br#"{"bytes":"AGFz"#).await,
            End::Silent => {
                // A home says nothing more on the connection: it ends when
                // the home lets go of it.
                stream.read_u8().await.ok();
                self.let_go.notify_one();
                return Ok(());
            }
        };
        for line in &rest {
            lines.piece(format!("{line}\n").as_bytes()).await?;
        }
        lines.end().await
    }
}

/// The builds role of a Locus, on a port of its own until it is dropped. It
/// answers the orders it lets in with its replies, in the order they were
/// given and whichever home's they are, and refuses every other request as the
/// shipped role refuses it.
pub struct BuildsRole {
    address: String,
    shared: Arc<Shared>,
    ordered: tokio::sync::Mutex<mpsc::UnboundedReceiver<Ordered>>,
    listens: AbortHandle,
}

impl BuildsRole {
    /// One that has the usual home.
    pub async fn start() -> Self {
        Self::of(Homes::default()).await
    }

    /// One that has these homes.
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    pub async fn of(homes: Homes) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap().to_string();
        let (orders, ordered) = mpsc::unbounded_channel();
        let shared = Arc::new(Shared {
            pool: Pool::builds(homes.clone()),
            homes,
            script: Mutex::default(),
            ordered: orders,
            let_go: Notify::new(),
        });
        let serving = shared.clone();
        let listens = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let serving = serving.clone();
                // A home that hung up is no fault of the role's.
                tokio::spawn(async move { serving.serve(stream).await.ok() });
            }
        });
        Self {
            address,
            shared,
            ordered: tokio::sync::Mutex::new(ordered),
            listens: listens.abort_handle(),
        }
    }

    /// Where it listens: a host and a port.
    pub fn address(&self) -> String {
        self.address.clone()
    }

    /// What it counted of its builds.
    pub fn pool(&self) -> &Pool {
        &self.shared.pool
    }

    /// The port the Compendium of `home` has its orders run through, on a
    /// Locus with this role and none that answers beside it. It signs with
    /// what the role knows the home by just now.
    pub fn client(&self, home: HomeId) -> Arc<BuildClient> {
        let endpoint = LocusEndpoint {
            dial: Arc::new(Runtime::nowhere()),
            service: SERVICE.to_owned(),
            root: self.shared.homes.root(home),
            builds: Some(self.address()),
            backends: None,
        };
        let locus = LocusClient::new(home, Some(endpoint));
        Arc::new(BuildClient::new(Arc::new(locus)))
    }

    /// Answers the next order nothing was said of yet with `reply`.
    pub fn replies(&self, reply: Reply) {
        self.shared.script().replies.push_back(reply);
    }

    /// From now on it has nothing to build `language` with.
    pub fn lacks(&self, language: &'static str) {
        self.shared.script().lacks.push(language);
    }

    /// The next order it let in, once it has.
    pub async fn ordered(&self) -> Option<Ordered> {
        self.ordered.lock().await.recv().await
    }

    /// Ends once a home has let go of an answer that was silent.
    pub async fn let_go(&self) {
        self.shared.let_go.notified().await;
    }
}

impl Drop for BuildsRole {
    fn drop(&mut self) {
        self.listens.abort();
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use compendium::BuildOrder;
    use prima::mac::Field;
    use prima::testkit::{Vectors, case_bytes, integer, unhex, vectors};
    use prima::{AthanorId, RunId, Secret};
    use serde_json::Value as Json;
    use serde_json::value::RawValue;

    use super::super::homes::home;
    use super::*;
    use crate::locus::builds;
    use crate::locus::builds::tests::{answers, given, named};

    fn wire() -> Vectors {
        vectors("locus_builds")
    }

    fn key(name: &str) -> Key {
        Secret::new(unhex(wire().section(name)).try_into().unwrap())
    }

    /// The name a header is refused by.
    fn named_so(why: Unheard) -> String {
        let (_, why) = unheard(why);
        why.as_text().unwrap().to_owned()
    }

    /// The files `listed` names, in the order of their paths.
    fn files_of(listed: &Json) -> Files {
        let listed = listed.as_object().unwrap();
        let bytes = |text: &Json| b64::decode(text.as_str().unwrap()).unwrap();
        let mut files: Files = listed
            .iter()
            .map(|(path, text)| (path.clone(), bytes(text)))
            .collect();
        files.sort_unstable();
        files
    }

    #[test]
    fn every_refusal_has_its_own_status() {
        let statuses = wire().section("statuses").as_object().unwrap();
        assert_eq!(statuses.len(), 9);
        for (word, at) in statuses {
            let refusal = BuildRefusal::of(word).unwrap();
            assert_eq!(u64::from(status(&refusal)), integer(at), "{word}");
            // Each is given with a reason its home reads.
            let line = super::refusal(&refusal, reason(&refusal));
            // One that does not take the home's word is to whoever ordered a
            // build as one that is not there.
            let told = match word.as_str() {
                "unauthorized" => "unavailable",
                word => word,
            };
            assert_eq!(answers(&line).unwrap_err().word(), told);
        }
    }

    #[test]
    fn a_header_that_does_not_verify_is_refused_by_its_reason() {
        let held = |_| Ok(key("request_key_hex"));
        for case in wire().cases("auth_rejected") {
            let (header, now) = (case["header"].as_str().unwrap(), integer(&case["now"]));
            let read = verified(header, now, held).map_err(named_so);
            // The header is held to first, and the body it is over after it.
            let read = read.and_then(|(_, hash)| {
                let body = case["body"].as_str().unwrap();
                (hash == Digest::of(body.as_bytes()))
                    .then_some(())
                    .ok_or("bad_mac".to_owned())
            });
            // `prima::mac` holds a MAC to its alphabet as it reads a header,
            // where the shipped role finds that no key makes such a one. It
            // is refused by both, each in a word of its own.
            let refused = match case["name"].as_str().unwrap() {
                "mac_not_base64url" => "malformed",
                _ => case["refusal"].as_str().unwrap(),
            };
            assert_eq!(read, Err(refused.to_owned()), "{case}");
        }
        for case in wire().cases("auth_accepted") {
            let (header, now) = (case["header"].as_str().unwrap(), integer(&case["now"]));
            let read = verified(header, now, held);
            let hash = Digest::of(case["body"].as_str().unwrap().as_bytes());
            let signed = Signed {
                home: HomeId::parse("abcdefghijklmnop").unwrap(),
                ts: integer(&case["ts"]),
                nonce: case["nonce"].as_str().unwrap().to_owned(),
            };
            assert_eq!(read, Ok((signed, hash)), "{case}");
        }
    }

    #[test]
    fn a_request_that_does_not_read_is_refused_as_the_role_refuses_it() {
        let mut seen = 0;
        for section in ["invalid_requests", "invalid_health_requests"] {
            for case in wire().cases(section) {
                // One is of a size alone, which nobody reads.
                let Some(body) = given(case) else {
                    let declared = integer(&case["declared_bytes"]);
                    assert!(declared > MAX_REQUEST_BYTES as u64);
                    assert_eq!(case["error"], "too_large");
                    continue;
                };
                let body = body.as_bytes();
                let read = if section == "invalid_requests" {
                    order(home(), body).map(drop)
                } else {
                    versioned(body).and_then(|it| exact(&it, &["version"]))
                };
                let name = &case["name"];
                let why = read.expect_err(&name.to_string());
                assert_eq!(named(why), case["error"], "{name}");
                let (refused, reason) = unread(why, body);
                assert_eq!(refused.word(), case["class"], "{name}");
                assert_eq!(u64::from(status(&refused)), integer(&case["status"]));
                if refused == BuildRefusal::ProtocolMismatch {
                    // The two versions are the whole reason. Any other is a
                    // sentence, which no home reads.
                    let line = super::refusal(&refused, reason);
                    assert_eq!(line, case["answer"], "{name}");
                }
                seen += 1;
            }
        }
        assert!(seen > 90, "{seen}");
        for also in wire().section("health_request")["also_read"]
            .as_array()
            .unwrap()
        {
            let read = versioned(also.as_str().unwrap().as_bytes());
            assert_eq!(read.and_then(|it| exact(&it, &["version"])), Ok(()));
        }
    }

    #[test]
    fn a_request_is_read_to_its_fields_and_written_as_it_was() {
        let (mut written, mut sums) = (Vec::new(), 0);
        // A deadline is of any size, and is held to as it is written.
        let raw = wire().raw_cases("request_reads");
        let deadlines = raw.iter().map(|case| {
            let fields: BTreeMap<String, Box<RawValue>> =
                serde_json::from_str(case["fields"].get()).unwrap();
            fields["deadline"].get().to_owned()
        });
        for (case, deadline) in wire().cases("request_reads").iter().zip(deadlines) {
            let (name, fields) = (case["name"].as_str().unwrap(), &case["fields"]);
            let body = given(case).unwrap();
            let read =
                order(home(), body.as_bytes()).unwrap_or_else(|why| panic!("{name}: {why:?}"));
            assert_eq!(read.athanor, fields["athanor_id"], "{name}");
            let (of, language) = target(read.kind).unwrap();
            assert_eq!((of, language), {
                let text = |name: &str| fields[name].as_str().unwrap();
                (text("target_type"), text("language"))
            });
            assert_eq!(read.deadline.as_str(), deadline, "{name}");
            assert_eq!(read.resolve, fields["resolve"], "{name}");
            let mut files = read.files.clone();
            files.sort_unstable();
            if let Some(listed) = fields.get("sources") {
                assert_eq!(files, files_of(listed), "{name}");
            } else {
                let mut all = Vec::new();
                for (path, bytes) in &files {
                    all.extend([path.as_bytes(), b"\0", bytes].concat());
                }
                assert_eq!(files.len() as u64, integer(&fields["sources_count"]));
                assert_eq!(Digest::of(&all).hex(), fields["sources_sha256"], "{name}");
                sums += 1;
            }
            let none = Vec::new();
            let libraries = fields.get("libraries").map(|it| it.as_array().unwrap());
            let libraries = libraries.unwrap_or(&none);
            assert_eq!(read.libraries.len(), libraries.len(), "{name}");
            for (library, fields) in read.libraries.iter().zip(libraries) {
                assert_eq!(library.reference.to_string(), fields["reference"]);
                assert_eq!(library.digest.to_string(), fields["digest"]);
                assert_eq!(library.component.len() as u64, integer(&fields["size"]));
                assert_eq!(library.wit, files_of(&fields["wit"]), "{name}");
            }

            // What a home writes of the same order is the same request.
            let library = |it: Library| {
                let below = ("deps/other/other.wit".to_owned(), Vec::new());
                compendium::Library {
                    entry: it.reference,
                    digest: it.digest,
                    component: it.component,
                    // Of a library's own dependencies nothing is sent.
                    wit: [it.wit, vec![below]].concat(),
                }
            };
            let again = BuildOrder {
                build: RunId::mint(1, [1; 10]),
                athanor: AthanorId::mint(1, [1; 10]),
                kind: read.kind,
                toolchain: language.to_owned(),
                sources: Digest::of(b""),
                files,
                libraries: read.libraries.into_iter().map(library).collect(),
            };
            let deadline = read.deadline.as_u64().unwrap_or_default();
            if builds::order(&read.athanor, &again, deadline) == Some(body) {
                written.push(name);
            }
        }
        assert_eq!(sums, 1);
        for whole in ["reagent", "tincture", "one_library", "two_libraries"] {
            assert!(written.contains(&whole), "{whole}: {written:?}");
        }
    }

    #[tokio::test]
    async fn a_request_is_let_in_once_in_time_and_as_it_was_signed() {
        let another = HomeId::mint([2; 10]);
        let homes = Homes::default();
        homes.has(another, [2; 32]);
        let role = BuildsRole::of(homes.clone()).await;
        let ordered = |deadline: u64| {
            let request = &wire().section("request")["fields"];
            let files = files_of(&request["sources"]);
            let order = BuildOrder {
                build: RunId::mint(1, [1; 10]),
                athanor: AthanorId::mint(1, [1; 10]),
                kind: EntryKind::Reagent,
                toolchain: "rust".to_owned(),
                sources: Digest::of(b""),
                files,
                libraries: Vec::new(),
            };
            builds::order("ath", &order, deadline).unwrap()
        };
        let by = |home: HomeId, key: &Key, nonce: &str, body: &str| {
            let home = Field::Text(home.as_str());
            let values = [home, Field::Integer(now_ms()), Field::Text(nonce)];
            REQUEST.sign(key, &values, body.as_bytes()).unwrap()
        };
        let own = homes.root(home()).builds_key();
        let signed = |nonce: &str, body: &str| by(home(), &own, nonce, body);
        let asked = |header: Option<&str>, body: &str| {
            let read = role.shared.admits(header, body.as_bytes()).map(drop);
            read.map_err(|(why, reason)| (why.word(), json::write(&reason)))
        };
        let body = ordered(now_ms() + 60_000);
        let first = signed("n_1", &body);
        assert_eq!(asked(Some(&first), &body), Ok(()));
        let unauthorized = |why: &str| Err(("unauthorized", format!("\"{why}\"")));
        assert_eq!(asked(Some(&first), &body), unauthorized("replayed"));
        assert_eq!(asked(None, &body), unauthorized("malformed"));
        // A header is spent by whatever comes behind it.
        let second = signed("n_2", &body);
        let other = format!("{body} ");
        assert_eq!(asked(Some(&second), &other), unauthorized("bad_mac"));
        assert_eq!(asked(Some(&second), &body), unauthorized("replayed"));
        // What one home said once another may say as well, by its own key and
        // no other home's.
        let others = homes.root(another).builds_key();
        assert_eq!(
            asked(Some(&by(another, &others, "n_1", &body)), &body),
            Ok(())
        );
        let as_another = by(another, &own, "n_4", &body);
        assert_eq!(asked(Some(&as_another), &body), unauthorized("bad_mac"));
        homes.says_nothing_of(another);
        let unsaid = asked(Some(&by(another, &others, "n_5", &body)), &body);
        assert_eq!(unsaid.unwrap_err().0, "unavailable");
        homes.forgets(another);
        let unknown = asked(Some(&by(another, &others, "n_5", &body)), &body);
        assert_eq!(unknown, unauthorized("unknown_home"));
        let late = ordered(now_ms());
        let refused = asked(Some(&signed("n_3", &late)), &late);
        assert_eq!(refused, Err(("timeout", r#"{"budget_ms":0}"#.to_owned())));
    }

    /// Each line the role writes is the one the wire has of the same.
    #[test]
    fn what_the_role_writes_is_the_wires_own() {
        let lines = wire().section("lines");
        let body = |of: &str| lines[of]["body"].as_str().unwrap();
        let progress = &lines["progress"];
        let text = |name: &str| progress[name].as_str().unwrap();
        assert_eq!(said(text("stage"), text("message")), body("progress"));
        let output = &lines["output"];
        let path = output["path"].as_str().unwrap().to_owned();
        let files = [(path, case_bytes(output, "bytes"))];
        assert_eq!(made(EntryKind::Reagent, &files)[0], body("output"));
        for stream in lines["streams"].as_array().unwrap() {
            if stream["name"] != "tincture" {
                continue;
            }
            let files = files_of(&stream["outputs"]);
            let written: Vec<Json> = made(EntryKind::Tincture, &files)
                .into_iter()
                .map(Json::from)
                .collect();
            assert_eq!(&written, stream["lines"].as_array().unwrap());
        }
        for refused in lines["refusals"].as_array().unwrap() {
            let why = BuildRefusal::of(refused["class"].as_str().unwrap()).unwrap();
            let reason = json::read(refused["reason"].to_string().as_bytes()).unwrap();
            assert_eq!(super::refusal(&why, reason), refused["body"]);
        }
    }

    /// A file longer than a line carries comes in as many as it takes, and
    /// one with nothing in it by its name alone.
    #[test]
    fn a_large_file_is_read_as_it_was_made() {
        let large: Vec<u8> = (0..MAX_CHUNK_BYTES * 2 + 1).map(|at| at as u8).collect();
        let files = vec![
            ("a.bin".to_owned(), large),
            ("b.txt".to_owned(), Vec::new()),
        ];
        let lines = made(EntryKind::Tincture, &files);
        assert_eq!(lines.len(), 4);
        let mut answer = builds::Answer::new(EntryKind::Tincture);
        let mut came = None;
        for line in lines {
            assert!(came.is_none());
            came = answer.line(line.as_bytes()).unwrap();
        }
        let made = came.unwrap().ok().unwrap();
        let read: Files = made
            .outputs
            .into_iter()
            .map(|it| (it.path, it.bytes))
            .collect();
        assert!(read == files);
    }
}
