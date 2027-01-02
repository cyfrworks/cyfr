// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a value of each type of Prima's that a contract may name is written.
//! Prima's own readers decide; this is the same grammar for whoever has the
//! contract and not Prima, held to the vectors those readers are held to.

use std::net::IpAddr;

use serde_json::Value;

/// The kinds of id each type of one is of, by what it begins with.
const IDS: [(&str, &[&str]); 16] = [
    ("prima::AthanorId", &["ath"]),
    ("prima::CardId", &["card"]),
    ("prima::EntryId", &["ent"]),
    ("prima::MessageId", &["msg"]),
    ("prima::OfferId", &["ofr"]),
    ("prima::PersonId", &["usr"]),
    ("prima::RestoreId", &["rst"]),
    ("prima::RunId", &["exec"]),
    ("prima::SessionId", &["ses"]),
    ("prima::ShareId", &["shr"]),
    ("prima::SharedThreadId", &["sth"]),
    ("prima::StandingId", &["std"]),
    ("prima::TileId", &["til"]),
    ("prima::ThreadId", &["thr"]),
    ("prima::ThreadRef", &["thr", "sth"]),
    ("prima::TurnId", &["turn"]),
];

/// Whether `text` is one of the type `rust` names, or none for a type nobody
/// said here how to write.
pub fn is_text(rust: &str, text: &str) -> Option<bool> {
    if let Some(prefixes) = id_prefixes(rust) {
        return Some(prefixes.iter().any(|prefix| is_id(prefix, text)));
    }
    match rust {
        "prima::HomeId" => Some(is_home(text)),
        "prima::EntryRef" => Some(is_entry_ref(text)),
        "prima::placement::Placement" => Some(is_placement(text)),
        _ => None,
    }
}

fn id_prefixes(rust: &str) -> Option<&'static [&'static str]> {
    IDS.iter()
        .find(|(name, _)| *name == rust)
        .map(|(_, prefixes)| *prefixes)
}

/// The spelling of Prima's identifiers in a JSON Schema pattern.
pub(crate) fn id_pattern(rust: &str) -> Option<String> {
    if rust == "prima::HomeId" {
        return Some("^[a-z2-7]{16}$".to_owned());
    }
    let prefixes = id_prefixes(rust)?.join("|");
    Some(format!(
        "^(?:{prefixes})_[0-9a-f]{{8}}-[0-9a-f]{{4}}-7[0-9a-f]{{3}}-[89ab][0-9a-f]{{3}}-[0-9a-f]{{12}}$"
    ))
}

/// The characters that bytes are written in by base64url, in a JSON Schema pattern.
pub(crate) const BASE64URL: &str = "^[A-Za-z0-9_-]*$";

/// Whether `text` has no others.
pub(crate) fn is_base64url(text: &str) -> bool {
    let is_one = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_');
    text.bytes().all(is_one)
}

/// The same for an object.
pub fn is_object(rust: &str, value: &Value) -> Option<bool> {
    let each = |name: &str, is_one: fn(&str) -> bool| {
        let mut items = value[name].as_array().into_iter().flatten();
        items.all(|item| item.as_str().is_some_and(is_one))
    };
    let may = |at: &str, is_one: fn(&str) -> bool| {
        let held = value.pointer(at).and_then(Value::as_str);
        held.is_none_or(is_one)
    };
    match rust {
        "prima::dest::Destination" => {
            Some(each("hosts", is_host_pattern) && each("paths", is_plain_path))
        }
        "prima::canvas::Pointing" => Some(
            each("nodes", is_node)
                && may("/row", is_node)
                && may("/pick/asset", is_digest)
                && may("/pick/geometry", is_digest)
                && may("/pick/part_name", |name| {
                    (1..=128).contains(&name.chars().count())
                })
                && value.pointer("/pick/normal").is_none_or(is_unit),
        ),
        _ => None,
    }
}

/// Whether `direction` is one unit long, in whole millionths of it: off by no
/// more than rounding each axis leaves. One whose axes are no such numbers is
/// not this one's to refuse.
fn is_unit(direction: &Value) -> bool {
    let axes = ["x", "y", "z"].map(|axis| direction[axis].as_i64().unwrap_or(0));
    let most = 1_000_000;
    if axes.iter().any(|along| !(-most..=most).contains(along)) {
        return true;
    }
    let long: i64 = axes.iter().map(|along| along * along).sum();
    ((most - 2) * (most - 2)..=(most + 2) * (most + 2)).contains(&long)
}

