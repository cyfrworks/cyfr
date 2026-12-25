// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home is told of itself when it starts: one JSON document, whole
//! and closed. A member it does not have, one that is missing and one that
//! contradicts another are refused by name, and nothing else says any of it:
//! no variable of the environment, no header and no call.

use std::collections::BTreeSet;
use std::fs::File;
use std::io::Read as _;
use std::net::{IpAddr, SocketAddr};
use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};

use opus::{EgressPolicy, LocusEndpoint};
use prima::HomeId;
use prima::digest::decode_hex;
use prima::identity::grammar::{Address, Home};
use prima::json::{self, Members, Value};
use prima::locus::envelope;
use prima::locus::worker::Root;
use prima::net::{self, Blocked, Reach, Verdict};
use prima::secret::Secret;

use crate::opening::Stop;

/// The one version of the document there is.
const VERSION: u64 = 1;
const MAX_BYTES: u64 = 256 * 1024;

/// The names a listener answers to, and where it listens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Loopback {
    pub(crate) bind: SocketAddr,
    pub(crate) hosts: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct HomeSocket {
    pub(crate) socket: PathBuf,
    pub(crate) hosts: Vec<String>,
}

/// One home's description. It is read once, whole, and nothing overrides a
/// field of it.
pub(crate) struct Description {
    pub(crate) home_id: HomeId,
    /// The home's own folder, which no other user reads.
    pub(crate) folder: PathBuf,
    /// The teller's socket.
    pub(crate) teller: PathBuf,
    /// The account directory's address.
    pub(crate) directory: Address,
    /// Who may vouch for that address beside the public authorities, each as
    /// PEM.
    pub(crate) directory_roots: Vec<String>,
    pub(crate) loopback: Option<Loopback>,
    pub(crate) home: Option<HomeSocket>,
    /// The folder of the screen's files. None for a home that shows none.
    pub(crate) prism: Option<PathBuf>,
    /// The release's seed folder. None for a home whose athanors begin empty.
    pub(crate) seed: Option<PathBuf>,
    /// Where Telegram's Bot API is, when it is not where Telegram has it.
    pub(crate) telegram_api: Option<String>,
    /// The hosts whose private addresses the operator lets requests reach.
    pub(crate) private_hosts: Vec<String>,
    /// The descriptor its supervisor hears it on.
    pub(crate) status_fd: Option<u32>,
    /// Where the home's Locus is. None for a home that runs nothing.
    pub(crate) locus: Option<LocusEndpoint>,
    /// Where the runners of that Locus call the home back.
    pub(crate) host_bind: Option<SocketAddr>,
}

fn refused(why: impl Into<String>) -> Stop {
    Stop::Refused(why.into())
}

/// The members of one object, each taken once. What is left at the end is
/// what it should not have.
struct Fields {
    /// The object's own name, with a dot, or nothing for the document's.
    of: &'static str,
    members: Members,
}

impl Fields {
    fn of(of: &'static str, value: Value) -> Result<Self, Stop> {
        match value {
            Value::Object(members) => Ok(Self { of, members }),
            _ => {
                let name = if of.is_empty() { "it" } else { of };
                let name = name.trim_end_matches('.');
                Err(refused(format!("the description: {name} is no object")))
            }
        }
    }

    fn wrong(&self, name: &str, why: &str) -> Stop {
        refused(format!("the description: {}{name} {why}", self.of))
    }

    /// The member `name` as `read` has it. What it holds is not repeated.
    fn may<T>(
        &mut self,
        name: &str,
        why: &str,
        read: impl FnOnce(Value) -> Option<T>,
    ) -> Result<Option<T>, Stop> {
        let Some(value) = self.members.remove(name) else {
            return Ok(None);
        };
        let read = read(value).ok_or_else(|| self.wrong(name, why))?;
        Ok(Some(read))
    }

    fn need<T>(
        &mut self,
        name: &str,
        why: &str,
        read: impl FnOnce(Value) -> Option<T>,
    ) -> Result<T, Stop> {
        let read = self.may(name, why, read)?;
        read.ok_or_else(|| self.wrong(name, "is missing"))
    }

    fn end(self) -> Result<(), Stop> {
        match self.members.names().next() {
            None => Ok(()),
            Some(name) => Err(self.wrong(name, "is not a member it has")),
        }
    }
}

