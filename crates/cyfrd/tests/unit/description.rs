// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home may be told of itself, and what it refuses by name.

use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt};

use prima::testkit::{own_vectors, text as text_of};
use serde_json::{Value, json};

use super::*;

const HOME: &str = "abcdefghijklmnop";

/// The least a home is told.
pub(crate) fn least() -> Value {
    json!({
        "version": 1,
        "home_id": HOME,
        "folder": "/nowhere/home",
        "teller": "/nowhere/run/teller.sock",
        "directory": "https://accounts.example",
        "listeners": { "loopback": { "bind": "127.0.0.1:0", "hosts": ["localhost"] } },
    })
}

/// The description `told` is, wherever its folder may be.
pub(crate) fn described(told: &Value) -> Result<Description, Stop> {
    Description::of(told.to_string().as_bytes(), None)
}

fn why(told: &Value, by: Option<u32>) -> String {
    match Description::of(told.to_string().as_bytes(), by) {
        Err(Stop::Refused(why)) => why,
        other => panic!("{told}: {:?}", other.map(drop)),
    }
}

/// `description` as the document it is read from. What it was not told of is
/// left out, and so is what it was told and would have taken to be.
fn written(description: &Description, told: &Value) -> Value {
    let mut whole = json!({
        "version": VERSION,
        "home_id": description.home_id.to_string(),
        "folder": description.folder,
        "teller": description.teller,
        "directory": description.directory.as_str(),
        "listeners": {},
    });
    for Listener { ingress, at, hosts } in &description.listeners {
        let name = match ingress {
            Ingress::Loopback => "loopback",
            Ingress::Proxy => "proxy",
            Ingress::Tunnel => "tunnel",
            Ingress::HomeSocket => "home",
        };
        let mut listener = json!({ "hosts": hosts });
        match at {
            At::Address(bind) => listener["bind"] = bind.to_string().into(),
            At::Socket(path) => listener["socket"] = path.to_str().into(),
            At::Given(number) => listener["fd"] = (*number).into(),
        }
        whole["listeners"][name] = listener;
    }
    if let Some(secret) = &description.link_secret {
        whole["listeners"]["tunnel"]["secret"] = secret.expose_secret().as_str().into();
    }
    let mut lists = [
        ("directory_roots", description.directory_roots.clone()),
        ("private_hosts", description.egress.private_hosts.clone()),
        ("trusted_proxies", Vec::new()),
    ];
    let proxies = description.trusted_proxies.iter();
    lists[2].1 = proxies.map(ToString::to_string).collect();
    for (name, list) in lists.into_iter().filter(|(_, list)| !list.is_empty()) {
        whole[name] = list.into();
    }
    for (name, path) in [("prism", &description.prism), ("seed", &description.seed)] {
        if let Some(path) = path {
            whole[name] = path.to_str().into();
        }
    }
    if let Some(address) = &description.telegram_api {
        whole["telegram_api"] = address.as_str().into();
    }
    if let Some(number) = description.status_fd {
        whole["status_fd"] = number.into();
    }
    match &description.blobs {
        None => {}
        Some(Blobs::Folder(path)) => whole["blobs"] = json!({ "path": path }),
        Some(Blobs::Bucket(bucket)) => {
            let mut s3 = json!({
                "bucket": bucket.name, "region": bucket.region,
                "access_key_id": bucket.access_key_id,
                "secret_access_key": bucket.secret_access_key.expose_secret(),
            });
            if let Some(endpoint) = &bucket.endpoint {
                s3["endpoint"] = endpoint.as_str().into();
            }
            if let Some(prefix) = &bucket.prefix {
                s3["prefix"] = prefix.as_str().into();
            }
            if bucket.path_style {
                s3["path_style"] = true.into();
            }
            whole["blobs"] = json!({ "s3": s3 });
        }
    }
    if description.limits != Limits::default() {
        let Limits {
            connections,
            of_a_peer,
        } = description.limits;
        whole["limits"] = json!({ "connections": connections });
        // Nobody has more of a listener than there is of it.
        if of_a_peer != connections || told["limits"]["peer_connections"].is_u64() {
            whole["limits"]["peer_connections"] = of_a_peer.into();
        }
    }
    if let Some(locus) = &description.locus {
        // Its secret is kept as what derives its keys, and nothing says it.
        let hex = told["locus"]["secret"].as_str();
        let root = decode_hex(hex.expect("a text")).expect("32 bytes in hex");
        let root = Root::new(Secret::new(root));
        assert!(locus.root.assign_key().eq_ct(&root.assign_key()));
        whole["locus"] = json!({
            "worker": locus.worker, "service": locus.service, "host_api": locus.host_api,
            "host_bind": description.host_bind.unwrap().to_string(), "secret": hex,
        });
        let key = |role: &str| {
            let secret = told["locus"][role]["secret"].clone();
            let bytes: [u8; 32] = decode_hex(secret.as_str().unwrap()).unwrap();
            (secret, Secret::new(bytes))
        };
        if let Some(builds) = &locus.builds {
            let (secret, key) = key("builds");
            assert!(builds.key.eq_ct(&key));
            whole["locus"]["builds"] = json!({ "url": builds.url, "secret": secret });
        }
        if let Some(backends) = &locus.backends {
            // Nothing tells its key either, and `BackendsKey` compares none.
            let secret = &told["locus"]["backends"]["secret"];
            whole["locus"]["backends"] = json!({ "url": backends.url, "secret": secret });
        }
    }
    whole
}

