// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files reagent: the athanor's storage read and written as text,
//! bytes (padded base64) and lines, changed by what a text says or by its
//! lines, listed, globbed, searched and drawn as a tree. Its operations are written over `Storage` so the
//! library tests run them against a store in memory; `Host` is CYFR's.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod ops;
#[cfg(test)]
mod tests;

use std::time::Instant;

use cyfr::host::storage;
use cyfr::host::types::Error;
use exports::api::{Edited, Failure, Found, LineEdit, Lines, Matches, Text, TreeView, Written};

/// What the operations need of CYFR's storage, `cyfr:host/storage`, and the
/// time.
#[allow(async_fn_in_trait)]
pub(crate) trait Storage {
    async fn read(&self, path: &str) -> Result<Vec<u8>, Error>;
    async fn write(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error>;
    async fn replace(
        &self,
        path: &str,
        was: String,
        contents: Vec<u8>,
    ) -> Result<Option<u64>, Error>;
    async fn append(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error>;
    async fn list(&self, prefix: &str) -> Result<Vec<String>, Error>;
    async fn delete(&self, path: &str) -> Result<bool, Error>;
    async fn exists(&self, path: &str) -> Result<bool, Error>;
    fn now(&self) -> Instant;
}

struct Host;

impl Storage for Host {
    async fn read(&self, path: &str) -> Result<Vec<u8>, Error> {
        storage::read(path.to_string()).await
    }
    async fn write(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error> {
        storage::write(path.to_string(), contents).await
    }
    async fn replace(
        &self,
        path: &str,
        was: String,
        contents: Vec<u8>,
    ) -> Result<Option<u64>, Error> {
        storage::replace(path.to_string(), was, contents).await
    }
    async fn append(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error> {
        storage::append(path.to_string(), contents).await
    }
    async fn list(&self, prefix: &str) -> Result<Vec<String>, Error> {
        storage::list(prefix.to_string()).await
    }
    async fn delete(&self, path: &str) -> Result<bool, Error> {
        storage::delete(path.to_string()).await
    }
    async fn exists(&self, path: &str) -> Result<bool, Error> {
        storage::exists(path.to_string()).await
    }
    fn now(&self) -> Instant {
        Instant::now()
    }
}

struct Reagent;

impl exports::api::Guest for Reagent {
    async fn read(path: String) -> Result<String, Failure> {
        ops::read(&Host, &path).await
    }
    async fn read_text(
        path: String,
        offset: Option<u64>,
        limit: Option<u64>,
    ) -> Result<Text, Failure> {
        ops::read_text(&Host, &path, offset, limit).await
    }
    async fn read_lines(
        path: String,
        start_line: Option<u32>,
        end_line: Option<u32>,
    ) -> Result<Lines, Failure> {
        ops::read_lines(&Host, &path, start_line, end_line).await
    }
    async fn write(path: String, content: String) -> Result<u64, Failure> {
        ops::write(&Host, &path, &content).await
    }
    async fn write_text(path: String, content: String) -> Result<Written, Failure> {
        ops::write_text(&Host, &path, content).await
    }
    async fn append(path: String, content: String) -> Result<u64, Failure> {
        ops::append(&Host, &path, &content).await
    }
    async fn append_text(path: String, content: String) -> Result<u64, Failure> {
        ops::append_text(&Host, &path, content).await
    }
    async fn edit(path: String, edits: Vec<LineEdit>) -> Result<Edited, Failure> {
        ops::edit(&Host, &path, edits).await
    }
    async fn replace(
        path: String,
        find: String,
        content: String,
        all: Option<bool>,
    ) -> Result<u32, Failure> {
        ops::replace(&Host, &path, &find, &content, all).await
    }
    async fn list(path: Option<String>) -> Result<Vec<String>, Failure> {
        ops::list(&Host, path.as_deref()).await
    }
    async fn delete(path: String) -> Result<bool, Failure> {
        ops::delete(&Host, &path).await
    }
    async fn exists(path: String) -> Result<bool, Failure> {
        ops::exists(&Host, &path).await
    }
    async fn search(pattern: Option<String>, base_path: Option<String>) -> Result<Found, Failure> {
        ops::search(&Host, pattern.as_deref(), base_path.as_deref()).await
    }
    async fn grep(
        pattern: String,
        path: Option<String>,
        include: Option<String>,
        max_results: Option<u32>,
        context_lines: Option<u32>,
        regex: Option<bool>,
        match_case: Option<bool>,
    ) -> Result<Matches, Failure> {
        let asked = ops::Asked {
            pattern: &pattern,
            path: path.as_deref(),
            include: include.as_deref(),
            max_results,
            context_lines,
            regex,
            match_case,
        };
        ops::grep(&Host, asked).await
    }
    async fn tree(path: Option<String>, depth: Option<u32>) -> Result<TreeView, Failure> {
        ops::tree(&Host, path.as_deref(), depth).await
    }
}

export!(Reagent);