fn text(value: Value) -> Option<String> {
    match value {
        Value::Text(text) if !text.is_empty() => Some(text),
        _ => None,
    }
}

fn texts(value: Value) -> Option<Vec<String>> {
    match value {
        Value::List(items) => items.into_iter().map(text).collect(),
        _ => None,
    }
}

/// A path from the root, with no step back in it.
fn path(value: Value) -> Option<PathBuf> {
    let path = PathBuf::from(text(value)?);
    let back = path.components().any(|it| it.as_os_str() == "..");
    (path.is_absolute() && !back).then_some(path)
}

fn socket_address(value: Value) -> Option<SocketAddr> {
    text(value)?.parse().ok()
}

/// A host's name as a browser says it: in lower case, with no port.
fn is_host(name: &str) -> bool {
    Home::parse(&format!("http://{name}")).is_some_and(|home| home.host() == name)
}

/// Whether `address` is this machine's alone or a private network's.
fn is_internal(address: IpAddr) -> bool {
    let reach = Reach {
        own: &[],
        private_host: true,
    };
    matches!(
        net::judge(address, reach),
        Verdict::Private | Verdict::Refused(Blocked::Loopback)
    )
}

/// One name at least, each a host's and none twice.
fn hosts(value: Value) -> Option<Vec<String>> {
    let hosts = texts(value)?;
    let each: BTreeSet<_> = hosts.iter().collect();
    let held = !hosts.is_empty() && each.len() == hosts.len();
    (held && hosts.iter().all(|host| is_host(host))).then_some(hosts)
}

const HOSTS: &str = "is not a list of host names, each once";
const PATH: &str = "is not a path from the root";
const ADDRESS: &str = "is not an address and a port";

/// Where the document is: a file, or a descriptor this process was started
/// with.
fn open(source: &str) -> Result<File, Stop> {
    let Some(number) = source.strip_prefix("fd:") else {
        let file = Path::new(source);
        let unread = |_| refused(format!("the description at {source} cannot be read"));
        let about = std::fs::symlink_metadata(file).map_err(unread)?;
        if !about.is_file() {
            return Err(refused(format!("the description at {source} is no file")));
        }
        return File::open(file).map_err(unread);
    };
    let number: u32 = number
        .parse()
        .map_err(|_| refused("--description is a path, or fd: and a number"))?;
    descriptor(number, File::options().read(true))
}

/// The descriptor `number`, opened anew: safe code has no other way to one
/// it was only handed, and none to close that one, which stays open for as
/// long as the process does. A pipe is its maker's own, so whoever starts
/// this as another user gives it to that user first.
pub(crate) fn descriptor(number: u32, how: &std::fs::OpenOptions) -> Result<File, Stop> {
    let opened = how.open(format!("/proc/self/fd/{number}"));
    opened.map_err(|why| {
        refused(match why.kind() {
            std::io::ErrorKind::PermissionDenied => {
                format!("descriptor {number} belongs to another user than the home's")
            }
            _ => format!("descriptor {number} cannot be opened"),
        })
    })
}

impl Description {
    /// The description `source` names: a path, or `fd:` and the number of a
    /// descriptor. It is read once.
    pub(crate) fn read(source: &str) -> Result<Self, Stop> {
        let file = open(source)?;
        let about = file
            .metadata()
            .map_err(|_| refused("the description cannot be read"))?;
        if !about.is_file() && !about.file_type().is_fifo() {
            return Err(refused("the description is no file and no pipe"));
        }
        // It may hold the secret this home's Locus knows it by, and nobody
        // rewrites what a home was told of itself.
        if about.is_file() && about.mode() & 0o7777 != 0o400 {
            let why = "the description's file is not its user's alone to read (0400)";
            return Err(refused(why));
        }
        // To its end: of a pipe there is nothing left to read afterwards, by
        // whichever descriptor.
        let mut bytes = Vec::new();
        let read = file.take(MAX_BYTES + 1).read_to_end(&mut bytes);
        read.map_err(|_| refused("the description cannot be read"))?;
        // Kept no longer than it takes to read it.
        let bytes = Secret::new(bytes);
        if bytes.expose_secret().len() as u64 > MAX_BYTES {
            return Err(refused("the description is too large"));
        }
        let description = Self::of(bytes.expose_secret())?;
        description.is_the_users_own()?;
        Ok(description)
    }

