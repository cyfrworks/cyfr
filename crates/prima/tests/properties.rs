// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What holds for any input: no parser panics, a codec reads back what it
//! wrote, an order is an order, what a turn has read only grows, and no
//! cut of a text lets a secret through.

use std::cmp::Ordering;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use ipnet::IpNet;
use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme, Target};
use prima::digest::Digest;
use prima::entry::compare_versions;
use prima::flow::{Reader, wider};
use prima::form::{Function, Type};
use prima::json::{self, Document, Float, MAX_SAFE_INTEGER, Value};
use prima::mask::{Forms, MASK};
use prima::net::{self, Blocked, Reach, Verdict};
use prima::teller::{Control, Flow, Frame, FrameKind, Template};
use prima::{
    AthanorId, CardId, EntryId, EntryRef, HomeId, PersonId, RunId, ScopeId, ScopeSet,
    SharedThreadId, StandingId, ThreadId, ThreadRef, TurnId, b64, jcs, secret,
};
use proptest::collection::{btree_map, vec};
use proptest::prelude::*;
use proptest::sample::{select, subsequence};

fn bytes() -> impl Strategy<Value = Vec<u8>> {
    vec(any::<u8>(), 0..256)
}

/// Any document, a few levels deep.
fn document() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        Just(Value::Null),
        any::<bool>().prop_map(Value::Bool),
        any::<i64>().prop_map(|n| Value::Integer(n.into())),
        any::<u64>().prop_map(|n| Value::Integer(n.into())),
        any::<f64>().prop_filter_map("a finite number", |f| Float::new(f).map(Value::Float)),
        // A float that is a whole number, which canonical JSON spells as
        // an integer.
        any::<i64>().prop_filter_map("a finite number", |n| Float::new(n as f64)
            .map(Value::Float)),
        any::<String>().prop_map(Value::Text),
    ];
    leaf.prop_recursive(4, 48, 6, |inner| {
        prop_oneof![
            vec(inner.clone(), 0..6).prop_map(Value::List),
            btree_map(any::<String>(), inner, 0..6)
                .prop_map(|members| Value::Object(members.into_iter().collect())),
        ]
    })
}

/// A document as a wire writes it, with one byte of it changed: bytes that
/// reach further into a reader than noise does.
fn nearly_a_document() -> impl Strategy<Value = Vec<u8>> {
    (document(), any::<prop::sample::Index>(), any::<u8>()).prop_map(|(value, at, byte)| {
        let mut bytes = json::write(&value).into_bytes();
        let at = at.index(bytes.len());
        bytes[at] = byte;
        bytes
    })
}

/// Hands `bytes` to every reader of bytes and of text. Each answers a
/// value or a refusal: reaching the end is the property.
fn read_by_every_parser(bytes: &[u8]) {
    let _ = json::read(bytes);
    let _ = json::read_carried(bytes);
    let _ = Control::decode(bytes);
    let _ = Frame::read(FrameKind::Control, bytes.to_vec());
    let _ = Frame::read(FrameKind::Data, bytes.to_vec());
    let _ = serde_json::from_slice::<Destination>(bytes);
    let _ = serde_json::from_slice::<EntryRef>(bytes);
    let _ = serde_json::from_slice::<PersonId>(bytes);
    let _ = serde_json::from_slice::<ScopeSet>(bytes);
    let _ = serde_json::from_slice::<Document>(bytes);

    let text = String::from_utf8_lossy(bytes);
    let _ = Document::parse(&text);
    let _ = EntryRef::parse(&text);
    let _ = compare_versions(&text, "1.0.0");
    let _ = HostPattern::parse(&text);
    let _ = PathPrefix::parse(&text);
    let _ = Template::parse(&text);
    let _ = Digest::parse(&text);
    let _ = PersonId::parse(&text);
    let _ = AthanorId::parse(&text);
    let _ = SharedThreadId::parse(&text);
    let _ = ThreadRef::parse(&text);
    let _ = ScopeId::parse(&text);
    let _ = HomeId::parse(&text);
    let _ = b64::decode(&text);
    let _ = b64::decode_carried(&text);
    let _ = b64::decode_url(&text);
    let _ = b64::decode_url_carried(&text);
    let _ = text.parse::<StandingId>();
    let _ = net::is_framing_or_override(&text);
    let _ = net::is_credential(&text);
    let _ = net::domain_allowed(&text, &[text.to_string(), format!("*.{text}")]);
    let _ = net::method_allowed(&text, &[text.to_string()]);
}

