// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a change is: the files that differ, and what each was before.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::Command;

pub struct Changes {
    root: PathBuf,
    /// The commit the working tree is compared with, when there is one.
    pub base: Option<String>,
    /// From the workspace's root, each once, in order.
    pub paths: Vec<String>,
}

impl Changes {
    /// `files`, or without them every file the working tree adds, modifies
    /// or deletes since the branch left `revision`, those Git does not
    /// track yet among them.
    ///
    /// A branch whose commits leave every file as it was is a change of
    /// none, and that is known of it. It is nothing to judge when no file
    /// was named, or when nothing was committed since `revision`: then
    /// nothing was compared.
    pub fn read(
        root: &Path,
        revision: Option<&str>,
        files: Option<&[String]>,
    ) -> Result<Self, String> {
        let base = revision.map(|it| left(root, it)).transpose()?;
        let paths: BTreeSet<String> = match (files, &base) {
            (Some(files), _) => files.iter().cloned().collect(),
            (None, Some(base)) => {
                let differ = ["diff", "--name-only", "--no-renames", "-z", base, "--"];
                let new = ["ls-files", "--others", "--exclude-standard", "-z"];
                let listed = git(root, &differ)? + &git(root, &new)?;
                listed.split_terminator('\0').map(str::to_owned).collect()
            }
            (None, None) => BTreeSet::new(),
        };
        let compared = match (&base, files) {
            (Some(base), None) => *base != git(root, &["rev-parse", "HEAD"])?.trim(),
            _ => false,
        };
        if paths.is_empty() && !compared {
            return Err("nothing is changed, so there is nothing to judge".to_owned());
        }
        for path in &paths {
            if path.split('/').any(|part| ["", ".", ".."].contains(&part)) {
                return Err(format!(
                    "{path}: a path is from the root, with no `.` or `..`"
                ));
            }
        }
        Ok(Self {
            root: root.to_owned(),
            base,
            paths: paths.into_iter().collect(),
        })
    }

    /// The file at `path` now: none when it is deleted.
    pub fn now(&self, path: &str) -> Result<Option<String>, String> {
        match std::fs::read(self.root.join(path)) {
            Ok(bytes) => text(path, bytes).map(Some),
            Err(why) if why.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(why) => Err(format!("{path}: {why}")),
        }
    }

    /// The file at `path` before the change: none when it is new, or when
    /// there is nothing to compare with.
    pub fn then(&self, path: &str) -> Result<Option<String>, String> {
        let Some(base) = &self.base else {
            return Ok(None);
        };
        if self.listed_then(path)?.is_empty() {
            return Ok(None);
        }
        git(&self.root, &["show", &format!("{base}:{path}")]).map(Some)
    }

    /// The one-based line numbers added to `path`.
    pub fn added(&self, path: &str, now: &str) -> Result<BTreeSet<usize>, String> {
        let then = match &self.base {
            Some(base) if !self.listed_then(path)?.is_empty() => base,
            _ => return Ok((1..=now.lines().count()).collect()),
        };
        let differ = [
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--text",
            "--unified=0",
            then,
            "--",
            path,
        ];
        added_lines(&git(&self.root, &differ)?)
            .ok_or_else(|| format!("{path}: unreadable diff hunk"))
    }

    /// The files at or under `path` before the change.
    pub fn listed_then(&self, path: &str) -> Result<Vec<String>, String> {
        let Some(base) = &self.base else {
            return Ok(Vec::new());
        };
        let list = [
            "ls-tree",
            "-r",
            "--name-only",
            "--full-tree",
            "-z",
            base,
            "--",
            path,
        ];
        let listed = git(&self.root, &list)?;
        Ok(listed.split_terminator('\0').map(str::to_owned).collect())
    }
}

fn added_lines(diff: &str) -> Option<BTreeSet<usize>> {
    let mut added = BTreeSet::new();
    let mut line_number = None;
    for line in diff.lines() {
        if let Some(header) = line.strip_prefix("@@ ") {
            let start = header.split_whitespace().nth(1)?.strip_prefix('+')?;
            line_number = Some(start.split(',').next()?.parse::<usize>().ok()?);
        } else if let Some(number) = &mut line_number {
            if line.starts_with('+') {
                added.insert(*number);
                *number += 1;
            } else if line.starts_with(' ') {
                *number += 1;
            }
        }
    }
    Some(added)
}

/// The commit a branch left `revision` at.
fn left(root: &Path, revision: &str) -> Result<String, String> {
    let commit = format!("{revision}^{{commit}}");
    let named = git(
        root,
        &["rev-parse", "--verify", "--end-of-options", &commit],
    )?;
    let left = git(root, &["merge-base", named.trim(), "HEAD"])
        .map_err(|_| format!("{revision} and HEAD have no commit in common"))?;
    Ok(left.trim().to_owned())
}

fn git(root: &Path, args: &[&str]) -> Result<String, String> {
    let ran = Command::new("git")
        .arg("-C")
        .arg(root)
        // A name is given as it is, and no pattern is read into one.
        .args(["-c", "core.quotePath=false", "--literal-pathspecs"])
        .args(args)
        .output()
        .map_err(|why| format!("git: {why}"))?;
    if !ran.status.success() {
        let why = String::from_utf8_lossy(&ran.stderr);
        return Err(format!("git {}: {}", args[0], why.trim()));
    }
    text(&format!("git {}", args[0]), ran.stdout)
}

fn text(of: &str, bytes: Vec<u8>) -> Result<String, String> {
    String::from_utf8(bytes).map_err(|_| format!("{of}: not UTF-8"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn added_lines_use_the_new_positions_of_each_hunk() {
        let diff = "+++ b/x.rs\n@@ -2 +2,2 @@\n-old\n+first\n+second\n@@ -8 +9,0 @@\n-gone\n@@ -17,0 +19 @@\n+last\n";
        assert_eq!(added_lines(diff), Some([2, 3, 19].into()));
    }
}
