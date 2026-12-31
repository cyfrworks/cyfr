// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any document is a type's notation or is refused, and no document
//! panics a type it is held to.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::form::{Function, Type};
use prima::json;

fuzz_target!(|bytes: &[u8]| {
    let Ok(value) = json::read(bytes) else {
        return;
    };
    let _ = Function::read(&value);
    // The document is read as a notation, and the same document is then
    // held to the type it noted.
    if let Ok(ty) = Type::read(&value) {
        let _ = ty.convert(&value);
    }
    if let Some([notation, held]) = value.as_list().and_then(|items| items.first_chunk()) {
        if let Ok(ty) = Type::read(notation) {
            let _ = ty.convert(held);
        }
    }
});
