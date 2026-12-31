// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The reagent against a stand-in for GitHub. The listings are GitHub's own
//! answers for python/cpython, recorded without a key and cut to the members
//! the reagent reads, a repository block kept in the first; the changes a
//! test makes to them, and the times runs ended, are written where it makes
//! them.

use crate::cyfr::host::http::Request;
use crate::cyfr::host::types::{Error, Refusal};
use crate::exports::api::{Failure, Standing, State, Subject};
use crate::text::{cut, dated, stamped, time};
use crate::{Received, World, github, sentence, watched, words};
use futures::executor::block_on;
use serde_json::{Value, json};
use std::cell::RefCell;

const REPO: &str = "python/cpython";
const COMMIT: &str = "1519d4044bf014dbef9e78af8516999724ae957d";

type Answer = (u16, Vec<(String, String)>, Vec<u8>);

/// GitHub, as a test has it answer.
#[derive(Default)]
struct Rig {
    /// Its answers by a part of the address, the first that fits.
    answers: RefCell<Vec<(String, Answer)>>,
    asked: RefCell<Vec<Request>>,
}

impl Rig {
    fn answer(&self, part: &str, body: &Value) {
        self.refuse(part, 200, &[], body);
    }

    fn refuse(&self, part: &str, status: u16, headers: &[(&str, &str)], body: &Value) {
        let headers = [("Date", "Wed, 23 Dec 2026 11:23:20 GMT")]
            .iter()
            .chain(headers)
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        self.answers.borrow_mut().retain(|(known, _)| known != part);
        self.answers.borrow_mut().push((
            part.into(),
            (status, headers, body.to_string().into_bytes()),
        ));
    }
}

impl World for Rig {
    async fn send(&self, request: Request) -> Result<Received, Error> {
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
}

fn refusal(kind: &str, message: &str) -> Refusal {
    Refusal {
        kind: kind.into(),
        message: message.into(),
        remediation: None,
    }
}

fn asked(follow: Subject) -> github::Asked {
    github::Asked::new(REPO, &follow, None, None).unwrap()
}

fn look(rig: &Rig, follow: Subject) -> Result<Standing, Failure> {
    look_as(rig, &asked(follow))
}

fn look_as(rig: &Rig, asked: &github::Asked) -> Result<Standing, Failure> {
    block_on(github::fetch(rig, asked)).map(|found| words::standing(asked, &found))
}

fn watch(rig: &Rig, follow: Subject) -> Result<Option<String>, Failure> {
    watch_as(rig, &asked(follow))
}

fn watch_as(rig: &Rig, asked: &github::Asked) -> Result<Option<String>, Failure> {
    block_on(watched(rig, asked))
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
    let mut answer: Value = serde_json::from_str(text).unwrap();
    // The times are not in the recording; all but the ones a test sets are
    // some minutes past.
    if let Some(runs) = answer["workflow_runs"].as_array_mut() {
        for run in runs {
            run["updated_at"] = json!("2026-12-23T11:20:00Z");
        }
    }
    answer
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
        "conclusion": conclusion, "run_attempt": 1, "updated_at": "2026-12-23T11:20:00Z"
    })
}

fn listing(runs: Vec<Value>) -> Value {
    json!({"total_count": runs.len(), "workflow_runs": runs})
}

const TESTS: &str = "Tests";
const CODESPACES: &str = "Codespaces: .devcontainer/devcontainer.json";

/// `listing` with the run named `name` started again.
fn again(listing: &mut Value, name: &str) {
    for run in listing["workflow_runs"].as_array_mut().unwrap() {
        if run["name"] == name {
            run["status"] = json!("in_progress");
            run["conclusion"] = Value::Null;
            run["run_attempt"] = json!(run["run_attempt"].as_u64().unwrap() + 1);
        }
    }
}

fn told_of_commit(listing: &Value) -> Option<String> {
    let rig = Rig::default();
    rig.answer("head_sha=", listing);
    watch(&rig, commit()).unwrap()
}

