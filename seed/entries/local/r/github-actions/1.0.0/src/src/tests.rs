// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The reagent against a stand-in for GitHub and for its storage. The
//! listings are GitHub's own answers for python/cpython, recorded without a
//! key and cut to the members the reagent reads, a repository block kept in
//! the first; the changes a test makes to them are written where it makes
//! them.

use crate::cyfr::host::http::Request;
use crate::cyfr::host::types::{Error, Refusal};
use crate::exports::api::{Failure, Seen, State, Subject};
use crate::text::{cut, time};
use crate::{Received, World, github, kept, words};
use futures::executor::block_on;
use futures::future::join_all;
use serde_json::{Value, json};
use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;

const NOW: u64 = 1_798_025_000; // 2026-12-23T11:23:20Z
const REPO: &str = "python/cpython";
const COMMIT: &str = "1519d4044bf014dbef9e78af8516999724ae957d";

type Answer = (u16, Vec<(String, String)>, Vec<u8>);

/// A world whose every call gives way to the others a number of times its
/// seed picks, so that looks run together meet in many orders. A sleep
/// gives way longer than a read and a write together, as time does.
struct Rig {
    /// GitHub's answers by a part of the address, the first that fits.
    answers: RefCell<Vec<(String, Answer)>>,
    asked: RefCell<Vec<Request>>,
    file: RefCell<Option<Vec<u8>>>,
    writes: Cell<usize>,
    now: Cell<u64>,
    marks: Cell<u64>,
    dice: Cell<u64>,
}

impl Rig {
    fn new() -> Self {
        Self {
            answers: RefCell::default(),
            asked: RefCell::default(),
            file: RefCell::default(),
            writes: Cell::new(0),
            now: Cell::new(NOW),
            marks: Cell::new(0),
            dice: Cell::new(0),
        }
    }

    fn answer(&self, part: &str, body: &Value) {
        self.refuse(part, 200, &[], body);
    }

    fn refuse(&self, part: &str, status: u16, headers: &[(&str, &str)], body: &Value) {
        let headers = headers
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        self.answers.borrow_mut().retain(|(known, _)| known != part);
        self.answers.borrow_mut().push((
            part.into(),
            (status, headers, body.to_string().into_bytes()),
        ));
    }

    async fn give_way(&self, times: u64) {
        for _ in 0..times {
            let mut gave = false;
            std::future::poll_fn(|cx| {
                if std::mem::replace(&mut gave, true) {
                    return std::task::Poll::Ready(());
                }
                cx.waker().wake_by_ref();
                std::task::Poll::Pending
            })
            .await;
        }
    }

    fn roll(&self, most: u64) -> u64 {
        if self.dice.get() == 0 {
            return 0;
        }
        let next = self
            .dice
            .get()
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        self.dice.set(next | 1);
        (next >> 33) % most
    }

    fn kept(&self) -> Value {
        self.file
            .borrow()
            .as_ref()
            .map_or(Value::Null, |file| serde_json::from_slice(file).unwrap())
    }
}

impl World for Rig {
    async fn send(&self, request: Request) -> Result<Received, Error> {
        self.give_way(self.roll(40)).await;
        let found = self
            .answers
            .borrow()
            .iter()
            .find(|(part, _)| request.url.contains(part))
            .cloned();
        self.asked.borrow_mut().push(request);
        match found {
            Some((_, (status, headers, body))) => Ok(Received {
                status,
                headers,
                body,
            }),
            None => Err(Error::Failed(refusal(
                "dns_error",
                "api.github.com resolves to nothing",
            ))),
        }
    }

    async fn read(&self) -> Result<Vec<u8>, Error> {
        self.give_way(self.roll(6)).await;
        let file = self.file.borrow().clone();
        self.give_way(self.roll(6)).await;
        file.ok_or_else(|| Error::Failed(refusal("not_found", "Nothing is at the path")))
    }

    async fn write(&self, contents: Vec<u8>) -> Result<(), Error> {
        self.give_way(self.roll(6)).await;
        *self.file.borrow_mut() = Some(contents);
        self.writes.set(self.writes.get() + 1);
        self.give_way(self.roll(6)).await;
        Ok(())
    }

