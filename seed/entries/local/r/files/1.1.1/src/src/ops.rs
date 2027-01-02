// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Each function of the `api` export, over any `Storage`, with the
//! defaults its WIT comment states applied here.

use std::future::Future;
use std::pin::Pin;
use std::time::{Duration, Instant};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use regex::{Regex, RegexBuilder};
use serde_json::json;
use sha2::{Digest as _, Sha256};

use crate::Storage;
use crate::cyfr::host::types::Error;
use crate::exports::api::{
    ContextLine, EditAction, Edited, Failure, Found, LeftOut, LineEdit, Lines, Match, Matches,
    Problem, Text, TreeView, Written,
};

/// The largest `search`, `grep` or `tree` answer, in bytes of its JSON
/// text; a raw `read` is bounded by the run's output room instead.
pub(crate) const MAX_ANSWER_BYTES: usize = 256_000;

/// The largest file that one write carries: what a run may send where its
/// manifest names no other `max_request_size`.
pub(crate) const MAX_WRITE_BYTES: u64 = 1 << 20;

/// The longest regular expression, in bytes, and the least and the most memory
/// it is built in. The engine goes through a line once however the pattern is
/// written, so with these a pattern cannot outgrow the run's memory.
pub(crate) const MAX_PATTERN_BYTES: usize = 4_096;
const BUILT_BYTES: [usize; 2] = [1 << 12, 1 << 20];

/// What a line's bytes times those its pattern is built in may come to. For
/// each byte of the line the engine goes through no more than all of the
/// pattern: at this bound the worst ones take some 16 seconds a line.
const LINE_WORK: u64 = 1 << 34;

/// How long a search goes on. The manifest gives a run five minutes, and the
/// rest of them is for the line and the file it is at, and for its answer.
pub(crate) const SEARCH_TIME: Duration = Duration::from_secs(260);

/// What a line takes in an answer beside its own words, at the least.
const LINE_BYTES: usize = 20;

/// The most lines that a refusal names, and the most files and lines that an
/// answer names as left out.
const LINES_NAMED: usize = 20;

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

/// How the lines of `text` end: as its first one does, `\n` when none ends.
fn line_end(text: &str) -> &'static str {
    match text.find('\n') {
        Some(at) if text[..at].ends_with('\r') => "\r\n",
        _ => "\n",
    }
}

/// An edit as it is applied: `content` in the place of the original lines
/// `start` to `end`. One that `inserts` after line `start` puts it after line
/// `end`, the last of those that go together with it.
struct Planned {
    start: usize,
    end: usize,
    inserts: bool,
    content: String,
}

impl Planned {
    /// Nothing where the edit names no line.
    fn of(edit: LineEdit) -> Option<Self> {
        let action = edit.action.unwrap_or(EditAction::Replace);
        let inserts = action == EditAction::Insert;
        let start = edit.start.unwrap_or(1);
        let end = edit.end.filter(|_| !inserts).unwrap_or(start) as usize;
        let start = start.max(u32::from(!inserts)) as usize;
        let content = edit.content.filter(|_| action != EditAction::Delete);
        (start <= end).then(|| Self {
            start,
            end,
            inserts,
            content: content.unwrap_or_default(),
        })
    }
}

/// The edits from the last place down, so that none moves a line another one
/// names.
fn plan(edits: Vec<LineEdit>) -> Result<Vec<Planned>, Failure> {
    let mut planned: Vec<Planned> = edits.into_iter().filter_map(Planned::of).collect();
    let named = planned.iter().filter(|e| !e.inserts);
    let mut named: Vec<(usize, usize)> = named.map(|e| (e.start, e.end)).collect();
    named.sort_unstable();
    if let Some(two) = named.windows(2).find(|two| two[1].0 <= two[0].1) {
        let line = two[1].0;
        let message = format!(
            "Two edits replace or delete line {line}. Nothing was changed: make one edit of them."
        );
        return Err(refused("overlapping_edits", message));
    }
    for e in planned.iter_mut().filter(|e| e.inserts) {
        let before = named.partition_point(|(start, _)| *start <= e.start);
        if let Some((_, end)) = named[..before].last() {
            e.end = e.end.max(*end);
        }
    }
    // What is put in one place later stands before what is there already.
    planned.reverse();
    planned.sort_by_key(|e| {
        let place = if e.inserts { e.end } else { e.start };
        std::cmp::Reverse((place, e.inserts, e.start))
    });
    Ok(planned)
}

