// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a credential may travel.

use std::collections::BTreeSet;
use std::fmt;

use serde::de::IntoDeserializer;
use serde::de::value::{self, StrDeserializer};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::op::{Bounded, OutOfBounds, check_each, check_integer, check_len, check_text};
use crate::{name_only, object_only};

/// The most hosts, methods or path prefixes one destination names.
pub const MAX_LIST: usize = 16;
/// The most bytes of a path prefix of one that is kept. Any two fit one fact of
/// a card, so that a card has room for all of the largest destination, whole:
/// whoever signs for where a credential goes reads all of it.
pub const MAX_PREFIX_BYTES: usize = 255;

/// A host a destination names: one name, or every name below one.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum HostPattern {
    Exact(String),
    /// `*.name`, without its `*.`.
    Below(String),
}

/// Text that is no host pattern, method or path prefix.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidDestination(pub &'static str);

impl fmt::Display for InvalidDestination {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "not a destination's {}", self.0)
    }
}

impl std::error::Error for InvalidDestination {}

/// A lowercase name of `least` labels or more, with no trailing dot.
fn is_host(text: &str, least: usize) -> bool {
    let label = |label: &str| {
        (1..=63).contains(&label.len())
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    };
    text.len() <= 253 && text.split('.').all(label) && text.split('.').count() >= least
}

impl HostPattern {
    pub fn parse(text: &str) -> Result<Self, InvalidDestination> {
        match text.strip_prefix("*.") {
            Some(base) if is_host(base, 2) => Ok(Self::Below(base.to_owned())),
            None if is_host(text, 1) => Ok(Self::Exact(text.to_owned())),
            _ => Err(InvalidDestination("host")),
        }
    }

    fn covers(&self, host: &str) -> bool {
        match self {
            Self::Exact(name) => name == host,
            Self::Below(base) => host
                .strip_suffix(base.as_str())
                .is_some_and(|head| head.len() > 1 && head.ends_with('.')),
        }
    }

    /// Whether every name this covers, `other` covers too.
    pub fn is_within(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Exact(name), _) => other.covers(name),
            (Self::Below(base), Self::Below(wider)) => base == wider || other.covers(base),
            (Self::Below(_), Self::Exact(_)) => false,
        }
    }
}

impl fmt::Display for HostPattern {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Exact(name) => f.write_str(name),
            Self::Below(base) => write!(f, "*.{base}"),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(remote = "Self", rename_all = "snake_case")]
pub enum Scheme {
    Https,
    /// Only where a binding itself says so.
    Http,
}

impl Scheme {
    /// As an address and a destination spell it.
    pub const fn word(&self) -> &'static str {
        match self {
            Self::Https => "https",
            Self::Http => "http",
        }
    }
}

name_only!(Scheme, Method);
object_only!(Destination);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(remote = "Self", rename_all = "UPPERCASE")]
pub enum Method {
    Get,
    Head,
    Post,
    Put,
    Patch,
    Delete,
    Options,
}

impl Method {
    /// As a request and a destination spell it.
    pub const fn word(&self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Head => "HEAD",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Patch => "PATCH",
            Self::Delete => "DELETE",
            Self::Options => "OPTIONS",
        }
    }

    /// The one `word` spells, in just that spelling.
    pub fn parse(word: &str) -> Option<Self> {
        let word: StrDeserializer<'_, value::Error> = word.into_deserializer();
        <Self as Deserialize>::deserialize(word).ok()
    }
}

/// A path prefix that matches whole segments: `/v1` covers `/v1` and
/// `/v1/chat`, and never `/v10`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PathPrefix(String);

/// Whether `path` has one spelling: it begins with `/`, and holds no empty
/// or dot segment, escape, parameter, query or fragment. What is refused
/// here is never rewritten, so what was checked is what is sent.
fn is_plain_path(path: &str) -> bool {
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"-._~!$&'()*+,=:@".contains(&b);
    let Some(rest) = path.strip_prefix('/') else {
        return false;
    };
    let segments: Vec<&str> = rest.split('/').collect();
    path.len() <= 2_048
        && segments.iter().enumerate().all(|(index, segment)| {
            let last = index + 1 == segments.len();
            (last || !segment.is_empty())
                && !matches!(*segment, "." | "..")
                && segment.bytes().all(plain)
        })
}

impl PathPrefix {
    pub fn parse(text: &str) -> Result<Self, InvalidDestination> {
        is_plain_path(text)
            .then(|| Self(text.strip_suffix('/').unwrap_or(text).to_owned()))
            .ok_or(InvalidDestination("path"))
    }

    fn covers(&self, path: &str) -> bool {
        path.strip_prefix(self.0.as_str())
            .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
    }
}

impl fmt::Display for PathPrefix {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(if self.0.is_empty() { "/" } else { &self.0 })
    }
}

