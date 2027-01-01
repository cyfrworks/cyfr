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
        let mut listener = match ingress {
            Ingress::Tunnel => json!({}),
            _ => json!({ "hosts": hosts }),
        };
        match at {
            At::Address(bind) => listener["bind"] = bind.to_string().into(),
            At::Socket(path) => listener["socket"] = path.to_str().into(),
            At::Given(number) => listener["fd"] = (*number).into(),
        }
        whole["listeners"][name] = listener;
    }
    if let Some(secret) = &description.link_secret {
        let said = &told["listeners"]["tunnel"]["secret"];
        assert!(secret.is(text_of(said)));
        whole["listeners"]["tunnel"]["secret"] = said.clone();
    }
    assert_eq!(
        description.ways.app.is_some(),
        description.link_secret.is_some()
    );
    // What a listener answers to is an address of the home's.
    let named = description.listeners.iter().flat_map(|it| &it.hosts);
    assert!(description.ways.names.iter().eq(named));
    for (name, way) in [
        ("browser", &description.ways.browser),
        ("network", &description.ways.network),
    ] {
        if let Some(way) = way {
            whole["ways"][name] = way.as_str().into();
        }
    }
    let mut lists = [
        ("directory_roots", description.directory_roots.clone()),
        ("chat_socket_roots", description.chat_socket_roots.clone()),
        ("private_hosts", description.egress.private_hosts.clone()),
        ("trusted_proxies", Vec::new()),
    ];
    let proxies = description.trusted_proxies.iter();
    lists[3].1 = proxies.map(ToString::to_string).collect();
    for (name, list) in lists.into_iter().filter(|(_, list)| !list.is_empty()) {
        whole[name] = list.into();
    }
    for (name, path) in [("prism", &description.prism), ("seed", &description.seed)] {
        if let Some(path) = path {
            whole[name] = path.to_str().into();
        }
    }
    for (name, address) in [
        ("telegram_api", &description.telegram_api),
        ("discord_api", &description.discord_api),
        ("discord_gateway", &description.discord_gateway),
        ("whatsapp_api", &description.whatsapp_api),
    ] {
        if let Some(address) = address {
            whole[name] = address.as_str().into();
        }
    }
    if let Some(number) = description.status_fd {
        whole["status_fd"] = number.into();
    }
    if let Some(replica) = &description.replica {
        whole["replica"] = json!({ "socket": replica.socket, "node": replica.node });
        for (name, said) in [
            ("standby", &replica.standby),
            ("takeover", &replica.takeover),
        ] {
            if let Some(said) = said {
                whole["replica"][name] = said.as_str().into();
            }
        }
    }
    if let Some(witness) = &description.witness {
        whole["witness"] = witness.to_str().into();
    }
    if let Some(place) = &description.place {
        whole["place"] = place.to_str().into();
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
    // The usual is the most there is, so one that says it outright says no
    // other than one that says nothing.
    let (held, usual) = (description.freshness, Freshness::default());
    for (name, held, usual) in [
        ("account_poll_ms", held.poll_ms(), usual.poll_ms()),
        ("account_freshness_ms", held.lasts_ms(), usual.lasts_ms()),
    ] {
        if held != usual || told[name].is_u64() {
            whole[name] = held.into();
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
            "address": locus.address, "service": locus.service, "identities": locus.identities,
            "secret": hex,
        });
        for (role, address) in [("builds", &locus.builds), ("backends", &locus.backends)] {
            if let Some(address) = address {
                whole["locus"][role] = address.as_str().into();
            }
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
        "account_freshness_ms",
        "account_poll_ms",
        "blobs",
        "chat_socket_roots",
        "directory",
        "directory_roots",
        "discord_api",
        "discord_gateway",
        "folder",
        "home_id",
        "limits",
        "listeners",
        "locus",
        "place",
        "prism",
        "private_hosts",
        "replica",
        "seed",
        "status_fd",
        "telegram_api",
        "teller",
        "trusted_proxies",
        "version",
        "ways",
        "whatsapp_api",
        "witness",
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
            &told["locus"]["builds"]["secret"],
            &told["locus"]["backends_secret"],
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

/// A home may be told to hold an account's keys to its directory more closely
/// than it does, and by nothing it is told less closely.
#[test]
fn how_an_accounts_keys_are_held_to_its_directory_is_only_ever_shortened() {
    const POLL: &str = "account_poll_ms";
    const LASTS: &str = "account_freshness_ms";
    let of = |said: &[(&str, u64)]| {
        let mut whole = least();
        for (name, ms) in said {
            whole[*name] = (*ms).into();
        }
        whole
    };
    let usual = Freshness::of(300_000, 86_400_000).unwrap();
    assert_eq!(Freshness::default(), usual);
    for (said, poll, lasts) in [
        (&[][..], 300_000, 86_400_000),
        (&[(POLL, 2_000)], 2_000, 86_400_000),
        (&[(LASTS, 900_000)], 300_000, 900_000),
        (&[(POLL, 2_000), (LASTS, 10_000)], 2_000, 10_000),
        (&[(POLL, 20_000), (LASTS, 60_000)], 20_000, 60_000),
        (&[(POLL, 300_000), (LASTS, 86_400_000)], 300_000, 86_400_000),
    ] {
        let read = described(&of(said)).ok().unwrap().freshness;
        assert_eq!(read, Freshness::of(poll, lasts).unwrap(), "{said:?}");
        assert!(read.poll_ms() <= usual.poll_ms() && read.lasts_ms() <= usual.lasts_ms());
    }

    let (polls, lasting) = (Freshness::POLL_MS, Freshness::LASTS_MS);
    let between = |bounds: &RangeInclusive<u64>| {
        let (least, most) = (bounds.start(), bounds.end());
        format!("is not a number of milliseconds from {least} to {most}")
    };
    for (name, bounds) in [(POLL, &polls), (LASTS, &lasting)] {
        for ms in [0, bounds.start() - 1, bounds.end() + 1, u64::MAX] {
            let expected = format!("the description: {name} {}", between(bounds));
            assert_eq!(why(&of(&[(name, ms)]), None), expected, "{ms}");
        }
    }
    // Whoever lowers the one alone is told of the other, and how far it goes
    // without.
    let (readings, poll) = (Freshness::READINGS, usual.poll_ms());
    let alone = readings * poll;
    for said in [
        &[(LASTS, alone - 1)][..],
        &[(POLL, 20_000), (LASTS, 59_999)],
        &[(POLL, 3_334), (LASTS, 10_000)],
    ] {
        let expected = format!(
            "the description: {LASTS} is less than {readings} times {POLL}, which is {poll} \
             where nothing is said of it: for less than {alone}, {} minutes, {POLL} is to be \
             lowered too",
            alone / 60_000,
        );
        assert_eq!(why(&of(said), None), expected, "{said:?}");
    }
}

#[test]
fn a_role_of_a_locus_is_at_a_host_and_a_port_and_nothing_more() {
    let read = |text: &str| host_and_port(prima::json::Value::from(text));
    for text in [
        "locus:4100",
        "a_b.c-d:1",
        "10.0.0.7:65535",
        "[fd00::3]:4400",
        "[::ffff:10.0.0.7]:80",
    ] {
        assert_eq!(read(text).as_deref(), Some(text));
    }
    for text in [
        "",
        ":",
        ":4100",
        "locus",
        "locus:",
        "locus:0",
        "locus:65536",
        "locus:+80",
        "locus:x",
        "locus:4100/",
        "locus:4100?at=1",
        "locus:4100#at",
        "http://locus:4100",
        "home@locus:4100",
        "@locus:4100",
        " locus:4100",
        "lo cus:4100",
        "fd00::3:4400",
        "[fd00::3]",
        "[fd00::3]4400",
        "[locus]:4400",
        "[fe80::1%eth0]:4400",
        "[]:4400",
    ] {
        assert_eq!(read(text), None, "{text}");
    }
}

#[test]
fn where_a_locus_listens_is_no_runs_to_reach() {
    let mut whole = least();
    assert_eq!(described(&whole).ok().unwrap().egress.own, []);
    whole["private_hosts"] = json!(["models.lan", "10.0.0.7"]);
    whole["locus"] = json!({
        "address": "127.0.0.1:4200", "service": "wrk_home",
        "identities": "/run/cyfr-locus/locus.json", "secret": "07".repeat(32),
    });
    let own = |whole: &Value| -> Vec<String> {
        let egress = described(whole).ok().unwrap().egress;
        assert_eq!(egress.private_hosts, ["models.lan", "10.0.0.7"]);
        egress.own.iter().map(ToString::to_string).collect()
    };
    assert_eq!(own(&whole), ["127.0.0.1/32"]);
    // Each of its roles, wherever that is.
    whole["locus"]["builds"] = "127.0.0.3:4100".into();
    whole["locus"]["backends"] = "127.0.0.4:4400".into();
    let last = ["127.0.0.3/32", "127.0.0.4/32"];
    assert_eq!(own(&whole)[1..], last);
    whole["locus"]["backends"] = "127.0.0.3:4400".into();
    assert_eq!(own(&whole)[1..], last[..1]);
    whole["locus"]["backends"] = "[fd00::3]:4400".into();
    assert_eq!(own(&whole)[1..], ["127.0.0.3/32", "fd00::3/128"]);
}

/// A tunnel's secret is spelled as the link service has it.
#[test]
fn a_tunnel_has_the_secret_that_the_link_service_proves_itself_with() {
    let mut whole = least();
    let vectors = prima::testkit::vectors("link");
    let tunnel = |secret: &Value| {
        json!({
            "socket": "/run/cyfr-link/cyfrd.sock", "secret": secret,
        })
    };
    for case in vectors.cases("secrets") {
        whole["listeners"]["tunnel"] = tunnel(&case["text"]);
        let told = described(&whole).unwrap_or_else(|why| panic!("{why}"));
        assert_eq!(written(&told, &whole), whole);
    }
    for case in vectors.cases("secret_refusals") {
        whole["listeners"]["tunnel"] = tunnel(&case["text"]);
        let named = "the description: listeners.tunnel.secret ";
        let is_named = why(&whole, None).starts_with(named);
        let what = text_of(&case["why"]);
        assert!(is_named, "{what}");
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

/// The socket of whoever keeps how far the home has come is told by its path,
/// and a home that is told of none asks its teller for that.
#[test]
fn a_home_is_told_who_its_witness_is_or_has_its_teller_for_one() {
    let mut told = least();
    let outside = described(&told).ok().unwrap().outside();
    assert_eq!(outside.witness, None);
    assert_eq!(outside.teller, Path::new("/nowhere/run/teller.sock"));
    told["witness"] = "/nowhere/run/witness.sock".into();
    let description = described(&told).ok().unwrap();
    assert_eq!(written(&description, &told), told);
    let at = description.outside().witness;
    assert_eq!(at.as_deref(), Some(Path::new("/nowhere/run/witness.sock")));
}