    /// What the document `bytes` says, held to itself.
    fn of(bytes: &[u8]) -> Result<Self, Stop> {
        // A member that is there twice does not read either.
        let document =
            json::read(bytes).map_err(|_| refused("the description is no JSON document"))?;
        let mut fields = Fields::of("", document)?;
        let version = |value: Value| value.as_integer().filter(|it| *it == VERSION);
        fields.need("version", "is not one this release reads", version)?;
        let home_id = |value| HomeId::parse(&text(value)?).ok();
        let home_id = fields.need("home_id", "is not a home's id", home_id)?;
        let folder = fields.need("folder", PATH, path)?;
        let teller = fields.need("teller", PATH, path)?;
        let directory = |value| Address::parse(&text(value)?);
        let directory = fields.need("directory", "is not an http or https address", directory)?;

        let listeners = fields.need("listeners", "is no object", Some)?;
        let mut listeners = Fields::of("listeners.", listeners)?;
        let loopback = listeners.may("loopback", "", Some)?.map(|value| {
            let mut fields = Fields::of("listeners.loopback.", value)?;
            let loopback = Loopback {
                bind: fields.need("bind", ADDRESS, socket_address)?,
                hosts: fields.need("hosts", HOSTS, hosts)?,
            };
            if !loopback.bind.ip().is_loopback() {
                return Err(fields.wrong("bind", "is not an address of this machine alone"));
            }
            fields.end().map(|()| loopback)
        });
        let loopback = loopback.transpose()?;
        let home = listeners.may("home", "", Some)?.map(|value| {
            let mut fields = Fields::of("listeners.home.", value)?;
            let home = HomeSocket {
                socket: fields.need("socket", PATH, path)?,
                hosts: fields.need("hosts", HOSTS, hosts)?,
            };
            fields.end().map(|()| home)
        });
        let home = home.transpose()?;
        listeners.end()?;
        match (&loopback, &home) {
            (None, None) => {
                return Err(refused("the description: listeners has none of them"));
            }
            (Some(loopback), Some(home)) => {
                let twice = loopback.hosts.iter().find(|host| home.hosts.contains(host));
                if let Some(host) = twice {
                    let why = format!("the description: {host} is served by two listeners");
                    return Err(refused(why));
                }
            }
            _ => {}
        }

        let private_hosts = |value| {
            let hosts = texts(value)?;
            hosts.iter().all(|host| is_host(host)).then_some(hosts)
        };
        let private_hosts = fields.may("private_hosts", HOSTS, private_hosts)?;
        let private_hosts = private_hosts.unwrap_or_default();
        let locus = fields.may("locus", "", Some)?;
        let locus = locus.map(|locus| endpoint(locus, &private_hosts));
        let (locus, host_bind) = locus.transpose()?.unzip();
        let status_fd = |value: Value| {
            let number = u32::try_from(value.as_integer()?).ok()?;
            // The first three are a process's own.
            (number > 2).then_some(number)
        };
        let description = Self {
            home_id,
            folder,
            teller,
            directory,
            directory_roots: fields
                .may("directory_roots", "is not a list of certificates", texts)?
                .unwrap_or_default(),
            loopback,
            home,
            prism: fields.may("prism", PATH, path)?,
            seed: fields.may("seed", PATH, path)?,
            telegram_api: fields.may("telegram_api", "is no address", text)?,
            private_hosts,
            status_fd: fields.may("status_fd", "is not a descriptor's number", status_fd)?,
            locus,
            host_bind,
        };
        fields.end()?;
        Ok(description)
    }

    /// Where the home's requests may go.
    pub(crate) fn egress(&self) -> EgressPolicy {
        match &self.locus {
            Some(locus) => locus.egress.clone(),
            None => EgressPolicy {
                private_hosts: self.private_hosts.clone(),
                own: Vec::new(),
            },
        }
    }