macro_rules! text_serde {
    ($name:ident) => {
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.collect_str(self)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                Self::parse(&text).map_err(serde::de::Error::custom)
            }
        }
    };
}

text_serde!(HostPattern);
text_serde!(PathPrefix);

/// The requests a credential may be attached to. An empty list of hosts or
/// methods covers nothing, and no paths means every path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Destination {
    pub hosts: Vec<HostPattern>,
    pub scheme: Scheme,
    pub port: u16,
    pub methods: Vec<Method>,
    pub paths: Vec<PathPrefix>,
}

/// What a request says of where it goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Target<'a> {
    pub scheme: Scheme,
    /// Lowercase, without a trailing dot.
    pub host: &'a str,
    pub port: u16,
    pub method: Method,
    /// Without its query.
    pub path: &'a str,
}

impl Destination {
    /// Whether the credential may be attached to this request.
    pub fn covers(&self, target: &Target<'_>) -> bool {
        self.scheme == target.scheme
            && self.port == target.port
            && self.methods.contains(&target.method)
            && is_host(target.host, 1)
            && self.hosts.iter().any(|host| host.covers(target.host))
            && is_plain_path(target.path)
            && (self.has_every_path() || self.paths.iter().any(|path| path.covers(target.path)))
    }

    /// Whether every path of its hosts is covered, however that is spelled: by
    /// naming none, or by `/`.
    pub fn has_every_path(&self) -> bool {
        self.paths.is_empty() || self.paths.iter().any(|path| path.0.is_empty())
    }

    /// What goes to no host by no method: a secret that is sent nowhere.
    pub const fn nowhere() -> Self {
        Self {
            hosts: Vec::new(),
            scheme: Scheme::Https,
            port: 443,
            methods: Vec::new(),
            paths: Vec::new(),
        }
    }

    /// What both cover: of two hosts or paths of which one is within the other, that
    /// one. That is nothing where their schemes or ports differ.
    pub fn both(&self, other: &Self) -> Self {
        if (self.scheme, self.port) != (other.scheme, other.port) {
            return Self::nowhere();
        }
        let narrower = |one: &HostPattern, other: &HostPattern| {
            let is_within = one.is_within(other);
            (is_within || other.is_within(one)).then(|| if is_within { one } else { other }.clone())
        };
        let below = |one: &PathPrefix, other: &PathPrefix| {
            let is_below = other.covers(&one.0);
            (is_below || one.covers(&other.0)).then(|| if is_below { one } else { other }.clone())
        };
        let methods = self.methods.iter().filter(|it| other.methods.contains(it));
        let paths = match (self.has_every_path(), other.has_every_path()) {
            (true, true) => Vec::new(),
            (true, false) => each_with_each(&other.paths, &other.paths, below),
            (false, true) => each_with_each(&self.paths, &self.paths, below),
            (false, false) => each_with_each(&self.paths, &other.paths, below),
        };
        Self {
            hosts: each_with_each(&self.hosts, &other.hosts, narrower),
            methods: methods.copied().collect(),
            paths,
            ..*self
        }
    }

    /// Whether there is a request that both cover.
    pub fn meets(&self, other: &Self) -> bool {
        let is_on = |host: &HostPattern| {
            let mut others = other.hosts.iter();
            others.any(|it| it.is_within(host) || host.is_within(it))
        };
        let is_at = |path: &PathPrefix| {
            let mut others = other.paths.iter();
            others.any(|it| it.covers(&path.0) || path.covers(&it.0))
        };
        self.scheme == other.scheme
            && self.port == other.port
            && self.methods.iter().any(|it| other.methods.contains(it))
            && self.hosts.iter().any(is_on)
            && (self.has_every_path() || other.has_every_path() || self.paths.iter().any(is_at))
    }

    /// Whether every request this covers, `other` covers too. Narrowing a
    /// credential is this and nothing else.
    pub fn is_within(&self, other: &Self) -> bool {
        self.scheme == other.scheme
            && self.port == other.port
            && self
                .methods
                .iter()
                .all(|method| other.methods.contains(method))
            && self
                .hosts
                .iter()
                .all(|host| other.hosts.iter().any(|wider| host.is_within(wider)))
            && (other.has_every_path()
                || !self.has_every_path()
                    && self
                        .paths
                        .iter()
                        .all(|path| other.paths.iter().any(|wider| wider.covers(&path.0))))
    }
}

/// What `of` makes of each of `ones` with each of `others`, each once.
fn each_with_each<T: Ord>(ones: &[T], others: &[T], of: impl Fn(&T, &T) -> Option<T>) -> Vec<T> {
    let pairs = ones
        .iter()
        .flat_map(|one| others.iter().map(move |other| (one, other)));
    let each: BTreeSet<_> = pairs.filter_map(|(one, other)| of(one, other)).collect();
    each.into_iter().collect()
}