pub(crate) async fn edit<S: Storage>(
    s: &S,
    path: &str,
    edits: Vec<LineEdit>,
) -> Result<Edited, Failure> {
    require(path)?;
    let planned = plan(edits)?;
    let text = read_utf8(s, path).await?;
    // Each line beside its own ending, so a line no edit touches is written
    // back byte for byte. A written line takes the file's.
    let mut lines: Vec<(&str, &str)> = text
        .split_inclusive('\n')
        .map(|whole| whole.split_at(whole.lines().next().unwrap_or_default().len()))
        .collect();
    let eol = line_end(&text);
    // A `\r` that is a line's own is not the beginning of its ending.
    let ending = |line: &str| if line.ends_with('\r') { "\r\n" } else { eol };

    let there = lines.len();
    let mut applied = 0usize;
    for e in &planned {
        let range = if e.inserts {
            e.end.min(there)..e.end.min(there)
        } else if e.start <= there {
            e.start - 1..e.end.min(there)
        } else {
            continue;
        };
        lines.splice(range, e.content.lines().map(|line| (line, ending(line))));
        applied += 1;
    }

    // Every line but the last ends; the last ends only when the file's
    // last line did, or when it is empty and would be no line without.
    let total = lines.len();
    for (i, (line, end)) in lines.iter_mut().enumerate() {
        if i + 1 < total || text.ends_with('\n') || line.is_empty() {
            if end.is_empty() {
                *end = ending(line);
            }
        } else {
            *end = "";
        }
    }
    let new = lines.iter().flat_map(|(line, end)| [*line, *end]).collect();
    put_back(s, path, &text, new).await?;
    Ok(Edited {
        edits_applied: n32(applied),
        total_lines: n32(total),
    })
}

/// Writes `new` where `path` still says `old`.
async fn put_back<S: Storage>(s: &S, path: &str, old: &str, new: String) -> Result<(), Failure> {
    let digest = Sha256::digest(old.as_bytes());
    let digits: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
    let was = format!("sha256:{digits}");
    let written = s.replace(path, was, new.into_bytes()).await;
    if written.map_err(failure)?.is_none() {
        let message = format!(
            "{path} was saved or deleted by somebody else meanwhile. Nothing was changed: \
             read it again before you change it."
        );
        return Err(refused("changed", message));
    }
    Ok(())
}

pub(crate) async fn replace<S: Storage>(
    s: &S,
    path: &str,
    find: &str,
    content: &str,
    all: Option<bool>,
) -> Result<u32, Failure> {
    require(path)?;
    if find.is_empty() {
        return Err(refused("invalid_request", "find is required".into()));
    }
    let text = read_utf8(s, path).await?;
    let as_there = |words: &str| match line_end(&text) {
        "\n" => words.to_string(),
        eol => words.replace("\r\n", "\n").replace('\n', eol),
    };
    let (find, content) = (as_there(find), as_there(content));
    let stands = Stands::of(&find, &text);
    if stands.times == 0 {
        let message = format!(
            "{path} does not say that anywhere. Nothing was changed: \
             capitals, spaces and line breaks have to be the same."
        );
        return Err(refused("no_match", message));
    }
    if stands.times > 1 && !all.unwrap_or(false) {
        let message = format!(
            "{path} says that {} times, on {}. Nothing was changed: \
             give more of the text around the one that is meant, or set all.",
            stands.times,
            stands.lines()
        );
        return Err(refused("many_matches", message));
    }
    let places = text.matches(&find).count() as u64;
    let bytes = text.len() as u64 - places * find.len() as u64 + places * content.len() as u64;
    if bytes > MAX_WRITE_BYTES {
        let message = format!(
            "{path} would come to {bytes} bytes, and no more than \
             {MAX_WRITE_BYTES} are written. Nothing was changed."
        );
        return Err(refused("request_too_large", message));
    }
    put_back(s, path, &text, text.replace(&find, &content)).await?;
    Ok(places as u32)
}

/// Where a text is found in another, one that lies over the last included.
struct Stands {
    times: usize,
    /// The first lines it begins on, each once, and whether there are more.
    on: Vec<usize>,
    more: bool,
}