proptest! {
    #[test]
    fn no_parser_panics_on_any_bytes(bytes in bytes()) {
        read_by_every_parser(&bytes);
    }

    #[test]
    fn no_parser_panics_on_a_document_with_a_byte_changed(bytes in nearly_a_document()) {
        read_by_every_parser(&bytes);
    }

    #[test]
    fn no_frame_head_panics(head in any::<[u8; 5]>()) {
        if let Ok((_, length)) = FrameKind::read(head) {
            prop_assert!(length <= prima::teller::MAX_FRAME_BYTES);
        }
    }

    #[test]
    fn no_document_panics_a_reader_of_types(value in document()) {
        let _ = Type::read(&value);
        let _ = Function::read(&value);
        if let Ok(ty) = Type::read(&value) {
            let _ = ty.convert(&value);
        }
    }
}

// Canonical JSON and the wires' own.
proptest! {
    #[test]
    fn a_canonical_document_reads_back_to_the_same_bytes(value in document()) {
        if let Ok(canonical) = jcs::canonical(&value) {
            let read = json::read(canonical.as_bytes());
            prop_assert!(read.is_ok(), "{canonical}");
            let again = jcs::canonical(&read.unwrap());
            prop_assert_eq!(again.as_deref(), Ok(canonical.as_str()), "{}", canonical);
        }
    }

    #[test]
    fn a_canonical_document_is_one_whatever_order_its_members_were_given_in(
        members in btree_map(any::<String>(), document(), 0..8),
    ) {
        let forwards: Value = Value::Object(members.clone().into_iter().collect());
        let backwards = Value::Object(members.into_iter().rev().collect());
        prop_assert_eq!(jcs::canonical(&forwards), jcs::canonical(&backwards));
    }

    #[test]
    fn a_canonical_objects_members_go_by_their_names_utf_16(
        // Letters no writer escapes, below and past the surrogates and
        // beyond the Basic Multilingual Plane, where the order of bytes
        // and of UTF-16 part.
        names in proptest::collection::btree_set("[1az\u{f6}\u{20ac}\u{fb33}\u{1f600}]{0,3}", 0..8),
    ) {
        let numbered = || names.iter().zip(0u64..);
        let object = Value::Object(
            numbered().map(|(name, n)| (name.clone(), Value::Integer(n.into()))).collect(),
        );
        let mut ordered: Vec<_> = numbered().collect();
        ordered.sort_by_key(|(name, _)| name.encode_utf16().collect::<Vec<_>>());
        let members: Vec<_> = ordered.iter().map(|(name, n)| format!("\"{name}\":{n}")).collect();
        prop_assert_eq!(jcs::canonical(&object), Ok(format!("{{{}}}", members.join(","))));
    }

    #[test]
    fn only_a_number_spelled_as_an_integer_past_2_53_has_no_canonical_form(value in document()) {
        fn is_exact(value: &Value) -> bool {
            match value {
                Value::Integer(n) => n
                    .as_i64()
                    .is_some_and(|n| n.unsigned_abs() <= MAX_SAFE_INTEGER),
                // A float from 2^53 to 10^21 is spelled as an integer.
                Value::Float(float) => {
                    let size = float.get().abs();
                    size <= MAX_SAFE_INTEGER as f64 || size >= 1e21
                }
                Value::List(items) => items.iter().all(is_exact),
                Value::Object(members) => members.iter().all(|(_, value)| is_exact(value)),
                Value::Null | Value::Bool(_) | Value::Text(_) => true,
            }
        }
        prop_assert_eq!(jcs::canonical(&value).is_ok(), is_exact(&value));
    }

    #[test]
    fn a_written_document_reads_back_as_itself(value in document()) {
        let written = json::write(&value);
        let read = json::read(written.as_bytes());
        prop_assert_eq!(read.as_ref(), Ok(&value), "{}", written);
        prop_assert_eq!(json::write(&read.unwrap()), written);
    }

    #[test]
    fn base64_reads_back_and_reads_one_spelling_alone(
        bytes in bytes(),
        text in "[A-Za-z0-9+/_=-]{0,24}",
    ) {
        prop_assert_eq!(b64::decode(&b64::encode(&bytes)), Some(bytes.clone()));
        prop_assert_eq!(b64::decode_url(&b64::encode_url(&bytes)), Some(bytes));
        if let Some(read) = b64::decode(&text) {
            prop_assert_eq!(b64::encode(&read), text.clone());
        }
        if let Some(read) = b64::decode_url(&text) {
            prop_assert_eq!(b64::encode_url(&read), text);
        }
    }

    #[test]
    fn a_digest_reads_back(bytes in bytes()) {
        let digest = Digest::of(&bytes);
        prop_assert_eq!(Digest::parse(&digest.to_string()), Ok(digest));
    }

    #[test]
    fn a_frame_reads_back(data in vec(any::<u8>(), 1..512), acked in any::<u64>()) {
        for frame in [Frame::Data(data), Frame::from(Flow::Ack { bytes: acked })] {
            let Ok(written) = frame.write() else {
                // A count no double holds has no canonical form, and no
                // credit comes near one.
                prop_assert!(acked > MAX_SAFE_INTEGER);
                continue;
            };
            let (head, payload) = written.split_at(prima::teller::FRAME_HEAD_BYTES);
            let (kind, length) = FrameKind::read(head.try_into().unwrap()).unwrap();
            prop_assert_eq!(length, payload.len());
            prop_assert_eq!(Frame::read(kind, payload.to_vec()), Ok(frame));
        }
    }

    #[test]
    fn a_control_frame_is_read_from_the_bytes_it_is_written_in_alone(bytes in nearly_a_document()) {
        if let Ok(control) = Control::decode(&bytes) {
            prop_assert_eq!(control.encode().map(String::into_bytes), Ok(bytes));
        }
    }
}

