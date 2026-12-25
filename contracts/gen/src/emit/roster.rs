// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `crates/cyfrd/src/gen/roster/<family>.rs`: each name bound to the method
//! that answers it, and to its examples for the conformance test. An owner
//! without the method does not compile.

use crate::emit::rust::{formatted, ident};
use crate::model::{Family, halves, pascal};

pub fn fragment(family: &Family) -> Result<String, String> {
    let owner = family.owner.replace('-', "_");
    let handlers = format!("{}Handlers", pascal(&family.name));
    let mut bindings = Vec::new();
    for op in &family.operations {
        let (name, action) = (pascal(&op.name), halves(&op.name).1);
        let answered_by = |action: &str| {
            format!(
                "move |call| {{\n\
                     let owner = owner.clone();\n\
                     Box::pin(async move {{ owner.{action}(call).await }})\n\
                 }}"
            )
        };
        let first = answered_by(&ident(action));
        bindings.push(if op.is_keyed() {
            // Whoever answers a call under a key answers its repeat.
            let repeat = answered_by(&format!("{action}_repeat"));
            format!(
                "table.keyed::<::{owner}::ops::{name}>(\n\
                     {{ let owner = owner.clone(); {first} }},\n\
                     {{ let owner = owner.clone(); {repeat} }},\n\
                 );"
            )
        } else {
            format!(
                "table.operation::<::{owner}::ops::{name}>(\n\
                     {{ let owner = owner.clone(); {first} }},\n\
                 );"
            )
        });
    }
    for stream in &family.streams {
        bindings.push(format!(
            "{{ let owner = owner.clone();\n\
             table.stream::<::{owner}::ops::{name}>(move |grant, after| {{\n\
                 let owner = owner.clone();\n\
                 Box::pin(async move {{ owner.{action}(grant, after).await }})\n\
             }}); }}",
            name = pascal(&stream.name),
            action = halves(&stream.name).1,
        ));
    }
    let of = |kind: &str, name: &str| {
        format!("held.{kind}::<::{owner}::ops::{}>().await;", pascal(name))
    };
    let operations = family.operations.iter().map(|op| of("operation", &op.name));
    let streams = family
        .streams
        .iter()
        .map(|stream| of("stream", &stream.name));
    let examples: Vec<String> = operations.chain(streams).collect();
    let code = format!(
        "pub(super) mod {module} {{\n\
             use std::sync::Arc;\n\
             use super::{{Owners, Table}};\n\
             pub(super) use ::{owner}::ops::{own_module}::declare;\n\
             pub(super) fn install(table: &mut Table, owners: &Owners) {{\n\
                 let owner: Arc<dyn ::{owner}::ops::{handlers}> = owners.{owner}.clone();\n\
                 {bindings}\n\
             }}\n\
             #[cfg(test)]\n\
             pub(super) async fn examples(held: &mut crate::conformance::Examples) {{\n\
                 {examples}\n\
             }}\n\
         }}\n",
        module = family.name,
        own_module = ident(&family.name),
        bindings = bindings.join("\n"),
        examples = examples.join("\n"),
    );
    formatted(family, &code)
}
