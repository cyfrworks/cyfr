// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The authority an assignment carries, for a root and for whatever a run
//! starts under it (`authority_wire.json`).
//!
//! A child is told its own node and nothing of its parent's: not what its
//! parent may reach, and not that it may reach more.

use prima::json::{Members, Value};
use prima::locus::authority::{Authority, Refused};

/// Whose authority is written: each entry from the root to the run itself,
/// without its version, and the digest of the run's own manifest.
pub(crate) struct Line<'a> {
    pub(crate) chain: &'a [String],
    pub(crate) manifest: &'a str,
    /// What the whole tree is counted by.
    pub(crate) budget: &'a str,
}

/// `authority` as an assignment carries it to a run at the end of `line`.
pub(crate) fn write(authority: &Authority, line: &Line<'_>) -> Result<Value, Refused> {
    let own = authority.node.as_deref().ok_or(Refused)?;
    let (Some(root), Some(last)) = (line.chain.first(), line.chain.last()) else {
        return Err(Refused);
    };
    if last != own {
        return Err(Refused);
    }
    let Value::Object(written) = authority.write_root(line.manifest, line.budget)? else {
        return Err(Refused);
    };
    let mut members: Members = written;
    let chain = line.chain.iter().map(|node| node.as_str().into());
    members.insert("chain".to_owned(), Value::List(chain.collect()));
    let depth = u64::try_from(line.chain.len() - 1).map_err(|_| Refused)?;
    members.insert("depth".to_owned(), depth.into());
    members.insert("source_ref".to_owned(), root.as_str().into());
    Ok(Value::Object(members))
}

#[cfg(test)]
mod tests {
    use prima::json;
    use prima::locus::authority::{Egress, Limits};
    use prima::testkit::{text, vectors};

    use super::*;

    fn authority(node: &str) -> Authority {
        Authority {
            node: Some(node.to_owned()),
            limits: Limits {
                rate_requests: 7,
                ..Limits::default()
            },
            egress: Egress {
                domains: vec!["api.example.test".to_owned()],
                methods: vec!["GET".to_owned()],
                schemes: vec!["https".to_owned()],
                private_ips: Vec::new(),
            },
        }
    }

    #[test]
    fn a_child_is_told_of_itself_and_where_it_stands() {
        let chain = ["r:local.daily-report", "r:supabase.com.database"].map(str::to_owned);
        let child = authority(&chain[1]);
        let line = Line {
            chain: &chain,
            manifest: "sha256:00",
            budget: "bgt_1",
        };
        let written = write(&child, &line).unwrap();
        assert_eq!(Authority::read(&written), Ok(child));

        // It has the members a bound child has, and says the same of where
        // it stands.
        let vectors = vectors("authority_wire");
        let mut carried = vectors.cases("read").iter();
        let of = |it: &&serde_json::Value| text(&it["why"]).starts_with("a bound child through");
        let carried = &carried.find(of).unwrap()["authority"];
        let carried = json::read(carried.to_string().as_bytes()).unwrap();
        let names = |value: &Value| -> Vec<String> {
            let members = value.as_object().unwrap();
            members.names().map(str::to_owned).collect()
        };
        assert_eq!(names(&written), names(&carried));
        for member in ["chain", "cursor", "depth", "source_ref"] {
            assert_eq!(written.get(member), carried.get(member), "{member}");
        }
        // Of its parent it is told the name alone.
        let nodes = written.get("policy").and_then(|it| it.get("nodes"));
        assert_eq!(names(nodes.unwrap()), [chain[1].clone()]);
    }

    #[test]
    fn a_root_is_the_end_of_its_own_line() {
        let chain = ["r:local.http".to_owned()];
        let root = authority(&chain[0]);
        let line = |chain| Line {
            chain,
            manifest: "sha256:00",
            budget: "bgt_1",
        };
        assert_eq!(
            write(&root, &line(&chain)),
            root.write_root("sha256:00", "bgt_1")
        );
        let another = ["r:local.other".to_owned()];
        assert_eq!(write(&root, &line(&another)), Err(Refused));
        assert_eq!(write(&root, &line(&[])), Err(Refused));
    }
}