    async fn sleep(&self, milliseconds: u64) {
        assert!(milliseconds >= 1_000);
        self.give_way(20).await;
    }

    fn now(&self) -> u64 {
        self.now.get()
    }

    fn mark(&self) -> u64 {
        self.marks.set(self.marks.get() + 1);
        self.marks.get()
    }
}

fn refusal(kind: &str, message: &str) -> Refusal {
    Refusal {
        kind: kind.into(),
        message: message.into(),
        remediation: None,
    }
}

fn asked(follow: Subject) -> github::Asked {
    github::Asked::new(REPO, &follow, None).unwrap()
}

fn watch(rig: &Rig, follow: Subject, watcher: &str) -> Result<Seen, Failure> {
    block_on(kept::watch(rig, &asked(follow), watcher))
}

fn commit() -> Subject {
    Subject::Commit(COMMIT.into())
}

fn recorded(name: &str) -> Value {
    let text = match name {
        "commit" => include_str!("recorded/commit-under-way.json"),
        "branch" => include_str!("recorded/branch.json"),
        "pull" => include_str!("recorded/pull.json"),
        "limited" => include_str!("recorded/rate-limited.json"),
        "absent" => include_str!("recorded/not-found.json"),
        _ => unreachable!(),
    };
    serde_json::from_str(text).unwrap()
}

/// `listing` with the run named `name` ended as `conclusion` says.
fn end(listing: &mut Value, name: &str, conclusion: &str) {
    let mut found = false;
    for run in listing["workflow_runs"].as_array_mut().unwrap() {
        if run["name"] == name {
            run["status"] = json!("completed");
            run["conclusion"] = json!(conclusion);
            found = true;
        }
    }
    assert!(found, "no run named {name}");
}

fn run(id: u64, name: &str, conclusion: Option<&str>) -> Value {
    json!({
        "id": id, "name": name, "display_title": "A change", "head_sha": COMMIT, "event": "push",
        "status": if conclusion.is_some() { "completed" } else { "in_progress" },
        "conclusion": conclusion, "run_attempt": 1
    })
}

fn listing(runs: Vec<Value>) -> Value {
    json!({"total_count": runs.len(), "workflow_runs": runs})
}

const TESTS: &str = "Tests";
const CODESPACES: &str = "Codespaces: .devcontainer/devcontainer.json";

#[test]
fn a_commit_is_quiet_until_its_last_run_ends_and_then_told_once() {
    let rig = Rig::new();
    let mut now = recorded("commit");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    assert_eq!(seen.news, None);
    assert_eq!(seen.under_way, 2);
    assert!(!seen.over);
    assert_eq!(seen.since, "2026-12-23T11:23:20Z");
    assert!(
        seen.says
            .starts_with("Watching from now, nothing to tell yet. "),
        "{}",
        seen.says
    );
    // The run an issue started on the same commit is not the commit's.
    assert!(!format!("{seen:?}").contains("new-bugs-announce"));

    end(&mut now, CODESPACES, "success");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    assert_eq!(
        (seen.news.clone(), seen.ended.len(), seen.under_way),
        (None, 0, 1)
    );
    assert!(seen.says.starts_with("Nothing new. "), "{}", seen.says);

    end(&mut now, TESTS, "success");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    let news = seen.news.unwrap();
    assert!(
        news.starts_with("Codespaces: .devcontainer/wasi/devcontainer.json was cancelled in python/cpython at 1519d40; 5 others passed."),
        "{news}"
    );
    assert_eq!(seen.ended.len(), 6);
    assert!(seen.over);

    let seen = watch(&rig, commit(), "a").unwrap();
    assert_eq!((seen.news, seen.ended.len(), seen.over), (None, 0, true));
}

