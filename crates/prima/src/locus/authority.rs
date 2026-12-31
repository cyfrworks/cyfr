// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The authority an assignment carries: the one node of a manifest a run
//! holds, its limits and its egress (`authority_wire.json`).

use crate::json::{MAX_SAFE_INTEGER, Members, Value, object};
use crate::net;

/// What one run may use, as its manifest's node declares it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Limits {
    pub max_concurrent_tasks: u64,
    pub max_memory_bytes: u64,
    pub max_request_size: u64,
    pub max_response_size: u64,
    pub rate_requests: u64,
    /// Written as `parse_duration` reads it.
    pub rate_window: String,
    pub timeout: String,
}

impl Default for Limits {
    /// What a run bound to no node is held to.
    fn default() -> Self {
        Self {
            max_concurrent_tasks: 1,
            max_memory_bytes: 64 * 1024 * 1024,
            max_request_size: 1024 * 1024,
            max_response_size: 5 * 1024 * 1024,
            rate_requests: 100,
            rate_window: "1m".into(),
            timeout: "30s".into(),
        }
    }
}

/// The milliseconds `text` spells: an optional sign and digits, then `ms`,
/// `s`, `m`, `h` or nothing, which is seconds.
pub fn parse_duration(text: &str) -> Option<i64> {
    let units = [("ms", 1), ("s", 1_000), ("m", 60_000), ("h", 3_600_000)];
    let (digits, unit) = units
        .iter()
        .find_map(|(suffix, unit)| text.strip_suffix(suffix).map(|digits| (digits, *unit)))
        .unwrap_or((text, 1_000));
    let unsigned = digits.strip_prefix(['+', '-']).unwrap_or(digits);
    if unsigned.is_empty() || !unsigned.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse::<i64>().ok()?.checked_mul(unit)
}

/// A value outside this wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Refused;

fn exactly<'a>(value: &'a Value, names: &[&str]) -> Result<&'a Members, Refused> {
    let members = value.as_object().ok_or(Refused)?;
    let known = members.len() == names.len() && names.iter().all(|name| members.contains_key(name));
    known.then_some(members).ok_or(Refused)
}

fn member<'a>(members: &'a Members, name: &str) -> Result<&'a Value, Refused> {
    members.get(name).ok_or(Refused)
}

fn count(value: &Value) -> Result<u64, Refused> {
    value.as_integer().ok_or(Refused)
}

/// A duration no shorter than `least` milliseconds.
fn duration(value: &Value, least: i64) -> Result<String, Refused> {
    let text = value.as_text().ok_or(Refused)?;
    parse_duration(text)
        .filter(|ms| *ms >= least)
        .ok_or(Refused)?;
    Ok(text.to_owned())
}

impl Limits {
    /// The milliseconds a run may take: none where `timeout` is no duration,
    /// which `Authority::read` refuses.
    pub fn timeout_ms(&self) -> u64 {
        parse_duration(&self.timeout)
            .and_then(|ms| ms.try_into().ok())
            .unwrap_or_default()
    }

    fn read(value: &Value) -> Result<Self, Refused> {
        let limits = exactly(
            value,
            &[
                "max_concurrent_tasks",
                "max_memory_bytes",
                "max_request_size",
                "max_response_size",
                "rate_limit",
                "timeout",
            ],
        )?;
        let rate = exactly(member(limits, "rate_limit")?, &["requests", "window"])?;
        Ok(Self {
            max_concurrent_tasks: count(member(limits, "max_concurrent_tasks")?)?,
            max_memory_bytes: count(member(limits, "max_memory_bytes")?)?,
            max_request_size: count(member(limits, "max_request_size")?)?,
            max_response_size: count(member(limits, "max_response_size")?)?,
            rate_requests: count(member(rate, "requests")?)?,
            // No window counts nothing.
            rate_window: duration(member(rate, "window")?, 1)?,
            timeout: duration(member(limits, "timeout")?, 0)?,
        })
    }

