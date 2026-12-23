// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The github-actions reagent: how the runs of a pull request, a branch, a
//! commit or one run stand, and what ended since a watcher last looked,
//! over `cyfr:host/http` and one file of `cyfr:host/storage`.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod github;
mod kept;
#[cfg(test)]
mod tests;
mod text;
mod words;

use cyfr::host::types::Error;
use cyfr::host::{clock, http, storage};
use exports::api::{Failure, Guest, Seen, Standing, Subject};
use std::hash::{BuildHasher, Hasher};
use wit_bindgen::StreamResult;

struct Reagent;

impl Guest for Reagent {
    async fn watch(
        repository: String,
        follow: Subject,
        watcher: String,
        use_key: Option<bool>,
    ) -> Result<Seen, Failure> {
        let asked = github::Asked::new(&repository, &follow, use_key)?;
        kept::watch(&Host, &asked, &watcher).await
    }

    async fn look(
        repository: String,
        follow: Subject,
        use_key: Option<bool>,
    ) -> Result<Standing, Failure> {
        let asked = github::Asked::new(&repository, &follow, use_key)?;
        let found = github::fetch(&Host, &asked).await?;
        Ok(words::standing(&asked, &found))
    }
}

export!(Reagent);

/// An answer of GitHub's, its body whole.
struct Received {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

/// What the reagent needs from outside it; the tests stand in for it.
#[allow(async_fn_in_trait)]
trait World {
    async fn send(&self, request: http::Request) -> Result<Received, Error>;
    async fn read(&self) -> Result<Vec<u8>, Error>;
    async fn write(&self, contents: Vec<u8>) -> Result<(), Error>;
    async fn sleep(&self, milliseconds: u64);
    /// Seconds since 1970, UTC.
    fn now(&self) -> u64;
    /// A number no other look has.
    fn mark(&self) -> u64;
}

/// The one file the reagent keeps, as the manifest declares it.
const FILE: &str = "data/github-actions/watchers.json";
/// The most bytes of an answer it reads: a hundred runs are about 1.3 MB.
const CAP: usize = 5 * 1024 * 1024;

struct Host;

impl World for Host {
    async fn send(&self, request: http::Request) -> Result<Received, Error> {
        let http::Response {
            status,
            headers,
            mut body,
            end,
        } = http::send(request).await?;
        let mut bytes = Vec::new();
        loop {
            bytes.reserve(64 * 1024);
            let (result, read) = body.read(bytes).await;
            bytes = read;
            // A body past the cap is left cut, and does not read as JSON.
            if bytes.len() > CAP {
                return Ok(Received {
                    status,
                    headers,
                    body: Vec::new(),
                });
            }
            if !matches!(result, StreamResult::Complete(_)) {
                break;
            }
        }
        drop(body);
        end.await?;
        Ok(Received {
            status,
            headers,
            body: bytes,
        })
    }

    async fn read(&self) -> Result<Vec<u8>, Error> {
        storage::read(FILE.into()).await
    }

    async fn write(&self, contents: Vec<u8>) -> Result<(), Error> {
        storage::write(FILE.into(), contents).await.map(|_| ())
    }

    async fn sleep(&self, milliseconds: u64) {
        let _ = clock::sleep(milliseconds).await;
    }

    fn now(&self) -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_secs())
    }

    fn mark(&self) -> u64 {
        // The hasher's keys are the sandbox's own randomness, new each run.
        std::collections::hash_map::RandomState::new()
            .build_hasher()
            .finish()
    }
}

/// CYFR's account of a call that did not succeed, in one sentence.
fn sentence(error: Error) -> String {
    match error {
        Error::Refused(refusal) | Error::Failed(refusal) => {
            format!("{} ({})", refusal.message, refusal.kind)
        }
        Error::Uncertain(operation) => format!("{operation}: its answer was lost"),
    }
}