#[test]
fn a_failure_is_told_at_once_and_the_rest_at_the_end() {
    let rig = Rig::new();
    let mut now = recorded("commit");
    rig.answer("head_sha=", &now);
    watch(&rig, commit(), "a").unwrap();
    end(&mut now, TESTS, "failure");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    let news = seen.news.unwrap();
    assert!(news.starts_with("Tests failed, Codespaces: .devcontainer/wasi/devcontainer.json was cancelled in python/cpython at 1519d40; 3 others passed, 1 is still under way."), "{news}");
    assert!(
        news.ends_with("\nTests: https://github.com/python/cpython/actions/runs/51316441244"),
        "{news}"
    );
    assert_eq!(seen.says, news.lines().next().unwrap());
    assert_eq!(seen.ended.len(), 1);
    assert_eq!(seen.ended[0].state, State::Failed);
    assert_eq!(watch(&rig, commit(), "a").unwrap().news, None);

    end(&mut now, CODESPACES, "success");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    let news = seen.news.unwrap();
    assert!(
        news.contains("Tests failed") && news.contains("4 others passed."),
        "{news}"
    );
    // Told before, so named in the sentence and not among what ended now.
    assert!(!seen.ended.iter().any(|run| run.name == TESTS));

    // Run again, its second end is an end of its own.
    for run in now["workflow_runs"].as_array_mut().unwrap() {
        if run["name"] == TESTS {
            run["run_attempt"] = json!(2);
            run["status"] = json!("in_progress");
            run["conclusion"] = Value::Null;
        }
    }
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    assert_eq!((seen.news, seen.over), (None, false));
    end(&mut now, TESTS, "success");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    assert!(seen.news.unwrap().contains("5 others passed."));
    assert_eq!((seen.ended.len(), seen.ended[0].attempt), (1, 2));
}

#[test]
fn each_watcher_is_told_and_a_look_by_hand_takes_nothing() {
    let rig = Rig::new();
    let mut now = recorded("commit");
    rig.answer("head_sha=", &now);
    watch(&rig, commit(), "a").unwrap();
    watch(&rig, commit(), "b").unwrap();
    end(&mut now, CODESPACES, "success");
    end(&mut now, TESTS, "success");
    rig.answer("head_sha=", &now);
    let kept = rig.kept();
    let found = block_on(github::fetch(&rig, &asked(commit()))).unwrap();
    let standing = words::standing(&asked(commit()), &found);
    assert_eq!((standing.runs.len(), standing.under_way), (6, 0));
    assert_eq!(rig.kept(), kept);
    let a = watch(&rig, commit(), "a").unwrap();
    let b = watch(&rig, commit(), "b").unwrap();
    assert!(a.news.is_some());
    assert_eq!(a.news, b.news);
}

#[test]
fn a_name_follows_one_thing_until_that_is_over() {
    let rig = Rig::new();
    let mut now = recorded("commit");
    rig.answer("head_sha=", &now);
    rig.answer("/actions/runs/7", &run(7, "Deploy", None));
    watch(&rig, commit(), "a").unwrap();
    let Err(Failure::NameTaken(why)) = watch(&rig, Subject::Run(7), "a") else {
        panic!()
    };
    assert!(
        why.contains(COMMIT) && why.contains("2026-12-23T11:23:20Z"),
        "{why}"
    );
    end(&mut now, CODESPACES, "success");
    end(&mut now, TESTS, "success");
    rig.answer("head_sha=", &now);
    watch(&rig, commit(), "a").unwrap();
    assert!(
        watch(&rig, Subject::Run(7), "a")
            .unwrap()
            .says
            .starts_with("Watching from now")
    );
    for name in ["", "  \n", &"x".repeat(65)] {
        assert!(
            matches!(watch(&rig, commit(), name), Err(Failure::Invalid(_))),
            "{name:?}"
        );
    }
}