/// Text near an id's: a prefix, and 36 characters most of which a UUID
/// could have.
fn nearly_an_id() -> impl Strategy<Value = String> {
    let prefix = select(vec![
        "usr", "ath", "sth", "thr", "exec", "turn", "ent", "card",
    ]);
    let exact = "[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}";
    let near = "[0-9a-fA-F-]{34,38}";
    (prefix, prop_oneof![exact, near]).prop_map(|(prefix, tail)| format!("{prefix}_{tail}"))
}

macro_rules! each_id_reads_only_what_it_writes {
    ($text:expr, $($id:ty),+) => {{
        let mut kinds = 0;
        $(
            if let Ok(id) = <$id>::parse($text) {
                prop_assert_eq!(&id.to_string(), $text);
                kinds += 1;
            }
        )+
        // One text is an id of one kind at most.
        prop_assert!(kinds <= 1, "{} is of {} kinds", $text, kinds);
    }};
}

proptest! {
    #[test]
    fn an_id_is_read_from_the_text_it_writes_and_by_its_own_kind_alone(text in nearly_an_id()) {
        each_id_reads_only_what_it_writes!(
            &text, PersonId, AthanorId, SharedThreadId, ThreadId, RunId, TurnId, EntryId, CardId
        );
        if let Ok(scope) = ScopeId::parse(&text) {
            prop_assert_eq!(scope.to_string(), text.clone());
        }
        if let Ok(thread) = ThreadRef::parse(&text) {
            prop_assert_eq!(thread.to_string(), text);
        }
    }

    #[test]
    fn a_minted_id_reads_back_and_sorts_by_when_it_was_made(
        (early, late) in (0u64..1 << 47, 1u64..1 << 47).prop_map(|(at, later)| (at, at + later)),
        random in any::<[[u8; 10]; 2]>(),
    ) {
        let (first, second) = (RunId::mint(early, random[0]), RunId::mint(late, random[1]));
        prop_assert_eq!(RunId::parse(&first.to_string()), Ok(first));
        prop_assert!(first < second);
        prop_assert!(first.to_string() < second.to_string());
        // The same text is no id of another kind.
        prop_assert!(TurnId::parse(&first.to_string()).is_err());
    }

    #[test]
    fn a_home_id_reads_back(random in any::<[u8; 10]>(), text in "[a-z2-7A-Z01]{14,18}") {
        let home = HomeId::mint(random);
        prop_assert_eq!(HomeId::parse(home.as_str()), Ok(home));
        if let Ok(home) = HomeId::parse(&text) {
            prop_assert_eq!(home.as_str(), text);
        }
    }

    #[test]
    fn an_entry_is_read_from_the_text_it_writes(
        text in "[rts]:[a-z0-9.-]{1,16}\\.[a-z0-9-]{1,8}(:[0-9a-z.+-]{1,12})?",
    ) {
        if let Ok(entry) = EntryRef::parse(&text) {
            prop_assert_eq!(entry.to_string(), text);
        }
    }
}