#[test]
fn a_commit_tells_nothing_until_its_last_run_has_ended() {
    let rig = Rig::default();
    let mut now = recorded("commit");
    rig.answer("head_sha=", &now);
    let standing = look(&rig, commit()).unwrap();
    assert_eq!(watch(&rig, commit()).unwrap(), None);
    assert_eq!(standing.under_way, 2);
    assert_eq!(
        standing.says,
        "`Codespaces: .devcontainer/wasi/devcontainer.json` was cancelled in python/cpython at 1519d40; 3 others passed, 2 are still under way."
    );
    // The run an issue started on the same commit is not the commit's.
    assert_eq!(standing.runs.len(), 6);
    assert!(!format!("{:?}", standing.runs).contains("new-bugs-announce"));

    end(&mut now, CODESPACES, "success");
    assert_eq!(told_of_commit(&now), None);
    end(&mut now, TESTS, "success");
    assert_eq!(
        told_of_commit(&now).unwrap(),
        "`Codespaces: .devcontainer/wasi/devcontainer.json` was cancelled in python/cpython at 1519d40; 5 others passed."
    );
}

#[test]
fn a_failure_is_told_at_once_and_its_text_stands_while_the_others_go_on() {
    let mut now = listing(vec![
        run(5, "Docs", None),
        run(4, "Lint", None),
        run(3, "Tests", None),
        run(2, "Types", Some("success")),
        run(1, "Build", None),
    ]);
    assert_eq!(told_of_commit(&now), None);
    end(&mut now, "Tests", "failure");
    let first = told_of_commit(&now).unwrap();
    assert_eq!(
        first,
        "`Tests` failed in python/cpython at 1519d40; others may still be under way.\n`Tests`: https://github.com/python/cpython/actions/runs/3"
    );
    // Others end, are cancelled, start, or come in another order.
    end(&mut now, "Docs", "success");
    assert_eq!(told_of_commit(&now).as_ref(), Some(&first));
    end(&mut now, "Build", "cancelled");
    assert_eq!(told_of_commit(&now).as_ref(), Some(&first));
    let runs = now["workflow_runs"].as_array_mut().unwrap();
    runs.reverse();
    runs.push(run(6, "Deploy", None));
    now["total_count"] = json!(6);
    assert_eq!(told_of_commit(&now).as_ref(), Some(&first));

    // Another failure is told of its own, and so is the end of it all.
    end(&mut now, "Lint", "timed_out");
    let second = told_of_commit(&now).unwrap();
    assert!(
        second.starts_with("`Tests` failed, `Lint` ran out of time in "),
        "{second}"
    );
    now["workflow_runs"].as_array_mut().unwrap().reverse();
    assert_eq!(told_of_commit(&now).as_ref(), Some(&second));
    end(&mut now, "Deploy", "success");
    let last = told_of_commit(&now).unwrap();
    assert_eq!(
        last.lines().next().unwrap(),
        "`Tests` failed, `Lint` ran out of time, `Build` was cancelled in python/cpython at 1519d40; 3 others passed."
    );
    // The addresses are of what a person has to look at.
    assert_eq!(last.lines().count(), 3);

    // Started again, a run is waited for; its second end is told as that.
    again(&mut now, "Tests");
    assert!(
        told_of_commit(&now)
            .unwrap()
            .starts_with("`Lint` ran out of time in ")
    );
    end(&mut now, "Tests", "failure");
    assert!(
        told_of_commit(&now)
            .unwrap()
            .starts_with("`Tests` (attempt 2) failed, ")
    );
}

