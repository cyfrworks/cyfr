// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `crates/cyfrd/src/gen/roster/<family>.rs`: each name bound to the method
//! that answers it. An owner without the method does not compile.

use crate::emit::rust::formatted;
use crate::model::{Family, halves, pascal};

pub fn fragment(family: &Family) -> Result<String, String> {
    let owner = family.owner.replace('-', "_");
    let handlers = format!("{}Handlers", pascal(&family.name));
    let mut bindings = Vec::new();
    for op in &family.operations {
        bindings.push(format!(
            "{{ let owner = owner.clone();\n\
             table.operation::<::{owner}::ops::{name}>(move |call| {{\n\
                 let owner = owner.clone();\n\
                 Box::pin(async move {{ owner.{action}(call).await }})\n\
             }}); }}",
            name = pascal(&op.name),
            action = halves(&op.name).1,
        ));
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
    let code = format!(
        "pub(super) mod {module} {{\n\
             use std::sync::Arc;\n\
             use super::{{Owners, Table}};\n\
             pub(super) fn install(table: &mut Table, owners: &Owners) {{\n\
                 let owner: Arc<dyn ::{owner}::ops::{handlers}> = owners.{owner}.clone();\n\
                 {bindings}\n\
             }}\n\
         }}\n",
        module = family.name,
        bindings = bindings.join("\n"),
    );
    formatted(family, &code)
}