fn version() -> impl Strategy<Value = String> {
    let number = || select(vec!["0", "1", "2", "9", "10", "11"]);
    let word = || select(vec!["0", "1", "10", "a", "b", "rc", "alpha", "x-1"]);
    (
        (number(), number(), number()),
        vec(word(), 0..3),
        vec(word(), 0..2),
    )
        .prop_map(|((major, minor, patch), pre, build)| {
            let mut version = format!("{major}.{minor}.{patch}");
            for (mark, parts) in [('-', pre), ('+', build)] {
                if !parts.is_empty() {
                    version.push(mark);
                    version.push_str(&parts.join("."));
                }
            }
            version
        })
}

proptest! {
    #[test]
    fn versions_are_in_one_order(
        versions in vec(prop_oneof![4 => version(), 1 => "[a-z0-9.]{0,6}"], 3),
    ) {
        let [a, b, c] = [&versions[0], &versions[1], &versions[2]];
        prop_assert_eq!(compare_versions(a, a), Ordering::Equal);
        prop_assert_eq!(compare_versions(a, b), compare_versions(b, a).reverse());
        if compare_versions(a, b) != Ordering::Greater && compare_versions(b, c) != Ordering::Greater {
            prop_assert_ne!(compare_versions(a, c), Ordering::Greater, "{} {} {}", a, b, c);
        }
        // What is equal to one is ordered as it is against every other.
        if compare_versions(a, b) == Ordering::Equal {
            prop_assert_eq!(compare_versions(a, c), compare_versions(b, c));
        }
    }

    #[test]
    fn a_build_orders_nothing(version in version(), other in version()) {
        let built = format!("{}+build.7", version.split('+').next().unwrap());
        prop_assert_eq!(compare_versions(&built, &other), compare_versions(&version, &other));
    }
}

const HOSTS: [&str; 6] = [
    "a.com",
    "b.a.com",
    "c.b.a.com",
    "x.org",
    "y.x.org",
    "a.com.x.org",
];
const PATTERNS: [&str; 10] = [
    "a.com",
    "b.a.com",
    "c.b.a.com",
    "x.org",
    "y.x.org",
    "a.com.x.org",
    "*.a.com",
    "*.b.a.com",
    "*.x.org",
    "*.com.x.org",
];
const PREFIXES: [&str; 7] = ["/", "/v1", "/v1/", "/v1/chat", "/v10", "/v1/chat/x", "/v2"];
const PATHS: [&str; 8] = [
    "/",
    "/v1",
    "/v1/",
    "/v1/chat",
    "/v10",
    "/v1/chat/x",
    "/v1/chats",
    "/v2/y",
];
const METHODS: [Method; 4] = [Method::Get, Method::Post, Method::Put, Method::Delete];
const PORTS: [u16; 2] = [443, 8443];

fn destination() -> impl Strategy<Value = Destination> {
    (
        subsequence(PATTERNS.to_vec(), 0..4),
        select(vec![Scheme::Https, Scheme::Http]),
        select(PORTS.to_vec()),
        subsequence(METHODS.to_vec(), 0..4),
        subsequence(PREFIXES.to_vec(), 0..3),
    )
        .prop_map(|(hosts, scheme, port, methods, paths)| Destination {
            hosts: hosts
                .into_iter()
                .map(|host| HostPattern::parse(host).unwrap())
                .collect(),
            scheme,
            port,
            methods,
            paths: paths
                .into_iter()
                .map(|path| PathPrefix::parse(path).unwrap())
                .collect(),
        })
}

/// Every request the pools can spell.
fn targets() -> impl Iterator<Item = Target<'static>> {
    HOSTS.into_iter().flat_map(|host| {
        PATHS.into_iter().flat_map(move |path| {
            METHODS.into_iter().flat_map(move |method| {
                PORTS.into_iter().flat_map(move |port| {
                    [Scheme::Https, Scheme::Http].map(|scheme| Target {
                        scheme,
                        host,
                        port,
                        method,
                        path,
                    })
                })
            })
        })
    })
}