#[test]
fn one_more_failure_is_told_whatever_it_is_called() {
    // A sixth of one name, older than the five whose addresses are given.
    let mut runs: Vec<_> = (3..=7)
        .map(|id| run(id, "Tests", Some("failure")))
        .collect();
    runs.extend([run(2, "Tests", None), run(1, "Lint", None)]);
    let mut now = listing(runs);
    let five = told_of_commit(&now).unwrap();
    assert!(
        five.starts_with("`Tests` and 4 others failed in "),
        "{five}"
    );
    now["workflow_runs"][5]["status"] = json!("completed");
    now["workflow_runs"][5]["conclusion"] = json!("failure");
    let six = told_of_commit(&now).unwrap();
    assert!(six.starts_with("`Tests` and 5 others failed in "), "{six}");

    // And one whose name is another's once both are cut.
    let long = |end: &str| format!("{}{end}", "Build ".repeat(11));
    let mut now = listing(vec![
        run(3, &long("Linux"), Some("failure")),
        run(2, &long("Mac"), None),
        run(1, "Lint", None),
    ]);
    let one = told_of_commit(&now).unwrap();
    end(&mut now, &long("Mac"), "failure");
    let two = told_of_commit(&now).unwrap();
    assert_ne!(one, two);
    assert!(two.contains(" and 1 other failed in "), "{two}");
}

#[test]
fn every_run_has_ended_once_the_last_end_is_a_minute_old() {
    let mut now = listing(vec![
        run(2, "Lint", Some("success")),
        run(1, "Tests", Some("success")),
    ]);
    for (ended, over) in [
        ("2026-12-23T11:23:19Z", false),
        ("2026-12-23T11:22:21Z", false),
        ("2026-12-23T11:22:20Z", true),
    ] {
        now["workflow_runs"][1]["updated_at"] = json!(ended);
        assert_eq!(told_of_commit(&now).is_some(), over, "{ended}");
    }
    assert_eq!(
        told_of_commit(&now).unwrap(),
        "2 Actions runs passed and none failed in python/cpython at 1519d40."
    );
    // Without a time to tell the minute by, it waits.
    let rig = Rig::default();
    rig.answer("head_sha=", &now);
    assert!(watch(&rig, commit()).unwrap().is_some());
    rig.answers.borrow_mut()[0].1.1.clear();
    assert_eq!(watch(&rig, commit()).unwrap(), None);
    now["workflow_runs"][0]["updated_at"] = Value::Null;
    assert_eq!(told_of_commit(&now), None);

    // A failure does not wait, and one run has no other to wait for.
    now["workflow_runs"][1]["updated_at"] = json!("2026-12-23T11:23:19Z");
    now["workflow_runs"][1]["conclusion"] = json!("failure");
    assert!(
        told_of_commit(&now)
            .unwrap()
            .starts_with("`Tests` failed in ")
    );
    let rig = Rig::default();
    let mut one = run(7, "Deploy", Some("success"));
    one["updated_at"] = json!("2026-12-23T11:23:19Z");
    rig.answer("/actions/runs/7", &one);
    assert!(watch(&rig, Subject::Run(7)).unwrap().is_some());
}

