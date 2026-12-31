// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `apps/prism/host/src/gen/catalog.rs`: what Prism's native host knows of
//! the wire catalog. It is one file of all the families, since the host
//! looks a name up and declares none of its types: the digest, and each
//! operation and stream of the external plane, in the order of their names.

use crate::model::{Family, pascal};
use crate::tree::Fragments;

/// Where it is, from the workspace's root.
pub const PLACE: &str = "apps/prism/host/src/gen/catalog.rs";

const USES: &str = "\
//! The wire catalog's digest, and every operation and stream of the
//! external plane.

use prima::op::{Lane, Replay};

use crate::catalog::{Operation, Stream};
";

/// The host's table of `families`, whose digest is `digest`. It is spelled as
/// rustfmt spells it, which the host's workspace holds each of its files to.
pub fn fragments(families: &[Family], digest: &str) -> Fragments {
    let is_external = |planes: &[String]| planes.iter().any(|plane| plane == "external");
    let mut operations: Vec<_> = families
        .iter()
        .flat_map(|family| &family.operations)
        .filter(|op| is_external(&op.planes))
        .collect();
    operations.sort_by(|one, two| one.name.cmp(&two.name));
    let mut streams: Vec<_> = families
        .iter()
        .flat_map(|family| &family.streams)
        .filter(|stream| is_external(&stream.planes))
        .collect();
    streams.sort_by(|one, two| one.name.cmp(&two.name));

    let operations = operations.into_iter().map(|op| {
        format!(
            "    Operation {{\n        name: {:?},\n        reads: {},\n        \
             kernel_only: {},\n        http: {},\n        replay: Replay::{},\n        \
             signed: {},\n    }},\n",
            op.name,
            op.effect == "read",
            op.kernel_only,
            op.is_http_alone(),
            pascal(&op.replay),
            op.fresh.is_some()
        )
    });
    let streams = streams.into_iter().map(|stream| {
        format!(
            "    Stream {{\n        name: {:?},\n        kernel_only: {},\n        \
             lane: Lane::{},\n    }},\n",
            stream.name,
            stream.kernel_only,
            pascal(&stream.lane)
        )
    });
    let text = format!(
        "{}\n{USES}\n\
         pub const CATALOG_DIGEST: &str =\n    {digest:?};\n\n\
         pub const OPERATIONS: &[Operation] = &[\n{}];\n\n\
         pub const STREAMS: &[Stream] = &[\n{}];\n",
        super::header("contracts/catalog/"),
        operations.collect::<String>(),
        streams.collect::<String>(),
    );
    Fragments::from([(PLACE.to_owned(), text)])
}