proptest! {
    #[test]
    fn within_is_an_order_and_never_reaches_further(
        a in destination(),
        b in destination(),
        c in destination(),
    ) {
        // Two destinations picked apart are seldom one within the other:
        // these agree with `b` wherever a host or a path does not decide.
        let near = |other: &Destination, methods: &dyn Fn(Method) -> bool| Destination {
            scheme: b.scheme,
            port: b.port,
            methods: METHODS.into_iter().filter(|method| methods(*method)).collect(),
            ..other.clone()
        };
        let a = near(&a, &|method| a.methods.contains(&method) && b.methods.contains(&method));
        let c = near(&c, &|method| c.methods.contains(&method) || b.methods.contains(&method));
        prop_assert!(a.is_within(&a));
        if a.is_within(&b) && b.is_within(&c) {
            prop_assert!(a.is_within(&c));
        }
        if a.is_within(&b) {
            for target in targets().filter(|target| a.covers(target)) {
                prop_assert!(b.covers(&target), "{:?} of {:?} past {:?}", target, a, b);
            }
        }
    }

    #[test]
    fn a_path_prefix_covers_whole_segments_and_no_part_of_one(
        prefix in vec(select(vec!["v1", "v10", "chat", "x"]), 0..3),
        path in vec(select(vec!["v1", "v10", "chat", "x"]), 0..4),
        (prefix_ends, path_ends) in any::<(bool, bool)>(),
    ) {
        let spelled = |segments: &[&str], ends_in_slash: bool| {
            let mut path = format!("/{}", segments.join("/"));
            if ends_in_slash && !segments.is_empty() {
                path.push('/');
            }
            path
        };
        let destination = Destination {
            hosts: vec![HostPattern::parse("a.com").unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Get],
            paths: vec![PathPrefix::parse(&spelled(&prefix, prefix_ends)).unwrap()],
        };
        let path_text = spelled(&path, path_ends);
        let target = Target {
            scheme: Scheme::Https,
            host: "a.com",
            port: 443,
            method: Method::Get,
            path: &path_text,
        };
        prop_assert_eq!(destination.covers(&target), path.starts_with(&prefix), "{}", path_text);
    }

    #[test]
    fn a_destination_is_read_as_it_is_written(destination in destination()) {
        let written = serde_json::to_string(&destination).unwrap();
        prop_assert_eq!(serde_json::from_str::<Destination>(&written).ok(), Some(destination));
    }

    #[test]
    fn a_host_and_a_path_read_back(text in "[a-z0-9.*/_-]{0,24}") {
        if let Ok(host) = HostPattern::parse(&text) {
            prop_assert_eq!(host.to_string(), text.clone());
        }
        if let Ok(path) = PathPrefix::parse(&text) {
            prop_assert_eq!(PathPrefix::parse(&path.to_string()), Ok(path));
        }
    }
}

/// The networks a home may call its own, none of which carries an IPv4
/// address inside an IPv6 one.
fn own() -> impl Strategy<Value = Vec<IpNet>> {
    subsequence(
        [
            "172.16.231.0/24",
            "10.8.0.0/16",
            "8.8.0.0/16",
            "2600:1::/64",
        ]
        .map(|net| net.parse::<IpNet>().unwrap())
        .to_vec(),
        0..4,
    )
}

/// Any IPv4 address, and those the policy names more often than chance
/// would.
fn v4() -> impl Strategy<Value = Ipv4Addr> {
    let named = select(
        [
            "0.0.0.0",
            "127.0.0.1",
            "169.254.169.254",
            "169.254.170.2",
            "100.100.100.200",
            "100.64.0.1",
            "10.8.0.1",
            "172.16.231.9",
            "192.168.1.1",
            "224.0.0.1",
            "255.255.255.255",
            "192.0.2.1",
            "8.8.8.8",
        ]
        .map(|address| address.parse::<Ipv4Addr>().unwrap())
        .to_vec(),
    );
    prop_oneof![any::<u32>().prop_map(Ipv4Addr::from), named]
}

