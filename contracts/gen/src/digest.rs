// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The catalog's digest: what a home and whoever connects to it compare, to
//! know that they were built of one wire catalog.
//!
//! It is SHA-256 over the canonical JSON (RFC 8785) of
//! `{"v": 1, "families": {…}}`, each family by its name as its file says it,
//! changed in two ways and no other. What the schema gives a default is
//! written out where the file leaves it out, so that saying one and leaving
//! it out are one catalog. What only tells a reader something is taken away,
//! by where it stands and never by its name alone: a payload may have a
//! member called `words`, and that one is of the wire.

use serde_json::{Map, Value, json};

use crate::emit::header;
use crate::sha256;
use crate::tree::Fragments;

/// What of an operation tells a reader something, and of a stream. What a home
/// writes down of an answer is its own, and nobody it answers is sent that.
const TOLD_OF_AN_OPERATION: [&str; 4] = ["summary", "words", "cases", "comes_to"];
const TOLD_OF_A_STREAM: [&str; 2] = ["summary", "cases"];
/// The same of a type: a keyword of its own, beside `type`.
const TOLD_OF_A_TYPE: [&str; 2] = ["examples", "x-words"];

/// Every file that holds it alone, by its path from the workspace's root: one
/// in each program that compares it, written in its language. The native
/// host has it with its table (`emit::native`).
pub const PLACES: [&str; 3] = [
    "crates/cyfrd/src/gen/catalog_digest.rs",
    "web/prism/app/src/gen/catalog_digest.ts",
    "web/prism/kernel/src/gen/catalog_digest.ts",
];

/// The constant, in each of its places.
pub fn fragments(digest: &str) -> Fragments {
    let says = "What a home and whoever connects to it compare: the digest of the wire catalog\n\
                /// each was built of.";
    let written = |path: &str| {
        let constant = if path.ends_with(".rs") {
            format!("/// {says}\npub(crate) const CATALOG_DIGEST: &str =\n    {digest:?};\n")
        } else {
            let says = says.replace("///", "//");
            format!("// {says}\nexport const CATALOG_DIGEST = {digest:?};\n")
        };
        format!("{}\n{constant}", header("contracts/catalog/"))
    };
    PLACES
        .iter()
        .map(|path| ((*path).to_owned(), written(path)))
        .collect()
}

/// The digest of the families `files` declare, each a name and its document
/// as `load::read` has passed it. `schema` is the catalog's.
pub fn of(schema: &Value, files: &[(String, Value)]) -> Result<String, String> {
    Ok(sha256::named(&canonical(&projection(schema, files))?))
}

/// What is hashed.
pub fn projection(schema: &Value, files: &[(String, Value)]) -> Value {
    let family = |(name, file): &(String, Value)| (name.clone(), projected(schema, file));
    let families: Map<String, Value> = files.iter().map(family).collect();
    json!({ "v": 1, "families": families })
}

fn projected(schema: &Value, file: &Value) -> Value {
    let mut file = file.clone();
    for operation in each(&mut file, "operations") {
        untold(operation, &TOLD_OF_AN_OPERATION);
        spelled_out(operation, &schema["$defs"]["Operation"]);
        operation.get_mut("args").into_iter().for_each(plain);
        each(operation, "answers").for_each(plain);
    }
    for stream in each(&mut file, "streams") {
        untold(stream, &TOLD_OF_A_STREAM);
        spelled_out(stream, &schema["$defs"]["Stream"]);
        stream.get_mut("subject").into_iter().for_each(plain);
    }
    each(&mut file, "$defs").for_each(plain);
    file
}

/// What each member of the member `name` of `value` holds, if it has one.
fn each<'v>(value: &'v mut Value, name: &str) -> impl Iterator<Item = &'v mut Value> {
    let members = value.get_mut(name).and_then(Value::as_object_mut);
    members.into_iter().flat_map(|members| members.values_mut())
}

fn untold(value: &mut Value, told: &[&str]) {
    if let Some(members) = value.as_object_mut() {
        members.retain(|name, _| !told.contains(&&**name));
    }
}