/// What a node of a canvas and an entry of a keyed list go by.
fn is_node(text: &str) -> bool {
    let is_letter =
        |byte: u8| byte.is_ascii_lowercase() || byte.is_ascii_digit() || b"_-".contains(&byte);
    (1..=64).contains(&text.len()) && text.bytes().all(is_letter)
}

/// `sha256:` and 64 lowercase hexadecimal digits.
pub fn is_digest(text: &str) -> bool {
    text.strip_prefix("sha256:").is_some_and(|digits| {
        digits.len() == 64
            && digits
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    })
}

/// Whether `text` is an id of the kind `prefix` names: that, `_` and a
/// UUIDv7 of RFC 9562's variant in lowercase.
pub fn is_id(prefix: &str, text: &str) -> bool {
    let tail = text
        .strip_prefix(prefix)
        .and_then(|rest| rest.strip_prefix('_'));
    tail.is_some_and(|tail| {
        tail.len() == 36
            && tail.bytes().enumerate().all(|(at, byte)| match at {
                8 | 13 | 18 | 23 => byte == b'-',
                14 => byte == b'7',
                19 => matches!(byte, b'8' | b'9' | b'a' | b'b'),
                _ => byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte),
            })
    })
}

/// 16 characters of lowercase base32.
fn is_home(text: &str) -> bool {
    let is_letter = |byte: u8| byte.is_ascii_lowercase() || (b'2'..=b'7').contains(&byte);
    text.len() == 16 && text.bytes().all(is_letter)
}

/// Lowercase letters, digits and inner hyphens.
fn is_label(text: &str) -> bool {
    let is_inner = |byte: u8| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-';
    !text.is_empty() && !text.starts_with('-') && !text.ends_with('-') && text.bytes().all(is_inner)
}

/// `major.minor.patch[-pre][+build]` (Semantic Versioning 2.0.0).
fn is_version(text: &str) -> bool {
    let is_digits = |part: &str| part.bytes().all(|byte| byte.is_ascii_digit());
    let is_number =
        |part: &str| !part.is_empty() && is_digits(part) && (part == "0" || !part.starts_with('0'));
    let is_word = |part: &str| {
        let is_inner = |byte: u8| byte.is_ascii_alphanumeric() || byte == b'-';
        !part.is_empty() && part.bytes().all(is_inner)
    };
    let cut = |text: &str, at: char| match text.split_once(at) {
        Some((text, rest)) => (text.to_owned(), Some(rest.to_owned())),
        None => (text.to_owned(), None),
    };
    let (text, build) = cut(text, '+');
    let (core, pre) = cut(&text, '-');
    core.split('.').count() == 3
        && core.split('.').all(is_number)
        && pre.is_none_or(|pre| {
            pre.split('.')
                .all(|part| is_word(part) && (is_number(part) || !is_digits(part)))
        })
        && build.is_none_or(|build| build.split('.').all(is_word))
}

/// `kind:namespace.name[:version]`.
fn is_entry_ref(text: &str) -> bool {
    let Some((kind, rest)) = text.split_once(':') else {
        return false;
    };
    let (path, version) = match rest.split_once(':') {
        Some((path, version)) => (path, Some(version)),
        None => (rest, None),
    };
    let Some((namespace, name)) = path.rsplit_once('.') else {
        return false;
    };
    // A name of the Internet's, or a person's short one.
    let is_namespace = if namespace.contains('.') {
        namespace.split('.').all(is_label) && namespace.parse::<IpAddr>().is_err()
    } else {
        is_label(namespace) && namespace.len() <= 39 && !namespace.contains("--")
    };
    text.len() <= 200
        && matches!(kind, "r" | "t" | "s")
        && is_namespace
        && is_label(name)
        && version.is_none_or(is_version)
}

/// A lowercase name, or every name below one: `*.example.com`.
fn is_host_pattern(text: &str) -> bool {
    let (name, least) = text.strip_prefix("*.").map_or((text, 1), |name| (name, 2));
    name.len() <= 253
        && name.split('.').count() >= least
        && name
            .split('.')
            .all(|label| is_label(label) && label.len() <= 63)
}

/// The headers only the client making a request sets: those that frame or
/// route it, override its method or its target, claim where it came from, or
/// say how its answer may be encoded. Every name that begins with
/// `x-forwarded-` is one too.
const THE_CLIENTS_OWN: [&str; 22] = [
    "accept-encoding",
    "connection",
    "content-length",
    "expect",
    "forwarded",
    "host",
    "keep-alive",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "true-client-ip",
    "upgrade",
    "via",
    "x-host",
    "x-http-method",
    "x-http-method-override",
    "x-method-override",
    "x-original-host",
    "x-original-url",
    "x-real-ip",
    "x-rewrite-url",
];