proptest! {
    #[test]
    fn an_address_is_judged_alike_however_it_is_carried(
        address in v4(),
        filler in any::<[u16; 5]>(),
        own in own(),
        private_host in any::<bool>(),
    ) {
        let reach = Reach { own: &own, private_host };
        let [a, b, c, d] = address.octets();
        let (high, low) = (u16::from_be_bytes([a, b]), u16::from_be_bytes([c, d]));
        let plain = net::judge(IpAddr::V4(address), reach);
        for carried in [
            address.to_ipv6_mapped(),
            Ipv6Addr::new(0x64, 0xff9b, 0, 0, 0, 0, high, low),
            Ipv6Addr::new(0x64, 0xff9b, 1, filler[0], filler[1], filler[2], high, low),
            Ipv6Addr::new(0x2002, high, low, filler[0], filler[1], filler[2], filler[3], filler[4]),
        ] {
            prop_assert_eq!(net::judge(IpAddr::V6(carried), reach), plain, "{}", carried);
        }
    }

    #[test]
    fn only_a_listed_host_reaches_a_private_address_and_nothing_else_changes_for_it(
        address in prop_oneof![
            v4().prop_map(IpAddr::V4),
            any::<u128>().prop_map(|bits| IpAddr::V6(Ipv6Addr::from(bits))),
        ],
        own in own(),
    ) {
        let unlisted = net::judge(address, Reach { own: &own, private_host: false });
        let listed = net::judge(address, Reach { own: &own, private_host: true });
        prop_assert_ne!(unlisted, Verdict::Private);
        match unlisted {
            Verdict::Refused(Blocked::Private) => prop_assert_eq!(listed, Verdict::Private),
            other => prop_assert_eq!(listed, other),
        }
        // And what a home calls its own is never dialed, listed or not.
        if own.iter().any(|net| net.contains(&address)) {
            prop_assert!(matches!(listed, Verdict::Refused(_)), "{} is {:?}", address, listed);
        }
    }
}

fn athanor(n: u8) -> AthanorId {
    AthanorId::mint(1, [n; 10])
}

fn thread(n: u8) -> SharedThreadId {
    SharedThreadId::mint(1, [n; 10])
}

/// A scope out of a few, so that readers and what was read meet.
fn scope() -> impl Strategy<Value = ScopeId> {
    prop_oneof![
        (0u8..4).prop_map(|n| ScopeId::Athanor(athanor(n))),
        (0u8..4).prop_map(|n| ScopeId::Shared(thread(n))),
    ]
}

fn scopes() -> impl Strategy<Value = ScopeSet> {
    vec(scope(), 0..6).prop_map(ScopeSet::from_iter)
}

fn reader() -> impl Strategy<Value = Reader> {
    (0u8..4, subsequence((0u8..4).collect::<Vec<_>>(), 0..4)).prop_map(|(own, seats)| Reader {
        athanor: athanor(own),
        seats: seats.into_iter().map(thread).collect(),
    })
}

fn opens(reader: &Reader, scope: &ScopeId) -> bool {
    match scope {
        ScopeId::Athanor(athanor) => reader.athanor == *athanor,
        ScopeId::Shared(thread) => reader.seats.contains(thread),
    }
}

proptest! {
    #[test]
    fn what_was_read_only_grows(
        mut read in scopes(),
        steps in vec(prop_oneof![scope().prop_map(Ok), scopes().prop_map(Err)], 0..8),
    ) {
        for step in steps {
            let before = read.clone();
            match &step {
                Ok(scope) => read.insert(*scope),
                Err(more) => read.absorb(more),
            }
            for held in before.iter() {
                prop_assert!(read.contains(held));
            }
            match step {
                Ok(scope) => prop_assert!(read.contains(&scope)),
                Err(more) => {
                    for scope in more.iter() {
                        prop_assert!(read.contains(scope));
                    }
                    // And it gains nothing that neither held.
                    for scope in read.iter() {
                        prop_assert!(before.contains(scope) || more.contains(scope));
                    }
                }
            }
        }
    }

    #[test]
    fn what_was_read_crosses_a_wire_whole(read in scopes()) {
        let written = serde_json::to_string(&read).unwrap();
        prop_assert_eq!(serde_json::from_str::<ScopeSet>(&written).ok(), Some(read));
    }

    #[test]
    fn wider_names_every_source_a_reader_cannot_open_and_no_other(
        read in scopes(),
        here in 0u8..4,
        readers in vec(reader(), 0..4),
    ) {
        let here = thread(here);
        let wider_than = wider(&read, here, &readers);
        for scope in read.iter() {
            let is_here = *scope == ScopeId::Shared(here);
            let is_closed_to_one = readers.iter().any(|reader| !opens(reader, scope));
            prop_assert_eq!(wider_than.contains(scope), !is_here && is_closed_to_one);
        }
        for scope in wider_than.iter() {
            prop_assert!(read.contains(scope));
        }
        if readers.iter().all(|reader| read.iter().all(|scope| opens(reader, scope))) {
            prop_assert!(wider_than.is_empty());
        }
    }

    #[test]
    fn one_more_reader_or_source_never_makes_it_less_wide(
        read in scopes(),
        more in scopes(),
        here in 0u8..4,
        readers in vec(reader(), 0..4),
        joins in reader(),
    ) {
        let here = thread(here);
        let before = wider(&read, here, &readers);
        let mut joined = readers.clone();
        joined.push(joins);
        let mut grown = read.clone();
        grown.absorb(&more);
        for after in [wider(&read, here, &joined), wider(&grown, here, &readers)] {
            for scope in before.iter() {
                prop_assert!(after.contains(scope));
            }
        }
    }
}

