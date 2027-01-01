// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One line of JSON for each job, on standard error: its kind, the entry,
//! the host, what came of it, the sizes and how long it took. Never a
//! header, a path or anything an envelope holds.

use std::fmt::Debug;
use std::io::Write as _;
use std::time::Instant;

use prima::EntryId;
use prima::teller::{Binding, CredentialKind, Grant, Job, TellerRefusal, WireRefusal};
use serde::Serialize;
use serde_json::json;

use crate::request;
use crate::transfer::Why;

/// What came of a job.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    Done,
    Refused(TellerRefusal),
    /// The upstream ended the connection with the request sent.
    Uncertain,
    /// The home hung up first.
    HomeLeft,
    Broke(WireRefusal),
}

/// A job as the log has it.
pub(crate) struct Entry {
    job: &'static str,
    credential: Option<(CredentialKind, EntryId)>,
    host: Option<String>,
    began: Instant,
    pub(crate) status: Option<u16>,
    pub(crate) request_bytes: u64,
    pub(crate) response_bytes: u64,
}

fn line(what: &impl Serialize) {
    let Ok(mut text) = serde_json::to_vec(what) else {
        return;
    };
    #[cfg(feature = "testkit")]
    crate::testkit::keep(&text);
    text.push(b'\n');
    if cfg!(test) {
        // Through the harness, which shows it for a test that failed.
        eprint!("{}", String::from_utf8_lossy(&text));
        return;
    }
    // A log nobody reads stops no job.
    let _ = std::io::stderr().write_all(&text);
}

impl Entry {
    pub(crate) fn of(job: &Job) -> Self {
        let of = |binding: &Binding| Some((binding.kind, binding.entry));
        let host = |url: &str| request::host(url).map(str::to_owned);
        let (job, credential, host) = match job {
            Job::Hello { .. } => ("hello", None, None),
            Job::Seal { binding, .. } => ("seal", of(binding), None),
            Job::Rewrap { binding, .. } => ("rewrap", of(binding), None),
            Job::Send { binding, head, .. } => ("send", of(binding), host(&head.url)),
            Job::Exchange { client, grant, .. } => {
                let endpoint = client.binding.oauth.as_ref();
                let host = endpoint.and_then(|oauth| host(&oauth.token_endpoint));
                let account = match grant {
                    Grant::Begin => return Self::began("exchange", of(&client.binding), None),
                    Grant::Code { account, .. } => account,
                    Grant::Refresh { account, .. } => &account.binding,
                };
                ("exchange", of(account), host)
            }
            // One credential is named, and of several none.
            Job::Disclose { values, .. } => match values.as_slice() {
                [value] => ("disclose", of(&value.binding), None),
                _ => ("disclose", None, None),
            },
            Job::Mask { disclosed, .. } => match disclosed.as_slice() {
                [held] => ("mask", of(&held.binding), None),
                _ => ("mask", None, None),
            },
            Job::Verify { binding, .. } => ("verify", of(binding), None),
            Job::Vouch { .. } => ("vouch", None, None),
            Job::Socket { binding, head, .. } => ("socket", of(binding), host(&head.url)),
        };
        Self::began(job, credential, host)
    }

    fn began(
        job: &'static str,
        credential: Option<(CredentialKind, EntryId)>,
        host: Option<String>,
    ) -> Self {
        Self {
            job,
            credential,
            host,
            began: Instant::now(),
            status: None,
            request_bytes: 0,
            response_bytes: 0,
        }
    }

    fn text(&self, outcome: Outcome) -> serde_json::Value {
        let outcome = match outcome {
            Outcome::Done => json!("done"),
            Outcome::Refused(why) => json!(why),
            Outcome::Uncertain => json!("uncertain"),
            Outcome::HomeLeft => json!("home_left"),
            Outcome::Broke(why) => json!(why.name()),
        };
        json!({
            "job": self.job,
            "kind": self.credential.map(|(kind, _)| kind),
            "entry": self.credential.map(|(_, entry)| entry),
            "host": self.host,
            "outcome": outcome,
            "status": self.status,
            "request_bytes": self.request_bytes,
            "response_bytes": self.response_bytes,
            "ms": u64::try_from(self.began.elapsed().as_millis()).unwrap_or(u64::MAX),
        })
    }

    pub(crate) fn write(&self, outcome: Outcome) {
        line(&self.text(outcome));
    }
}

/// A connection that said no job this wire has.
pub(crate) fn broke(why: WireRefusal) {
    line(&json!({ "job": null, "outcome": why.name() }));
}

/// A connection of a user who is not the one there is for it: `not_the_home`,
/// or `not_the_teller`, of whom no more is said.
pub(crate) fn stranger(outcome: &str, uid: Option<u32>) {
    line(&json!({ "job": null, "outcome": outcome, "uid": uid }));
}

/// Its files, sealed for another machine or not.
pub(crate) fn exported(why: Option<&Why>) {
    let outcome = why.map_or("done", |why| why.0);
    line(&json!({ "job": "export", "outcome": outcome }));
}

/// A file of the teller's own that cannot be used.
pub(crate) fn trouble(file: &str, why: &impl Debug) {
    line(&json!({ "file": file, "outcome": format!("{why:?}") }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::send_job;

    #[test]
    fn a_line_says_what_was_done_and_nothing_that_was_in_it() {
        let job = send_job(
            "https://api.openai.com/v1/private-path?private-query",
            &[("x-note", "private-header")],
        );
        let text = Entry::of(&job)
            .text(Outcome::Refused(TellerRefusal::BindingMismatch))
            .to_string();
        assert!(!text.contains("private"), "{text}");
        for part in [
            r#""job":"send""#,
            r#""kind":"api_key""#,
            r#""entry":"ent_"#,
            r#""host":"api.openai.com""#,
            r#""outcome":"binding_mismatch""#,
        ] {
            assert!(text.contains(part), "{part} in {text}");
        }
        let odd = send_job("https://private@private/", &[]);
        let text = Entry::of(&odd).text(Outcome::Done).to_string();
        assert!(text.contains(r#""host":null"#), "{text}");
    }
}