/// Writes out each default `kind` gives that `value` leaves out. A member
/// with no default is never added.
fn spelled_out(value: &mut Value, kind: &Value) {
    let Some(members) = value.as_object_mut() else {
        return;
    };
    let declared = kind["properties"].as_object().into_iter().flatten();
    for (name, says) in declared {
        if let Some(default) = says.get("default") {
            members
                .entry(name.clone())
                .or_insert_with(|| default.clone());
        }
    }
}

/// Takes what only tells a reader something from a type, and from each type
/// in it. A name among `properties` is a member's and no keyword.
fn plain(kind: &mut Value) {
    untold(kind, &TOLD_OF_A_TYPE);
    each(kind, "properties").for_each(plain);
    kind.get_mut("items").into_iter().for_each(plain);
    let cases = kind.get_mut("oneOf").and_then(Value::as_array_mut);
    cases.into_iter().flatten().for_each(plain);
}

/// `value` as RFC 8785 writes it: members in the order of their names'
/// UTF-16 units, and no space. A number that is not whole, or that JSON's
/// readers do not all hold exactly, is no contract's.
pub fn canonical(value: &Value) -> Result<String, String> {
    const MOST: i64 = 9_007_199_254_740_991;
    Ok(match value {
        Value::Null | Value::Bool(_) | Value::String(_) => value.to_string(),
        Value::Number(number) => match number.as_i64() {
            Some(whole) if (-MOST..=MOST).contains(&whole) => whole.to_string(),
            _ => return Err(format!("{number} has no one spelling in a catalog")),
        },
        Value::Array(items) => {
            let items: Result<Vec<String>, String> = items.iter().map(canonical).collect();
            format!("[{}]", items?.join(","))
        }
        Value::Object(members) => {
            let mut named: Vec<(&String, &Value)> = members.iter().collect();
            named.sort_by(|(one, _), (two, _)| one.encode_utf16().cmp(two.encode_utf16()));
            let members: Result<Vec<String>, String> = named
                .into_iter()
                .map(|(name, held)| Ok(format!("{}:{}", json!(name), canonical(held)?)))
                .collect();
            format!("{{{}}}", members?.join(","))
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::emit::MARK;
    use crate::written::is_digest;

    #[test]
    fn a_document_has_one_spelling() {
        // The control characters, the quote and the backslash as RFC 8785
        // writes them, and a name past the first plane before one that is in
        // it: by its units, and not by its bytes.
        let value = json!({
            "\u{e000}": 1, "\u{1f600}": -2, "b": [true, null, "é/\u{7f}"],
            "a": { "z": "\u{8}\t\n\u{c}\r\"\\\u{1f}", "A": 0 }
        });
        assert_eq!(
            canonical(&value).unwrap(),
            "{\"a\":{\"A\":0,\"z\":\"\\b\\t\\n\\f\\r\\\"\\\\\\u001f\"},\
             \"b\":[true,null,\"é/\u{7f}\"],\"\u{1f600}\":-2,\"\u{e000}\":1}"
        );
        for number in [
            json!(0.5),
            json!(9_007_199_254_740_992_i64),
            json!(u64::MAX),
        ] {
            assert!(canonical(&json!([number])).is_err());
        }
    }

    /// Each place has the constant in its own language, and says that it was
    /// generated.
    #[test]
    fn the_constant_is_the_same_everywhere() {
        let digest = sha256::named("a catalog");
        assert!(is_digest(&digest));
        let fragments = fragments(&digest);
        assert_eq!(fragments.len(), PLACES.len());
        for (path, text) in &fragments {
            assert!(text.contains(MARK) && text.ends_with(";\n"), "{path}");
            assert_eq!(text.matches(&format!("{digest:?}")).count(), 1, "{path}");
        }
        let rust = &fragments[PLACES[0]];
        assert!(
            rust.contains("pub(crate) const CATALOG_DIGEST: &str ="),
            "{rust}"
        );
        let script = &fragments[PLACES[2]];
        assert!(
            script.contains("export const CATALOG_DIGEST = "),
            "{script}"
        );
    }
}