impl Stands {
    /// Goes through both once (Knuth, Morris and Pratt): `find` is not empty.
    fn of(find: &str, text: &str) -> Stands {
        let (find, text) = (find.as_bytes(), text.as_bytes());
        // For each length, how much of the text's start its end is as well.
        let mut back = vec![0; find.len() + 1];
        let step = |back: &[usize], mut fits: usize, byte: u8| {
            while fits > 0 && find.get(fits) != Some(&byte) {
                fits = back[fits];
            }
            fits + usize::from(find[fits] == byte)
        };
        for at in 1..find.len() {
            back[at + 1] = step(&back, back[at], find[at]);
        }
        let breaks = find.iter().filter(|&&byte| byte == b'\n').count();
        let (mut line, mut fits) = (1, 0);
        let mut stands = Stands {
            times: 0,
            on: Vec::new(),
            more: false,
        };
        for &byte in text {
            fits = step(&back, fits, byte);
            line += usize::from(byte == b'\n');
            if fits < find.len() {
                continue;
            }
            stands.times += 1;
            let begins = line - breaks;
            if stands.on.last() == Some(&begins) {
                continue;
            }
            if stands.on.len() < LINES_NAMED {
                stands.on.push(begins);
            } else {
                stands.more = true;
            }
        }
        stands
    }

    fn lines(&self) -> String {
        let of = if self.on.len() == 1 { "line" } else { "lines" };
        let named: Vec<String> = self.on.iter().map(usize::to_string).collect();
        let more = if self.more { " and more" } else { "" };
        format!("{of} {}{more}", named.join(", "))
    }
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

/// When a search stops, whatever is left of it.
struct Until(Instant);

impl Until {
    fn of<S: Storage>(s: &S) -> Self {
        Self(s.now() + SEARCH_TIME)
    }

    fn is_over<S: Storage>(&self, s: &S) -> bool {
        s.now() >= self.0
    }
}

struct Search<'a> {
    base: &'a str,
    pattern: &'a str,
    found: Found,
    /// What the answer takes so far.
    bytes: usize,
    until: Until,
}

pub(crate) async fn search<S: Storage>(
    s: &S,
    pattern: Option<&str>,
    base_path: Option<&str>,
) -> Result<Found, Failure> {
    let base = base_path.unwrap_or(ROOT);
    let mut state = Search {
        base,
        pattern: pattern.unwrap_or("**/*"),
        found: Found {
            paths: Vec::new(),
            unfinished: false,
        },
        bytes: 0,
        until: Until::of(s),
    };
    walk_glob(s, base.to_string(), &mut state).await?;
    let mut found = state.found;
    found.paths.sort();
    let answer = json!({"paths": found.paths, "unfinished": found.unfinished});
    within(answer.to_string().len())?;
    Ok(found)
}

fn walk_glob<'a, S: Storage>(
    s: &'a S,
    dir: String,
    state: &'a mut Search<'_>,
) -> Walk<'a, Result<(), Failure>> {
    Box::pin(async move {
        for entry in s.list(&dir).await.map_err(failure)? {
            if state.until.is_over(s) {
                state.found.unfinished = true;
                break;
            }
            let full = join_path(&dir, &entry);
            if entry.ends_with('/') {
                walk_glob(s, full, state).await?;
            } else if glob_match(state.pattern, &strip_base(&full, state.base)) {
                // Its quotes and what parts it from the next.
                state.bytes += full.len() + 3;
                within(state.bytes)?;
                state.found.paths.push(full);
            }
        }
        Ok(())
    })
}

/// What `grep` is asked, as its WIT comment says it.
#[derive(Default)]
pub(crate) struct Asked<'a> {
    pub pattern: &'a str,
    pub path: Option<&'a str>,
    pub include: Option<&'a str>,
    pub max_results: Option<u32>,
    pub context_lines: Option<u32>,
    pub regex: Option<bool>,
    pub match_case: Option<bool>,
}

/// What a line is looked at for.
enum Sought {
    Text(String),
    /// In lower case, as the line is then too.
    TextInAnyCase(String),
    /// Beside it, the longest line it is held against.
    Pattern(Regex, usize),
}