/// The headers that ask for a part of an answer: no credential goes in one.
const IN_PARTS: [&str; 3] = ["range", "if-range", "request-range"];

/// Where in a request a credential goes, with `{}` for it once: a header in
/// lower case, `?` and one member of the query, or what the path begins with.
/// Before a header, `socket `, a pointer to a member and ` + ` say that it is
/// that member of a socket's first message too.
fn is_placement(text: &str) -> bool {
    let is_shown = |byte: u8| matches!(byte, b' '..=b'~');
    let is_named = |name: &str, others: &[u8]| {
        let is_inner = |byte: u8| byte.is_ascii_alphanumeric() || others.contains(&byte);
        !name.is_empty() && name.bytes().all(is_inner)
    };
    let is_header = |text: &str| {
        text.split_once(": ").is_some_and(|(name, value)| {
            is_named(name, b"!#$%&'*+-.^_`|~")
                && name.len() <= 256
                && !name.bytes().any(|byte| byte.is_ascii_uppercase())
                && !THE_CLIENTS_OWN.contains(&name)
                && !IN_PARTS.contains(&name)
                && !name.starts_with("x-forwarded-")
                && value.contains("{}")
                && value.trim() == value
        })
    };
    let is_one = text.len() <= 512 && text.bytes().all(is_shown) && text.matches("{}").count() == 1;
    let is_member = |member: &str| {
        let names = member.strip_prefix('/');
        names.is_some_and(|names| names.split('/').all(|name| is_named(name, b"-_")))
    };
    let is_spelled = if let Some(rest) = text.strip_prefix("socket ") {
        let parts = rest.split_once(" + ");
        parts.is_some_and(|(member, header)| is_member(member) && is_header(header))
    } else if text.starts_with('/') {
        !text.ends_with('/') && is_plain_path(&text.replace("{}", "x"))
    } else if let Some((name, value)) = text.strip_prefix('?').and_then(|it| it.split_once('=')) {
        is_named(name, b"-._~") && value.contains("{}") && !value.contains(['&', ';', '#'])
    } else {
        is_header(text)
    };
    is_one && is_spelled
}

