// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The github-actions reagent: how the runs of a pull request, a branch, a
//! commit or one run stand on GitHub Actions, over `cyfr:host/http`. It
//! remembers nothing.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod github;
#[cfg(test)]
mod tests;
mod text;
mod words;

use cyfr::host::http;
use cyfr::host::types::Error;
use exports::api::{Failure, Guest, Pause, Standing, Subject};
use wit_bindgen::StreamResult;

struct Reagent;

impl Guest for Reagent {
    async fn watch(
        repository: String,
        follow: Subject,
        workflow: Option<String>,
        use_key: Option<bool>,
    ) -> Result<Option<String>, Failure> {
        let asked = github::Asked::new(&repository, &follow, workflow.as_deref(), use_key)?;
        watched(&Host, &asked).await
    }

    async fn look(
        repository: String,
        follow: Subject,
        workflow: Option<String>,
        use_key: Option<bool>,
    ) -> Result<Standing, Failure> {
        let asked = github::Asked::new(&repository, &follow, workflow.as_deref(), use_key)?;
        let found = github::fetch(&Host, &asked).await?;
        Ok(words::standing(&asked, &found))
    }
}

export!(Reagent);

/// What `watch` answers. When a pause ends is left to `look`: it moves with
/// each answer, and one pause would be told again and again.
async fn watched(world: &impl World, asked: &github::Asked) -> Result<Option<String>, Failure> {
    match github::fetch(world, asked).await {
        Ok(found) => Ok(words::watch(asked, &found)),
        Err(Failure::TooManyRequests(pause)) => Err(Failure::TooManyRequests(Pause {
            until: None,
            ..pause
        })),
        Err(failure) => Err(failure),
    }
}

/// An answer of GitHub's, its body whole.
struct Received {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Received {
    fn header(&self, name: &str) -> Option<&str> {
        let named = |(key, _): &&(String, String)| key.eq_ignore_ascii_case(name);
        self.headers
            .iter()
            .find(named)
            .map(|(_, value)| value.trim())
    }
}

/// What the reagent needs from outside it; the tests stand in for it.
#[allow(async_fn_in_trait)]
trait World {
    async fn send(&self, request: http::Request) -> Result<Received, Error>;
}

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
}

/// What is said of an answer GitHub did not give, whichever way that went:
/// one trouble of its own or of the network takes several.
const NO_ANSWER: &str = "GitHub gave no answer: it was not reached, or it has trouble of its own";

/// CYFR's account of a call that did not succeed, in one sentence.
fn sentence(error: Error) -> String {
    match error {
        Error::Refused(refusal) | Error::Failed(refusal)
            if !["timeout", "http_error", "dns_error"].contains(&refusal.kind.as_str()) =>
        {
            format!("{} ({})", refusal.message, refusal.kind)
        }
        _ => NO_ANSWER.into(),
    }
}
