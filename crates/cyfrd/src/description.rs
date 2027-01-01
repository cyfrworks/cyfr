// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home is told of itself when it starts: one JSON document, whole
//! and closed. A member it does not have, one that is missing and one that
//! contradicts another are refused by name, and nothing else says any of it:
//! no variable of the environment, no header and no call.

use std::collections::BTreeSet;
use std::fs::File;
use std::io::Read as _;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::ops::RangeInclusive;
use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};

use arca::Replica;
use opus::EgressPolicy;
use prima::digest::decode_hex;
use prima::identity::grammar::{Address, Home};
use prima::json::{self, Members, Value};
use prima::link::LinkSecret;
use prima::locus::worker::Root;
use prima::net::{self, Blocked, Leads, Reach, Verdict, leads};
use prima::secret::Secret;
use prima::{HomeId, Ingress};
use rustls::pki_types::CertificateDer;
use rustls::pki_types::pem::PemObject as _;
use sanctum::{Freshness, Opened};

use crate::opening::{Outside, Stop};

/// The one version of the document there is.
pub(crate) const VERSION: u64 = 1;
pub(crate) const MAX_BYTES: u64 = 256 * 1024;

/// Where a listener listens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum At {
    Address(SocketAddr),
    /// A socket that the home makes there.
    Socket(PathBuf),
    /// A socket that whoever started the home made, and listens at for it:
    /// the number of the descriptor it was handed over as.
    Given(u32),
}

/// One way in, and the names the home answers to on it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Listener {
    pub(crate) ingress: Ingress,
    pub(crate) at: At,
    pub(crate) hosts: Vec<String>,
}

/// Where the bytes of a home's blobs are.
pub(crate) enum Blobs {
    Folder(PathBuf),
    Bucket(
        #[cfg_attr(
            not(test),
            expect(
                dead_code,
                reason = "this release opens no home whose blobs are in one"
            )
        )]
        Bucket,
    ),
}

/// A bucket of an object store, and the machine's key to it.
#[cfg_attr(
    not(test),
    expect(
        dead_code,
        reason = "this release opens no home whose blobs are in one"
    )
)]
pub(crate) struct Bucket {
    pub(crate) name: String,
    pub(crate) region: String,
    /// None for the region's own at AWS.
    pub(crate) endpoint: Option<Home>,
    /// What every object's name begins with.
    pub(crate) prefix: Option<String>,
    /// Whether the bucket is in the path of a request and not in its host.
    pub(crate) path_style: bool,
    pub(crate) access_key_id: String,
    pub(crate) secret_access_key: Secret<String>,
}

/// How much there may be at once.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Limits {
    /// The most connections of one listener.
    pub(crate) connections: usize,
    /// The most of them that are one peer's.
    pub(crate) of_a_peer: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            connections: 1_024,
            of_a_peer: 512,
        }
    }
}

/// The most either may be said to be.
const MAX_CONNECTIONS: usize = 65_536;

/// One home's description. It is read once, whole, and nothing overrides a
/// field of it.
pub(crate) struct Description {
    /// Its path, as it was named. None for one that came by a descriptor, which
    /// nobody else reads.
    pub(crate) path: Option<String>,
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
    /// How often that is asked for an account's log, and how long the keys it
    /// last said are believed while it does not answer.
    pub(crate) freshness: Freshness,
    /// Who may vouch for a chat platform's socket beside the public
    /// authorities, each as PEM. They vouch for nothing else.
    pub(crate) chat_socket_roots: Vec<String>,
    /// One at least, and none twice.
    pub(crate) listeners: Vec<Listener>,
    /// What the link service opens its channel with. None for a home that has
    /// no tunnel.
    pub(crate) link_secret: Option<LinkSecret>,
    /// The ways to the home that are open.
    pub(crate) ways: Opened,
    /// Who the proxy's listener lets in. Empty for a home that has none.
    pub(crate) trusted_proxies: Vec<IpAddr>,
    /// None for the home's own folder.
    pub(crate) blobs: Option<Blobs>,
    /// By what the home is claimed in the object storage it is kept in as well.
    /// None for one that is kept here alone.
    pub(crate) replica: Option<Replica>,
    /// The socket of whoever hosts the home and keeps how far it has come. None
    /// for one whose teller does.
    pub(crate) witness: Option<PathBuf>,
    /// The socket at which whoever hosts the home gives it a place on a node that
    /// runs virtual machines. None for one that has its own Locus alone.
    pub(crate) place: Option<PathBuf>,
    pub(crate) limits: Limits,
    /// The folder of the screen's files. None for a home that shows none.
    pub(crate) prism: Option<PathBuf>,
    /// The release's seed folder. None for a home whose athanors begin empty.
    pub(crate) seed: Option<PathBuf>,
    /// Where Telegram's Bot API, Discord's API and its Gateway, and
    /// WhatsApp's Graph API are, each when it is not where its platform has
    /// it.
    pub(crate) telegram_api: Option<String>,
    pub(crate) discord_api: Option<String>,
    pub(crate) discord_gateway: Option<String>,
    pub(crate) whatsapp_api: Option<String>,
    /// Where the home's requests may go.
    pub(crate) egress: EgressPolicy,
    /// The descriptor its supervisor hears it on.
    pub(crate) status_fd: Option<u32>,
    /// The home's Locus. None for a home that runs nothing.
    pub(crate) locus: Option<Locus>,
}