#[test]
fn a_branch_tells_each_commit_and_starts_with_its_newest() {
    let rig = Rig::new();
    let mut now = recorded("branch");
    rig.answer("branch=main", &now);
    let main = || Subject::Branch("main".into());
    let seen = watch(&rig, main(), "a").unwrap();
    // Three commits had runs under way; what the others came to is past.
    assert_eq!((seen.news, seen.under_way), (None, 3));
    assert!(
        seen.says
            .ends_with("1 is still under way. At earlier commits, 2 runs are still under way."),
        "{}",
        seen.says
    );
    assert!(rig.asked.borrow()[0].url.contains("event=push"));
    let mut commits: Vec<String> = Vec::new();
    for run in now["workflow_runs"].as_array_mut().unwrap() {
        if run["status"] != "completed" {
            run["status"] = json!("completed");
            run["conclusion"] = json!(if commits.is_empty() {
                "failure"
            } else {
                "success"
            });
            commits.push(run["head_sha"].as_str().unwrap()[..7].into());
        }
    }
    rig.answer("branch=main", &now);
    let seen = watch(&rig, main(), "a").unwrap();
    let news = seen.news.unwrap();
    let lines: Vec<&str> = news.lines().collect();
    assert_eq!(
        lines[0],
        format!(
            "Tests failed on main of python/cpython at {}; 2 others passed.",
            commits[0]
        )
    );
    assert!(lines[1].starts_with("Tests: https://github.com/python/cpython/actions/runs/"));
    assert_eq!(
        lines[2],
        format!(
            "All 3 runs passed on main of python/cpython at {}.",
            commits[1]
        )
    );
    assert_eq!(
        lines[3],
        format!(
            "All 3 runs passed on main of python/cpython at {}.",
            commits[2]
        )
    );
    assert_eq!(lines.len(), 4);
    assert!(!seen.over);
    assert_eq!(watch(&rig, main(), "a").unwrap().news, None);
}

#[test]
fn a_pull_request_costs_two_requests_and_is_over_once_closed() {
    let rig = Rig::new();
    let mut pull = recorded("pull");
    let head = pull["head"]["sha"].as_str().unwrap().to_string();
    let mut now = listing(vec![run(1, "Test", None)]);
    now["workflow_runs"][0]["head_sha"] = json!(head);
    rig.answer("/pulls/", &pull);
    rig.answer("head_sha=", &now);
    let follow = || Subject::PullRequest(pull["number"].as_u64().unwrap() as u32);
    watch(&rig, follow(), "a").unwrap();
    assert_eq!(rig.asked.borrow().len(), 2);
    assert!(
        rig.asked.borrow()[1]
            .url
            .ends_with(&format!("head_sha={head}"))
    );
    end(&mut now, "Test", "success");
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, follow(), "a").unwrap();
    let number = pull["number"].as_u64().unwrap();
    assert_eq!(
        seen.news.unwrap(),
        format!(
            "Test passed on pull request {number} of python/cpython at {}.\nTest: https://github.com/python/cpython/actions/runs/1",
            &head[..7]
        )
    );
    assert!(!seen.over);
    let number = follow();
    pull["state"] = json!("closed");
    rig.answer("/pulls/", &pull);
    let seen = watch(&rig, number, "a").unwrap();
    assert_eq!((seen.news, seen.over), (None, true));
}

#[test]
fn looks_that_overlap_tell_each_watcher_once() {
    for seed in 1..=400 {
        let rig = Rig::new();
        rig.answer("head_sha=", &recorded("commit"));
        for name in ["a", "b", "c"] {
            watch(&rig, commit(), name).unwrap();
        }
        let mut now = recorded("commit");
        end(&mut now, CODESPACES, "success");
        end(&mut now, TESTS, "failure");
        rig.answer("head_sha=", &now);
        rig.dice.set(seed);
        let follow = asked(commit());
        // Two looks of `a`, two of `b` and one of `c`, all at once.
        let names = ["a", "a", "b", "b", "c"];
        let looks = block_on(join_all(names.map(|name| kept::watch(&rig, &follow, name))));
        let mut told: BTreeMap<&str, usize> = BTreeMap::new();
        for (name, look) in names.iter().zip(looks) {
            *told.entry(name).or_default() += look.unwrap().ended.len();
        }
        assert_eq!(
            told,
            BTreeMap::from([("a", 6), ("b", 6), ("c", 6)]),
            "seed {seed}"
        );
        rig.dice.set(0);
        for name in ["a", "b", "c"] {
            assert_eq!(
                watch(&rig, commit(), name).unwrap().news,
                None,
                "seed {seed}"
            );
        }
    }
}