/// What a credential is written in here: nothing `MASK` is written in, so
/// a form found in what was masked was let through and is no part of a
/// mask.
const CREDENTIAL: &str = "[a-c0-2 /+_.\"-]{1,12}";

fn hex(bytes: &[u8], upper: bool) -> String {
    bytes
        .iter()
        .map(|byte| {
            if upper {
                format!("{byte:02X}")
            } else {
                format!("{byte:02x}")
            }
        })
        .collect()
}

/// Forms of a credential worked out apart from the ones under test: as it
/// is and, where it is long enough to be encoded, in base64 and in
/// hexadecimal.
fn known_forms(credential: &str) -> Vec<String> {
    let mut forms = vec![credential.to_owned()];
    if credential.len() >= prima::mask::MIN_ENCODED_BYTES {
        let padded = b64::encode(credential.as_bytes());
        let url = padded.replace('+', "-").replace('/', "_");
        forms.extend([
            padded.trim_end_matches('=').to_owned(),
            url.trim_end_matches('=').to_owned(),
            padded,
            url,
            hex(credential.as_bytes(), false),
            hex(credential.as_bytes(), true),
        ]);
    }
    forms
}

/// Credentials, and a text that holds some of their forms among other
/// bytes of the same letters.
fn credentials_in_a_text() -> impl Strategy<Value = (Vec<String>, String)> {
    vec(CREDENTIAL, 1..4).prop_flat_map(|credentials| {
        let forms: Vec<String> = credentials
            .iter()
            .flat_map(|credential| known_forms(credential))
            .collect();
        let piece = prop_oneof![
            3 => select(forms),
            2 => "[a-c0-2 /+_.\"=-]{0,6}",
            // The beginning of a form, which is none.
            1 => (select(credentials.clone()), any::<prop::sample::Index>())
                .prop_map(|(credential, cut)| credential[..cut.index(credential.len())].to_owned()),
        ];
        (
            Just(credentials),
            vec(piece, 0..8).prop_map(|pieces| pieces.concat()),
        )
    })
}

fn contains(text: &[u8], form: &[u8]) -> bool {
    !form.is_empty() && text.windows(form.len()).any(|part| part == form)
}

/// `text` cut where `cuts` say, each a place in what is left.
fn cut_up<'t>(text: &'t [u8], cuts: &[prop::sample::Index]) -> Vec<&'t [u8]> {
    let mut pieces = Vec::new();
    let mut rest = text;
    for cut in cuts {
        let (piece, after) = rest.split_at(cut.index(rest.len() + 1));
        pieces.push(piece);
        rest = after;
    }
    pieces.push(rest);
    pieces
}

