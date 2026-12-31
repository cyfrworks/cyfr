// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How runs stand, in sentences, and when a watch has something to tell.

use crate::exports::api::{Run as Row, Standing, State};
use crate::github::{Asked, Follow, Found, Run, quoted, short, shown};

/// The most workflows a sentence names of one kind, and the most addresses
/// it is followed by: the longest text a watch tells is under 4,000 characters by these
/// and by the length of a name.
const NAMED: usize = 5;
/// The most workflows named where the one asked for has no run.
const OFFERED: usize = 20;
/// How long every run has to have been over, in seconds, before that is
/// said: GitHub starts some workflows only when others end.
const SETTLED: u64 = 60;

/// One commit's runs, newest first.
struct Group<'a> {
    commit: &'a str,
    runs: Vec<&'a Run>,
    unlisted: Option<&'a str>,
}

impl Group<'_> {
    fn count(&self, state: State) -> usize {
        self.runs.iter().filter(|run| run.state == state).count()
    }

    /// Whether every run listed is over, and has been for a while. One run
    /// or one workflow followed by itself is over as it ends.
    fn over(&self, asked: &Asked, at: Option<u64>) -> bool {
        let settled = |run: &&Run| {
            at.zip(run.changed)
                .is_some_and(|(at, changed)| at >= changed + SETTLED)
        };
        self.count(State::UnderWay) == 0
            && (asked.workflow.is_some()
                || matches!(asked.follow, Follow::Run(_))
                || self.runs.iter().all(settled))
    }
}

/// How much a sentence says.
#[derive(Clone, Copy, PartialEq)]
enum Told {
    /// Everything as it stands now.
    Now,
    /// What went wrong, while others may go on.
    Early,
    /// What it all came to.
    Final,
}

pub fn standing(asked: &Asked, found: &Found) -> Standing {
    let groups = groups(asked, found);
    let newest = groups.first();
    Standing {
        says: match newest {
            Some(group) => format!("{}.", sentence(asked, group, Told::Now)),
            None => none(asked, found),
        },
        under_way: newest.map_or(0, |group| group.count(State::UnderWay)) as u32,
        runs: newest.map_or(Vec::new(), |group| rows(asked, &group.runs)),
    }
}

/// That there is no run to speak of, and which workflows there are when the
/// one asked for is not among them.
fn none(asked: &Asked, found: &Found) -> String {
    let of = format!("{} of {}", asked.followed(), asked.repository);
    let mut names: Vec<String> = Vec::new();
    for run in &found.runs {
        let name = quoted(&run.name);
        if !names.contains(&name) {
            names.push(name);
        }
    }
    match &asked.workflow {
        Some(workflow) if !names.is_empty() => {
            let unlisted = found.unlisted.as_ref();
            format!(
                "GitHub lists no run of {} for {of}; it lists runs of {}{}.",
                quoted(&shown(workflow)),
                listed(names, 0, OFFERED),
                unlisted.map_or(String::new(), |unlisted| format!("; {unlisted}"))
            )
        }
        _ => format!("No Actions run yet for {of}."),
    }
}

/// The runs that count by commit, the newest commit first.
fn groups<'a>(asked: &Asked, found: &'a Found) -> Vec<Group<'a>> {
    let mut groups: Vec<Group> = Vec::new();
    for run in &found.runs {
        match groups.iter_mut().find(|group| group.commit == run.commit) {
            Some(group) => group.runs.push(run),
            None => groups.push(Group {
                commit: &run.commit,
                runs: vec![run],
                unlisted: None,
            }),
        }
    }
    // What was not listed is older than all of it.
    if let Some(oldest) = groups.last_mut() {
        oldest.unlisted = found.unlisted.as_deref();
    }
    if let Some(workflow) = &asked.workflow {
        for group in &mut groups {
            group.runs.retain(|run| run.workflow == *workflow);
        }
        groups.retain(|group| !group.runs.is_empty());
    }
    groups
}

/// What `watch` tells: of the newest commit that has something to tell, from
/// how things stand alone:
/// the same standing gives the same text. A commit whose run was started
/// again had its say, and no older commit speaks in its place meanwhile.
pub fn watch(asked: &Asked, found: &Found) -> Option<String> {
    for group in groups(asked, found) {
        let told = if group.over(asked, found.at) {
            Told::Final
        } else if group.runs.iter().any(|run| urgent(run.state)) {
            Told::Early
        } else if group
            .runs
            .iter()
            .any(|run| run.state == State::UnderWay && run.attempt > 1)
        {
            return None;
        } else {
            continue;
        };
        let mut text = format!("{}.", sentence(asked, &group, told));
        let alone = group.runs.len() == 1;
        let shown = group.runs.iter().filter(|run| alone || urgent(run.state));
        for run in shown.take(NAMED) {
            text.push_str(&format!("\n{}: {}", label(run), address(asked, run)));
        }
        return Some(text);
    }
    None
}

/// What a person may act on before the other runs have ended.
fn urgent(state: State) -> bool {
    matches!(
        state,
        State::Failed | State::TimedOut | State::NeedsApproval
    )
}