/// Where a home's Locus is, each role of it at a host and a port, and what the
/// two know each other by.
pub(crate) struct Locus {
    /// Where its runtime listens.
    pub(crate) address: String,
    pub(crate) service: String,
    /// The file that says whom the home takes for it.
    pub(crate) identities: PathBuf,
    pub(crate) root: Root,
    pub(crate) builds: Option<String>,
    pub(crate) backends: Option<String>,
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

/// A path from the root, with no step back in it and nothing that no path
/// has.
fn path(value: Value) -> Option<PathBuf> {
    let path = PathBuf::from(text(value).filter(|it| !it.contains('\0'))?);
    let back = path.components().any(|it| it.as_os_str() == "..");
    (path.is_absolute() && !back).then_some(path)
}

/// The most bytes the path of a socket spans: the kernel keeps 108, the NUL
/// at its end among them.
pub(crate) const MAX_SOCKET_PATH_BYTES: usize = 107;

fn socket_path(value: Value) -> Option<PathBuf> {
    path(value).filter(|it| it.as_os_str().len() <= MAX_SOCKET_PATH_BYTES)
}

fn socket_address(value: Value) -> Option<SocketAddr> {
    text(value)?.parse().ok()
}

/// Where something listens, by its name or its address, and nothing more: no
/// scheme before it, nobody it is asked as, and no path after it.
pub(crate) fn host_and_port(value: Value) -> Option<String> {
    let text = text(value)?;
    let (host, port) = text.rsplit_once(':')?;
    let is_port =
        port.bytes().all(|b| b.is_ascii_digit()) && port.parse::<u16>().is_ok_and(|port| port > 0);
    let is_named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    let is_host = match host.strip_prefix('[') {
        Some(rest) => {
            let inside = rest.strip_suffix(']')?;
            inside.parse::<Ipv6Addr>().is_ok()
        }
        None => !host.is_empty() && host.bytes().all(is_named),
    };
    (is_host && is_port).then_some(text)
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

/// One address at least, each of a machine on a network of its own and none
/// twice. A proxy that is on none reaches the home by no such network.
fn proxies(value: Value) -> Option<Vec<IpAddr>> {
    let one = |text: String| text.parse().ok().filter(|it: &IpAddr| is_internal(*it));
    let proxies: Option<Vec<IpAddr>> = texts(value)?.into_iter().map(one).collect();
    let proxies = proxies?;
    let each: BTreeSet<_> = proxies.iter().map(IpAddr::to_canonical).collect();
    (!proxies.is_empty() && each.len() == proxies.len()).then_some(proxies)
}

/// The number of a descriptor. The first three are a process's own.
fn descriptor_number(value: Value) -> Option<u32> {
    let number = u32::try_from(value.as_integer()?).ok()?;
    (number > 2 && i32::try_from(number).is_ok()).then_some(number)
}

const HOSTS: &str = "is not a list of host names, each once";
const HOST: &str = "is not a list of the one name the home has there";
const ROOTS: &str = "is not a list of certificates";
const PATH: &str = "is not a path from the root";
const SOCKET: &str = "is not a path from the root, of 107 bytes at the most";
const ADDRESS: &str = "is not an address and a port";
const DESCRIPTOR: &str = "is not a descriptor's number";
const HOST_AND_PORT: &str = "is not a host and a port";

/// Certificates in PEM, one at least in each.
fn roots(value: Value) -> Option<Vec<String>> {
    let is_one = |pem: &String| {
        let mut each = CertificateDer::pem_slice_iter(pem.as_bytes()).peekable();
        each.peek().is_some() && each.all(|root| root.is_ok())
    };
    texts(value).filter(|roots| roots.iter().all(is_one))
}

/// Where the document is: a file, or a descriptor this process was started
/// with, which has its number.
fn open(source: &str) -> Result<(File, Option<u32>), Stop> {
    let Some(number) = source.strip_prefix("fd:") else {
        let file = Path::new(source);
        let unread = |_| refused(format!("the description at {source} cannot be read"));
        let about = std::fs::symlink_metadata(file).map_err(unread)?;
        if !about.is_file() {
            return Err(refused(format!("the description at {source} is no file")));
        }
        return File::open(file).map(|file| (file, None)).map_err(unread);
    };
    let number: u32 = number
        .parse()
        .map_err(|_| refused("--description is a path, or fd: and a number"))?;
    // Read to its end, a pipe this process could write to would have none.
    is_alone(number, End::Read)?;
    Ok((descriptor(number, End::Read)?, Some(number)))
}

/// Which end of a pipe a descriptor is to be.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum End {
    Read,
    Written,
}

/// Fails if another descriptor of this process is the other end of the pipe
/// that `number` is the end `end` of, whatever it was handed over for. A
/// second one of the same end does no harm.
pub(crate) fn is_alone(number: u32, end: End) -> Result<(), Stop> {
    let all = Path::new("/proc/self/fd");
    let pipe = |at: &Path| {
        let about = std::fs::metadata(at).ok()?;
        let is_pipe = about.file_type().is_fifo();
        is_pipe.then(|| (about.dev(), about.ino()))
    };
    let its = all.join(number.to_string());
    let Some(own) = pipe(&its) else {
        return Ok(());
    };
    let other = match end {
        End::Read => 0o200,
        End::Written => 0o400,
    };
    let unlisted = |_| refused("the descriptors this was started with cannot be looked at");
    for one in std::fs::read_dir(all).map_err(unlisted)? {
        let at = one.map_err(unlisted)?.path();
        let open_for = std::fs::symlink_metadata(&at).map_or(0, |about| about.mode());
        if at != its && open_for & other != 0 && pipe(&at) == Some(own) {
            let name = at.file_name().unwrap_or_default().display();
            let why = format!("descriptor {number} is of a pipe whose other end is {name}");
            return Err(refused(why));
        }
    }
    Ok(())
}

/// The descriptor `number`, opened anew: safe code has no other way to one
/// it was only handed, and none to close that one, which stays open for as
/// long as the process does. A pipe is its maker's own, so whoever starts
/// this as another user gives it to that user first.
///
/// One of a pipe's other end, or of both, is refused: for as long as this
/// process has it, the pipe never ends for whoever waits for that.
pub(crate) fn descriptor(number: u32, end: End) -> Result<File, Stop> {
    let at = format!("/proc/self/fd/{number}");
    let unopened = |why: std::io::Error| {
        refused(match why.kind() {
            std::io::ErrorKind::PermissionDenied => {
                format!("descriptor {number} belongs to another user than the home's")
            }
            _ => format!("descriptor {number} cannot be opened"),
        })
    };
    // What it is open for is what the link to it may be used for.
    let open_for = std::fs::symlink_metadata(&at).map_err(unopened)?.mode() & 0o600;
    let is_pipe = std::fs::metadata(&at).is_ok_and(|about| about.file_type().is_fifo());
    let (used_for, said) = match end {
        End::Read => (0o400, "read from"),
        End::Written => (0o200, "written to"),
    };
    if is_pipe && open_for != used_for {
        let why = format!("descriptor {number} is not the end of a pipe that is {said}");
        return Err(refused(why));
    }
    let mut how = File::options();
    how.read(end == End::Read).write(end == End::Written);
    how.open(&at).map_err(unopened)
}

impl Description {
    /// Who keeps what is known of the home outside its file.
    pub(crate) fn outside(&self) -> Outside {
        Outside {
            teller: self.teller.clone(),
            witness: self.witness.clone(),
        }
    }

