// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How runs stand, in sentences.

use crate::exports::api::{Run as Row, Standing, State};
use crate::github::{Asked, Follow, Found, Run, short};

/// The most characters of a news text.
pub const NEWS: usize = 4_000;
/// The most workflows a sentence names of one kind, and the most addresses
/// it is followed by.
const NAMED: usize = 5;
const ADDRESSES: usize = 10;

/// One commit's runs, newest first.
pub struct Group<'a> {
    pub commit: &'a str,
    pub runs: Vec<&'a Run>,
    /// Runs of the commit GitHub counts and did not list.
    more: usize,
}

impl Group<'_> {
    pub fn under_way(&self) -> usize {
        self.runs
            .iter()
            .filter(|run| run.state == State::UnderWay)
            .count()
    }
}

/// The runs by commit, the newest commit first.
pub fn groups(found: &Found) -> Vec<Group<'_>> {
    let mut groups: Vec<Group> = Vec::new();
    for run in &found.runs {
        match groups.iter_mut().find(|group| group.commit == run.commit) {
            Some(group) => group.runs.push(run),
            None => groups.push(Group {
                commit: &run.commit,
                runs: vec![run],
                more: found.more,
            }),
        }
    }
    groups
}

/// How a commit's runs stand, in one sentence: what did not pass by name,
/// then the others by number.
pub fn sentence(asked: &Asked, group: &Group) -> String {
    let of = |state: State| group.runs.iter().filter(move |run| run.state == state);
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
        let mut names: Vec<String> = Vec::new();
        for run in of(state) {
            let name = label(run);
            if !names.contains(&name) {
                names.push(name);
            }
        }
        if !names.is_empty() {
            let verb = if names.len() == 1 { one } else { many };
            troubles.push(format!("{} {verb}", listed(names)));
        }
    }
    let (passed, skipped, under_way) = (
        of(State::Passed).count(),
        of(State::Skipped).count(),
        group.under_way(),
    );
    let at = format!("{} at {}", place(asked), short(group.commit));
    let mut counts = Vec::new();
    let head = if !troubles.is_empty() {
        if passed > 0 {
            counts.push(format!(
                "{passed} {} passed",
                if passed == 1 { "other" } else { "others" }
            ));
        }
        format!("{}{at}", troubles.join(", "))
    } else if passed > 0 {
        let whole = under_way == 0 && group.more == 0;
        match of(State::Passed).next() {
            Some(run) if passed == 1 => format!("{} passed{at}", label(run)),
            _ if whole && passed == 2 => format!("Both runs passed{at}"),
            _ if whole => format!("All {passed} runs passed{at}"),
            _ => format!("{passed} runs passed{at}"),
        }
    } else if under_way > 0 {
        let head = format!(
            "{}{at}",
            counted(under_way, "is still under way", "are still under way")
        );
        return finish(head, skipped, 0, group.more);
    } else {
        return finish(
            format!("{}{at}", counted(skipped, "was skipped", "were skipped")),
            0,
            0,
            group.more,
        );
    };
    let head = if counts.is_empty() {
        head
    } else {
        format!("{head}; {}", counts.join(", "))
    };
    finish(head, skipped, under_way, group.more)
}

fn finish(mut out: String, skipped: usize, under_way: usize, more: usize) -> String {
    let mut add = |text: String| {
        out.push_str(if out.contains("; ") { ", " } else { "; " });
        out.push_str(&text);
    };
    if skipped > 0 {
        add(format!(
            "{skipped} {} skipped",
            if skipped == 1 { "was" } else { "were" }
        ));
    }
    if under_way > 0 {
        add(format!(
            "{under_way} {} still under way",
            if under_way == 1 { "is" } else { "are" }
        ));
    }
    if more > 0 {
        add(format!(
            "{more} older {} not looked at",
            if more == 1 { "run was" } else { "runs were" }
        ));
    }
    out
}

fn counted(count: usize, one: &str, many: &str) -> String {
    if count == 1 {
        format!("1 run {one}")
    } else {
        format!("{count} runs {many}")
    }
}

fn place(asked: &Asked) -> String {
    match asked.follow {
        Follow::Commit(_) | Follow::Run(_) => format!(" in {}", asked.repository),
        _ => format!(" on {} of {}", asked.followed(), asked.repository),
    }
}

fn label(run: &Run) -> String {
    if run.attempt > 1 {
        format!("{} (attempt {})", run.name, run.attempt)
    } else {
        run.name.clone()
    }
}

fn listed(mut names: Vec<String>) -> String {
    let rest = names.len().saturating_sub(NAMED);
    names.truncate(NAMED);
    if rest > 0 {
        names.push(format!("{rest} more"));
    }
    match names.pop() {
        Some(last) if !names.is_empty() => format!("{} and {last}", names.join(", ")),
        Some(last) => last,
        None => String::new(),
    }
}

/// The news of each commit in `told` (its runs, and those of them to tell):
/// its sentence, then the address of each run told that did not pass, or
/// of the one run there is. A commit that no longer fits is counted.
pub fn news(asked: &Asked, told: &[(&Group, Vec<&Run>)]) -> Option<String> {
    let mut out = String::new();
    let mut length = 0;
    for (index, (group, runs)) in told.iter().enumerate() {
        let mut part = format!("{}.", sentence(asked, group));
        let alone = group.runs.len() == 1;
        let shown = runs
            .iter()
            .filter(|run| alone || !matches!(run.state, State::Passed | State::Skipped));
        for run in shown.take(ADDRESSES) {
            part.push_str(&format!("\n{}: {}", label(run), address(asked, run)));
        }
        let size = part.chars().count() + 1;
        // Forty characters are kept for the line that counts the rest.
        if length + size > NEWS - 40 {
            let rest = told.len() - index;
            let line = if rest == 1 {
                "1 more commit has news.".into()
            } else {
                format!("{rest} more commits have news.")
            };
            out.push_str(&line);
            break;
        }
        out.push_str(&part);
        out.push('\n');
        length += size;
    }
    let out = out.trim_end();
    (!out.is_empty()).then(|| out.to_string())
}

/// What a look says when it has no news.
pub fn quiet(asked: &Asked, groups: &[Group], first: bool) -> String {
    let start = if first {
        "Watching from now, nothing to tell yet"
    } else {
        "Nothing new"
    };
    let earlier: usize = groups.iter().skip(1).map(Group::under_way).sum();
    let earlier = match earlier {
        0 => String::new(),
        _ => format!(
            " At earlier commits, {}.",
            counted(earlier, "is still under way", "are still under way")
        ),
    };
    format!("{start}. {}.{earlier}", newest(asked, groups))
}

/// How the newest commit's runs stand.
fn newest(asked: &Asked, groups: &[Group]) -> String {
    match groups.first() {
        Some(group) => sentence(asked, group),
        None => format!(
            "No run yet for {} of {}",
            asked.followed(),
            asked.repository
        ),
    }
}

pub fn standing(asked: &Asked, found: &Found) -> Standing {
    let groups = groups(found);
    let runs = groups.first().map_or(&[][..], |group| &group.runs);
    Standing {
        says: format!("{}.", newest(asked, &groups)),
        under_way: groups.first().map_or(0, Group::under_way) as u32,
        runs: rows(asked, runs),
    }
}

pub fn rows(asked: &Asked, runs: &[&Run]) -> Vec<Row> {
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