/// How a commit's runs stand, in one sentence: what did not pass by name,
/// then the others by number.
fn sentence(asked: &Asked, group: &Group, told: Told) -> String {
    let mut troubles = Vec::new();
    for (state, one, many) in [
        (State::Failed, "failed", "failed"),
        (State::TimedOut, "ran out of time", "ran out of time"),
        (
            State::NeedsApproval,
            "needs an approval",
            "need an approval",
        ),
        (State::Cancelled, "was cancelled", "were cancelled"),
        (
            State::Ended,
            "ended without a result",
            "ended without a result",
        ),
    ] {
        if told == Told::Early && !urgent(state) {
            continue;
        }
        let mut names: Vec<String> = Vec::new();
        for run in group.runs.iter().filter(|run| run.state == state) {
            let name = label(run);
            if !names.contains(&name) {
                names.push(name);
            }
        }
        if !names.is_empty() {
            let count = group.count(state);
            let verb = if count == 1 { one } else { many };
            let same = count - names.len();
            troubles.push(format!("{} {verb}", listed(names, same, NAMED)));
        }
    }
    let at = place(asked, group.commit);
    if told == Told::Early {
        return format!("{}{at}; others may still be under way", troubles.join(", "));
    }
    let [passed, skipped, under_way] =
        [State::Passed, State::Skipped, State::UnderWay].map(|state| group.count(state));
    let mut more = Vec::new();
    let head = if !troubles.is_empty() {
        if passed > 0 {
            more.push(format!(
                "{passed} {} passed",
                match (&asked.workflow, passed) {
                    (None, 1) => "other",
                    (None, _) => "others",
                    (Some(_), 1) => "other run of it",
                    (Some(_), _) => "other runs of it",
                }
            ));
        }
        troubles.join(", ")
    } else if passed == 1 {
        let run = group.runs.iter().find(|run| run.state == State::Passed);
        format!("{} passed", run.map_or(String::new(), |run| label(run)))
    } else if passed > 0 {
        // Said of all of them only where all of them were seen to end: any
        // commit of a branch may have runs past the ones GitHub listed.
        let whole = under_way == 0
            && group.unlisted.is_none()
            && !matches!(asked.follow, Follow::Branch(_));
        format!(
            "{} passed{}",
            counted(asked, passed),
            if whole { " and none failed" } else { "" }
        )
    } else if under_way > 0 {
        format!(
            "{} {} under way",
            counted(asked, under_way),
            if under_way == 1 { "is" } else { "are" }
        )
    } else {
        format!(
            "{} {} skipped",
            counted(asked, skipped),
            if skipped == 1 { "was" } else { "were" }
        )
    };
    let nothing_ended = troubles.is_empty() && passed == 0;
    if told == Told::Now && skipped > 0 && !(nothing_ended && under_way == 0) {
        more.push(format!(
            "{skipped} {} skipped",
            if skipped == 1 { "was" } else { "were" }
        ));
    }
    if under_way > 0 && !nothing_ended {
        more.push(format!(
            "{under_way} {} still under way",
            if under_way == 1 { "is" } else { "are" }
        ));
    }
    more.extend(group.unlisted.map(String::from));
    if more.is_empty() {
        format!("{head}{at}")
    } else {
        format!("{head}{at}; {}", more.join(", "))
    }
}

fn counted(asked: &Asked, count: usize) -> String {
    let runs = if count == 1 { "run" } else { "runs" };
    match &asked.workflow {
        Some(workflow) => format!("{count} {runs} of {}", quoted(&shown(workflow))),
        None => format!("{count} Actions {runs}"),
    }
}

fn place(asked: &Asked, commit: &str) -> String {
    let (repository, commit) = (&asked.repository, short(commit));
    match asked.follow {
        Follow::Commit(_) | Follow::Run(_) => format!(" in {repository} at {commit}"),
        Follow::Branch(_) => format!(" on {} of {repository} at {commit}", asked.followed()),
        Follow::PullRequest(_) => format!(
            " on {commit}, the newest commit of {} of {repository}",
            asked.followed()
        ),
    }
}

fn label(run: &Run) -> String {
    if run.attempt > 1 {
        format!("{} (attempt {})", quoted(&run.name), run.attempt)
    } else {
        quoted(&run.name)
    }
}

/// At most `most` of `names`, and how many there are beside those, the
/// `same` that go by a name among them already counted in.
fn listed(mut names: Vec<String>, same: usize, most: usize) -> String {
    let rest = same + names.len().saturating_sub(most);
    names.truncate(most);
    if rest > 0 {
        names.push(format!(
            "{rest} {}",
            if rest == 1 { "other" } else { "others" }
        ));
    }
    match names.pop() {
        Some(last) if !names.is_empty() => format!("{} and {last}", names.join(", ")),
        Some(last) => last,
        None => String::new(),
    }
}

fn rows(asked: &Asked, runs: &[&Run]) -> Vec<Row> {
    runs.iter()
        .map(|run| Row {
            name: run.name.clone(),
            state: run.state,
            address: address(asked, run),
            commit: run.commit.clone(),
            title: run.title.clone(),
            attempt: run.attempt,
        })
        .collect()
}

/// A run's page, written from its number alone, never from GitHub's text.
fn address(asked: &Asked, run: &Run) -> String {
    format!(
        "https://github.com/{}/actions/runs/{}",
        asked.repository, run.id
    )
}