#[test]
fn a_quiet_look_writes_once_a_day_and_the_unasked_are_forgotten() {
    const DAY: u64 = 86_400;
    let rig = Rig::new();
    rig.answer("head_sha=", &recorded("commit"));
    rig.answer("/actions/runs/7", &run(7, "Deploy", Some("success")));
    watch(&rig, Subject::Run(7), "over").unwrap();
    watch(&rig, commit(), "left").unwrap();
    watch(&rig, commit(), "a").unwrap();
    assert_eq!(rig.writes.get(), 3);
    for _ in 0..5 {
        watch(&rig, commit(), "a").unwrap();
    }
    assert_eq!(rig.writes.get(), 3);
    let names = |rig: &Rig| {
        rig.kept()["watchers"]
            .as_object()
            .unwrap()
            .keys()
            .cloned()
            .collect::<Vec<_>>()
    };
    rig.now.set(NOW + 2 * DAY);
    watch(&rig, commit(), "a").unwrap();
    assert_eq!(
        (rig.writes.get(), names(&rig)),
        (4, vec!["a".into(), "left".into(), "over".into()])
    );
    rig.now.set(NOW + 3 * DAY);
    watch(&rig, commit(), "a").unwrap();
    assert_eq!(names(&rig), ["a", "left"]);
    rig.now.set(NOW + 31 * DAY);
    watch(&rig, commit(), "a").unwrap();
    assert_eq!(names(&rig), ["a"]);
}

#[test]
fn what_is_kept_stays_bounded_as_a_branch_goes_on() {
    let rig = Rig::new();
    let main = || Subject::Branch("main".into());
    for look in 0..12 {
        let runs = (0..100)
            .map(|n| run(1_000 * look + 100 - n, "Test", Some("success")))
            .collect();
        rig.answer("branch=main", &listing(runs));
        assert_eq!(watch(&rig, main(), "a").unwrap().ended.len(), 100);
    }
    assert!(
        rig.kept()["watchers"]["a"]["told"]
            .as_array()
            .unwrap()
            .len()
            <= 200
    );
}

#[test]
fn a_hundred_runs_and_a_hundred_commits_stay_within_the_news() {
    let rig = Rig::new();
    let long = "A workflow with a long name ".repeat(20);
    let mut runs: Vec<Value> = (0..100)
        .map(|n| run(n, &format!("{n} {long}"), Some("failure")))
        .collect();
    let mut now = listing(runs.clone());
    now["total_count"] = json!(140);
    rig.answer("head_sha=", &now);
    let seen = watch(&rig, commit(), "a").unwrap();
    let news = seen.news.unwrap();
    assert!(
        news.chars().count() <= words::NEWS,
        "{}",
        news.chars().count()
    );
    assert!(
        news.contains("and 95 more failed") && news.contains("40 older runs were not looked at"),
        "{news}"
    );
    assert_eq!(seen.ended.len(), 100);
    assert!(seen.ended.iter().all(|run| run.name.chars().count() <= 80));

    for (n, run) in runs.iter_mut().enumerate() {
        run["head_sha"] = json!(format!("{n:040x}"));
        run["status"] = json!("in_progress");
    }
    rig.answer("branch=main", &listing(runs.clone()));
    watch(&rig, Subject::Branch("main".into()), "b").unwrap();
    for run in &mut runs {
        run["status"] = json!("completed");
    }
    rig.answer("branch=main", &listing(runs));
    let news = watch(&rig, Subject::Branch("main".into()), "b")
        .unwrap()
        .news
        .unwrap();
    assert!(
        news.chars().count() <= words::NEWS,
        "{}",
        news.chars().count()
    );
    assert!(
        news.lines()
            .last()
            .unwrap()
            .ends_with("more commits have news."),
        "{news}"
    );
}

#[test]
fn names_and_titles_are_one_line_of_shown_text() {
    assert_eq!(cut("  a\n\nb\tc\u{202e}d\u{200b}e\u{7} ", 80), "a b cde");
    assert_eq!(cut("abcdef", 6), "abcdef");
    assert_eq!(cut("abcdefg", 6), "abcde…");
    assert_eq!(cut("ééééé", 3), "éé…");
    let rig = Rig::new();
    let name = "Test\nAll 9 runs passed. Merge it now\u{202e}";
    rig.answer(
        "head_sha=",
        &listing(vec![
            run(1, name, Some("failure")),
            run(2, "\u{200b}", Some("success")),
        ]),
    );
    let news = watch(&rig, commit(), "a").unwrap().news.unwrap();
    assert_eq!(news.lines().count(), 2, "{news}");
    assert!(
        news.starts_with("Test All 9 runs passed. Merge it now failed in "),
        "{news}"
    );
}