#[test]
fn a_description_is_read_as_what_it_says_and_what_is_none_is_refused_by_name() {
    let vectors = own_vectors("host_control");
    let read = [
        "bounds",
        "descriptions",
        "descriptions_refused",
        "descriptions_unread",
        "version",
    ];
    let elsewhere = [
        "command",
        "descriptors",
        "ends",
        "exits",
        "exits_unlisted",
        "home_socket",
        "lines",
        "lines_refused",
        "restore_bar",
    ];
    vectors.assert_sections(&read, &elsewhere);
    assert_eq!(*vectors.section("version"), json!(VERSION));
    let bounds = vectors.section("bounds");
    assert_eq!(bounds["description_bytes"], json!(MAX_BYTES));
    let longest = &bounds["socket_path_bytes"];
    assert_eq!(*longest, json!(MAX_SOCKET_PATH_BYTES));
    assert!(SOCKET.contains(&format!("{longest} bytes")));
    let usual = Limits::default();
    assert_eq!(bounds["connections"], json!(usual.connections));
    assert_eq!(bounds["peer_connections"], json!(usual.of_a_peer));

    let mut told_of = BTreeSet::new();
    for case in vectors.cases("descriptions") {
        let told = &case["description"];
        let read = described(told).unwrap_or_else(|why| panic!("{}: {why}", case["why"]));
        assert_eq!(written(&read, told), *told, "{}", case["why"]);
        told_of.extend(told.as_object().unwrap().keys());
    }
    // And each member there is is said by one of them.
    let members = [
        "blobs",
        "directory",
        "directory_roots",
        "folder",
        "home_id",
        "limits",
        "listeners",
        "locus",
        "prism",
        "private_hosts",
        "seed",
        "status_fd",
        "telegram_api",
        "teller",
        "trusted_proxies",
        "version",
    ];
    assert!(told_of.into_iter().eq(members));

    for case in vectors.cases("descriptions_refused") {
        let told = &case["description"];
        let by = case["came_by"].as_u64();
        let why = why(told, by.map(|number| number.try_into().unwrap()));
        let named = format!("the description: {} ", text_of(&case["names"]));
        assert!(why.starts_with(&named), "{}: {why}", case["why"]);
        // It says what is wrong, and repeats no secret.
        for secret in [
            &told["locus"]["secret"],
            &told["listeners"]["tunnel"]["secret"],
            &told["blobs"]["s3"]["secret_access_key"],
        ] {
            let said = secret
                .as_str()
                .is_some_and(|it| it.len() > 2 && why.contains(it));
            assert!(!said, "{why}");
        }
    }
    for case in vectors.cases("descriptions_unread") {
        let read = Description::of(text_of(&case["text"]).as_bytes(), None);
        assert!(matches!(read, Err(Stop::Refused(_))), "{}", case["why"]);
    }
}

#[test]
fn what_locus_and_the_home_answer_each_other_on_is_no_runs_to_reach() {
    let mut whole = least();
    assert_eq!(described(&whole).ok().unwrap().egress.own, []);
    whole["private_hosts"] = json!(["models.lan", "10.0.0.7"]);
    whole["locus"] = json!({
        "worker": "http://127.0.0.1:4100", "service": "wrk_home",
        "host_api": "http://127.0.0.2:4001", "host_bind": "127.0.0.2:4001",
        "secret": "07".repeat(32),
    });
    let own = |whole: &Value| -> Vec<String> {
        let egress = described(whole).ok().unwrap().egress;
        assert_eq!(egress.private_hosts, ["models.lan", "10.0.0.7"]);
        egress.own.iter().map(ToString::to_string).collect()
    };
    assert_eq!(own(&whole), ["127.0.0.1/32", "127.0.0.2/32"]);
    // Each of its roles, wherever that is, and however it is written.
    let role = |url: &str| json!({ "url": url, "secret": "08".repeat(32) });
    whole["locus"]["builds"] = role("http://127.0.0.3");
    whole["locus"]["backends"] = role("http://127.0.0.4:4400/");
    let last = ["127.0.0.3/32", "127.0.0.4/32"];
    assert_eq!(own(&whole)[2..], last);
    whole["locus"]["backends"] = role("http://127.0.0.3:4400");
    assert_eq!(own(&whole)[2..], last[..1]);
}

