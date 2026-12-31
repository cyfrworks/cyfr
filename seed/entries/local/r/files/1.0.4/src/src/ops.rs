// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Each function of the `api` export, over any `Storage`, with the
//! defaults its WIT comment states applied here.

use std::future::Future;
use std::pin::Pin;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::json;

use crate::Storage;
use crate::cyfr::host::types::Error;
use crate::exports::api::{
    ContextLine, EditAction, Edited, Failure, LineEdit, Lines, Match, Matches, Problem, Text,
    TreeView, Written,
};

/// The largest `search`, `grep` or `tree` answer, in bytes of its JSON
/// text; a raw `read` is bounded by the run's output room instead.
pub(crate) const MAX_ANSWER_BYTES: usize = 256_000;

/// Where a call that names no path begins: the one folder the manifest names.
const ROOT: &str = "data/";

type Walk<'a, T> = Pin<Box<dyn Future<Output = T> + 'a>>;

fn failure(error: Error) -> Failure {
    match error {
        Error::Refused(r) => Failure::Refused(Problem {
            reason: r.kind,
            message: r.message,
        }),
        Error::Failed(r) => Failure::Failed(Problem {
            reason: r.kind,
            message: r.message,
        }),
        Error::Uncertain(operation) => Failure::Uncertain(operation),
    }
}

fn refused(reason: &str, message: String) -> Failure {
    Failure::Refused(Problem {
        reason: reason.into(),
        message,
    })
}

fn require(path: &str) -> Result<(), Failure> {
    if path.is_empty() {
        return Err(refused("invalid_request", "path is required".into()));
    }
    Ok(())
}

fn decode(content: &str) -> Result<Vec<u8>, Failure> {
    STANDARD.decode(content).map_err(|e| {
        refused(
            "invalid_request",
            format!("content is not padded base64: {e}"),
        )
    })
}

fn within(answer_bytes: usize) -> Result<(), Failure> {
    if answer_bytes > MAX_ANSWER_BYTES {
        return Err(Failure::TooLarge(answer_bytes as u64));
    }
    Ok(())
}

fn n32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

async fn read_utf8<S: Storage>(s: &S, path: &str) -> Result<String, Failure> {
    let bytes = s.read(path).await.map_err(failure)?;
    String::from_utf8(bytes).map_err(|_| {
        Failure::Failed(Problem {
            reason: "invalid_utf8".into(),
            message: format!("{path} is not UTF-8 text; read it with read"),
        })
    })
}

pub(crate) async fn read<S: Storage>(s: &S, path: &str) -> Result<String, Failure> {
    require(path)?;
    Ok(STANDARD.encode(s.read(path).await.map_err(failure)?))
}

pub(crate) async fn read_text<S: Storage>(
    s: &S,
    path: &str,
    offset: Option<u64>,
    limit: Option<u64>,
) -> Result<Text, Failure> {
    require(path)?;
    let text = read_utf8(s, path).await?;
    let total = text.len();
    let requested = offset.unwrap_or(0);
    let content = if requested > 0 || limit.is_some() {
        let mut start = usize::try_from(requested).unwrap_or(usize::MAX).min(total);
        while start < total && !text.is_char_boundary(start) {
            start += 1;
        }
        let mut end = limit
            .map(|l| {
                start
                    .saturating_add(usize::try_from(l).unwrap_or(usize::MAX))
                    .min(total)
            })
            .unwrap_or(total);
        while end > start && !text.is_char_boundary(end) {
            end -= 1;
        }
        if start >= total || end <= start {
            ""
        } else {
            &text[start..end]
        }
    } else {
        &text
    };
    Ok(Text {
        content: content.to_string(),
        size: total as u64,
        offset: requested,
        length: content.len() as u64,
    })
}

pub(crate) async fn read_lines<S: Storage>(
    s: &S,
    path: &str,
    start_line: Option<u32>,
    end_line: Option<u32>,
) -> Result<Lines, Failure> {
    require(path)?;
    let text = read_utf8(s, path).await?;
    let lines: Vec<&str> = text.lines().collect();
    let total = lines.len();
    let start = start_line.unwrap_or(1).max(1) as usize;
    let end = end_line.map_or(total, |e| e as usize).min(total);
    if start > end {
        return Ok(Lines {
            content: String::new(),
            start: n32(start),
            end: n32(start - 1),
            total_lines: n32(total),
        });
    }
    let numbered: Vec<String> = lines[start - 1..end]
        .iter()
        .enumerate()
        .map(|(i, line)| format!("{:>4}\t{}", start + i, line))
        .collect();
    Ok(Lines {
        content: numbered.join("\n"),
        start: n32(start),
        end: n32(end),
        total_lines: n32(total),
    })
}

