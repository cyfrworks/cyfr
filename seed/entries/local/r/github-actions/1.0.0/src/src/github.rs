// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was asked, checked, and what GitHub answers to it.

use crate::cyfr::host::http::{Method, Request};
use crate::exports::api::{Failure, Pause, State, Subject};
use crate::text::{cut, time};
use crate::{Received, World, sentence};
use serde::Deserialize;

/// The most runs GitHub lists in one answer.
pub const PAGE: usize = 100;
const NAME: usize = 80;
const TITLE: usize = 120;

/// Events whose runs GitHub hangs on the default branch's newest commit,
/// though they are about something else.
const ELSEWHERE: [&str; 9] = [
    "issues",
    "issue_comment",
    "discussion",
    "discussion_comment",
    "schedule",
    "watch",
    "fork",
    "label",
    "milestone",
];

/// One question, its parts known to be safe in an address.
pub struct Asked {
    pub repository: String,
    pub follow: Follow,
    key: bool,
}

pub enum Follow {
    PullRequest(u32),
    Branch(String),
    Commit(String),
    Run(u64),
}

impl Asked {
    pub fn new(repository: &str, follow: &Subject, use_key: Option<bool>) -> Result<Self, Failure> {
        let repository = repository.trim();
        let whole = |part: &str, max: usize, more: &str| {
            !part.is_empty()
                && part.len() <= max
                && part
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || more.contains(c))
        };
        let named = repository.split_once('/').is_some_and(|(owner, name)| {
            whole(owner, 39, "-_") && whole(name, 100, "-_.") && name != "." && name != ".."
        });
        if !named {
            return Err(Failure::Invalid(
                "repository is written owner/name, as rust-lang/rust".into(),
            ));
        }
        let follow = match follow {
            Subject::PullRequest(number) => Follow::PullRequest(*number),
            Subject::Branch(branch) => {
                if branch.trim().is_empty()
                    || branch.len() > 255
                    || branch.chars().any(char::is_control)
                {
                    return Err(Failure::Invalid(
                        "branch is a branch's name, as main".into(),
                    ));
                }
                Follow::Branch(branch.trim().into())
            }
            Subject::Commit(commit) => {
                let commit = commit.trim().to_ascii_lowercase();
                if commit.len() != 40 || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err(Failure::Invalid(
                        "commit is the commit's whole name, 40 characters of 0-9 and a-f".into(),
                    ));
                }
                Follow::Commit(commit)
            }
            Subject::Run(id) => Follow::Run(*id),
        };
        Ok(Self {
            repository: repository.into(),
            follow,
            key: use_key.unwrap_or(false),
        })
    }

    /// What is followed, in words: `pull request 12`.
    pub fn followed(&self) -> String {
        match &self.follow {
            Follow::PullRequest(number) => format!("pull request {number}"),
            Follow::Branch(branch) => cut(branch, NAME),
            Follow::Commit(commit) => format!("commit {}", short(commit)),
            Follow::Run(id) => format!("run {id}"),
        }
    }

    /// What is followed, whole, to tell one watcher's from another's.
    pub fn target(&self) -> String {
        let follow = match &self.follow {
            Follow::PullRequest(number) => format!("pull-request {number}"),
            Follow::Branch(branch) => format!("branch {branch}"),
            Follow::Commit(commit) => format!("commit {commit}"),
            Follow::Run(id) => format!("run {id}"),
        };
        format!("{} {follow}", self.repository.to_ascii_lowercase())
    }
}

pub fn short(commit: &str) -> &str {
    commit.get(..7).unwrap_or(commit)
}

/// One run as GitHub lists it, its texts cut.
#[derive(Clone, Debug)]
pub struct Run {
    pub id: u64,
    pub attempt: u32,
    pub name: String,
    pub title: String,
    pub commit: String,
    pub state: State,
}

/// What an answer holds, newest run first.
pub struct Found {
    pub runs: Vec<Run>,
    /// Runs GitHub counts past the ones it listed, of a pull request's or
    /// a commit's.
    pub more: usize,
    /// Whether the pull request can still take a commit.
    pub open: bool,
}

#[derive(Deserialize)]
struct Listed {
    total_count: usize,
    workflow_runs: Vec<Told>,
}

#[derive(Deserialize)]
struct Told {
    id: u64,
    name: Option<String>,
    display_title: Option<String>,
    head_sha: String,
    event: String,
    status: Option<String>,
    conclusion: Option<String>,
    run_attempt: Option<u32>,
}

#[derive(Deserialize)]
struct Pull {
    state: String,
    head: Head,
}

#[derive(Deserialize)]
struct Head {
    sha: String,
}

#[derive(Deserialize)]
struct Said {
    message: String,
}

impl From<Told> for Run {
    fn from(told: Told) -> Self {
        let state = match (told.status.as_deref(), told.conclusion.as_deref()) {
            (Some("completed"), Some("success" | "neutral")) => State::Passed,
            (Some("completed"), Some("failure" | "startup_failure")) => State::Failed,
            (Some("completed"), Some("timed_out")) => State::TimedOut,
            (Some("completed"), Some("cancelled")) => State::Cancelled,
            (Some("completed"), Some("skipped")) => State::Skipped,
            (Some("completed"), Some("action_required")) => State::NeedsApproval,
            (Some("completed"), _) => State::Ended,
            _ => State::UnderWay,
        };
        let name = cut(told.name.as_deref().unwrap_or(""), NAME);
        Self {
            id: told.id,
            attempt: told.run_attempt.unwrap_or(1),
            name: if name.is_empty() {
                format!("run {}", told.id)
            } else {
                name
            },
            title: cut(told.display_title.as_deref().unwrap_or(""), TITLE),
            commit: cut(&told.head_sha, 40),
            state,
        }
    }
}