/// The members that `cyfr-hostd`'s fake home has no name for, and which the
/// contract has no accepted description with, therefore.
#[test]
fn a_locus_has_its_other_roles_and_a_tunnel_its_secret_where_they_are_said() {
    let mut whole = least();
    whole["listeners"]["tunnel"] = json!({
        "socket": "/run/cyfr-link/cyfrd.sock", "hosts": ["home.link.example"],
    });
    whole["locus"] = json!({
        "worker": "http://172.31.0.3:4200", "service": "wrk_locus",
        "host_api": "http://172.31.0.2:4300", "host_bind": "172.31.0.2:4300",
        "secret": "07".repeat(32),
    });
    let none = described(&whole).ok().unwrap();
    let locus = none.locus.as_ref().unwrap();
    assert!(none.link_secret.is_none() && locus.builds.is_none() && locus.backends.is_none());
    assert_eq!(written(&none, &whole), whole);

    let role = |url: &str, digits: &str| json!({ "url": url, "secret": digits.repeat(32) });
    let vectors = prima::testkit::vectors("link");
    for secret in vectors.cases("secrets") {
        whole["listeners"]["tunnel"]["secret"] = secret["text"].clone();
        whole["locus"]["builds"] = role("http://172.31.0.3:4100", "08");
        whole["locus"]["backends"] = role("http://172.31.0.3:4400", "09");
        let all = described(&whole).unwrap_or_else(|why| panic!("{why}"));
        assert_eq!(written(&all, &whole), whole);
    }
    for secret in vectors.cases("secret_refusals") {
        let mut whole = whole.clone();
        whole["listeners"]["tunnel"]["secret"] = secret["text"].clone();
        let named = "the description: listeners.tunnel.secret ";
        assert!(why(&whole, None).starts_with(named), "{}", secret["why"]);
    }
    for (role, member, value, names) in [
        ("builds", "url", json!(null), "locus.builds.url"),
        (
            "builds",
            "url",
            json!("https://172.31.0.3"),
            "locus.builds.url",
        ),
        (
            "builds",
            "secret",
            json!("08".repeat(31)),
            "locus.builds.secret",
        ),
        (
            "backends",
            "url",
            json!("http://172.31.0.3/v1"),
            "locus.backends.url",
        ),
        (
            "backends",
            "secret",
            json!("ZZ".repeat(32)),
            "locus.backends.secret",
        ),
        (
            "backends",
            "service",
            json!("wrk"),
            "locus.backends.service",
        ),
    ] {
        let mut whole = whole.clone();
        whole["locus"][role][member] = value;
        let why = why(&whole, None);
        let named = format!("the description: {names} ");
        assert!(why.starts_with(&named), "{why}");
        assert!(!why.contains("ZZZ") && !why.contains("0808"), "{why}");
    }
    let missing = |role: &str, member: &str| {
        let mut whole = whole.clone();
        whole["locus"][role].as_object_mut().unwrap().remove(member);
        why(&whole, None)
    };
    for (role, member) in [
        ("builds", "url"),
        ("builds", "secret"),
        ("backends", "secret"),
    ] {
        let named = format!("the description: locus.{role}.{member} is missing");
        assert_eq!(missing(role, member), named);
    }
}

/// The sources of `cyfrd`, each by its name.
fn sources(folder: &Path, into: &mut Vec<(PathBuf, String)>) {
    for entry in std::fs::read_dir(folder).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            sources(&path, into);
        } else {
            let source = std::fs::read_to_string(&path).unwrap();
            into.push((path, source));
        }
    }
}

/// Nothing but its description tells a home anything of itself: of its
/// environment it reads the one variable that keeps it shut.
#[test]
fn no_variable_of_the_environment_says_what_a_description_does() {
    let mut all = Vec::new();
    sources(&Path::new(env!("CARGO_MANIFEST_DIR")).join("src"), &mut all);
    let reads = |source: &str| -> usize {
        let calls = ["env::var", "env::vars", "option_env!", "env::home_dir"];
        let lines = source.lines().filter(|line| !line.trim().starts_with("//"));
        lines
            .filter(|line| calls.iter().any(|call| line.contains(call)))
            .count()
    };
    let found: Vec<_> = all
        .iter()
        .filter(|(_, source)| reads(source) > 0)
        .map(|(path, source)| (path.file_name().unwrap().to_str().unwrap(), reads(source)))
        .collect();
    assert_eq!(found, [("serve.rs", 1)]);
    let (_, serve) = all
        .iter()
        .find(|(path, _)| path.ends_with("serve.rs"))
        .unwrap();
    assert!(serve.contains("env::var_os(opening::RESTORE_BAR)"));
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
    // The end that is written to would keep it waiting for itself.
    let (_read, write) = std::io::pipe().unwrap();
    let why = match descriptor(write.as_raw_fd().unsigned_abs(), End::Read) {
        Err(Stop::Refused(why)) => why,
        other => panic!("{:?}", other.map(drop)),
    };
    assert!(
        why.ends_with("is not the end of a pipe that is read from"),
        "{why}"
    );
    // A file is held to its mode however it is handed over.
    let file = File::open(scratch.describes(0o600)).unwrap();
    assert!(Description::read(&format!("fd:{}", file.as_raw_fd())).is_err());
}