pub(crate) async fn write<S: Storage>(s: &S, path: &str, content: &str) -> Result<u64, Failure> {
    require(path)?;
    let bytes = decode(content)?;
    if is_text_file(path) && std::str::from_utf8(&bytes).is_err() {
        return Err(refused(
            "invalid_utf8",
            format!(
                "Content is not valid UTF-8 for text file: {path}. \
                 Source files (.rs, .toml, .json, .wit, etc.) must be valid UTF-8."
            ),
        ));
    }
    s.write(path, bytes).await.map_err(failure)
}

pub(crate) async fn write_text<S: Storage>(
    s: &S,
    path: &str,
    content: String,
) -> Result<Written, Failure> {
    require(path)?;
    let lines = n32(content.lines().count());
    let bytes = s.write(path, content.into_bytes()).await.map_err(failure)?;
    Ok(Written { bytes, lines })
}

pub(crate) async fn append<S: Storage>(s: &S, path: &str, content: &str) -> Result<u64, Failure> {
    require(path)?;
    let bytes = decode(content)?;
    s.append(path, bytes).await.map_err(failure)
}

pub(crate) async fn append_text<S: Storage>(
    s: &S,
    path: &str,
    content: String,
) -> Result<u64, Failure> {
    require(path)?;
    s.append(path, content.into_bytes()).await.map_err(failure)
}

pub(crate) async fn edit<S: Storage>(
    s: &S,
    path: &str,
    edits: Vec<LineEdit>,
) -> Result<Edited, Failure> {
    require(path)?;
    let text = read_utf8(s, path).await?;
    // Each line keeps its own ending, so a line no edit touches is written
    // back byte for byte. A written line takes the file's ending: that of
    // its first line that has one, `\n` when none has.
    let mut lines: Vec<String> = text.split_inclusive('\n').map(str::to_string).collect();
    let eol = match lines.first().filter(|l| l.ends_with('\n')) {
        Some(line) if line.ends_with("\r\n") => "\r\n",
        _ => "\n",
    };

    let mut planned: Vec<(usize, usize, EditAction, String)> = edits
        .into_iter()
        .map(|e| {
            let start = e.start.unwrap_or(1) as usize;
            let end = e.end.map_or(start, |end| end as usize);
            (
                start,
                end,
                e.action.unwrap_or(EditAction::Replace),
                e.content.unwrap_or_default(),
            )
        })
        .collect();
    // Every edit's lines are the original file's: applying from the
    // highest start down leaves the lines above each edit unmoved. The
    // sort is stable, so equal starts apply in the order given.
    planned.sort_by_key(|e| std::cmp::Reverse(e.0));

    let mut applied = 0usize;
    for (start, end, action, content) in planned {
        let new_lines = || content.lines().map(|line| format!("{line}{eol}"));
        match action {
            EditAction::Replace => {
                let s = start.saturating_sub(1);
                if s < lines.len() {
                    let e = end.min(lines.len());
                    if s < e {
                        lines.drain(s..e);
                    }
                    lines.splice(s..s, new_lines());
                    applied += 1;
                }
            }
            EditAction::Insert => {
                let at = start.min(lines.len());
                lines.splice(at..at, new_lines());
                applied += 1;
            }
            EditAction::Delete => {
                let (s, e) = (start.saturating_sub(1), end.min(lines.len()));
                if s < e {
                    lines.drain(s..e);
                    applied += 1;
                }
            }
        }
    }

    // Every line but the last ends; the last ends only when the file's
    // last line did.
    let total = lines.len();
    for (i, line) in lines.iter_mut().enumerate() {
        if i + 1 < total || text.ends_with('\n') {
            if !line.ends_with('\n') {
                line.push_str(eol);
            }
        } else if let Some(bare) = line.strip_suffix('\n') {
            *line = bare.strip_suffix('\r').unwrap_or(bare).to_string();
        }
    }
    s.write(path, lines.concat().into_bytes())
        .await
        .map_err(failure)?;
    Ok(Edited {
        edits_applied: n32(applied),
        total_lines: n32(total),
    })
}

pub(crate) async fn list<S: Storage>(s: &S, path: Option<&str>) -> Result<Vec<String>, Failure> {
    s.list(path.unwrap_or(ROOT)).await.map_err(failure)
}

pub(crate) async fn delete<S: Storage>(s: &S, path: &str) -> Result<bool, Failure> {
    require(path)?;
    s.delete(path).await.map_err(failure)
}

pub(crate) async fn exists<S: Storage>(s: &S, path: &str) -> Result<bool, Failure> {
    require(path)?;
    s.exists(path).await.map_err(failure)
}