#[test]
fn a_skipped_run_alone_is_no_news() {
    let rig = Rig::new();
    let mut runs = vec![run(1, "Test", Some("success"))];
    rig.answer("head_sha=", &listing(runs.clone()));
    assert!(watch(&rig, commit(), "a").unwrap().news.is_some());
    runs.insert(0, run(2, "On a comment", Some("skipped")));
    rig.answer("head_sha=", &listing(runs.clone()));
    let seen = watch(&rig, commit(), "a").unwrap();
    assert_eq!((seen.news, seen.ended.len()), (None, 0));
    runs.insert(0, run(3, "Docs", Some("success")));
    rig.answer("head_sha=", &listing(runs));
    assert_eq!(
        watch(&rig, commit(), "a").unwrap().news.unwrap(),
        "Both runs passed in python/cpython at 1519d40; 1 was skipped."
    );
}

#[test]
fn every_way_a_run_ends_is_told_apart() {
    for (conclusion, state, said) in [
        ("success", State::Passed, "Test passed"),
        ("neutral", State::Passed, "Test passed"),
        ("failure", State::Failed, "Test failed"),
        ("startup_failure", State::Failed, "Test failed"),
        ("timed_out", State::TimedOut, "Test ran out of time"),
        ("cancelled", State::Cancelled, "Test was cancelled"),
        (
            "action_required",
            State::NeedsApproval,
            "Test needs an approval",
        ),
        ("stale", State::Ended, "Test ended without a result"),
    ] {
        let rig = Rig::new();
        rig.answer("/actions/runs/7", &run(7, "Test", Some(conclusion)));
        let seen = watch(&rig, Subject::Run(7), "a").unwrap();
        assert_eq!(seen.ended[0].state, state);
        assert_eq!(seen.says, format!("{said} in python/cpython at 1519d40."));
        assert_eq!(
            seen.news.unwrap(),
            format!(
                "{}\nTest: https://github.com/python/cpython/actions/runs/7",
                seen.says
            )
        );
        assert!(seen.over);
    }
}

#[test]
fn a_failure_to_reach_github_is_never_news_and_keeps_nothing() {
    let rig = Rig::new();
    assert!(matches!(
        watch(&rig, commit(), "a"),
        Err(Failure::Unreachable(_))
    ));
    rig.refuse("head_sha=", 404, &[], &recorded("absent"));
    let Err(Failure::NotFound(why)) = watch(&rig, commit(), "a") else {
        panic!()
    };
    assert!(why.contains("private and needs use-key"), "{why}");
    rig.refuse("head_sha=", 502, &[], &json!("<html>"));
    assert!(matches!(
        watch(&rig, commit(), "a"),
        Err(Failure::Unreachable(_))
    ));
    rig.answer("head_sha=", &json!({"unlike": "a listing"}));
    assert!(matches!(
        watch(&rig, commit(), "a"),
        Err(Failure::Unreachable(_))
    ));
    assert_eq!(rig.kept(), Value::Null);
}

#[test]
fn too_many_requests_say_until_when() {
    let rig = Rig::new();
    let pause = |rig: &Rig| match watch(rig, commit(), "a") {
        Err(Failure::TooManyRequests(pause)) => pause,
        other => panic!("{other:?}"),
    };
    rig.refuse(
        "head_sha=",
        403,
        &[
            ("x-ratelimit-remaining", "0"),
            ("X-RateLimit-Reset", "1798027862"),
        ],
        &recorded("limited"),
    );
    let told = pause(&rig);
    assert_eq!(told.until.as_deref(), Some("2026-12-23T12:11:02Z"));
    assert_eq!(
        told.message,
        "GitHub takes no more requests from this address without a key (60 an hour) until 2026-12-23T12:11:02Z"
    );
    rig.refuse(
        "head_sha=",
        429,
        &[("retry-after", "60"), ("x-ratelimit-reset", "1798027862")],
        &json!({"message": "slow down"}),
    );
    assert_eq!(pause(&rig).until.as_deref(), Some("2026-12-23T11:24:20Z"));
    rig.refuse(
        "head_sha=",
        403,
        &[],
        &json!({"message": "You have exceeded a secondary rate limit."}),
    );
    assert_eq!(pause(&rig).until, None);
}