    /// Fails unless the home's folder is this user's, and nobody else's.
    fn is_the_users_own(&self) -> Result<(), Stop> {
        let wrong = |why: &str| refused(format!("the description: folder {why}"));
        let about = std::fs::symlink_metadata(&self.folder);
        let about = about.map_err(|_| wrong("is not there"))?;
        if !about.is_dir() {
            return Err(wrong("is no folder"));
        }
        if about.uid() != rustix::process::geteuid().as_raw() {
            return Err(wrong("belongs to another user"));
        }
        if about.mode() & 0o7777 != 0o700 {
            return Err(wrong("is not shut to every other user (0700)"));
        }
        Ok(())
    }
}

/// The home's Locus, and the address its runners call the home back at.
fn endpoint(value: Value, private_hosts: &[String]) -> Result<(LocusEndpoint, SocketAddr), Stop> {
    const URL: &str = "is not an http address";
    let mut fields = Fields::of("locus.", value)?;
    let url = |value| {
        let url = text(value)?;
        envelope::base_url(&url)?
            .starts_with("http://")
            .then_some(url)
    };
    let secret = |value: Value| {
        let secret = Secret::new(text(value)?);
        decode_hex::<32>(secret.expose_secret()).map(Secret::new)
    };
    let worker = fields.need("worker", URL, url)?;
    let service = fields.need("service", "is no name", text)?;
    let host_api = fields.need("host_api", URL, url)?;
    let host_bind = fields.need("host_bind", ADDRESS, socket_address)?;
    let root = Root::new(fields.need("secret", "is not 32 bytes in hex", secret)?);
    // Whoever reaches it is asked for its attempt's keys, and only the
    // island's own network has a reason to reach it.
    if !is_internal(host_bind.ip()) {
        return Err(fields.wrong("host_bind", "is not an address of a network of its own"));
    }
    fields.end()?;
    // What Locus and the home answer each other on is no run's to reach.
    let authority = worker.trim_start_matches("http://").trim_end_matches('/');
    let served = authority.parse::<SocketAddr>().map(|at| at.ip()).ok();
    let own = [Some(host_bind.ip()), served].into_iter().flatten();
    let egress = EgressPolicy {
        private_hosts: private_hosts.to_vec(),
        own: own.map(IpAddr::into).collect(),
    };
    let endpoint = LocusEndpoint {
        worker,
        service,
        host_api,
        root,
        egress,
    };
    Ok((endpoint, host_bind))
}