impl Sought {
    fn new(asked: &Asked<'_>) -> Result<Sought, Failure> {
        let match_case = asked.match_case.unwrap_or(false);
        if asked.regex.unwrap_or(false) {
            return pattern(asked.pattern, match_case);
        }
        Ok(if match_case {
            Sought::Text(asked.pattern.to_string())
        } else {
            Sought::TextInAnyCase(asked.pattern.to_lowercase())
        })
    }

    fn is_in(&self, line: &str) -> bool {
        match self {
            Sought::Text(text) => line.contains(text),
            Sought::TextInAnyCase(text) => line.to_lowercase().contains(text),
            Sought::Pattern(pattern, _) => pattern.is_match(line),
        }
    }

    fn takes(&self, line: &str) -> bool {
        !matches!(self, Sought::Pattern(_, most) if line.len() > *most)
    }
}

fn pattern(pattern: &str, match_case: bool) -> Result<Sought, Failure> {
    let invalid = |why: &str| {
        let message = format!("The pattern is no regular expression that grep takes: {why}.");
        refused("invalid_pattern", message)
    };
    if pattern.len() > MAX_PATTERN_BYTES {
        let why = format!("it has {} bytes, past {MAX_PATTERN_BYTES}", pattern.len());
        return Err(invalid(&why));
    }
    // The least it is built in says how much there is to go through for each
    // byte of a line.
    let [mut size, most] = BUILT_BYTES;
    loop {
        let built = RegexBuilder::new(pattern)
            .case_insensitive(!match_case)
            .size_limit(size)
            .build();
        return match built {
            Ok(regex) => {
                let longest = LINE_WORK / size as u64;
                Ok(Sought::Pattern(regex, longest as usize))
            }
            Err(regex::Error::CompiledTooBig(_)) if size < most => {
                size *= 2;
                continue;
            }
            Err(regex::Error::CompiledTooBig(_)) => {
                Err(invalid("it repeats too much, or too large a part"))
            }
            // It shows the pattern first, and says what is wrong last.
            Err(regex::Error::Syntax(shown)) => {
                Err(invalid(shown.rsplit("error: ").next().unwrap_or(&shown)))
            }
            Err(other) => Err(invalid(&other.to_string())),
        };
    }
}

struct Grep<'a> {
    sought: Sought,
    include: Option<&'a str>,
    context: usize,
    max: usize,
    matches: Vec<Match>,
    /// What the answer takes so far, at the least.
    bytes: usize,
    truncated: bool,
    unfinished: bool,
    left_out: Vec<LeftOut>,
    until: Until,
}

impl Grep<'_> {
    /// Counts words into the answer before they are copied there, so one that
    /// grows too large ends the search and not the run.
    fn takes(&mut self, words: &str) -> Result<(), Failure> {
        self.bytes += words.len() + LINE_BYTES;
        within(self.bytes)
    }

    /// Whether the search is over before everything was looked at.
    fn ends<S: Storage>(&mut self, s: &S) -> bool {
        if self.until.is_over(s) {
            self.unfinished = true;
            return true;
        }
        self.truncated
    }

    /// Goes on without a file, or without one line of it.
    fn leaves(&mut self, file: &str, line: Option<usize>, reason: &str) -> Result<(), Failure> {
        self.unfinished = true;
        if self.left_out.len() < LINES_NAMED {
            self.takes(file)?;
            self.takes(reason)?;
            self.left_out.push(LeftOut {
                file: file.to_string(),
                line: line.map(n32),
                reason: reason.to_string(),
            });
        }
        Ok(())
    }
}