impl Bounded for Destination {
    fn check(&self) -> Result<(), OutOfBounds> {
        check_len("hosts", self.hosts.len(), 1, MAX_LIST)?;
        check_len("methods", self.methods.len(), 1, MAX_LIST)?;
        check_len("paths", self.paths.len(), 0, MAX_LIST)?;
        let within = |path: &PathPrefix| check_text("paths", &path.0, 0, MAX_PREFIX_BYTES);
        check_each("paths", &self.paths, within)?;
        check_integer("port", self.port.into(), 1, u16::MAX.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn to(hosts: &[&str], methods: &[Method], paths: &[&str]) -> Destination {
        Destination {
            hosts: hosts
                .iter()
                .map(|host| HostPattern::parse(host).unwrap())
                .collect(),
            scheme: Scheme::Https,
            port: 443,
            methods: methods.to_vec(),
            paths: paths
                .iter()
                .map(|path| PathPrefix::parse(path).unwrap())
                .collect(),
        }
    }

    fn post(host: &'static str, path: &'static str) -> Target<'static> {
        Target {
            scheme: Scheme::Https,
            host,
            port: 443,
            method: Method::Post,
            path,
        }
    }

    #[test]
    fn a_host_pattern_is_a_name_or_every_name_below_one() {
        for text in ["api.openai.com", "*.openai.com", "localhost", "a-1.example"] {
            assert_eq!(HostPattern::parse(text).unwrap().to_string(), text);
        }
        for text in [
            "*",
            "*.",
            "*.com",
            "",
            ".",
            "a..b",
            "API.openai.com",
            "api.openai.com.",
            "-a.com",
            "a_b.com",
            "*.*.com",
            "a.*.com",
            "é.com",
        ] {
            assert_eq!(
                HostPattern::parse(text),
                Err(InvalidDestination("host")),
                "{text}"
            );
        }
    }

    #[test]
    fn a_path_with_two_spellings_is_refused() {
        for path in [
            "", "v1", "//a", "/a//b", "/a/./b", "/a/../b", "/..", "/a%2fb", "/a%2e", "/a;b",
            "/a?b", "/a#b", "/a\\b", "/a b", "/é",
        ] {
            assert_eq!(
                PathPrefix::parse(path),
                Err(InvalidDestination("path")),
                "{path}"
            );
            let open = to(&["a.example"], &[Method::Post], &[]);
            let target = Target {
                path,
                ..post("a.example", "/")
            };
            assert!(!open.covers(&target), "{path}");
        }
    }

    #[test]
    fn a_destination_covers_whole_segments_and_whole_labels() {
        let chat = to(
            &["api.openai.com", "*.example.com"],
            &[Method::Post],
            &["/v1"],
        );
        for (host, path) in [
            ("api.openai.com", "/v1"),
            ("api.openai.com", "/v1/chat"),
            ("a.example.com", "/v1/"),
            ("a.b.example.com", "/v1/x"),
        ] {
            assert!(chat.covers(&post(host, path)), "{host}{path}");
        }
        for (host, path) in [
            ("api.openai.com", "/v10"),
            ("api.openai.com", "/"),
            ("example.com", "/v1"),
            ("xexample.com", "/v1"),
            (".example.com", "/v1"),
            ("openai.com", "/v1"),
            ("API.openai.com", "/v1"),
        ] {
            assert!(!chat.covers(&post(host, path)), "{host}{path}");
        }
        let target = post("api.openai.com", "/v1");
        assert!(!chat.covers(&Target {
            method: Method::Get,
            ..target
        }));
        assert!(!chat.covers(&Target {
            port: 8443,
            ..target
        }));
        assert!(!chat.covers(&Target {
            scheme: Scheme::Http,
            ..target
        }));
    }

    #[test]
    fn what_both_cover_is_the_narrower_of_each_part() {
        use Method::{Get, Post};
        let names = ["a.test", "b.test", "*.example.com"];
        let one = to(&names, &[Get, Post], &["/v1", "/v2/x"]);
        let other = to(
            &["api.example.com", "*.a.example.com", "b.test", "c.test"],
            &[Post],
            &["/v1/chat", "/v1/files", "/v2", "/v3"],
        );
        let both = to(
            &["api.example.com", "b.test", "*.a.example.com"],
            &[Post],
            &["/v1/chat", "/v1/files", "/v2/x"],
        );
        assert_eq!(one.both(&other), both);
        assert_eq!(other.both(&one), both);
        assert!(both.is_within(&one) && both.is_within(&other));
        // Of another scheme or port they have nothing in common.
        for elsewhere in [
            Destination {
                port: 8443,
                ..one.clone()
            },
            Destination {
                scheme: Scheme::Http,
                ..one.clone()
            },
        ] {
            assert_eq!(one.both(&elsewhere), Destination::nowhere());
        }
        // No paths, or `/` among them, is every path.
        for every in [&[] as &[&str], &["/", "/v9"]] {
            let open = to(&names, &[Get, Post], every);
            assert_eq!(open.both(&one), one);
            assert_eq!(one.both(&open), one);
            assert!(open.both(&open).paths.is_empty());
        }
    }

    #[test]
    fn within_is_no_wider_in_any_part() {
        use Method::{Get, Post};
        let base = to(&["*.example.com"], &[Get, Post], &["/v1"]);
        for narrower in [
            base.clone(),
            to(&["a.example.com"], &[Get, Post], &["/v1"]),
            to(&["*.a.example.com"], &[Post], &["/v1/chat"]),
        ] {
            assert!(narrower.is_within(&base), "{narrower:?}");
        }
        for wider in [
            to(&["example.com"], &[Post], &["/v1"]),
            to(&["*.example.com", "b.test"], &[Post], &["/v1"]),
            to(&["a.example.com"], &[Method::Delete], &["/v1"]),
            to(&["a.example.com"], &[Post], &[]),
            to(&["a.example.com"], &[Post], &["/"]),
            to(&["a.example.com"], &[Post], &["/v2"]),
            Destination {
                port: 8443,
                ..base.clone()
            },
            Destination {
                scheme: Scheme::Http,
                ..base.clone()
            },
        ] {
            assert!(!wider.is_within(&base), "{wider:?}");
        }
        assert!(!to(&["*.example.com"], &[Post], &[]).is_within(&to(
            &["a.example.com"],
            &[Post],
            &[]
        )));
    }

    /// Naming no path and naming `/` are one: neither is wider than the other,
    /// and each is wider than any path below.
    #[test]
    fn every_path_is_one_thing_however_it_is_spelled() {
        let of = |paths: &[&str]| to(&["a.example"], &[Method::Post], paths);
        let every = [of(&[]), of(&["/"]), of(&["/v1", "/"])];
        for one in &every {
            assert!(one.covers(&post("a.example", "/any/where")), "{one:?}");
            for other in &every {
                assert!(one.is_within(other), "{one:?} in {other:?}");
            }
            assert!(of(&["/v1"]).is_within(one), "{one:?}");
            assert!(!one.is_within(&of(&["/v1"])), "{one:?}");
        }
    }

    #[test]
    fn two_meet_where_one_request_can_go_with_both() {
        use Method::{Get, Post};
        let base = to(
            &["*.example.com", "b.test"],
            &[Get, Post],
            &["/v1", "/v2/a"],
        );
        for other in [
            base.clone(),
            to(&["a.example.com"], &[Post], &[]),
            to(&["a.example.com"], &[Post], &["/"]),
            to(&["c.test", "b.test"], &[Get], &["/v1/chat"]),
            to(&["*.a.example.com"], &[Get], &["/v2"]),
        ] {
            assert!(base.meets(&other) && other.meets(&base), "{other:?}");
        }
        for other in [
            to(&["example.com"], &[Post], &[]),
            to(&["b.test"], &[Method::Delete], &[]),
            to(&["b.test"], &[Post], &["/v10", "/v2/b"]),
            Destination {
                port: 8443,
                ..base.clone()
            },
            Destination {
                scheme: Scheme::Http,
                ..base.clone()
            },
            Destination::nowhere(),
        ] {
            assert!(!base.meets(&other) && !other.meets(&base), "{other:?}");
        }
    }

    #[test]
    fn nowhere_covers_nothing_and_nothing_is_within_it() {
        let nowhere = Destination::nowhere();
        assert!(!nowhere.covers(&post("a.example", "/")));
        let somewhere = to(&["a.example"], &[Method::Post], &["/v1"]);
        assert!(!somewhere.is_within(&nowhere));
    }

    #[test]
    fn a_destination_crosses_as_text() {
        let json = r#"{"hosts":["api.telegram.org"],"scheme":"https","port":443,"methods":["POST"],"paths":["/"]}"#;
        let destination: Destination = serde_json::from_str(json).unwrap();
        assert_eq!(serde_json::to_string(&destination).unwrap(), json);
        assert!(serde_json::from_str::<Destination>(&json.replace("443", "443,\"x\":1")).is_err());
    }

    #[test]
    fn a_method_s_word_is_the_one_it_is_written_as() {
        use Method::{Delete, Get, Head, Options, Patch, Post, Put};
        for method in [Get, Head, Post, Put, Patch, Delete, Options] {
            assert_eq!(serde_json::to_value(method).unwrap(), method.word());
        }
    }
}