pub(crate) async fn search<S: Storage>(
    s: &S,
    pattern: Option<&str>,
    base_path: Option<&str>,
) -> Result<Vec<String>, Failure> {
    let pattern = pattern.unwrap_or("**/*");
    let base = base_path.unwrap_or(ROOT);
    let mut found = Vec::new();
    walk_glob(s, base.to_string(), base, pattern, &mut found).await?;
    found.sort();
    within(serde_json::to_string(&found).map_or(usize::MAX, |t| t.len()))?;
    Ok(found)
}

fn walk_glob<'a, S: Storage>(
    s: &'a S,
    dir: String,
    base: &'a str,
    pattern: &'a str,
    found: &'a mut Vec<String>,
) -> Walk<'a, Result<(), Failure>> {
    Box::pin(async move {
        for entry in s.list(&dir).await.map_err(failure)? {
            let full = join_path(&dir, &entry);
            if entry.ends_with('/') {
                walk_glob(s, full, base, pattern, found).await?;
            } else if glob_match(pattern, &strip_base(&full, base)) {
                found.push(full);
            }
        }
        Ok(())
    })
}

struct Grep<'a> {
    pattern: String,
    include: Option<&'a str>,
    context: usize,
    max: usize,
    matches: Vec<Match>,
    truncated: bool,
}

pub(crate) async fn grep<S: Storage>(
    s: &S,
    pattern: &str,
    path: Option<&str>,
    include: Option<&str>,
    max_results: Option<u32>,
    context_lines: Option<u32>,
) -> Result<Matches, Failure> {
    let mut state = Grep {
        pattern: pattern.to_lowercase(),
        include,
        context: context_lines.unwrap_or(2) as usize,
        max: max_results.unwrap_or(50) as usize,
        matches: Vec::new(),
        truncated: false,
    };
    walk_grep(s, path.unwrap_or(ROOT).to_string(), &mut state).await?;
    let answer = json!({
        "matches": state.matches.iter().map(|m| json!({
            "file": m.file,
            "line": m.line,
            "content": m.content,
            "context": m.context.iter().map(|c| json!({"line": c.line, "content": c.content})).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
        "truncated": state.truncated,
    });
    within(answer.to_string().len())?;
    Ok(Matches {
        matches: state.matches,
        truncated: state.truncated,
    })
}

fn walk_grep<'a, S: Storage>(
    s: &'a S,
    dir: String,
    state: &'a mut Grep<'_>,
) -> Walk<'a, Result<(), Failure>> {
    Box::pin(async move {
        for entry in s.list(&dir).await.map_err(failure)? {
            if state.truncated {
                break;
            }
            let full = join_path(&dir, &entry);
            if entry.ends_with('/') {
                walk_grep(s, full, state).await?;
                continue;
            }
            if state
                .include
                .is_some_and(|include| !glob_match(include, &entry))
                || is_likely_binary(&entry)
            {
                continue;
            }
            let Some(text) = s
                .read(&full)
                .await
                .ok()
                .and_then(|b| String::from_utf8(b).ok())
            else {
                continue;
            };
            grep_content(&full, &text, state);
        }
        Ok(())
    })
}

fn grep_content(file: &str, text: &str, state: &mut Grep<'_>) {
    let lines: Vec<&str> = text.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        if !line.to_lowercase().contains(&state.pattern) {
            continue;
        }
        // A match past `max` is only looked for to say the list was cut.
        if state.matches.len() >= state.max {
            state.truncated = true;
            return;
        }
        let first = i.saturating_sub(state.context);
        let last = i
            .saturating_add(state.context)
            .saturating_add(1)
            .min(lines.len());
        let context = (first..last)
            .filter(|&j| j != i)
            .map(|j| ContextLine {
                line: n32(j + 1),
                content: lines[j].to_string(),
            })
            .collect();
        state.matches.push(Match {
            file: file.to_string(),
            line: n32(i + 1),
            content: line.trim().to_string(),
            context,
        });
    }
}

pub(crate) async fn tree<S: Storage>(
    s: &S,
    path: Option<&str>,
    depth: Option<u32>,
) -> Result<TreeView, Failure> {
    let path = path.unwrap_or(ROOT);
    let depth = depth.unwrap_or(3) as usize;
    let mut drawn = format!("{}\n", if path.is_empty() { "." } else { path });
    let mut count = 0usize;
    if depth > 0 {
        let entries = s.list(path).await.map_err(failure)?;
        draw(
            s,
            path.to_string(),
            entries,
            0,
            depth,
            String::new(),
            &mut drawn,
            &mut count,
        )
        .await;
    }
    let tree = drawn.trim_end().to_string();
    within(json!({"tree": tree, "count": count}).to_string().len())?;
    Ok(TreeView {
        tree,
        count: n32(count),
    })
}