pub(crate) async fn grep<S: Storage>(s: &S, asked: Asked<'_>) -> Result<Matches, Failure> {
    let mut state = Grep {
        sought: Sought::new(&asked)?,
        include: asked.include,
        context: asked.context_lines.unwrap_or(2) as usize,
        max: asked.max_results.unwrap_or(50) as usize,
        matches: Vec::new(),
        bytes: 0,
        truncated: false,
        unfinished: false,
        left_out: Vec::new(),
        until: Until::of(s),
    };
    walk_grep(s, asked.path.unwrap_or(ROOT).to_string(), &mut state).await?;
    let answer = json!({
        "matches": state.matches.iter().map(|m| json!({
            "file": m.file,
            "line": m.line,
            "content": m.content,
            "context": m.context.iter().map(|c| json!({"line": c.line, "content": c.content})).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
        "truncated": state.truncated,
        "unfinished": state.unfinished,
        "left-out": state.left_out.iter().map(|l| json!({"file": l.file, "line": l.line, "reason": l.reason})).collect::<Vec<_>>(),
    });
    within(answer.to_string().len())?;
    Ok(Matches {
        matches: state.matches,
        truncated: state.truncated,
        unfinished: state.unfinished,
        left_out: state.left_out,
    })
}

fn walk_grep<'a, S: Storage>(
    s: &'a S,
    dir: String,
    state: &'a mut Grep<'_>,
) -> Walk<'a, Result<(), Failure>> {
    Box::pin(async move {
        for entry in s.list(&dir).await.map_err(failure)? {
            if state.ends(s) {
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
            let text = match read_utf8(s, &full).await {
                Ok(text) => text,
                Err(Failure::Refused(why) | Failure::Failed(why)) => {
                    state.leaves(&full, None, &why.reason)?;
                    continue;
                }
                Err(_) => {
                    state.leaves(&full, None, "uncertain")?;
                    continue;
                }
            };
            grep_content(s, &full, &text, state)?;
        }
        Ok(())
    })
}

fn grep_content<S: Storage>(
    s: &S,
    file: &str,
    text: &str,
    state: &mut Grep<'_>,
) -> Result<(), Failure> {
    let mut end = 0;
    for (i, whole) in text.split_inclusive('\n').enumerate() {
        let start = end;
        end += whole.len();
        let line = whole.lines().next().unwrap_or_default();
        if state.ends(s) {
            return Ok(());
        }
        if !state.sought.takes(line) {
            state.leaves(file, Some(i + 1), "line_too_long")?;
            continue;
        }
        if !state.sought.is_in(line) {
            continue;
        }
        // A match past `max` is only looked for to say the list was cut.
        if state.matches.len() >= state.max {
            state.truncated = true;
            return Ok(());
        }
        let content = line.trim();
        state.takes(file)?;
        state.takes(content)?;
        let mut context = Vec::new();
        for (up, line) in text[..start].lines().rev().take(state.context).enumerate() {
            state.takes(line)?;
            context.push(ContextLine {
                line: n32(i - up),
                content: line.to_string(),
            });
        }
        context.reverse();
        for (down, line) in text[end..].lines().take(state.context).enumerate() {
            state.takes(line)?;
            context.push(ContextLine {
                line: n32(i + 2 + down),
                content: line.to_string(),
            });
        }
        state.matches.push(Match {
            file: file.to_string(),
            line: n32(i + 1),
            content: content.to_string(),
            context,
        });
    }
    Ok(())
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

/// Whether the whole of `path` is as `pattern` says. It goes through the path
/// once for each part of the pattern that is another than the last, and is
/// over as soon as no beginning of the path is left that fits.
pub(crate) fn glob_match(pattern: &str, path: &str) -> bool {
    let (mut pattern, path) = (pattern.as_bytes(), path.as_bytes());
    // Whether what was read of the pattern takes the path's first so many bytes.
    let mut takes = vec![false; path.len() + 1];
    takes[0] = true;
    // Which stars it took since the last other part: none, `*` or `**`. One
    // that takes no more than those before it changes nothing.
    let mut stars = 0;
    while let Some((&part, rest)) = pattern.split_first() {
        pattern = rest;
        if part != b'*' {
            let mut fits = false;
            for (i, &byte) in path.iter().enumerate().rev() {
                takes[i + 1] = takes[i] && (byte == part || part == b'?' && byte != b'/');
                fits |= takes[i + 1];
            }
            if !fits {
                return false;
            }
            takes[0] = false;
            stars = 0;
            continue;
        }
        // `**` crosses `/`, and a `/` after it is part of it.
        let crosses = pattern.first() == Some(&b'*');
        if crosses {
            pattern = &pattern[1..];
            pattern = pattern.strip_prefix(b"/").unwrap_or(pattern);
        }
        let these = if crosses { 2 } else { 1 };
        if these <= stars {
            continue;
        }
        stars = these;
        for (i, &byte) in path.iter().enumerate() {
            takes[i + 1] |= takes[i] && (crosses || byte != b'/');
        }
    }
    takes[path.len()]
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