    /// The description `source` names: a path, or `fd:` and the number of a
    /// descriptor. It is read once.
    pub(crate) fn read(source: &str) -> Result<Self, Stop> {
        let (file, number) = open(source)?;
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
        let mut description = Self::of(bytes.expose_secret(), number)?;
        description.is_the_users_own()?;
        description.path = number.is_none().then(|| source.to_owned());
        Ok(description)
    }

    /// What the document `bytes` says, held to itself and to the number of
    /// the descriptor it came by, if it came by one.
    fn of(bytes: &[u8], by: Option<u32>) -> Result<Self, Stop> {
        // A member that is there twice does not read either.
        let document =
            json::read(bytes).map_err(|_| refused("the description is no JSON document"))?;
        let mut fields = Fields::of("", document)?;
        let version = |value: Value| value.as_integer().filter(|it| *it == VERSION);
        fields.need("version", "is not one this release reads", version)?;
        let home_id = |value| HomeId::parse(&text(value)?).ok();
        let home_id = fields.need("home_id", "is not a home's id", home_id)?;
        let folder = fields.need("folder", PATH, path)?;
        let teller = fields.need("teller", SOCKET, socket_path)?;
        let directory = |value| Address::parse(&text(value)?);
        let directory = fields.need("directory", "is not an http or https address", directory)?;

        let (listeners, link_secret) = listeners(fields.need("listeners", "", Some)?)?;
        let by_link = link_secret.is_some().then(|| directory.home());
        let mut ways = ways(fields.may("ways", "", Some)?, by_link)?;
        ways.names = listeners.iter().flat_map(|it| it.hosts.clone()).collect();
        let is_proxy = |it: &Listener| it.ingress == Ingress::Proxy;
        let trusted = "is not a list of addresses of a network of its own, each once";
        let trusted = fields.may("trusted_proxies", trusted, proxies)?;
        let is_proxied = listeners.iter().any(is_proxy);
        if is_proxied != trusted.is_some() {
            let why = if is_proxied {
                "is missing: a proxy is listened for, and none is trusted"
            } else {
                "is for a proxy, and none is listened for"
            };
            return Err(fields.wrong("trusted_proxies", why));
        }

        let private_hosts = |value| {
            let hosts = texts(value)?;
            hosts.iter().all(|host| is_host(host)).then_some(hosts)
        };
        let private_hosts = fields.may("private_hosts", HOSTS, private_hosts)?;
        let locus = fields.may("locus", "", Some)?.map(locus).transpose()?;
        let own: BTreeSet<_> = locus.iter().flat_map(served).collect();
        let egress = EgressPolicy {
            private_hosts: private_hosts.unwrap_or_default(),
            own: own.into_iter().map(IpAddr::into).collect(),
        };
        let freshness = freshness(&mut fields)?;
        let blobs = fields.may("blobs", "", Some)?.map(blobs).transpose()?;
        let replica = fields.may("replica", "", Some)?.map(replica).transpose()?;
        let witness = fields.may("witness", SOCKET, socket_path)?;
        let place = fields.may("place", SOCKET, socket_path)?;
        let limits = fields.may("limits", "", Some)?.map(limits).transpose()?;
        let status_fd = fields.may("status_fd", DESCRIPTOR, descriptor_number)?;
        let mut places = vec![("teller".to_owned(), At::Socket(teller.clone()))];
        places.extend(by.map(|number| ("--description".to_owned(), At::Given(number))));
        let relay = replica.iter().map(|it| At::Socket(it.socket.clone()));
        places.extend(relay.map(|at| ("replica.socket".to_owned(), at)));
        let keeps = witness.iter().map(|it| At::Socket(it.clone()));
        places.extend(keeps.map(|at| ("witness".to_owned(), at)));
        let asked = place.iter().map(|it| At::Socket(it.clone()));
        places.extend(asked.map(|at| ("place".to_owned(), at)));
        places.extend(listeners.iter().map(|it| (it.member(), it.at.clone())));
        places.extend(status_fd.map(|number| ("status_fd".to_owned(), At::Given(number))));
        apart(&places)?;
        let description = Self {
            path: None,
            home_id,
            folder,
            teller,
            directory,
            directory_roots: fields
                .may("directory_roots", ROOTS, roots)?
                .unwrap_or_default(),
            freshness,
            chat_socket_roots: fields
                .may("chat_socket_roots", ROOTS, roots)?
                .unwrap_or_default(),
            listeners,
            link_secret,
            ways,
            trusted_proxies: trusted.unwrap_or_default(),
            blobs,
            replica,
            witness,
            place,
            limits: limits.unwrap_or_default(),
            prism: fields.may("prism", PATH, path)?,
            seed: fields.may("seed", PATH, path)?,
            telegram_api: fields.may("telegram_api", "is no address", text)?,
            discord_api: fields.may("discord_api", "is no address", text)?,
            discord_gateway: fields.may("discord_gateway", "is no address", text)?,
            whatsapp_api: fields.may("whatsapp_api", "is no address", text)?,
            egress,
            status_fd,
            locus,
        };
        fields.end()?;
        Ok(description)
    }