    /// As a node carries them. A count past 2^53 − 1 is refused.
    fn write(&self) -> Result<Value, Refused> {
        let count = |value: u64| {
            (value <= MAX_SAFE_INTEGER)
                .then(|| Value::from(value))
                .ok_or(Refused)
        };
        Ok(object([
            ("max_concurrent_tasks", count(self.max_concurrent_tasks)?),
            ("max_memory_bytes", count(self.max_memory_bytes)?),
            ("max_request_size", count(self.max_request_size)?),
            ("max_response_size", count(self.max_response_size)?),
            (
                "rate_limit",
                object([
                    ("requests", count(self.rate_requests)?),
                    ("window", self.rate_window.as_str().into()),
                ]),
            ),
            ("timeout", self.timeout.as_str().into()),
        ]))
    }
}

/// Where a run may send requests, as its manifest declares it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Egress {
    pub domains: Vec<String>,
    pub methods: Vec<String>,
    pub schemes: Vec<String>,
    pub private_ips: Vec<String>,
}

impl Egress {
    /// Whether the manifest reaches this request. The person's answer and
    /// the address are asked after it.
    pub fn allows(&self, scheme: &str, host: &str, method: &str) -> bool {
        self.schemes.iter().any(|allowed| allowed == scheme)
            && net::domain_allowed(host, &self.domains)
            && net::method_allowed(method, &self.methods)
    }

    fn read(value: &Value) -> Result<Self, Refused> {
        let members = value.as_object().ok_or(Refused)?;
        let mut egress = Self::default();
        for (name, value) in members.iter() {
            let list = match name {
                "domains" => &mut egress.domains,
                "methods" => &mut egress.methods,
                "schemes" => &mut egress.schemes,
                "private_ips" => &mut egress.private_ips,
                _ => return Err(Refused),
            };
            if *value == Value::Null {
                continue;
            }
            *list = value
                .as_list()
                .ok_or(Refused)?
                .iter()
                .map(|item| item.as_text().map(str::to_owned).ok_or(Refused))
                .collect::<Result<_, _>>()?;
        }
        Ok(egress)
    }

    fn write(&self) -> Value {
        let list =
            |items: &[String]| Value::List(items.iter().map(|item| item.as_str().into()).collect());
        object([
            ("domains", list(&self.domains)),
            ("methods", list(&self.methods)),
            ("private_ips", list(&self.private_ips)),
            ("schemes", list(&self.schemes)),
        ])
    }
}

/// What a run holds: one entry's node, or nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Authority {
    /// The entry's reference without its version, or none for a run bound
    /// to no node.
    pub node: Option<String>,
    pub limits: Limits,
    pub egress: Egress,
}

impl Authority {
    /// The authority `value` carries, in the parts a runner reads.
    pub fn read(value: &Value) -> Result<Self, Refused> {
        let cursor = value.get("cursor").ok_or(Refused)?;
        let node = if cursor.as_text() == Some("unbound") {
            None
        } else {
            let name = member(exactly(cursor, &["bound"])?, "bound")?;
            Some(name.as_text().ok_or(Refused)?.to_owned())
        };
        let limits = match &node {
            None => Limits::default(),
            Some(name) => {
                let nodes = value.get("policy").and_then(|policy| policy.get("nodes"));
                let node = nodes.and_then(|nodes| nodes.get(name)).ok_or(Refused)?;
                Limits::read(node.get("limits").ok_or(Refused)?)?
            }
        };
        let egress = match value.get("resources") {
            None => Egress::default(),
            Some(resources) => match resources.as_object().ok_or(Refused)?.get("egress") {
                None => Egress::default(),
                Some(egress) => Egress::read(egress)?,
            },
        };
        Ok(Self {
            node,
            limits,
            egress,
        })
    }