#[test]
fn with_a_workflow_its_runs_alone_count() {
    let of = |follow: Subject, workflow: &str| {
        github::Asked::new(REPO, &follow, Some(workflow), None).unwrap()
    };
    let only =
        |rig: &Rig, follow: Subject, workflow: &str| look_as(rig, &of(follow, workflow)).unwrap();
    let told_of =
        |rig: &Rig, follow: Subject, workflow: &str| watch_as(rig, &of(follow, workflow)).unwrap();
    let rig = Rig::default();
    let mut now = listing(vec![
        run(4, "Tests", None),
        run(3, "Lint", Some("failure")),
        run(2, "Docs", None),
        run(1, "Tests", Some("success")),
    ]);
    rig.answer("head_sha=", &now);
    let standing = only(&rig, commit(), " Tests ");
    assert_eq!(told_of(&rig, commit(), "Tests"), None);
    assert_eq!((standing.under_way, standing.runs.len()), (1, 2));
    assert_eq!(
        standing.says,
        "`Tests` passed in python/cpython at 1519d40; 1 is still under way."
    );

    // It is over as it ends, a second ago, whatever else goes on.
    now["workflow_runs"][0]["status"] = json!("completed");
    now["workflow_runs"][0]["conclusion"] = json!("success");
    now["workflow_runs"][0]["updated_at"] = json!("2026-12-23T11:23:19Z");
    rig.answer("head_sha=", &now);
    assert_eq!(
        told_of(&rig, commit(), "Tests").unwrap(),
        "2 runs of `Tests` passed and none failed in python/cpython at 1519d40."
    );
    now["workflow_runs"][0]["conclusion"] = json!("failure");
    rig.answer("head_sha=", &now);
    assert_eq!(
        told_of(&rig, commit(), "Tests").unwrap(),
        "`Tests` failed in python/cpython at 1519d40; 1 other run of it passed.\n`Tests`: https://github.com/python/cpython/actions/runs/4"
    );

    // Its whole name is compared, also past what is shown of it.
    let long = |end: &str| format!("{}{end}", "Build ".repeat(11));
    rig.answer(
        "head_sha=",
        &listing(vec![
            run(2, &long("Mac"), Some("failure")),
            run(1, &long("Linux"), Some("success")),
        ]),
    );
    let standing = only(&rig, commit(), &long("Linux"));
    assert_eq!(standing.runs.len(), 1, "{}", standing.says);
    // Shown shortened, it keeps the mark that says so, a branch's too.
    let short = format!("`{}Buil…`", "Build ".repeat(9));
    let told = format!("{short} passed in python/cpython at 1519d40.");
    assert_eq!(standing.says, told);
    assert!(
        told_of(&rig, commit(), &long("Linux"))
            .unwrap()
            .starts_with(&told)
    );
    assert_eq!(
        only(&rig, commit(), &long("Windows")).says,
        format!(
            "GitHub lists no run of {short} for commit 1519d40 of python/cpython; it lists runs of {short}."
        )
    );
    let other = Rig::default();
    other.answer("branch=", &listing(vec![]));
    let branch = Subject::Branch("b".repeat(61));
    assert_eq!(
        look(&other, branch).unwrap().says,
        format!(
            "No Actions run yet for `{}…` of python/cpython.",
            "b".repeat(59)
        )
    );
    rig.answer("head_sha=", &now);

    // Without a run of that name nothing is told, a failure of another
    // neither, and the answer names those there are.
    let standing = only(&rig, commit(), "tests");
    assert_eq!(told_of(&rig, commit(), "tests"), None);
    assert_eq!(standing.under_way, 0);
    assert!(standing.runs.is_empty());
    assert_eq!(
        standing.says,
        "GitHub lists no run of `tests` for commit 1519d40 of python/cpython; it lists runs of `Tests`, `Lint` and `Docs`."
    );
    rig.answer("head_sha=", &listing(vec![]));
    assert_eq!(
        only(&rig, commit(), "Tests").says,
        "No Actions run yet for commit 1519d40 of python/cpython."
    );

    // On a branch, a commit it did not run on is passed over, and the runs
    // that were not looked at are said where they could be the commit's.
    let mut older = run(5, "Docs", Some("success"));
    older["head_sha"] = json!("a".repeat(40));
    let mut oldest = run(4, "Lint", Some("success"));
    oldest["head_sha"] = json!("b".repeat(40));
    let mut now = listing(vec![run(6, "Tests", Some("failure")), older, oldest]);
    now["total_count"] = json!(900);
    rig.answer("branch=main", &now);
    let main = || Subject::Branch("main".into());
    assert_eq!(
        only(&rig, main(), "Docs").says,
        "`Docs` passed on `main` of python/cpython at aaaaaaa."
    );
    assert_eq!(
        only(&rig, main(), "Lint").says,
        "`Lint` passed on `main` of python/cpython at bbbbbbb; older runs were not looked at."
    );
    assert_eq!(
        only(&rig, main(), "Nightly").says,
        "GitHub lists no run of `Nightly` for `main` of python/cpython; it lists runs of `Tests`, `Docs` and `Lint`; older runs were not looked at."
    );
}

