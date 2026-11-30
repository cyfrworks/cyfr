// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A JSON caller's call of a reagent's typed function (C3): a stand-in
//! until the boundary is joined.

use wasmtime::component::types::ComponentFunc;
use wasmtime::component::{Component, ComponentExportIndex, Val};

pub struct Export {
    pub name: String,
    pub index: ComponentExportIndex,
    pub ty: ComponentFunc,
}

pub struct Fault {
    pub kind: FaultKind,
    pub path: String,
    pub sentence: String,
}

pub enum FaultKind {
    UnknownFunction,
    NoJsonForm,
    Invalid,
    TooLarge,
}

fn stand_in() -> Fault {
    Fault {
        kind: FaultKind::Invalid,
        path: String::new(),
        sentence: "the JSON boundary is not joined yet".to_owned(),
    }
}

pub fn function_name(_input: &[u8]) -> Result<String, Fault> {
    Err(stand_in())
}

pub fn find(
    _engine: &wasmtime::Engine,
    _component: &Component,
    _name: &str,
) -> Result<Export, Fault> {
    Err(stand_in())
}

pub fn arguments(_export: &Export, _input: &[u8], _limit: u64) -> Result<Vec<Val>, Fault> {
    Err(stand_in())
}

pub fn result(_export: &Export, _results: &[Val], _room: usize) -> Result<String, Fault> {
    Err(stand_in())
}