    /// The authority of a root run of `node`, whose manifest digest is
    /// `digest` and whose budget is `budget`.
    pub fn write_root(&self, digest: &str, budget: &str) -> Result<Value, Refused> {
        let node = self.node.as_deref().ok_or(Refused)?;
        let resources = object([("egress", self.egress.write())]);
        let edges = object([("@ingress", resources.clone())]);
        let policy = object([
            ("canonical", "jcs-1".into()),
            (
                "nodes",
                object([(
                    node,
                    object([("edges", edges), ("limits", self.limits.write()?)]),
                )]),
            ),
        ]);
        Ok(object([
            ("activation", object([(node, digest.into())])),
            ("budget", object([("id", budget.into())])),
            ("chain", Value::List(vec![node.into()])),
            ("cursor", object([("bound", node.into())])),
            ("depth", 0u64.into()),
            ("policy", policy),
            ("resources", resources),
            ("source_ref", node.into()),
        ]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json;
    use crate::testkit::{text, vectors};

    fn value(value: &serde_json::Value) -> Value {
        json::read(value.to_string().as_bytes()).unwrap()
    }

    #[test]
    fn authority_wire() {
        let vectors = vectors("authority_wire");
        vectors.assert_sections(
            &["version", "read", "refused", "durations", "egress"],
            // What a platform caps every limit at, and how long a run waits at
            // cards: the owner of runs says both.
            &["ceiling", "at_cards_ms"],
        );
        assert_eq!(vectors.section("version"), 1);
        for case in vectors.cases("read") {
            let read = Authority::read(&value(&case["authority"]));
            let limits = read.map(|authority| authority.limits.write().unwrap());
            assert_eq!(limits, Ok(value(&case["limits"])), "{}", case["why"]);
        }
        for case in vectors.cases("refused") {
            let read = Authority::read(&value(&case["authority"]));
            assert_eq!(read, Err(Refused), "{}", case["why"]);
        }
        for case in vectors.cases("egress") {
            let read = Authority::read(&value(&case["authority"])).map(|read| read.egress.write());
            let expected = case["egress"].as_object().map(|_| value(&case["egress"]));
            assert_eq!(read.ok(), expected, "{case}");
        }
    }

    #[test]
    fn authority_wire_durations() {
        for case in vectors("authority_wire").cases("durations") {
            // Past 64 bits of milliseconds, which one carried reader
            // holds and no other does.
            let expected = if case.get("go").is_some() {
                None
            } else {
                case["ms"].as_i64()
            };
            assert_eq!(parse_duration(text(&case["text"])), expected, "{case}");
        }
    }

    #[test]
    fn host_api_edge_checks() {
        for case in vectors("host_api").cases("edge_checks") {
            let egress = Egress::read(&value(&case["egress"])).unwrap();
            let (scheme, host) = (text(&case["scheme"]), text(&case["host"]));
            let method = text(&case["method"]);
            let why = &case["why"];
            assert_eq!(
                net::domain_allowed(host, &egress.domains),
                case["domain_allowed"] == true,
                "{why}"
            );
            assert_eq!(
                net::method_allowed(method, &egress.methods),
                case["method_allowed"] == true,
                "{why}"
            );
            let all = ["domain_allowed", "method_allowed", "scheme_allowed"];
            let allowed = all.iter().all(|part| case[*part] == true);
            assert_eq!(egress.allows(scheme, host, method), allowed, "{why}");
        }
    }

    #[test]
    fn a_root_authority_reads_back() {
        let authority = Authority {
            node: Some("r:local.http".into()),
            limits: Limits {
                max_concurrent_tasks: 4,
                ..Limits::default()
            },
            egress: Egress {
                domains: vec!["*".into()],
                methods: vec!["GET".into()],
                schemes: vec!["https".into()],
                private_ips: vec![],
            },
        };
        let wire = authority.write_root("sha256:00", "bgt_1").unwrap();
        assert_eq!(Authority::read(&wire), Ok(authority));
    }
}