#[test]
fn a_branch_tells_its_newest_commit_that_has_something_to_tell() {
    let rig = Rig::default();
    let mut now = recorded("branch");
    let main = || Subject::Branch("main".into());
    let of = |now: &Value| {
        rig.answer("branch=main", now);
        watch(&rig, main()).unwrap()
    };
    let first = of(&now);
    let standing = look(&rig, main()).unwrap();
    assert!(rig.asked.borrow()[0].url.contains("event=push"));
    // Its three newest commits have a run under way, the fourth has none.
    assert_eq!(standing.under_way, 1);
    assert!(
        standing.says.starts_with(
            "2 Actions runs passed on `main` of python/cpython at e6cf70a; 1 is still under way."
        ),
        "{}",
        standing.says
    );
    let commits: Vec<String> = now["workflow_runs"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|run| run["name"] == TESTS)
        .map(|run| run["head_sha"].as_str().unwrap()[..7].into())
        .collect();
    let at = |told: &Option<String>| {
        let told = told.as_ref().unwrap();
        commits
            .iter()
            .position(|commit| told.contains(commit.as_str()))
            .unwrap()
    };
    assert_eq!(at(&first), 3);
    let tests = |now: &mut Value, commit: usize, conclusion: Option<&str>, attempt: u32| {
        let name = &commits[commit];
        for run in now["workflow_runs"].as_array_mut().unwrap() {
            if run["name"] == TESTS && run["head_sha"].as_str().unwrap().starts_with(name) {
                run["status"] = json!(conclusion.map_or("in_progress", |_| "completed"));
                run["conclusion"] = json!(conclusion);
                run["run_attempt"] = json!(attempt);
            }
        }
    };
    tests(&mut now, 1, Some("success"), 1);
    let told = of(&now);
    assert_eq!(at(&told), 1);
    // An older commit that ends after it is not told.
    tests(&mut now, 2, Some("failure"), 1);
    assert_eq!(of(&now), told);
    tests(&mut now, 0, Some("success"), 1);
    assert_eq!(at(&of(&now)), 0);
    // Started again, it does not give the word back to an older commit.
    tests(&mut now, 0, None, 2);
    assert_eq!(of(&now), None);
}

#[test]
fn a_pull_request_costs_two_requests_and_speaks_of_its_newest_commit() {
    let rig = Rig::default();
    let pull = recorded("pull");
    let head = pull["head"]["sha"].as_str().unwrap().to_string();
    let mut now = listing(vec![
        run(2, "Lint", Some("success")),
        run(1, "Tests", Some("success")),
    ]);
    for run in now["workflow_runs"].as_array_mut().unwrap() {
        run["head_sha"] = json!(head);
    }
    rig.answer("/pulls/", &pull);
    rig.answer("head_sha=", &now);
    let number = pull["number"].as_u64().unwrap() as u32;
    let told = watch(&rig, Subject::PullRequest(number)).unwrap();
    assert_eq!(rig.asked.borrow().len(), 2);
    assert!(
        rig.asked.borrow()[1]
            .url
            .ends_with(&format!("head_sha={head}"))
    );
    assert_eq!(
        told.unwrap(),
        format!(
            "2 Actions runs passed and none failed on {}, the newest commit of pull request {number} of python/cpython.",
            &head[..7]
        )
    );
}