/// What GitHub shows of what was asked: one request, and two for a pull
/// request, whose newest commit has to be asked for.
pub async fn fetch(world: &impl World, asked: &Asked) -> Result<Found, Failure> {
    let base = format!("https://api.github.com/repos/{}", asked.repository);
    let runs = format!("{base}/actions/runs?per_page={PAGE}&exclude_pull_requests=true");
    match &asked.follow {
        Follow::Run(id) => {
            let told: Told = get(world, asked, format!("{base}/actions/runs/{id}")).await?;
            Ok(Found {
                runs: vec![told.into()],
                more: 0,
                open: false,
            })
        }
        // Only a branch's own pushes: `branch` alone also lists the pull
        // requests of forks whose branch has the same name.
        Follow::Branch(branch) => {
            let url = format!("{runs}&event=push&branch={}", encoded(branch));
            let listed: Listed = get(world, asked, url).await?;
            Ok(Found {
                runs: listed
                    .workflow_runs
                    .into_iter()
                    .take(PAGE)
                    .map(Run::from)
                    .collect(),
                more: 0,
                open: true,
            })
        }
        Follow::Commit(commit) => of_commit(world, asked, &runs, commit, false).await,
        Follow::PullRequest(number) => {
            let pull: Pull = get(world, asked, format!("{base}/pulls/{number}")).await?;
            of_commit(world, asked, &runs, &pull.head.sha, pull.state == "open").await
        }
    }
}

async fn of_commit(
    world: &impl World,
    asked: &Asked,
    runs: &str,
    commit: &str,
    open: bool,
) -> Result<Found, Failure> {
    let listed: Listed = get(world, asked, format!("{runs}&head_sha={}", encoded(commit))).await?;
    Ok(Found {
        more: listed
            .total_count
            .saturating_sub(listed.workflow_runs.len()),
        runs: listed
            .workflow_runs
            .into_iter()
            .take(PAGE)
            .filter(|told| !ELSEWHERE.contains(&told.event.as_str()))
            .map(Run::from)
            .collect(),
        open,
    })
}

async fn get<T: for<'a> Deserialize<'a>>(
    world: &impl World,
    asked: &Asked,
    url: String,
) -> Result<T, Failure> {
    let header = |name: &str, value: &str| (name.to_string(), value.to_string());
    let request = Request {
        method: Method::Get,
        url,
        headers: vec![
            header("user-agent", "cyfr-github-actions"),
            header("accept", "application/vnd.github+json"),
            header("x-github-api-version", "2022-11-28"),
        ],
        body: Vec::new(),
        // CYFR attaches the key; this reagent never holds it.
        connection: asked.key.then(|| "github".into()),
    };
    let received = world
        .send(request)
        .await
        .map_err(|error| Failure::Unreachable(sentence(error)))?;
    if received.status != 200 {
        return Err(refused(&received, asked, world.now()));
    }
    serde_json::from_slice(&received.body)
        .map_err(|_| Failure::Unreachable("GitHub's answer does not read".into()))
}

/// What an answer that is not the one asked for means.
fn refused(received: &Received, asked: &Asked, now: u64) -> Failure {
    let header = |name: &str| {
        received
            .headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.trim())
    };
    let number = |name: &str| header(name).and_then(|value| value.parse::<u64>().ok());
    let message = serde_json::from_slice::<Said>(&received.body)
        .map(|said| cut(&said.message, 200))
        .unwrap_or_default();
    let (repository, followed) = (&asked.repository, asked.followed());
    match received.status {
        403 | 429
            if received.status == 429
                || header("retry-after").is_some()
                || header("x-ratelimit-remaining") == Some("0")
                || message.to_ascii_lowercase().contains("rate limit") =>
        {
            // A pause GitHub names in seconds comes first: it is the one
            // for asking too fast, and the hour's reset is then another's.
            let until = number("retry-after")
                .map(|seconds| now.saturating_add(seconds.min(86_400)))
                .or_else(|| number("x-ratelimit-reset"))
                .filter(|until| *until < now.saturating_add(604_800))
                .map(time);
            let whose = if asked.key {
                "with this key"
            } else {
                "from this address without a key (60 an hour)"
            };
            Failure::TooManyRequests(Pause {
                message: match &until {
                    Some(until) => format!("GitHub takes no more requests {whose} until {until}"),
                    None => format!("GitHub takes no more requests {whose} for now"),
                },
                until,
            })
        }
        401 => Failure::NotAllowed("GitHub does not accept the key".into()),
        403 => Failure::NotAllowed(format!(
            "GitHub refuses to show {followed} of {repository}: {message}"
        )),
        404 if asked.key => Failure::NotFound(format!(
            "GitHub shows no {followed} of {repository} to this key"
        )),
        404 => Failure::NotFound(format!(
            "GitHub shows no {followed} of {repository} without a key: it is not there, or it is private and needs use-key"
        )),
        301 | 302 | 307 | 308 => Failure::NotFound(format!(
            "{repository} has another name on GitHub now; give that one"
        )),
        422 => Failure::Invalid(format!("GitHub does not take the question: {message}")),
        status => Failure::Unreachable(format!("GitHub answered {status}")),
    }
}

/// `text` as one value of an address's query.
fn encoded(text: &str) -> String {
    text.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                char::from(b).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}