#[allow(clippy::too_many_arguments)]
fn draw<'a, S: Storage>(
    s: &'a S,
    dir: String,
    entries: Vec<String>,
    depth: usize,
    max_depth: usize,
    prefix: String,
    out: &'a mut String,
    count: &'a mut usize,
) -> Walk<'a, ()> {
    Box::pin(async move {
        let total = entries.len();
        for (i, entry) in entries.iter().enumerate() {
            let last = i + 1 == total;
            let connector = if last {
                "\u{2514}\u{2500}\u{2500} "
            } else {
                "\u{251c}\u{2500}\u{2500} "
            };
            out.push_str(&format!(
                "{prefix}{connector}{}\n",
                entry.trim_end_matches('/')
            ));
            *count += 1;
            if entry.ends_with('/') && depth + 1 < max_depth {
                let child = join_path(&dir, entry);
                // A subdirectory that cannot be listed is drawn empty.
                if let Ok(children) = s.list(&child).await {
                    let child_prefix =
                        format!("{prefix}{}", if last { "    " } else { "\u{2502}   " });
                    draw(
                        s,
                        child,
                        children,
                        depth + 1,
                        max_depth,
                        child_prefix,
                        out,
                        count,
                    )
                    .await;
                }
            }
        }
    })
}

pub(crate) fn join_path(dir: &str, entry: &str) -> String {
    if dir.is_empty() {
        entry.to_string()
    } else {
        format!("{}/{}", dir.trim_end_matches('/'), entry)
    }
}

fn strip_base(path: &str, base: &str) -> String {
    if base.is_empty() {
        return path.to_string();
    }
    match path.strip_prefix(base.trim_end_matches('/')) {
        Some(rest) => rest.trim_start_matches('/').to_string(),
        None => path.to_string(),
    }
}

pub(crate) fn glob_match(pattern: &str, path: &str) -> bool {
    glob(pattern.as_bytes(), 0, path.as_bytes(), 0)
}

fn glob(pat: &[u8], mut pi: usize, path: &[u8], mut si: usize) -> bool {
    while pi < pat.len() {
        // `**` crosses `/`, and a `/` after it is part of it.
        if pi + 1 < pat.len() && pat[pi] == b'*' && pat[pi + 1] == b'*' {
            let mut next = pi + 2;
            if next < pat.len() && pat[next] == b'/' {
                next += 1;
            }
            return (si..=path.len()).any(|pos| glob(pat, next, path, pos));
        }
        if si >= path.len() {
            break;
        }
        match pat[pi] {
            b'*' => {
                for pos in si..=path.len() {
                    if pos > si && path[pos - 1] == b'/' {
                        break;
                    }
                    if glob(pat, pi + 1, path, pos) {
                        return true;
                    }
                }
                return false;
            }
            b'?' if path[si] != b'/' => {
                pi += 1;
                si += 1;
            }
            c if c == path[si] => {
                pi += 1;
                si += 1;
            }
            _ => return false,
        }
    }
    while pi < pat.len() && pat[pi] == b'*' {
        pi += 1;
        if pi < pat.len() && pat[pi] == b'/' {
            pi += 1;
        }
    }
    pi == pat.len() && si == path.len()
}

fn is_likely_binary(name: &str) -> bool {
    const EXTS: &[&str] = &[
        ".wasm", ".png", ".jpg", ".jpeg", ".gif", ".ico", ".pdf", ".zip", ".tar", ".gz", ".bz2",
        ".7z", ".exe", ".dll", ".so", ".dylib", ".o", ".a", ".class", ".pyc",
    ];
    let lower = name.to_lowercase();
    EXTS.iter().any(|ext| lower.ends_with(ext))
}

fn is_text_file(path: &str) -> bool {
    const EXTS: &[&str] = &[
        ".rs",
        ".toml",
        ".json",
        ".wit",
        ".md",
        ".txt",
        ".yaml",
        ".yml",
        ".html",
        ".css",
        ".js",
        ".ts",
        ".tsx",
        ".jsx",
        ".py",
        ".rb",
        ".ex",
        ".exs",
        ".erl",
        ".hrl",
        ".go",
        ".c",
        ".h",
        ".cpp",
        ".java",
        ".kt",
        ".swift",
        ".sh",
        ".bash",
        ".zsh",
        ".fish",
        ".xml",
        ".svg",
        ".csv",
        ".sql",
        ".graphql",
        ".proto",
        ".cfg",
        ".ini",
        ".env",
        ".gitignore",
        ".dockerignore",
    ];
    let lower = path.to_lowercase();
    EXTS.iter().any(|ext| lower.ends_with(ext))
        || lower.ends_with("makefile")
        || lower.ends_with("dockerfile")
}