#[cfg(test)]
pub(crate) mod tests {
    use std::io::Write as _;
    use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt};

    use super::*;

    const HOME: &str = "abcdefghijklmnop";

    /// The least a home is told.
    pub(crate) fn least() -> serde_json::Value {
        serde_json::json!({
            "version": 1,
            "home_id": HOME,
            "folder": "/nowhere/home",
            "teller": "/nowhere/run/teller.sock",
            "directory": "https://accounts.example",
            "listeners": { "loopback": { "bind": "127.0.0.1:0", "hosts": ["localhost"] } },
        })
    }

    /// The description `text` is, wherever its folder may be.
    pub(crate) fn described(text: &serde_json::Value) -> Result<Description, Stop> {
        Description::of(text.to_string().as_bytes())
    }

    /// `least` with `member`, by its dotted path, as `value`, or without it.
    fn with(member: &str, value: Option<serde_json::Value>) -> serde_json::Value {
        let mut whole = least();
        let mut at = &mut whole;
        let mut steps = member.split('.').peekable();
        while let Some(step) = steps.next() {
            if steps.peek().is_none() {
                match value {
                    Some(value) => at[step] = value,
                    None => drop(at.as_object_mut().unwrap().remove(step)),
                }
                break;
            }
            at = &mut at[step];
        }
        whole
    }

    fn why(text: &serde_json::Value) -> String {
        match described(text) {
            Err(Stop::Refused(why)) => why,
            other => panic!("{:?}", other.map(drop)),
        }
    }

    fn locus() -> serde_json::Value {
        serde_json::json!({
            "worker": "http://127.0.0.1:4100", "service": "wrk_home",
            "host_api": "http://127.0.0.1:4001", "host_bind": "127.0.0.1:4001",
            "secret": "07".repeat(32),
        })
    }

    #[test]
    fn what_a_home_is_told_is_all_it_knows() {
        let least = described(&least()).ok().unwrap();
        assert_eq!(least.home_id.to_string(), HOME);
        assert_eq!(least.directory.as_str(), "https://accounts.example");
        assert!(least.home.is_none() && least.locus.is_none() && least.prism.is_none());
        assert!(least.status_fd.is_none() && least.egress().private_hosts.is_empty());

        let mut whole = with("directory", Some("http://127.0.0.1:4500/at".into()));
        for (member, value) in [
            ("directory_roots", serde_json::json!(["a certificate"])),
            ("prism", "/opt/cyfr/prism".into()),
            ("seed", "/opt/cyfr/seed".into()),
            ("telegram_api", "https://bots.example/".into()),
            (
                "private_hosts",
                serde_json::json!(["models.lan", "10.0.0.7"]),
            ),
            ("status_fd", 5.into()),
            ("locus", locus()),
        ] {
            whole[member] = value;
        }
        whole["listeners"]["home"] =
            serde_json::json!({ "socket": "/run/cyfr/http.sock", "hosts": ["home.example"] });
        let whole = described(&whole).ok().unwrap();
        assert_eq!(whole.status_fd, Some(5));
        assert_eq!(whole.home.as_ref().unwrap().hosts, ["home.example"]);
        assert_eq!(whole.egress().private_hosts, ["models.lan", "10.0.0.7"]);
        let own: Vec<_> = whole.egress().own.iter().map(ToString::to_string).collect();
        assert_eq!(own, ["127.0.0.1/32", "127.0.0.1/32"]);
        assert_eq!(whole.host_bind.unwrap().port(), 4001);
        assert_eq!(whole.locus.unwrap().service, "wrk_home");
    }

    #[test]
    fn what_does_not_read_is_refused_by_name() {
        use serde_json::Value::Null;
        let long = |n: usize| serde_json::Value::from("x".repeat(n));
        for (member, value) in [
            ("version", Some(2.into())),
            ("version", Some("1".into())),
            ("home_id", Some("HOME".into())),
            ("folder", Some("home".into())),
            ("folder", Some("/var/../etc".into())),
            ("teller", Some(Null)),
            ("directory", Some("accounts.example".into())),
            ("directory", Some("ftp://accounts.example".into())),
            ("directory", Some("https://accounts.example/?a".into())),
            ("listeners.loopback.bind", Some("0.0.0.0:4000".into())),
            ("listeners.loopback.bind", Some("192.0.2.1:4000".into())),
            ("listeners.loopback.bind", Some("localhost:4000".into())),
            ("listeners.loopback.hosts", Some(serde_json::json!([]))),
            (
                "listeners.loopback.hosts",
                Some(serde_json::json!(["localhost", "localhost"])),
            ),
            (
                "listeners.loopback.hosts",
                Some(serde_json::json!(["localhost:4000"])),
            ),
            (
                "listeners.loopback.hosts",
                Some(serde_json::json!(["LOCALHOST"])),
            ),
            ("directory_roots", Some("a certificate".into())),
            ("prism", Some("dist".into())),
            ("private_hosts", Some(serde_json::json!(["*.lan"]))),
            ("status_fd", Some(1.into())),
            ("status_fd", Some("5".into())),
            // What the document does not have at all.
            ("teller_dir", Some("/x".into())),
            ("listeners.proxy", Some(serde_json::json!({}))),
            ("listeners.loopback.tls", Some(true.into())),
            // And what it cannot be without.
            ("version", None),
            ("home_id", None),
            ("folder", None),
            ("teller", None),
            ("directory", None),
            ("listeners", None),
            ("listeners.loopback.bind", None),
            ("listeners.loopback.hosts", None),
        ] {
            let why = why(&with(member, value));
            assert!(
                why.starts_with(&format!("the description: {member} ")),
                "{why}"
            );
        }
        for (member, value) in [
            ("worker", Some("https://127.0.0.1:4100".into())),
            ("worker", Some("127.0.0.1:4100".into())),
            ("service", Some("".into())),
            ("host_api", None),
            ("host_bind", Some("0.0.0.0:4001".into())),
            ("host_bind", Some("93.184.215.14:4001".into())),
            ("secret", Some(long(64))),
            ("secret", Some("07".into())),
            ("secret", None),
            ("key", Some("07".into())),
        ] {
            let mut locus = locus();
            match value {
                Some(value) => locus[member] = value,
                None => drop(locus.as_object_mut().unwrap().remove(member)),
            }
            let why = why(&with("locus", Some(locus)));
            assert!(
                why.starts_with(&format!("the description: locus.{member} ")),
                "{why}"
            );
            // It names what is wrong and repeats none of it.
            assert!(!why.contains("07") && !why.contains("xx"), "{why}");
        }
        let none = with("listeners", Some(serde_json::json!({})));
        assert_eq!(why(&none), "the description: listeners has none of them");
        let mut twice = least();
        twice["listeners"]["home"] =
            serde_json::json!({ "socket": "/run/http.sock", "hosts": ["localhost"] });
        assert_eq!(
            why(&twice),
            "the description: localhost is served by two listeners"
        );
        for text in ["", "[]", "{", r#"{"version":1,"version":1}"#] {
            assert!(Description::of(text.as_bytes()).is_err(), "{text}");
        }
    }

    /// A folder of a test's own, gone when this is.
    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Self {
            let name = format!("cyfrd-description-{name}-{}", std::process::id());
            let folder = std::env::temp_dir().join(name);
            let made = std::fs::DirBuilder::new().mode(0o700).create(&folder);
            made.unwrap();
            Self(folder)
        }

        /// A description of a home in this folder's `home`, in a file.
        fn describes(&self, mode: u32) -> String {
            let mut whole = least();
            whole["folder"] = self.0.join("home").to_str().into();
            let path = self.0.join("home.json");
            let _ = std::fs::remove_file(&path);
            std::fs::write(&path, whole.to_string()).unwrap();
            // Whatever this process's own mask is.
            std::fs::set_permissions(&path, PermissionsExt::from_mode(mode)).unwrap();
            path.to_str().unwrap().to_owned()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_homes_folder_and_its_description_are_its_users_alone() {
        let scratch = Scratch::new("folder");
        let refused = |source: &str| match Description::read(source) {
            Err(Stop::Refused(why)) => why,
            other => panic!("{:?}", other.map(drop)),
        };
        let source = scratch.describes(0o400);
        assert!(refused(&source).ends_with("folder is not there"));
        let home = scratch.0.join("home");
        std::fs::write(&home, "").unwrap();
        assert!(refused(&source).ends_with("folder is no folder"));
        std::fs::remove_file(&home).unwrap();
        std::fs::create_dir(&home).unwrap();
        for mode in [0o755, 0o750, 0o1700, 0o500] {
            std::fs::set_permissions(&home, PermissionsExt::from_mode(mode)).unwrap();
            assert!(refused(&source).contains("0700"), "{mode:o}");
        }
        std::fs::set_permissions(&home, PermissionsExt::from_mode(0o700)).unwrap();
        assert!(Description::read(&source).is_ok());

        for mode in [0o600, 0o440, 0o404, 0o500, 0o4400] {
            assert!(
                refused(&scratch.describes(mode)).contains("0400"),
                "{mode:o}"
            );
        }
        assert!(refused("/nowhere/home.json").contains("cannot be read"));
        assert!(refused(scratch.0.to_str().unwrap()).contains("is no file"));
        assert!(refused("fd:x").contains("a number"));
        assert!(refused("fd:9999").contains("9999 cannot be opened"));
    }

    #[test]
    fn a_description_is_read_from_a_descriptor_it_was_handed() {
        use std::os::fd::AsRawFd as _;
        let scratch = Scratch::new("descriptor");
        let made = std::fs::DirBuilder::new()
            .mode(0o700)
            .create(scratch.0.join("home"));
        made.unwrap();
        let path = scratch.describes(0o400);
        let (mut read, mut write) = std::io::pipe().unwrap();
        write.write_all(&std::fs::read(&path).unwrap()).unwrap();
        drop(write);
        let source = format!("fd:{}", read.as_raw_fd());
        assert!(Description::read(&source).is_ok());
        // There is nothing more in it, for whoever still holds it.
        assert_eq!(read.read(&mut [0; 1]).unwrap(), 0);
        assert!(Description::read(&source).is_err());
        let file = File::open(&path).unwrap();
        assert!(Description::read(&format!("fd:{}", file.as_raw_fd())).is_ok());
        // A file is held to its mode however it is handed over.
        let file = File::open(scratch.describes(0o600)).unwrap();
        assert!(Description::read(&format!("fd:{}", file.as_raw_fd())).is_err());
    }
}