/// A path with one spelling: no empty or dot segment, escape, query or
/// fragment.
fn is_plain_path(text: &str) -> bool {
    let is_plain = |byte: u8| byte.is_ascii_alphanumeric() || b"-._~!$&'()*+,=:@".contains(&byte);
    let Some(rest) = text.strip_prefix('/') else {
        return false;
    };
    let last = rest.split('/').count() - 1;
    text.len() <= 2_048
        && rest.split('/').enumerate().all(|(at, segment)| {
            (at == last || !segment.is_empty())
                && !matches!(segment, "." | "..")
                && segment.bytes().all(is_plain)
        })
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// A type that is added to the schema is one somebody says how to write.
    #[test]
    fn every_type_a_contract_may_name_is_read() {
        let schema = include_str!("../../schema/catalog.schema.json");
        let schema: Value = serde_json::from_str(schema).unwrap();
        let named = |def: &str| schema["$defs"][def]["enum"].as_array().unwrap().clone();
        for rust in named("RustText") {
            let rust = rust.as_str().unwrap();
            assert_eq!(is_text(rust, "no such thing"), Some(false), "{rust}");
        }
        for rust in named("RustObject") {
            assert!(is_object(rust.as_str().unwrap(), &json!({})).is_some());
        }
        assert_eq!(is_object("prima::canvas::Pick", &json!({})), None);
        assert_eq!(IDS.len() + 3, named("RustText").len());
        assert_eq!(is_text("prima::Secret", "a"), None);
    }

    #[test]
    fn an_id_is_of_its_own_kind_and_spelling() {
        let thread = "thr_01a09fee-045b-770b-b745-a62792bb8798";
        assert_eq!(is_text("prima::ThreadId", thread), Some(true));
        assert_eq!(is_text("prima::ThreadRef", thread), Some(true));
        assert_eq!(is_text("prima::SharedThreadId", thread), Some(false));
        let shared = thread.replace("thr_", "sth_");
        assert_eq!(is_text("prima::ThreadRef", &shared), Some(true));
        // Each as long as an id is.
        for other in [
            "x".repeat(40),
            thread.replace("thr_", "ath_"),
            thread.replace("-770b-", "-470b-"),
            // Version 7 of another variant than RFC 9562's.
            thread.replace("-b745-", "-0745-"),
            thread.replace("-b745-", "-7745-"),
            thread.replace("-b745-", "-c745-"),
            thread.replace("-b745-", "-f745-"),
            thread.to_uppercase().replace("THR", "thr"),
            thread.replace('-', "0"),
            thread.replace("a627", "g627"),
        ] {
            assert_eq!(other.len(), 40);
            assert_eq!(is_text("prima::ThreadId", &other), Some(false), "{other}");
        }
        for variant in ["8", "9", "a", "b"] {
            let rfc = thread.replace("-b745-", &format!("-{variant}745-"));
            assert_eq!(is_text("prima::ThreadId", &rfc), Some(true), "{rfc}");
        }
        for (home, is_one) in [
            ("abcdefghijklmnop", true),
            ("abcdefghijkl2347", true),
            ("abcdefghijkl2389", false),
            ("ABCDEFGHIJKLMNOP", false),
            ("abcdefghijklmno", false),
        ] {
            assert_eq!(is_text("prima::HomeId", home), Some(is_one), "{home}");
        }
    }

    /// Every reader of a reference reaches the same verdict on each of these.
    #[test]
    fn an_entrys_reference_is_the_carried_vectors() {
        let vectors = include_str!("../../../contracts/vectors/entry_refs.json");
        let vectors: Value = serde_json::from_str(vectors).unwrap();
        let cases = vectors["cases"].as_array().unwrap();
        for case in cases {
            let is_one = is_text("prima::EntryRef", case["ref"].as_str().unwrap());
            assert_eq!(is_one, case["valid"].as_bool(), "{case}");
        }
        let valid = cases.iter().filter(|case| case["valid"] == true).count();
        assert!(valid > 5 && cases.len() - valid > 5);
    }

    /// The same of where in a request a credential goes.
    #[test]
    fn a_placement_is_the_carried_vectors() {
        let vectors = include_str!("../../../contracts/vectors/placements.json");
        let vectors: Value = serde_json::from_str(vectors).unwrap();
        for (section, is_one) in [("cases", true), ("refused", false)] {
            for case in vectors[section].as_array().unwrap() {
                let text = case["placement"].as_str().unwrap();
                let read = is_text("prima::placement::Placement", text);
                assert_eq!(read, Some(is_one), "{case}");
            }
        }
    }

    #[test]
    fn a_pointing_names_nodes_a_row_and_a_shape() {
        let is_one = |value: &Value| is_object("prima::canvas::Pointing", value) == Some(true);
        let digest = format!("sha256:{}", "0a".repeat(32));
        let whole = json!({
            "revision": 1, "nodes": ["hut", "note-1"], "row": "r_7",
            "pick": {
                "asset": digest, "geometry": digest, "part_name": "Plate 1",
                "normal": { "x": 577_350, "y": -577_350, "z": 577_351 }
            }
        });
        assert!(is_one(&whole) && is_one(&json!({ "revision": 0, "nodes": [] })));
        for (at, other) in [
            ("/nodes/1", json!("Hut")),
            ("/nodes/0", json!("")),
            ("/nodes/0", json!("a".repeat(65))),
            ("/row", json!("rows.r7")),
            ("/pick/asset", json!(digest.to_uppercase())),
            ("/pick/geometry", json!(&digest[7..])),
            ("/pick/part_name", json!("")),
            ("/pick/part_name", json!("é".repeat(129))),
            ("/pick/normal", json!({ "x": 0, "y": 0, "z": 0 })),
            (
                "/pick/normal",
                json!({ "x": 1_000_000, "y": 1_000_000, "z": 0 }),
            ),
            (
                "/pick/normal",
                json!({ "x": 577_352, "y": 577_352, "z": 577_352 }),
            ),
        ] {
            let mut changed = whole.clone();
            *changed.pointer_mut(at).unwrap() = other;
            assert!(!is_one(&changed), "{changed}");
        }
    }

    #[test]
    fn a_destination_names_hosts_and_paths() {
        let to = |host: &str, path: &str| json!({ "hosts": [host], "paths": [path] });
        let is_one = |value: &Value| is_object("prima::dest::Destination", value) == Some(true);
        for (host, path) in [
            ("api.example.com", "/v1"),
            ("*.example.com", "/"),
            ("localhost", "/v1/"),
        ] {
            assert!(is_one(&to(host, path)), "{host} {path}");
        }
        for host in [
            "",
            "a b",
            "API.example.com",
            "*.com",
            "-a.b",
            "https://a.b",
            "a.b.",
        ] {
            assert!(!is_one(&to(host, "/v1")), "{host}");
        }
        for path in ["", "v1", "/a//b", "/a/../b", "/%2e", "/a?b", "/a#b"] {
            assert!(!is_one(&to("a.b", path)), "{path}");
        }
    }
}