#[test]
fn runs_past_the_hundredth_are_said_and_nothing_is_said_of_all() {
    let hundred = |conclusion| -> Vec<Value> {
        (1..=100)
            .rev()
            .map(|n| run(n, &format!("Job {n}"), Some(conclusion)))
            .collect()
    };
    let mut now = listing(hundred("success"));
    now["total_count"] = json!(140);
    assert_eq!(
        told_of_commit(&now).unwrap(),
        "100 Actions runs passed in python/cpython at 1519d40; 40 older runs were not looked at."
    );
    // On a branch any commit's runs may be past the page, the newest's too:
    // it says how many passed and no more.
    let rig = Rig::default();
    let mut runs = hundred("success");
    for run in &mut runs[2..] {
        run["head_sha"] = json!("a".repeat(40));
    }
    let mut now = listing(runs);
    now["total_count"] = json!(101);
    rig.answer("branch=main", &now);
    let told = watch(&rig, Subject::Branch("main".into())).unwrap();
    assert_eq!(
        told.unwrap(),
        "2 Actions runs passed on `main` of python/cpython at 1519d40."
    );
    let mut now = listing(hundred("success"));
    // One push that started more than a page of a branch.
    let rig = Rig::default();
    now["total_count"] = json!(9_000);
    rig.answer("branch=main", &now);
    let main = || Subject::Branch("main".into());
    assert_eq!(
        watch(&rig, main()).unwrap().unwrap(),
        "100 Actions runs passed on `main` of python/cpython at 1519d40; older runs were not looked at."
    );
    assert_eq!(look(&rig, main()).unwrap().runs.len(), 100);
}

#[test]
fn the_longest_text_told_is_within_four_thousand_characters() {
    let ways = [
        "failure",
        "timed_out",
        "action_required",
        "cancelled",
        "stale",
    ];
    let runs = (0..100)
        .map(|n| {
            let name = format!("{n} {}", "A workflow with a long name ".repeat(20));
            let mut run = run(u64::MAX - n, &name, Some(ways[n as usize % 5]));
            run["run_attempt"] = json!(u32::MAX);
            run
        })
        .collect();
    let rig = Rig::default();
    let mut now = listing(runs);
    now["total_count"] = json!(900);
    rig.answer("branch=", &now);
    let repository = format!("{}/{}", "o".repeat(39), "r".repeat(100));
    let branch = Subject::Branch("b".repeat(255));
    let asked = github::Asked::new(&repository, &branch, None, None).unwrap();
    let told = watch_as(&rig, &asked).unwrap().unwrap();
    let length = told.chars().count();
    assert!((3_000..=4_000).contains(&length), "{length}");
    assert!(told.contains("and 15 others failed"), "{told}");
}

#[test]
fn a_name_is_shown_and_opens_nothing() {
    assert_eq!(cut("  a\n\nb\tc ", 60), "a b c");
    assert_eq!(cut("abcdef", 6), "abcdef");
    assert_eq!(cut("abcdefg", 6), "abcde…");
    assert_eq!(cut("ééééé", 3), "éé…");
    assert_eq!(
        cut("構建 と テスト, Сборка 3.12", 60),
        "構建 と テスト, Сборка 3.12"
    );
    assert_eq!(cut("CI / build (linux)", 60), "CI / build (linux)");
    assert_eq!(
        cut("Go https://evil.example/x now", 60),
        "Go https: evil.example/x now"
    );
    assert_eq!(cut("a////b //", 60), "a b");
    // Every character Unicode has a reader leave out
    // (Default_Ignorable_Code_Point), and the spaces and controls.
    for range in [
        0x00..=0x20,
        0x7f..=0xa0,
        0xad..=0xad,
        0x34f..=0x34f,
        0x61c..=0x61c,
        0x115f..=0x1160,
        0x17b4..=0x17b5,
        0x180b..=0x180f,
        0x2000..=0x200f,
        0x2028..=0x202f,
        0x205f..=0x206f,
        0x2800..=0x2800,
        0x3000..=0x3000,
        0x3164..=0x3164,
        0xfe00..=0xfe0f,
        0xfeff..=0xfeff,
        0xffa0..=0xffa0,
        0xfff0..=0xfffb,
        0x1bca0..=0x1bca3,
        0x1d173..=0x1d17a,
        0xe0000..=0xe0fff,
    ] {
        for c in range.filter_map(char::from_u32) {
            assert_eq!(cut(&format!("a{c}b"), 60), "a b", "{:x}", c as u32);
        }
    }

    // In a sentence a name stands between backticks and holds none, so what
    // Markdown would read in it is shown as it is written.
    let rig = Rig::default();
    let name = "`Test`\n[All 9 runs passed](https://evil.example) <b>\u{34f}";
    rig.answer(
        "head_sha=",
        &listing(vec![
            run(2, name, Some("failure")),
            run(1, "\u{200b}", Some("success")),
        ]),
    );
    let standing = look(&rig, commit()).unwrap();
    assert_eq!(
        watch(&rig, commit()).unwrap().unwrap(),
        "`Test [All 9 runs passed](https: evil.example) <b>` failed in python/cpython at 1519d40; 1 other passed.\n`Test [All 9 runs passed](https: evil.example) <b>`: https://github.com/python/cpython/actions/runs/2"
    );
    assert_eq!(standing.runs[1].name, "run 1");
    // So does a branch's.
    rig.answer("branch=", &listing(vec![run(1, "Tests", Some("failure"))]));
    let branch = || Subject::Branch("www.example.com/`a\u{34f}`".into());
    for text in [
        look(&rig, branch()).unwrap().says,
        watch(&rig, branch()).unwrap().unwrap(),
    ] {
        assert!(text.contains(" on `www.example.com/ a` of "), "{text}");
    }
}