    /// The home's own socket, for its user alone, beside the teller's.
    pub(crate) fn admin(&self) -> PathBuf {
        self.teller.with_file_name("admin.sock")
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

/// What the listener that lets people in by `ingress` is called.
pub(crate) fn name_of(ingress: Ingress) -> &'static str {
    match ingress {
        Ingress::Loopback => "loopback",
        Ingress::Proxy => "proxy",
        Ingress::Tunnel => "tunnel",
        Ingress::HomeSocket => "home",
    }
}

impl Listener {
    /// The member that says where it is.
    pub(crate) fn member(&self) -> String {
        let at = match self.at {
            At::Address(_) => "bind",
            At::Socket(_) => "socket",
            At::Given(_) => "fd",
        };
        format!("listeners.{}.{at}", name_of(self.ingress))
    }
}

/// Every listener there is, one at least, and the tunnel's secret.
fn listeners(value: Value) -> Result<(Vec<Listener>, Option<LinkSecret>), Stop> {
    let mut fields = Fields::of("listeners.", value)?;
    let mut all: Vec<Listener> = Vec::new();
    let mut link_secret = None;
    for (of, ingress) in [
        ("listeners.loopback.", Ingress::Loopback),
        ("listeners.proxy.", Ingress::Proxy),
        ("listeners.tunnel.", Ingress::Tunnel),
        ("listeners.home.", Ingress::HomeSocket),
    ] {
        let Some(value) = fields.may(name_of(ingress), "", Some)? else {
            continue;
        };
        let mut fields = Fields::of(of, value)?;
        let at = match ingress {
            Ingress::Loopback | Ingress::Proxy => {
                let bind = fields.need("bind", ADDRESS, socket_address)?;
                // What is said there is said in the clear.
                if ingress == Ingress::Loopback && !bind.ip().is_loopback() {
                    return Err(fields.wrong("bind", "is not an address of this machine alone"));
                }
                if !is_internal(bind.ip()) {
                    let why = "is not an address of a network of its own";
                    return Err(fields.wrong("bind", why));
                }
                At::Address(bind)
            }
            Ingress::Tunnel => {
                let secret = |value| LinkSecret::parse(&text(value)?);
                let why = "is not 64 lowercase hexadecimal digits";
                link_secret = Some(fields.need("secret", why, secret)?);
                At::Socket(fields.need("socket", SOCKET, socket_path)?)
            }
            Ingress::HomeSocket => {
                let given = fields.may("fd", DESCRIPTOR, descriptor_number)?;
                match (fields.may("socket", SOCKET, socket_path)?, given) {
                    (Some(path), None) => At::Socket(path),
                    (None, Some(number)) => At::Given(number),
                    (Some(_), Some(_)) => return Err(fields.wrong("fd", "is beside a socket")),
                    (None, None) => {
                        return Err(fields.wrong("socket", "is missing, and so is fd"));
                    }
                }
            }
        };
        // Whoever is at the home's socket has one name for each home.
        let (most, why) = match ingress {
            Ingress::HomeSocket => (1, HOST),
            _ => (usize::MAX, HOSTS),
        };
        // By its link the home has a name of its own, which it knows itself.
        let hosts = |value| hosts(value).filter(|hosts| hosts.len() <= most);
        let hosts = match ingress {
            Ingress::Tunnel => Vec::new(),
            _ => fields.need("hosts", why, hosts)?,
        };
        fields.end()?;
        let served = all.iter().flat_map(|other| &other.hosts);
        if let Some(host) = served.into_iter().find(|host| hosts.contains(host)) {
            let why = format!("the description: listeners has two that serve {host}");
            return Err(refused(why));
        }
        all.push(Listener { ingress, at, hosts });
    }
    fields.end()?;
    if all.is_empty() {
        return Err(refused("the description: listeners has none of them"));
    }
    Ok((all, link_secret))
}

/// Where a browser opens the home, as its devices and whoever is invited are told,
/// and by whose directory the link is handed out that the app comes by.
fn ways(value: Option<Value>, app: Option<Home>) -> Result<Opened, Stop> {
    let mut opened = Opened {
        app,
        ..Opened::default()
    };
    let Some(value) = value else {
        return Ok(opened);
    };
    const ABROAD: &str = "is not an https address of another computer than whoever asks";
    let abroad = |value| {
        let home = Home::parse(&text(value)?)?;
        let is_way = home.as_str().starts_with("https://") && leads(home.host()) != Leads::Nowhere;
        is_way.then_some(home)
    };
    let mut fields = Fields::of("ways.", value)?;
    opened.browser = fields.may("browser", ABROAD, abroad)?;
    opened.network = fields.may("network", ABROAD, abroad)?;
    fields.end()?;
    Ok(opened)
}

/// Fails if two of `places`, each with the member that names it, are one.
/// The later would find the earlier there, or take its place.
fn apart(places: &[(String, At)]) -> Result<(), Stop> {
    for (nth, (name, at)) in places.iter().enumerate() {
        // Whichever port is free is another each time.
        let any = matches!(at, At::Address(bind) if bind.port() == 0);
        let same = places.iter().take(nth).find(|(_, other)| other == at);
        if let Some((other, _)) = same.filter(|_| !any) {
            return Err(refused(format!(
                "the description: {name} is where {other} is"
            )));
        }
    }
    Ok(())
}

fn blobs(value: Value) -> Result<Blobs, Stop> {
    let mut fields = Fields::of("blobs.", value)?;
    let folder = fields.may("path", PATH, path)?;
    let bucket = fields.may("s3", "", Some)?.map(bucket).transpose()?;
    fields.end()?;
    match (folder, bucket) {
        (Some(folder), None) => Ok(Blobs::Folder(folder)),
        (None, Some(bucket)) => Ok(Blobs::Bucket(bucket)),
        (Some(_), Some(_)) => Err(refused("the description: blobs has two places")),
        (None, None) => Err(refused("the description: blobs has no place")),
    }
}

fn bucket(value: Value) -> Result<Bucket, Stop> {
    let mut fields = Fields::of("blobs.s3.", value)?;
    let name = |value| text(value).filter(|it| (3..=63).contains(&it.len()) && is_host(it));
    let region = |value| text(value).filter(|it| !it.contains('.') && is_host(it));
    let endpoint = |value| Home::parse(&text(value)?);
    let prefix = |value| {
        let is_part = |part: &str| !["", ".", ".."].contains(&part);
        let held = |it: &String| it.split('/').all(is_part) && !it.contains(char::is_control);
        text(value).filter(held)
    };
    let is_key = |it: &String| it.bytes().all(|b| b.is_ascii_graphic());
    let secret = |value| {
        let secret = Secret::new(text(value)?);
        is_key(secret.expose_secret()).then_some(secret)
    };
    let bucket = Bucket {
        name: fields.need("bucket", "is not a bucket's name", name)?,
        region: fields.need("region", "is not a region's name", region)?,
        endpoint: fields.may("endpoint", "is not an http or https origin", endpoint)?,
        prefix: fields.may("prefix", "is not what a name begins with", prefix)?,
        path_style: fields
            .may("path_style", "is not true or false", |it| it.as_bool())?
            .unwrap_or_default(),
        access_key_id: fields.need("access_key_id", "is not a key's id", |value| {
            text(value).filter(is_key)
        })?,
        secret_access_key: fields.need("secret_access_key", "is not a key", secret)?,
    };
    fields.end()?;
    Ok(bucket)
}

/// Whose the home is in object storage, and where that is asked.
fn replica(value: Value) -> Result<Replica, Stop> {
    const NODE: &str = "is not a node's id";
    let mut fields = Fields::of("replica.", value)?;
    let is_id = |it: &String| it.len() <= 64 && it.bytes().all(|b| b.is_ascii_alphanumeric());
    let node = |value| text(value).filter(is_id);
    let replica = Replica {
        socket: fields.need("socket", SOCKET, socket_path)?,
        node: fields.need("node", NODE, node)?,
        standby: fields.may("standby", NODE, node)?,
        takeover: fields.may("takeover", "is no version", text)?,
    };
    if replica.standby.as_ref() == Some(&replica.node) {
        return Err(fields.wrong("standby", "is the node itself"));
    }
    fields.end()?;
    Ok(replica)
}

fn limits(value: Value) -> Result<Limits, Stop> {
    let mut fields = Fields::of("limits.", value)?;
    let why = "is not a number from 1 to 65536";
    let count = |value: Value| {
        let count = usize::try_from(value.as_integer()?).ok();
        count.filter(|count| (1..=MAX_CONNECTIONS).contains(count))
    };
    let usual = Limits::default();
    let connections = fields.may("connections", why, count)?;
    let connections = connections.unwrap_or(usual.connections);
    let of_a_peer = fields.may("peer_connections", why, count)?;
    if of_a_peer.is_some_and(|of_a_peer| of_a_peer > connections) {
        return Err(fields.wrong("peer_connections", "is more than a listener has room for"));
    }
    fields.end()?;
    Ok(Limits {
        connections,
        of_a_peer: of_a_peer.unwrap_or(usual.of_a_peer.min(connections)),
    })
}

/// What `fields` say of how an account's keys are held to its directory.
fn freshness(fields: &mut Fields) -> Result<Freshness, Stop> {
    let within = |bounds: RangeInclusive<u64>| {
        move |value: Value| value.as_integer().filter(|ms| bounds.contains(ms))
    };
    let why = "is not a number of milliseconds from 2000 to 300000";
    let poll = fields.may("account_poll_ms", why, within(Freshness::POLL_MS))?;
    let why = "is not a number of milliseconds from 10000 to 86400000";
    let lasts = fields.may("account_freshness_ms", why, within(Freshness::LASTS_MS))?;
    let usual = Freshness::default();
    let poll = poll.unwrap_or(usual.poll_ms());
    let read = Freshness::of(poll, lasts.unwrap_or(usual.lasts_ms()));
    let why = "is less than 3 times account_poll_ms, which is 300000 where nothing is said of \
               it: for less than 900000, 15 minutes, account_poll_ms is to be lowered too";
    read.ok_or_else(|| fields.wrong("account_freshness_ms", why))
}

/// The addresses `locus` answers on, which are no run's to reach.
fn served(locus: &Locus) -> impl Iterator<Item = IpAddr> {
    let roles = [
        Some(&locus.address),
        locus.builds.as_ref(),
        locus.backends.as_ref(),
    ];
    let at = roles.into_iter().flatten();
    at.filter_map(|at| Some(at.parse::<SocketAddr>().ok()?.ip()))
}

fn locus(value: Value) -> Result<Locus, Stop> {
    let mut fields = Fields::of("locus.", value)?;
    let root = |value| {
        let secret = Secret::new(text(value)?);
        let secret = decode_hex(secret.expose_secret())?;
        Some(Root::new(Secret::new(secret)))
    };
    let locus = Locus {
        address: fields.need("address", HOST_AND_PORT, host_and_port)?,
        service: fields.need("service", "is no name", text)?,
        identities: fields.need("identities", PATH, path)?,
        root: fields.need("secret", "is not 32 bytes in hex", root)?,
        builds: fields.may("builds", HOST_AND_PORT, host_and_port)?,
        backends: fields.may("backends", HOST_AND_PORT, host_and_port)?,
    };
    fields.end()?;
    Ok(locus)
}

#[cfg(test)]
#[path = "../tests/unit/description.rs"]
pub(crate) mod tests;