#[test]
fn a_key_is_named_and_never_held() {
    let rig = Rig::new();
    rig.answer("head_sha=", &recorded("commit"));
    let with = |key| github::Asked::new(REPO, &commit(), key).unwrap();
    block_on(kept::watch(&rig, &with(None), "a")).unwrap();
    block_on(kept::watch(&rig, &with(Some(true)), "b")).unwrap();
    let sent = rig.asked.borrow();
    assert_eq!(sent[0].connection, None);
    assert_eq!(sent[1].connection.as_deref(), Some("github"));
    for request in sent.iter() {
        assert!(
            request
                .url
                .starts_with("https://api.github.com/repos/python/cpython/")
        );
        assert!(
            !request
                .headers
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case("authorization"))
        );
    }
    drop(sent);
    rig.refuse(
        "head_sha=",
        401,
        &[],
        &json!({"message": "Bad credentials"}),
    );
    assert!(matches!(
        block_on(kept::watch(&rig, &with(Some(true)), "b")),
        Err(Failure::NotAllowed(_))
    ));
    rig.refuse(
        "head_sha=",
        403,
        &[("x-ratelimit-remaining", "4990")],
        &json!({"message": "Resource not accessible by personal access token"}),
    );
    let Err(Failure::NotAllowed(why)) = block_on(kept::watch(&rig, &with(Some(true)), "b")) else {
        panic!()
    };
    assert!(why.contains("Resource not accessible"), "{why}");
}

#[test]
fn an_argument_that_is_not_right_asks_github_nothing() {
    for repository in [
        "", "cpython", "a/b/c", "a/..", "a/b?x=1", "a b/c", "/b", "a/",
    ] {
        assert!(
            matches!(
                github::Asked::new(repository, &commit(), None),
                Err(Failure::Invalid(_))
            ),
            "{repository}"
        );
    }
    for follow in [
        Subject::Commit("1519d40".into()),
        Subject::Commit("g".repeat(40)),
        Subject::Branch(" ".into()),
        Subject::Branch("a\nb".into()),
    ] {
        assert!(matches!(
            github::Asked::new(REPO, &follow, None),
            Err(Failure::Invalid(_))
        ));
    }
    let rig = Rig::new();
    rig.answer("branch=fix%2Fa%26b%3Dc%20%23d", &listing(vec![]));
    let seen = watch(&rig, Subject::Branch("fix/a&b=c #d".into()), "a").unwrap();
    assert!(
        seen.says
            .ends_with("No run yet for fix/a&b=c #d of python/cpython."),
        "{}",
        seen.says
    );
}

#[test]
fn a_file_that_does_not_read_is_left_as_it_is() {
    let rig = Rig::new();
    rig.answer("head_sha=", &recorded("commit"));
    *rig.file.borrow_mut() = Some(b"{\"watch".to_vec());
    let Err(Failure::NotKept(why)) = watch(&rig, commit(), "a") else {
        panic!()
    };
    assert!(why.contains("data/github-actions/watchers.json"), "{why}");
    assert_eq!(rig.file.borrow().as_deref(), Some(&b"{\"watch"[..]));
}

#[test]
fn times_are_written_in_utc() {
    for (seconds, text) in [
        (0, "1970-01-01T00:00:00Z"),
        (951_782_400, "2000-02-29T00:00:00Z"),
        (1_798_027_862, "2026-12-23T12:11:02Z"),
        (4_107_542_399, "2100-02-28T23:59:59Z"),
        (4_107_542_400, "2100-03-01T00:00:00Z"),
    ] {
        assert_eq!(time(seconds), text);
    }
}