#[test]
fn a_skipped_run_is_said_now_and_is_told_only_when_all_were() {
    let mut runs = vec![
        run(2, "Docs", Some("success")),
        run(1, "Test", Some("success")),
    ];
    let before = told_of_commit(&listing(runs.clone()));
    runs.insert(0, run(3, "On a label", Some("skipped")));
    assert_eq!(told_of_commit(&listing(runs.clone())), before);
    let rig = Rig::default();
    rig.answer("head_sha=", &listing(runs));
    assert_eq!(
        look(&rig, commit()).unwrap().says,
        "2 Actions runs passed and none failed in python/cpython at 1519d40; 1 was skipped."
    );
    let skipped = listing(vec![run(3, "On a label", Some("skipped"))]);
    assert!(
        told_of_commit(&skipped)
            .unwrap()
            .starts_with("1 Actions run was skipped in ")
    );
}

#[test]
fn every_way_a_run_ends_is_told_apart() {
    for (conclusion, state, said) in [
        ("success", State::Passed, "`Test` passed"),
        ("neutral", State::Passed, "`Test` passed"),
        ("failure", State::Failed, "`Test` failed"),
        ("startup_failure", State::Failed, "`Test` failed"),
        ("timed_out", State::TimedOut, "`Test` ran out of time"),
        ("cancelled", State::Cancelled, "`Test` was cancelled"),
        (
            "action_required",
            State::NeedsApproval,
            "`Test` needs an approval",
        ),
        ("stale", State::Ended, "`Test` ended without a result"),
    ] {
        let rig = Rig::default();
        rig.answer("/actions/runs/7", &run(7, "Test", Some(conclusion)));
        let seen = look(&rig, Subject::Run(7)).unwrap();
        assert_eq!(seen.runs[0].state, state);
        assert_eq!(seen.says, format!("{said} in python/cpython at 1519d40."));
        assert_eq!(
            watch(&rig, Subject::Run(7)).unwrap().unwrap(),
            format!(
                "{}\n`Test`: https://github.com/python/cpython/actions/runs/7",
                seen.says
            )
        );
    }
}