proptest! {
    #[test]
    fn no_cut_of_a_text_lets_a_credential_through(
        (credentials, text) in credentials_in_a_text(),
        cuts in vec(any::<prop::sample::Index>(), 0..6),
    ) {
        let secrets: Vec<&str> = credentials.iter().map(String::as_str).collect();
        let forms = Forms::of_credentials(&secrets);
        let whole = forms.whole(text.as_bytes());
        for form in credentials.iter().flat_map(|credential| known_forms(credential)) {
            prop_assert!(!contains(&whole, form.as_bytes()), "{:?} in {:?}", form, whole);
        }

        let mut stream = forms.stream();
        let mut out = Vec::new();
        for piece in cut_up(text.as_bytes(), &cuts) {
            out.extend(stream.push(piece));
            // What is out stays out: it is the beginning of the whole.
            prop_assert!(whole.starts_with(&out));
        }
        out.extend(stream.finish());
        prop_assert_eq!(&out, &whole);

        // Stopped short, what is held is masked and never let out.
        let mut stream = forms.stream();
        let pushed = stream.push(text.as_bytes());
        prop_assert!(whole.starts_with(&pushed));
        let end = if pushed.len() < whole.len() { MASK.as_bytes() } else { b"" };
        prop_assert_eq!(stream.cut(), end);
    }

    #[test]
    fn a_form_that_holds_another_is_masked_whole(
        inner in "[d-f]{8,10}",
        (before, after) in ("[d-f]{0,3}", "[d-f]{1,3}"),
        (head, tail) in ("[a-c ]{0,8}", "[a-c ]{0,8}"),
    ) {
        // The text's own letters are none of a credential's.
        let outer = format!("{before}{inner}{after}");
        let text = format!("{head}{outer}{tail}");
        let masked = format!("{head}{MASK}{tail}");
        for forms in [
            Forms::of_credentials(&[&inner, &outer]),
            Forms::of_credentials(&[&outer, &inner]),
            Forms::of_session_values(&[&inner, &outer]),
        ] {
            prop_assert_eq!(forms.whole(text.as_bytes()), masked.as_bytes());
        }
    }

    #[test]
    fn a_text_that_holds_no_form_is_let_through_as_it_is(
        credentials in vec("[d-f]{4,8}", 1..3),
        text in "[a-c ]{0,48}",
    ) {
        // No letter of the text is in a credential, its base64 begins with
        // a capital and its hexadecimal is digits.
        let secrets: Vec<&str> = credentials.iter().map(String::as_str).collect();
        let forms = Forms::of_credentials(&secrets);
        prop_assert_eq!(forms.whole(text.as_bytes()), text.as_bytes());
        let mut stream = forms.stream();
        prop_assert_eq!(stream.push(text.as_bytes()), text.as_bytes());
        prop_assert!(stream.cut().is_empty());
    }

    #[test]
    fn no_cut_of_a_sessions_output_lets_a_value_through(
        values in vec("[a-c0-2_.-]{0,12}( [a-c0-2_.-]{0,12})?", 1..4),
        pieces in vec(prop_oneof![Just(None), "[a-c0-2 _.-]{0,6}".prop_map(Some)], 0..8),
        picks in vec(any::<prop::sample::Index>(), 8),
        cuts in vec(any::<prop::sample::Index>(), 0..6),
    ) {
        let text: String = pieces
            .iter()
            .zip(&picks)
            .map(|(piece, pick)| piece.clone().unwrap_or_else(|| pick.get(&values).clone()))
            .collect();
        let named: Vec<&str> = values.iter().map(String::as_str).collect();
        let forms = Forms::of_session_values(&named);
        let whole = forms.whole(text.as_bytes());
        for value in &values {
            let last = value.rsplit(' ').next().unwrap();
            for form in [value.as_str(), last] {
                if form.len() >= prima::mask::MIN_SESSION_VALUE_BYTES {
                    prop_assert!(!contains(&whole, form.as_bytes()), "{:?} in {:?}", form, whole);
                }
            }
        }
        let mut stream = forms.stream();
        let mut out = Vec::new();
        for piece in cut_up(text.as_bytes(), &cuts) {
            out.extend(stream.push(piece));
            prop_assert!(whole.starts_with(&out));
        }
        out.extend(stream.finish());
        prop_assert_eq!(out, whole);
    }

    #[test]
    fn two_secrets_are_the_same_when_their_bytes_are(a in bytes(), b in bytes()) {
        prop_assert_eq!(secret::eq_ct(&a, &b), a == b);
        prop_assert!(secret::eq_ct(&a, &a.clone()));
        let mut wire = a.clone();
        let read = secret::from_wire(&mut wire);
        prop_assert!(wire.iter().all(|byte| *byte == 0));
        prop_assert!(read.eq_ct(&prima::Secret::new(a)));
    }
}