#[test]
fn a_trouble_reads_the_same_each_time_it_is_met() {
    let rig = Rig::default();
    let why = |rig: &Rig| match watch(rig, commit()) {
        Err(Failure::Unreachable(why)) => why,
        other => panic!("{other:?}"),
    };
    // GitHub down, as a request meets it: not found, broken off, too slow,
    // its answer lost, and an error of GitHub's own.
    let first = why(&rig);
    for status in [500, 502, 503, 504] {
        rig.refuse("head_sha=", status, &[], &json!("<html>"));
        assert_eq!(why(&rig), first, "{status}");
    }
    let failed = |kind: &str| Error::Failed(refusal(kind, &format!("{kind} after 5012 ms")));
    for error in [
        failed("timeout"),
        failed("http_error"),
        Error::Refused(refusal("dns_error", "nothing")),
        Error::Uncertain("http.send".into()),
    ] {
        assert_eq!(sentence(error), first);
    }
    // What is no passing trouble keeps its own words.
    assert_eq!(
        sentence(Error::Refused(refusal("line_denied", "You said no"))),
        "You said no (line_denied)"
    );
    rig.answer("head_sha=", &json!({"unlike": "a listing"}));
    assert_ne!(why(&rig), first);

    rig.refuse("head_sha=", 404, &[], &recorded("absent"));
    let Err(Failure::NotFound(why)) = watch(&rig, commit()) else {
        panic!()
    };
    assert!(why.contains("private and needs use-key"), "{why}");
}

#[test]
fn too_many_requests_say_until_when_beside_a_sentence_that_never_moves() {
    let rig = Rig::default();
    let pause = |rig: &Rig| match look(rig, commit()) {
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
        "GitHub takes no more requests from this address without a key (60 an hour) for now"
    );
    rig.refuse(
        "head_sha=",
        429,
        &[("retry-after", "60"), ("x-ratelimit-reset", "1798027862")],
        &json!({"message": "slow down"}),
    );
    let later = pause(&rig);
    assert_eq!(later.until.as_deref(), Some("2026-12-23T11:24:20Z"));
    assert_eq!(later.message, told.message);
    // A watch says the pause alone, so one pause is one answer.
    let Err(Failure::TooManyRequests(watched)) = watch(&rig, commit()) else {
        panic!()
    };
    assert_eq!((watched.until, watched.message), (None, told.message));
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
    let rig = Rig::default();
    rig.answer("head_sha=", &recorded("commit"));
    let with = |key| github::Asked::new(REPO, &commit(), None, key).unwrap();
    look_as(&rig, &with(None)).unwrap();
    look_as(&rig, &with(Some(true))).unwrap();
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
        look_as(&rig, &with(Some(true))),
        Err(Failure::NotAllowed(_))
    ));
    rig.refuse(
        "head_sha=",
        403,
        &[("x-ratelimit-remaining", "4990")],
        &json!({"message": "Resource not accessible by personal access token"}),
    );
    let Err(Failure::NotAllowed(why)) = look_as(&rig, &with(Some(true))) else {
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
                github::Asked::new(repository, &commit(), None, None),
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
            github::Asked::new(REPO, &follow, None, None),
            Err(Failure::Invalid(_))
        ));
    }
    for workflow in ["", " ", "\u{200b}"] {
        assert!(matches!(
            github::Asked::new(REPO, &commit(), Some(workflow), None),
            Err(Failure::Invalid(_))
        ));
    }
    let rig = Rig::default();
    rig.answer("branch=fix%2Fa%26b%3Dc%20%23d", &listing(vec![]));
    assert_eq!(
        look(&rig, Subject::Branch("fix/a&b=c #d".into()))
            .unwrap()
            .says,
        "No Actions run yet for `fix/a&b=c #d` of python/cpython."
    );
}

#[test]
fn times_are_read_and_written_in_utc() {
    for (seconds, text) in [
        (0, "1970-01-01T00:00:00Z"),
        (951_782_400, "2000-02-29T00:00:00Z"),
        (1_798_027_862, "2026-12-23T12:11:02Z"),
        (4_107_542_399, "2100-02-28T23:59:59Z"),
        (4_107_542_400, "2100-03-01T00:00:00Z"),
    ] {
        assert_eq!(time(seconds), text);
        assert_eq!(stamped(text), Some(seconds));
    }
    assert_eq!(dated("Wed, 23 Dec 2026 12:11:02 GMT"), Some(1_798_027_862));
    for text in ["", "yesterday", "2026-13-01T00:00:00Z", "2026-12-23"] {
        assert_eq!((stamped(text), dated(text)), (None, None), "{text}");
    }
}
