// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::cell::{Cell, OnceCell, RefCell};
use std::collections::BTreeMap;
use std::future::Future;
use std::pin::pin;
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

use sha2::{Digest as _, Sha256};

use crate::Storage;
use crate::cyfr::host::types::{Error, Refusal};
use crate::exports::api::{EditAction, Failure, LineEdit, Matches};
use crate::ops::{self, Asked, MAX_ANSWER_BYTES, MAX_PATTERN_BYTES, MAX_WRITE_BYTES, SEARCH_TIME};

/// The store's futures are ready at once, so one poll answers.
fn run<F: Future>(f: F) -> F::Output {
    match pin!(f).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(v) => v,
        Poll::Pending => panic!("a store future was pending"),
    }
}

/// Files by path; a directory is any prefix ending in `/`. `fail` answers
/// an operation on a path with an error instead. `saves` is what somebody else
/// does to a file once it was read: other bytes, or none where it is deleted.
/// `reads` and `lists` count, and each of either takes `each`.
#[derive(Default)]
struct Mem {
    saves: RefCell<Vec<(String, Option<Vec<u8>>)>>,
    began: OnceCell<Instant>,
    reads: Cell<u32>,
    lists: Cell<u32>,
    each: Duration,
    files: RefCell<BTreeMap<String, Vec<u8>>>,
    fail: RefCell<Vec<(&'static str, String, Error)>>,
    writes: RefCell<u32>,
}

impl Mem {
    fn with(files: &[(&str, &str)]) -> Mem {
        let mem = Mem::default();
        for (path, text) in files {
            mem.put(path, text.as_bytes());
        }
        mem
    }
    fn put(&self, path: &str, bytes: &[u8]) {
        self.files.borrow_mut().insert(path.into(), bytes.into());
    }
    fn text(&self, path: &str) -> String {
        String::from_utf8(self.files.borrow()[path].clone()).unwrap()
    }
    fn failing(self, op: &'static str, path: &str, error: Error) -> Mem {
        self.fail.borrow_mut().push((op, path.into(), error));
        self
    }
    fn check(&self, op: &str, path: &str) -> Result<(), Error> {
        match self
            .fail
            .borrow()
            .iter()
            .find(|(o, p, _)| *o == op && p == path)
        {
            Some((_, _, e)) => Err(e.clone()),
            None => Ok(()),
        }
    }
}

fn not_found(path: &str) -> Error {
    Error::Failed(Refusal {
        kind: "not_found".into(),
        message: format!("{path} does not exist"),
        remediation: None,
    })
}

impl Storage for Mem {
    async fn read(&self, path: &str) -> Result<Vec<u8>, Error> {
        self.check("read", path)?;
        self.reads.set(self.reads.get() + 1);
        let there = self.files.borrow().get(path).cloned();
        let mut saves = self.saves.borrow_mut();
        if let Some(at) = saves.iter().position(|(of, _)| of == path) {
            match saves.remove(at).1 {
                Some(bytes) => self.put(path, &bytes),
                None => drop(self.files.borrow_mut().remove(path)),
            }
        }
        there.ok_or_else(|| not_found(path))
    }
    fn now(&self) -> Instant {
        *self.began.get_or_init(Instant::now) + self.each * (self.reads.get() + self.lists.get())
    }
    async fn write(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error> {
        self.check("write", path)?;
        *self.writes.borrow_mut() += 1;
        let n = contents.len() as u64;
        self.files.borrow_mut().insert(path.into(), contents);
        Ok(n)
    }
    async fn append(&self, path: &str, contents: Vec<u8>) -> Result<u64, Error> {
        self.check("append", path)?;
        let n = contents.len() as u64;
        self.files
            .borrow_mut()
            .entry(path.into())
            .or_default()
            .extend(contents);
        Ok(n)
    }
    async fn replace(
        &self,
        path: &str,
        was: String,
        contents: Vec<u8>,
    ) -> Result<Option<u64>, Error> {
        self.check("replace", path)?;
        let digest = |bytes: &Vec<u8>| {
            let digits = Sha256::digest(bytes)
                .iter()
                .fold(String::new(), |all, byte| all + &format!("{byte:02x}"));
            format!("sha256:{digits}")
        };
        if self.files.borrow().get(path).map(digest) != Some(was) {
            return Ok(None);
        }
        self.write(path, contents).await.map(Some)
    }
    /// An empty path is in no folder the manifest names, so the home refuses it.
    async fn list(&self, prefix: &str) -> Result<Vec<String>, Error> {
        self.check("list", prefix)?;
        self.lists.set(self.lists.get() + 1);
        if prefix.is_empty() {
            return Err(Error::Refused(refusal("storage_denied")));
        }
        let dir = format!("{}/", prefix.trim_end_matches('/'));
        let mut names: Vec<String> = Vec::new();
        for path in self.files.borrow().keys() {
            if let Some(rest) = path.strip_prefix(&dir) {
                let name = match rest.find('/') {
                    Some(i) => rest[..=i].to_string(),
                    None => rest.to_string(),
                };
                if names.last() != Some(&name) {
                    names.push(name);
                }
            }
        }
        Ok(names)
    }
    async fn delete(&self, path: &str) -> Result<bool, Error> {
        self.check("delete", path)?;
        Ok(self.files.borrow_mut().remove(path).is_some())
    }
    async fn exists(&self, path: &str) -> Result<bool, Error> {
        self.check("exists", path)?;
        Ok(self.files.borrow().contains_key(path))
    }
}

fn refusal(kind: &str) -> Refusal {
    Refusal {
        kind: kind.into(),
        message: format!("a {kind}"),
        remediation: None,
    }
}

fn shown<T: std::fmt::Debug>(r: Result<T, Failure>) -> String {
    format!("{r:?}")
}

fn edit(
    action: Option<EditAction>,
    start: Option<u32>,
    end: Option<u32>,
    content: Option<&str>,
) -> LineEdit {
    LineEdit {
        action,
        start,
        end,
        content: content.map(str::to_string),
    }
}

#[test]
fn host_errors_keep_their_case_and_reason() {
    let mem = Mem::with(&[("a.txt", "x")])
        .failing("read", "a.txt", Error::Refused(refusal("storage_denied")))
        .failing("append", "log", Error::Uncertain("append log".into()))
        .failing("delete", "a.txt", Error::Failed(refusal("not_found")));
    assert_eq!(
        shown(run(ops::read(&mem, "a.txt"))),
        r#"Err(Failure::Refused(Problem { reason: "storage_denied", message: "a storage_denied" }))"#
    );
    assert_eq!(
        shown(run(ops::append_text(&mem, "log", "x".into()))),
        r#"Err(Failure::Uncertain("append log"))"#
    );
    assert_eq!(
        shown(run(ops::delete(&mem, "a.txt"))),
        r#"Err(Failure::Failed(Problem { reason: "not_found", message: "a not_found" }))"#
    );
}

#[test]
fn every_path_taking_function_refuses_an_empty_path_before_storage() {
    let mem = Mem::default().failing("read", "", Error::Uncertain("never asked".into()));
    let want = r#"Err(Failure::Refused(Problem { reason: "invalid_request", message: "path is required" }))"#;
    assert_eq!(shown(run(ops::read(&mem, ""))), want);
    assert_eq!(shown(run(ops::read_text(&mem, "", None, None))), want);
    assert_eq!(shown(run(ops::read_lines(&mem, "", None, None))), want);
    assert_eq!(shown(run(ops::write(&mem, "", "eA=="))), want);
    assert_eq!(shown(run(ops::write_text(&mem, "", "x".into()))), want);
    assert_eq!(shown(run(ops::append(&mem, "", "eA=="))), want);
    assert_eq!(shown(run(ops::append_text(&mem, "", "x".into()))), want);
    assert_eq!(shown(run(ops::edit(&mem, "", vec![]))), want);
    assert_eq!(shown(run(ops::replace(&mem, "", "a", "b", None))), want);
    assert_eq!(shown(run(ops::delete(&mem, ""))), want);
    assert_eq!(shown(run(ops::exists(&mem, ""))), want);
}

#[test]
fn raw_bytes_cross_as_padded_base64_both_ways() {
    let mem = Mem::default();
    assert_eq!(shown(run(ops::write(&mem, "img.bin", "AP8Q"))), "Ok(3)");
    assert_eq!(mem.files.borrow()["img.bin"], vec![0x00, 0xff, 0x10]);
    assert_eq!(shown(run(ops::read(&mem, "img.bin"))), r#"Ok("AP8Q")"#);
    assert_eq!(shown(run(ops::append(&mem, "img.bin", "AQ=="))), "Ok(1)");
    assert_eq!(shown(run(ops::read(&mem, "img.bin"))), r#"Ok("AP8QAQ==")"#);
}

#[test]
fn content_that_is_not_padded_base64_is_refused_unwritten() {
    let mem = Mem::default();
    for bad in ["AQ", "AQ=", "A!==", "AP8Q\n"] {
        let r = shown(run(ops::write(&mem, "f.bin", bad)));
        assert!(r.starts_with(r#"Err(Failure::Refused(Problem { reason: "invalid_request", message: "content is not padded base64"#), "{bad}: {r}");
        let r = shown(run(ops::append(&mem, "f.bin", bad)));
        assert!(r.contains("invalid_request"), "{bad}: {r}");
    }
    assert!(mem.files.borrow().is_empty());
}

#[test]
fn a_text_file_written_as_bytes_must_be_utf8() {
    let mem = Mem::default();
    let r = shown(run(ops::write(&mem, "src/main.rs", "/w==")));
    assert!(r.starts_with(r#"Err(Failure::Refused(Problem { reason: "invalid_utf8", message: "Content is not valid UTF-8 for text file: src/main.rs."#), "{r}");
    assert!(mem.files.borrow().is_empty());
    assert_eq!(shown(run(ops::write(&mem, "blob.bin", "/w=="))), "Ok(1)");
}

#[test]
fn read_text_takes_a_window_on_char_boundaries() {
    let mem = Mem::with(&[("t.txt", "héllo wörld")]);
    let whole = run(ops::read_text(&mem, "t.txt", None, None)).unwrap();
    assert_eq!(
        (
            whole.content.as_str(),
            whole.size,
            whole.offset,
            whole.length
        ),
        ("héllo wörld", 13, 0, 13)
    );
    // Offset 2 falls inside é and moves forward to 3; the limit's end at 9
    // falls inside ö and moves back.
    let part = run(ops::read_text(&mem, "t.txt", Some(2), Some(6))).unwrap();
    assert_eq!(
        (part.content.as_str(), part.size, part.offset, part.length),
        ("llo w", 13, 2, 5)
    );
    let past = run(ops::read_text(&mem, "t.txt", Some(99), None)).unwrap();
    assert_eq!(
        (past.content.as_str(), past.offset, past.length),
        ("", 99, 0)
    );
    let huge = run(ops::read_text(&mem, "t.txt", Some(0), Some(u64::MAX))).unwrap();
    assert_eq!(huge.content, "héllo wörld");
}

#[test]
fn text_reads_refuse_bytes_that_are_not_utf8() {
    let mem = Mem::default();
    mem.put("b.dat", &[0xff, 0xfe]);
    let want = r#"Err(Failure::Failed(Problem { reason: "invalid_utf8", message: "b.dat is not UTF-8 text; read it with read" }))"#;
    assert_eq!(shown(run(ops::read_text(&mem, "b.dat", None, None))), want);
    assert_eq!(shown(run(ops::read_lines(&mem, "b.dat", None, None))), want);
    assert_eq!(shown(run(ops::edit(&mem, "b.dat", vec![]))), want);
    let replaced = run(ops::replace(&mem, "b.dat", "a", "b", Some(true)));
    assert_eq!(shown(replaced), want);
}

#[test]
fn read_lines_numbers_a_range() {
    let mem = Mem::with(&[("l.txt", "one\ntwo\nthree\nfour\n"), ("empty.txt", "")]);
    let all = run(ops::read_lines(&mem, "l.txt", None, None)).unwrap();
    assert_eq!(all.content, "   1\tone\n   2\ttwo\n   3\tthree\n   4\tfour");
    assert_eq!((all.start, all.end, all.total_lines), (1, 4, 4));
    let mid = run(ops::read_lines(&mem, "l.txt", Some(2), Some(3))).unwrap();
    assert_eq!(
        (mid.content.as_str(), mid.start, mid.end),
        ("   2\ttwo\n   3\tthree", 2, 3)
    );
    let clamped = run(ops::read_lines(&mem, "l.txt", Some(0), Some(99))).unwrap();
    assert_eq!((clamped.start, clamped.end), (1, 4));
}

#[test]
fn read_lines_shows_nothing_as_an_empty_range() {
    let mem = Mem::with(&[("l.txt", "one\ntwo\n"), ("empty.txt", "")]);
    for (path, start, end, want) in [
        ("empty.txt", None, None, (1, 0, 0)),
        ("l.txt", Some(5), None, (5, 4, 2)),
        ("l.txt", Some(2), Some(1), (2, 1, 2)),
    ] {
        let r = run(ops::read_lines(&mem, path, start, end)).unwrap();
        assert_eq!(
            (r.content.as_str(), (r.start, r.end, r.total_lines)),
            ("", want),
            "{path} {start:?} {end:?}"
        );
    }
}

#[test]
fn text_writes_answer_bytes_and_lines() {
    let mem = Mem::default();
    let w = run(ops::write_text(&mem, "n.md", "a\nb\n".into())).unwrap();
    assert_eq!((w.bytes, w.lines), (4, 2));
    assert_eq!(
        shown(run(ops::append_text(&mem, "n.md", "c\n".into()))),
        "Ok(2)"
    );
    assert_eq!(mem.text("n.md"), "a\nb\nc\n");
}

#[test]
fn edits_use_the_original_lines_from_the_bottom_up() {
    // Review #3822, point 8: delete line 1 and replace line 3.
    let mem = Mem::with(&[("f", "A\nB\nC\n")]);
    let edits = vec![
        edit(Some(EditAction::Delete), Some(1), None, None),
        edit(Some(EditAction::Replace), Some(3), None, Some("X")),
    ];
    let r = run(ops::edit(&mem, "f", edits)).unwrap();
    assert_eq!((r.edits_applied, r.total_lines), (2, 2));
    assert_eq!(mem.text("f"), "B\nX\n");
}

#[test]
fn an_edit_keeps_each_untouched_line_and_its_ending_byte_for_byte() {
    // Windows endings: written lines take them, untouched ones keep them.
    let mem = Mem::with(&[("w", "a\r\nb\r\nc\r\n")]);
    let edits = vec![
        edit(Some(EditAction::Replace), Some(2), None, Some("X\nY")),
        edit(Some(EditAction::Insert), Some(3), None, Some("Z")),
    ];
    run(ops::edit(&mem, "w", edits)).unwrap();
    assert_eq!(mem.files.borrow()["w"], b"a\r\nX\r\nY\r\nc\r\nZ\r\n");
    // A mixed file: each untouched line keeps its own ending, and a written
    // line takes the first line's.
    let mem = Mem::with(&[("m", "a\nb\r\nc\n")]);
    run(ops::edit(
        &mem,
        "m",
        vec![edit(None, Some(3), None, Some("X"))],
    ))
    .unwrap();
    assert_eq!(mem.files.borrow()["m"], b"a\nb\r\nX\n");
    // A last line without an ending: the file still ends without one, and
    // the line it was ends once another follows it.
    let mem = Mem::with(&[("n", "a\r\nb")]);
    run(ops::edit(
        &mem,
        "n",
        vec![edit(Some(EditAction::Insert), Some(2), None, Some("c"))],
    ))
    .unwrap();
    assert_eq!(mem.files.borrow()["n"], b"a\r\nb\r\nc");
    run(ops::edit(
        &mem,
        "n",
        vec![edit(Some(EditAction::Delete), Some(3), None, None)],
    ))
    .unwrap();
    assert_eq!(mem.files.borrow()["n"], b"a\r\nb");
}

#[test]
fn inserts_after_one_line_stand_in_the_order_given() {
    let mem = Mem::with(&[("f", "A\nB")]);
    let edits = vec![
        edit(Some(EditAction::Insert), Some(1), None, Some("first")),
        edit(Some(EditAction::Insert), Some(1), None, Some("second")),
    ];
    run(ops::edit(&mem, "f", edits)).unwrap();
    assert_eq!(mem.text("f"), "A\nfirst\nsecond\nB");
}

/// Numbers that look random and are the same at every run (xorshift).
struct Dice(u64);

impl Dice {
    fn below(&mut self, sides: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0 % sides
    }
    /// A text of up to seven lines, each another or empty, with its ends.
    fn lines(&mut self) -> Vec<(String, &'static str)> {
        let count = self.below(8);
        let ends = [["\n", "\n"], ["\r\n", "\r\n"], ["\n", "\r\n"]][self.below(3) as usize];
        let mut lines: Vec<_> = (1..=count)
            .map(|n| match self.below(4) {
                0 => (String::new(), ends[self.below(2) as usize]),
                _ => (format!("old {n}"), ends[self.below(2) as usize]),
            })
            .collect();
        if let Some((line, end)) = lines.last_mut()
            && !line.is_empty()
            && self.below(2) == 0
        {
            *end = "";
            if self.below(3) == 0 {
                line.push('\r');
            }
        }
        lines
    }
    fn edit(&mut self, n: usize) -> LineEdit {
        let action = [
            None,
            Some(EditAction::Replace),
            Some(EditAction::Insert),
            Some(EditAction::Delete),
        ][self.below(4) as usize];
        let start = self.below(10) as u32;
        let content = [
            "",
            "\n",
            "{}",
            "{}\n",
            "{}\r\n{} too",
            "{}\n\n{} too\n",
            "{}\r",
        ];
        let content =
            content[self.below(content.len() as u64) as usize].replace("{}", &format!("new {n}"));
        edit(
            action,
            Some(start).filter(|_| self.below(8) > 0),
            Some(start + self.below(4) as u32)
                .filter(|_| self.below(3) > 0)
                .map(|end| end.saturating_sub(u32::from(self.below(6) == 0) * 2)),
            Some(content.as_str()).filter(|_| self.below(8) > 0),
        )
    }
}

fn joined(lines: &[(String, &str)]) -> String {
    lines
        .iter()
        .map(|(line, end)| format!("{line}{end}"))
        .collect()
}

/// What `edit` promises, read one line of the file after the other: the lines
/// afterwards and how many edits found something to do, or nothing where two
/// replace or delete one line.
fn promised(
    old: &[(String, &'static str)],
    edits: &[LineEdit],
) -> Option<(Vec<(String, &'static str)>, u32)> {
    const PAST: u32 = 20;
    let inserts = |e: &LineEdit| e.action == Some(EditAction::Insert);
    let first = |e: &LineEdit| e.start.unwrap_or(1);
    let names = |e: &LineEdit, line: u32| {
        !inserts(e) && line > 0 && first(e) <= line && line <= e.end.unwrap_or(first(e))
    };
    for line in 1..PAST {
        let named = |e: &&LineEdit| names(e, line);
        if edits.iter().filter(named).count() > 1 {
            return None;
        }
    }
    let eol = old
        .first()
        .map_or("\n", |(_, end)| if end.is_empty() { "\n" } else { end });
    let ending = |line: &str| if line.ends_with('\r') { "\r\n" } else { eol };
    let written = |e: &LineEdit| -> Vec<(String, &'static str)> {
        let content = e.content.clone().unwrap_or_default().replace("\r\n", "\n");
        let lines = content
            .split('\n')
            .map(|line| (line.to_string(), ending(line)));
        let mut lines: Vec<(String, &'static str)> = lines.collect();
        lines.pop_if(|(line, _)| line.is_empty());
        lines
    };
    let there = old.len() as u32;
    let (mut new, mut waiting) = (Vec::new(), Vec::new());
    for line in 0..PAST {
        let by = edits.iter().find(|e| names(e, line));
        match by {
            None if 0 < line && line <= there => new.push(old[line as usize - 1].clone()),
            Some(e) if line == first(e).max(1) && line <= there => {
                if e.action != Some(EditAction::Delete) {
                    new.extend(written(e));
                }
            }
            _ => {}
        }
        // All that stands after a line of a range stands after the whole.
        for e in edits.iter().filter(|e| inserts(e) && first(e) == line) {
            waiting.extend(written(e));
        }
        if !by.is_some_and(|e| names(e, line + 1)) {
            new.append(&mut waiting);
        }
    }
    let ended = old.last().is_some_and(|(_, end)| !end.is_empty());
    let last = new.len().wrapping_sub(1);
    for (at, (line, end)) in new.iter_mut().enumerate() {
        if at == last && !ended && !line.is_empty() {
            *end = "";
        } else if end.is_empty() {
            *end = ending(line);
        }
    }
    let applied = |e: &&LineEdit| inserts(e) || (1..=there).any(|line| names(e, line));
    Some((new, edits.iter().filter(applied).count() as u32))
}

#[test]
fn any_edits_of_one_call_come_to_what_is_promised_or_change_nothing() {
    let mut dice = Dice(0x5eed);
    let mut came = [0; 2];
    for _ in 0..50_000 {
        let old = dice.lines();
        let edits: Vec<LineEdit> = (0..dice.below(5)).map(|n| dice.edit(n as usize)).collect();
        let mem = Mem::with(&[("f", &joined(&old))]);
        let case = format!("{old:?} {edits:?}");
        let answer = run(ops::edit(&mem, "f", edits.clone()));
        let Some((new, applied)) = promised(&old, &edits) else {
            let refused =
                matches!(&answer, Err(Failure::Refused(why)) if why.reason == "overlapping_edits");
            assert!(refused, "{case} {answer:?}");
            assert_eq!(
                (mem.text("f"), *mem.writes.borrow()),
                (joined(&old), 0),
                "{case}"
            );
            came[0] += 1;
            continue;
        };
        let answer = answer.unwrap();
        assert_eq!(mem.text("f"), joined(&new), "{case}");
        assert_eq!(
            (answer.edits_applied, answer.total_lines),
            (applied, new.len() as u32),
            "{case}"
        );
        came[1] += 1;
    }
    assert!(came.iter().all(|&times| times > 5_000), "{came:?}");
}

/// The numbers an edit goes by are those the file is shown with.
#[test]
fn lines_are_shown_and_found_with_the_numbers_they_have() {
    let mut dice = Dice(0x11e5);
    for _ in 0..5_000 {
        let text = dice.lines();
        let mem = Mem::with(&[("data/f", &joined(&text))]);
        let bound = |dice: &mut Dice| Some(dice.below(10) as u32).filter(|&at| at < 9);
        let (from, to) = (bound(&mut dice), bound(&mut dice));
        let shown = run(ops::read_lines(&mem, "data/f", from, to)).unwrap();
        let first = from.unwrap_or(1).max(1);
        let numbered: Vec<(u32, &String)> = (1..).zip(text.iter().map(|(line, _)| line)).collect();
        let want: Vec<String> = numbered
            .iter()
            .filter(|(n, _)| first <= *n && *n <= to.unwrap_or(u32::MAX))
            .map(|(n, line)| format!("{n:>4}\t{line}"))
            .collect();
        let case = format!("{text:?} {from:?} {to:?}");
        assert_eq!(shown.content, want.join("\n"), "{case}");
        let (last, total) = (first + want.len() as u32 - 1, text.len() as u32);
        assert_eq!(
            (shown.start, shown.end, shown.total_lines),
            (first, last, total),
            "{case}"
        );
        let asked = Asked {
            pattern: "old",
            path: None,
            include: None,
            max_results: None,
            context_lines: None,
            regex: None,
            match_case: None,
        };
        let found = run(ops::grep(&mem, asked)).unwrap().matches;
        let found: Vec<(u32, &str)> = found.iter().map(|it| (it.line, &*it.content)).collect();
        // Each is told trimmed.
        let said = numbered.iter().map(|(n, line)| (*n, line.trim()));
        let said = said.filter(|(_, line)| !line.is_empty());
        assert_eq!(found, said.collect::<Vec<_>>(), "{case}");
    }
}

#[test]
fn an_insert_after_a_line_that_goes_is_put_where_it_was() {
    use EditAction::{Delete, Insert, Replace};
    let of = |action, start, end, text| edit(Some(action), Some(start), end, Some(text));
    for (edits, after) in [
        (
            vec![of(Delete, 2, None, ""), of(Insert, 2, None, "X")],
            "A\nX\nC\nD\n",
        ),
        (
            vec![of(Insert, 2, None, "X"), of(Replace, 2, None, "1\n2")],
            "A\n1\n2\nX\nC\nD\n",
        ),
        // Inside what goes together, in the order of their lines.
        (
            vec![
                of(Insert, 3, None, "Y"),
                of(Insert, 2, None, "X"),
                of(Replace, 2, Some(3), "1"),
            ],
            "A\n1\nX\nY\nD\n",
        ),
    ] {
        let mem = Mem::with(&[("f", "A\nB\nC\nD\n")]);
        run(ops::edit(&mem, "f", edits)).unwrap();
        assert_eq!(mem.text("f"), after);
    }
}

/// A line that is put at the end and deleted again leaves every byte as it was,
/// a `\r` with no line break after it too.
#[test]
fn a_line_put_at_the_end_and_deleted_leaves_the_file_as_it_was() {
    let mut dice = Dice(0xb0b);
    let mut texts: Vec<_> = (0..5_000).map(|_| joined(&dice.lines())).collect();
    texts.push("A\r".into());
    for text in texts {
        let mem = Mem::with(&[("f", &text)]);
        let end = text.split_inclusive('\n').count() as u32;
        let insert = edit(Some(EditAction::Insert), Some(end), None, Some("B"));
        run(ops::edit(&mem, "f", vec![insert])).unwrap();
        let shown = run(ops::read_lines(&mem, "f", Some(end + 1), None)).unwrap();
        assert!(shown.content.ends_with("\tB"), "{text:?}");
        let delete = edit(Some(EditAction::Delete), Some(end + 1), None, None);
        run(ops::edit(&mem, "f", vec![delete])).unwrap();
        assert_eq!(mem.text("f"), text);
    }
}

#[test]
fn edits_of_one_line_are_refused_before_anything_is_read() {
    let of = |action, start, end| edit(Some(action), Some(start), Some(end), Some("X"));
    use EditAction::{Delete, Insert, Replace};
    let why = "Two edits replace or delete line 3. Nothing was changed: make one edit of them.";
    for edits in [
        vec![of(Delete, 3, 3), of(Delete, 2, 3)],
        vec![of(Replace, 1, 9), of(Insert, 0, 0), of(Delete, 3, 4)],
    ] {
        let mem = Mem::with(&[("f", "A\nB\nC\nD\n")]);
        let Err(Failure::Refused(problem)) = run(ops::edit(&mem, "f", edits)) else {
            panic!("{why}");
        };
        assert_eq!(
            (&*problem.reason, &*problem.message),
            ("overlapping_edits", why)
        );
        assert_eq!((mem.reads.get(), &*mem.text("f")), (0, "A\nB\nC\nD\n"));
    }
}

#[test]
fn an_edit_defaults_to_replacing_line_one() {
    let mem = Mem::with(&[("f", "A\nB\nC\n")]);
    run(ops::edit(
        &mem,
        "f",
        vec![edit(None, None, None, Some("Z\nY"))],
    ))
    .unwrap();
    assert_eq!(mem.text("f"), "Z\nY\nB\nC\n");
    run(ops::edit(
        &mem,
        "f",
        vec![edit(None, Some(2), Some(3), None)],
    ))
    .unwrap();
    assert_eq!(mem.text("f"), "Z\nC\n");
}

#[test]
fn insert_places_lines_after_its_start() {
    let mem = Mem::with(&[("f", "A\nB\n")]);
    run(ops::edit(
        &mem,
        "f",
        vec![edit(Some(EditAction::Insert), Some(0), None, Some("top"))],
    ))
    .unwrap();
    assert_eq!(mem.text("f"), "top\nA\nB\n");
    run(ops::edit(
        &mem,
        "f",
        vec![edit(Some(EditAction::Insert), Some(99), None, Some("end"))],
    ))
    .unwrap();
    assert_eq!(mem.text("f"), "top\nA\nB\nend\n");
}

#[test]
fn edits_past_the_end_are_not_applied_but_the_file_is_written() {
    let mem = Mem::with(&[("f", "A\n")]);
    let r = run(ops::edit(
        &mem,
        "f",
        vec![
            edit(Some(EditAction::Replace), Some(5), None, Some("X")),
            edit(Some(EditAction::Delete), Some(3), Some(4), None),
        ],
    ))
    .unwrap();
    assert_eq!((r.edits_applied, r.total_lines), (0, 1));
    assert_eq!(mem.text("f"), "A\n");
    run(ops::edit(&mem, "f", vec![])).unwrap();
    assert_eq!(*mem.writes.borrow(), 2);
}

#[test]
fn an_uncertain_edit_write_is_uncertain() {
    let mem =
        Mem::with(&[("f", "A\n")]).failing("replace", "f", Error::Uncertain("write f".into()));
    assert_eq!(
        shown(run(ops::edit(
            &mem,
            "f",
            vec![edit(None, None, None, Some("B"))]
        ))),
        r#"Err(Failure::Uncertain("write f"))"#
    );
}

/// What a replace is refused for: its reason and its sentence.
fn why(answer: Result<u32, Failure>) -> (String, String) {
    match answer {
        Err(Failure::Refused(problem)) => (problem.reason, problem.message),
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_replace_changes_the_one_place_that_says_it() {
    let mem = Mem::with(&[("f", "Done by Monday.\nby monday\n")]);
    let one = run(ops::replace(&mem, "f", "by Monday", "by Friday", None));
    assert_eq!(shown(one), "Ok(1)");
    assert_eq!(mem.text("f"), "Done by Friday.\nby monday\n");
    // Several lines as one text, and nothing in their place.
    let cut = run(ops::replace(&mem, "f", ".\nby monday", "", Some(false)));
    assert_eq!(shown(cut), "Ok(1)");
    assert_eq!(mem.text("f"), "Done by Friday\n");
}

#[test]
fn a_replace_of_every_place_says_how_many_there_were() {
    let mem = Mem::with(&[("f", "one two one\none\n")]);
    let all = run(ops::replace(&mem, "f", "one", "one one", Some(true)));
    assert_eq!(shown(all), "Ok(3)");
    assert_eq!(mem.text("f"), "one one two one one\none one\n");
    let mem = Mem::with(&[("f", "aaaa a")]);
    let none_over_another = run(ops::replace(&mem, "f", "aa", "b", Some(true)));
    assert_eq!(shown(none_over_another), "Ok(2)");
    assert_eq!(mem.text("f"), "bb a");
}

#[test]
fn a_text_that_is_there_more_than_once_is_left_and_each_line_named() {
    let mem = Mem::with(&[("data/f", "x\nold old\ny\nold\n"), ("data/one", "old old")]);
    for all in [None, Some(false)] {
        let (reason, message) = why(run(ops::replace(&mem, "data/f", "old", "new", all)));
        assert_eq!(reason, "many_matches");
        assert_eq!(
            message,
            "data/f says that 3 times, on lines 2, 4. Nothing was changed: \
             give more of the text around the one that is meant, or set all."
        );
    }
    let (_, message) = why(run(ops::replace(&mem, "data/one", "old", "new", None)));
    assert!(message.contains("2 times, on line 1."), "{message}");
    // A long list of lines is cut, and the count is not.
    mem.put("data/long", "old\n".repeat(5_000).as_bytes());
    let (_, message) = why(run(ops::replace(&mem, "data/long", "old", "new", None)));
    assert!(message.contains("5000 times"), "{message}");
    assert!(message.contains(", 19, 20 and more."), "{message}");
    assert_eq!(*mem.writes.borrow(), 0);
}

#[test]
fn a_text_that_is_not_there_is_said_to_be_missing() {
    let mem = Mem::with(&[("data/f", "Old\n")]);
    for all in [None, Some(true)] {
        let (reason, message) = why(run(ops::replace(&mem, "data/f", "old", "new", all)));
        assert_eq!(reason, "no_match");
        assert!(message.starts_with("data/f does not say that"), "{message}");
    }
    let (reason, message) = why(run(ops::replace(&mem, "data/f", "", "new", None)));
    assert_eq!(
        (reason.as_str(), message.as_str()),
        ("invalid_request", "find is required")
    );
    let missing = shown(run(ops::replace(&mem, "data/g", "a", "b", None)));
    assert!(missing.contains(r#"reason: "not_found""#), "{missing}");
    assert_eq!(*mem.writes.borrow(), 0);
}

/// Lines are shown without how they end, so a text of several is found, and
/// one is put there, as the file's own lines end.
#[test]
fn a_replace_takes_a_line_break_as_the_file_has_it() {
    let mem = Mem::with(&[("w", "a\r\nb\r\nc\r\n"), ("u", "a\nb\r\n")]);
    let answer = run(ops::replace(&mem, "w", "a\nb", "X\nY\r\nZ", None));
    assert_eq!(shown(answer), "Ok(1)");
    assert_eq!(mem.text("w"), "X\r\nY\r\nZ\r\nc\r\n");
    // Where lines end in `\n`, a `\r` is a character like another.
    let answer = run(ops::replace(&mem, "u", "b\r\n", "c\n", None));
    assert_eq!(shown(answer), "Ok(1)");
    assert_eq!(mem.text("u"), "a\nc\n");
}

/// Places that lie over one another are more than one place, and which is meant
/// is not said.
#[test]
fn places_that_lie_over_one_another_are_more_than_one() {
    for (text, find, said) in [
        ("ababa", "aba", "2 times, on line 1."),
        ("x\na\na\na\n", "a\na", "2 times, on lines 2, 3."),
        ("aabaabaa", "aabaa", "2 times, on line 1."),
        ("éaéaé", "éaé", "2 times, on line 1."),
    ] {
        let mem = Mem::with(&[("f", text)]);
        let (reason, message) = why(run(ops::replace(&mem, "f", find, "new", None)));
        assert_eq!(reason, "many_matches");
        assert!(message.contains(said), "{text:?} {message}");
        assert_eq!(mem.text("f"), text);
        // Of all, those that are left once the first is another text.
        let all = run(ops::replace(&mem, "f", find, "new", Some(true)));
        assert_eq!(shown(all), "Ok(1)");
    }
    // A text that begins as the last one ended, and is there once.
    let mem = Mem::with(&[("f", "aabaaabaab")]);
    let one = run(ops::replace(&mem, "f", "aabaab", "new", None));
    assert_eq!(shown(one), "Ok(1)");
    assert_eq!(mem.text("f"), "aabanew");
}

/// What somebody saved between the look at a file and the write stays.
#[test]
fn a_file_that_was_saved_meanwhile_is_left_as_it_is() {
    let replace = |mem: &Mem| run(ops::replace(mem, "f", "A", "B", None)).map(|_| ());
    let edits = |mem: &Mem| {
        let edits = vec![edit(None, None, None, Some("B"))];
        run(ops::edit(mem, "f", edits)).map(|_| ())
    };
    for change in [&replace as &dyn Fn(&Mem) -> Result<(), Failure>, &edits] {
        let mem = Mem::with(&[("f", "A\n")]);
        let theirs = Some(b"A and more\n".to_vec());
        mem.saves.borrow_mut().push(("f".into(), theirs));
        let Err(Failure::Refused(problem)) = change(&mem) else {
            panic!("it was written over");
        };
        assert_eq!(problem.reason, "changed");
        assert_eq!(mem.text("f"), "A and more\n");

        let mem = Mem::with(&[("f", "A\n")]);
        mem.saves.borrow_mut().push(("f".into(), None));
        assert!(shown(change(&mem)).contains(r#"reason: "changed""#));
        assert!(mem.files.borrow().is_empty());

        // The same bytes saved once more are no change.
        let mem = Mem::with(&[("f", "A\n")]);
        let same = Some(b"A\n".to_vec());
        mem.saves.borrow_mut().push(("f".into(), same));
        assert_eq!(shown(change(&mem)), "Ok(())");
        assert_eq!((mem.text("f"), mem.reads.get()), ("B\n".into(), 1));
    }
}

/// How large it would be is known before any of it is made.
#[test]
fn a_replace_that_makes_a_file_too_large_is_refused_before_it_is_made() {
    let text = "a".repeat(100 << 10);
    let mem = Mem::with(&[("data/f", &text)]);
    let long = "b".repeat(200 << 20);
    let (reason, message) = why(run(ops::replace(&mem, "data/f", "a", &long, Some(true))));
    assert_eq!(reason, "request_too_large");
    let said = "data/f would come to 21474836480000 bytes, and no more than 1048576 are written.";
    assert!(message.starts_with(said), "{message}");
    assert_eq!((mem.text("data/f"), *mem.writes.borrow()), (text, 0));
    // As many as there may be are written, and one more is not.
    let most = MAX_WRITE_BYTES as usize;
    let mem = Mem::with(&[("f", "xy")]);
    let over = run(ops::replace(&mem, "f", "x", &"b".repeat(most), None));
    assert_eq!(why(over).0, "request_too_large");
    let fits = run(ops::replace(&mem, "f", "x", &"b".repeat(most - 1), None));
    assert_eq!(shown(fits), "Ok(1)");
    assert_eq!(mem.text("f").len(), most);
}

#[test]
fn an_uncertain_replace_is_uncertain() {
    let mem =
        Mem::with(&[("f", "A\n")]).failing("replace", "f", Error::Uncertain("write f".into()));
    assert_eq!(
        shown(run(ops::replace(&mem, "f", "A", "B", None))),
        r#"Err(Failure::Uncertain("write f"))"#
    );
}

#[test]
fn list_delete_and_exists_pass_to_storage() {
    let mem = Mem::with(&[("a.txt", "a"), ("data/c.txt", "c"), ("data/d/b.txt", "b")]);
    assert_eq!(run(ops::list(&mem, None)).unwrap(), ["c.txt", "d/"]);
    assert_eq!(run(ops::list(&mem, Some("data/d/"))).unwrap(), ["b.txt"]);
    assert_eq!(shown(run(ops::exists(&mem, "a.txt"))), "Ok(true)");
    assert_eq!(shown(run(ops::delete(&mem, "a.txt"))), "Ok(true)");
    assert_eq!(shown(run(ops::delete(&mem, "a.txt"))), "Ok(false)");
    assert_eq!(shown(run(ops::exists(&mem, "a.txt"))), "Ok(false)");
}

fn project() -> Mem {
    Mem::with(&[
        ("data/README.md", "Hello\n"),
        ("data/src/lib.rs", "fn a() {}\n// TODO one\n"),
        ("data/src/deep/x.rs", "line\nTodo two\nend\n"),
        ("data/src/deep/y.txt", "nothing\n"),
        ("data/img/logo.png", "TODO in a binary\n"),
    ])
}

#[test]
fn search_globs_under_a_base() {
    let mem = project();
    assert_eq!(
        run(ops::search(&mem, None, None)).unwrap().paths,
        [
            "data/README.md",
            "data/img/logo.png",
            "data/src/deep/x.rs",
            "data/src/deep/y.txt",
            "data/src/lib.rs"
        ]
    );
    assert_eq!(
        run(ops::search(&mem, Some("**/*.rs"), None)).unwrap().paths,
        ["data/src/deep/x.rs", "data/src/lib.rs"]
    );
    assert_eq!(
        run(ops::search(&mem, Some("*.rs"), Some("data/src")))
            .unwrap()
            .paths,
        ["data/src/lib.rs"]
    );
    assert_eq!(
        run(ops::search(&mem, Some("deep/?.rs"), Some("data/src/")))
            .unwrap()
            .paths,
        ["data/src/deep/x.rs"]
    );
}

#[test]
fn a_listing_failure_fails_a_search_and_a_grep() {
    let mem = project().failing(
        "list",
        "data/src/deep/",
        Error::Refused(refusal("storage_denied")),
    );
    assert!(shown(run(ops::search(&mem, None, None))).contains("storage_denied"));
    assert!(shown(run(ops::grep(&mem, asked("x")))).contains("storage_denied"));
}

/// A `grep` for plain text that names nothing else.
fn asked(pattern: &str) -> Asked<'_> {
    Asked {
        pattern,
        ..Asked::default()
    }
}

/// A `grep` for a regular expression.
fn asked_by(pattern: &str) -> Asked<'_> {
    Asked {
        regex: Some(true),
        ..asked(pattern)
    }
}

#[test]
fn grep_finds_lines_case_blind_with_context() {
    let mem = project();
    let r = run(ops::grep(&mem, asked("todo"))).unwrap();
    assert!(!r.truncated);
    let found: Vec<(&str, u32, &str)> = r
        .matches
        .iter()
        .map(|m| (m.file.as_str(), m.line, m.content.as_str()))
        .collect();
    assert_eq!(
        found,
        [
            ("data/src/deep/x.rs", 2, "Todo two"),
            ("data/src/lib.rs", 2, "// TODO one")
        ]
    );
    let ctx: Vec<(u32, &str)> = r.matches[0]
        .context
        .iter()
        .map(|c| (c.line, c.content.as_str()))
        .collect();
    assert_eq!(ctx, [(1, "line"), (3, "end")]);
    let bare = Asked {
        context_lines: Some(0),
        ..asked("todo")
    };
    let none = run(ops::grep(&mem, bare)).unwrap();
    assert!(none.matches[0].context.is_empty());
}

#[test]
fn grep_narrows_by_path_and_include_and_goes_on_past_unreadable_files() {
    let mem = project().failing(
        "read",
        "data/src/lib.rs",
        Error::Refused(refusal("storage_denied")),
    );
    mem.put("data/src/deep/z.rs", &[0xff, b'T', b'O', b'D', b'O']);
    let narrow = Asked {
        path: Some("data/src"),
        include: Some("*.rs"),
        ..asked("TODO")
    };
    let r = run(ops::grep(&mem, narrow)).unwrap();
    let files: Vec<&str> = r.matches.iter().map(|m| m.file.as_str()).collect();
    assert_eq!(files, ["data/src/deep/x.rs"]);
    assert_eq!(
        left(&r),
        [
            ("data/src/deep/z.rs", None, "invalid_utf8"),
            ("data/src/lib.rs", None, "storage_denied"),
        ]
    );
}

#[test]
fn grep_says_truncated_only_when_a_match_was_left_out() {
    let mem = Mem::with(&[("data/a", "x\nx\n"), ("data/b", "x\n")]);
    let most = |max| Asked {
        max_results: Some(max),
        ..asked("x")
    };
    let exact = run(ops::grep(&mem, most(3))).unwrap();
    assert_eq!((exact.matches.len(), exact.truncated), (3, false));
    let cut = run(ops::grep(&mem, most(2))).unwrap();
    assert_eq!((cut.matches.len(), cut.truncated), (2, true));
    let zero = run(ops::grep(&mem, most(0))).unwrap();
    assert_eq!((zero.matches.len(), zero.truncated), (0, true));
}

#[test]
fn tree_draws_as_before() {
    let mem = project();
    let t = run(ops::tree(&mem, None, None)).unwrap();
    assert_eq!(
        t.tree,
        "data/\n\
         ├── README.md\n\
         ├── img\n\
         │   └── logo.png\n\
         └── src\n    \
             ├── deep\n    \
             │   ├── x.rs\n    \
             │   └── y.txt\n    \
             └── lib.rs"
    );
    assert_eq!(t.count, 8);
    let shallow = run(ops::tree(&mem, Some("data/src"), Some(1))).unwrap();
    assert_eq!(
        (shallow.tree.as_str(), shallow.count),
        ("data/src\n├── deep\n└── lib.rs", 2)
    );
    let none = run(ops::tree(&mem, None, Some(0))).unwrap();
    assert_eq!((none.tree.as_str(), none.count), ("data/", 0));
    // A path that is given is taken as it is, an empty one too.
    let empty = run(ops::tree(&mem, Some(""), Some(0))).unwrap();
    assert_eq!((empty.tree.as_str(), empty.count), (".", 0));
}

#[test]
fn tree_fails_on_its_root_and_draws_an_unlistable_subdirectory_empty() {
    let denied = Error::Refused(refusal("storage_denied"));
    let root = project().failing("list", "data/src", denied.clone());
    assert!(shown(run(ops::tree(&root, Some("data/src"), None))).contains("storage_denied"));
    let sub = project().failing("list", "data/src/deep/", denied);
    let t = run(ops::tree(&sub, Some("data/src"), None)).unwrap();
    assert_eq!(
        (t.tree.as_str(), t.count),
        ("data/src\n├── deep\n└── lib.rs", 2)
    );
}

#[test]
fn answers_past_256000_bytes_are_too_large() {
    // A search answer is `{"paths":["n",…],"unfinished":false}`: 30 bytes
    // beside each name's length and 3 of its own, the last comma apart.
    let mem = Mem::default();
    for i in 0..15_056 {
        mem.put(&format!("data/f{i:08}"), b"");
    }
    mem.put(&format!("data/{}", "z".repeat(10)), b"");
    let found = run(ops::search(&mem, None, None)).unwrap();
    let answer = serde_json::json!({ "paths": found.paths, "unfinished": found.unfinished });
    assert_eq!(answer.to_string().len(), MAX_ANSWER_BYTES);
    mem.put(&format!("data/{}", "z".repeat(11)), b"");
    mem.files
        .borrow_mut()
        .remove(&format!("data/{}", "z".repeat(10)));
    assert_eq!(
        shown(run(ops::search(&mem, None, None))),
        format!("Err(Failure::TooLarge({}))", MAX_ANSWER_BYTES + 1)
    );
}

#[test]
fn a_tree_and_a_grep_past_the_bound_are_too_large() {
    let mem = Mem::default();
    for i in 0..20_000 {
        mem.put(&format!("data/f{i:08}"), b"needle\n");
    }
    assert!(shown(run(ops::tree(&mem, None, None))).starts_with("Err(Failure::TooLarge("));
    let all = Asked {
        max_results: Some(20_000),
        ..asked("needle")
    };
    assert!(shown(run(ops::grep(&mem, all))).starts_with("Err(Failure::TooLarge("));
}

/// The matching lines of one file, by number.
fn lines(text: &str, asked: Asked<'_>) -> Vec<u32> {
    let mem = Mem::with(&[("data/f", text)]);
    let found = run(ops::grep(&mem, asked)).unwrap();
    found.matches.iter().map(|m| m.line).collect()
}

#[test]
fn a_pattern_is_one_only_where_grep_is_told_so() {
    let text = "a.c\nabc\nA.C\n";
    assert_eq!(lines(text, asked("a.c")), [1, 3]);
    let plain = Asked {
        regex: Some(false),
        ..asked("a.c")
    };
    assert_eq!(lines(text, plain), [1, 3]);
    assert_eq!(lines(text, asked_by("a.c")), [1, 2, 3]);
    // One line at a time: its own ends, however it ends in the file.
    let text = "one\r\ntwo one\r\none two\r\n";
    assert_eq!(lines(text, asked_by("^one")), [1, 3]);
    assert_eq!(lines(text, asked_by("one$")), [1, 2]);
    assert_eq!(lines(text, asked_by(r"one\s+two")), [3]);
    assert_eq!(lines(text, asked_by(r"^(two|three)\b")), [2]);
}

/// In every language, for a pattern as for plain text.
#[test]
fn case_is_ignored_unless_it_is_to_match() {
    let text = "Ärger 1\närger 2\nПривет\nпривет\n";
    let cased = |of: Asked<'static>| Asked {
        match_case: Some(true),
        ..of
    };
    for of in [asked, asked_by] {
        assert_eq!(lines(text, of("ärger")), [1, 2]);
        assert_eq!(lines(text, of("ПРИВЕТ")), [3, 4]);
        assert_eq!(lines(text, cased(of("ärger"))), [2]);
        assert_eq!(lines(text, cased(of("Привет"))), [3]);
    }
    assert_eq!(lines(text, asked_by(r"^\w+ \d$")), [1, 2]);
}

#[test]
fn a_pattern_that_is_no_valid_one_is_refused_with_what_is_wrong() {
    // Refused before a file is looked for.
    let mem = Mem::default().failing("list", "data/", Error::Uncertain("never asked".into()));
    let long = "a".repeat(MAX_PATTERN_BYTES + 1);
    for (pattern, wrong) in [
        ("(ab", "unclosed group"),
        ("*a", "repetition operator missing expression"),
        (
            "[z-a]",
            "invalid character class range, the start must be <= the end",
        ),
        (
            "(?=a)b",
            "look-around, including look-ahead and look-behind, is not supported",
        ),
        (r"(a)\1", "backreferences are not supported"),
        ("(\nerror: x", "unclosed group"),
        (
            "(a{1000}){1000}",
            "it repeats too much, or too large a part",
        ),
        (&long, "it has 4097 bytes, past 4096"),
    ] {
        let Err(Failure::Refused(problem)) = run(ops::grep(&mem, asked_by(pattern))) else {
            panic!("{pattern} was taken");
        };
        assert_eq!(problem.reason, "invalid_pattern");
        let want = format!("The pattern is no regular expression that grep takes: {wrong}.");
        assert_eq!(problem.message, want);
    }
    // The same as plain text is only text.
    assert_eq!(lines("f(ab)\n", asked("(ab")), [1]);
}

/// Patterns that take an engine which goes back longer than anybody waits,
/// against a line made for them.
#[test]
fn no_pattern_keeps_a_search_busy() {
    let line = "a".repeat(20_000);
    let of = Instant::now();
    for pattern in ["(a+)+$b", "(a|a)*b", "(.*a){12}b", "(a*)*c"] {
        let mem = Mem::with(&[("data/f", &line)]);
        let found = run(ops::grep(&mem, asked_by(pattern))).unwrap();
        assert!(found.matches.is_empty() && !found.unfinished, "{pattern}");
    }
    // Many names, and patterns that are as large as a call may be: some that
    // fit none from early on, and some that fit all of them to the end.
    let mem = Mem::default();
    for i in 0..200 {
        mem.put(&format!("data/{i:04}{}", "a".repeat(236)), b"");
    }
    for stars in [
        "x".repeat(200_000),
        "?".repeat(200_000),
        "*".repeat(200_000),
        "**/".repeat(60_000),
        "*?".repeat(100_000),
        format!("{}b", "*a".repeat(200)),
    ] {
        let found = run(ops::search(&mem, Some(&stars), None)).unwrap();
        let all = stars.trim_matches(['*', '/']).is_empty();
        assert_eq!(found.paths.len(), if all { 200 } else { 0 });
        let include = Asked {
            include: Some(&stars),
            ..asked("x")
        };
        assert!(run(ops::grep(&mem, include)).unwrap().matches.is_empty());
    }
    assert!(of.elapsed().as_secs() < 60, "{:?}", of.elapsed());
}

/// The larger a pattern, the shorter the lines it is held against: one that is
/// too long is named and left out, and the others are searched.
#[test]
fn a_line_too_long_for_its_pattern_is_left_out_and_named() {
    let long = "a".repeat(100_000);
    let mem = Mem::with(&[("data/f", &format!("{long}b\nab\n")), ("data/g", "ab\n")]);
    let found = run(ops::grep(&mem, asked_by("(a?){1300}b"))).unwrap();
    let places: Vec<_> = found.matches.iter().map(|m| (&*m.file, m.line)).collect();
    assert_eq!(places, [("data/f", 2), ("data/g", 1)]);
    assert_eq!(left(&found), [("data/f", Some(1), "line_too_long")]);
    assert!(found.unfinished && !found.truncated);
    // A pattern as people write them, and plain text, take a line of any length.
    let mem = Mem::with(&[("data/f", &"a".repeat(1_500_000))]);
    for of in [asked_by(r"\d+$"), asked("a7")] {
        let found = run(ops::grep(&mem, of)).unwrap();
        assert!(found.matches.is_empty() && !found.unfinished);
    }
    // The first of many are named.
    let mem = Mem::with(&[("data/f", &format!("{long}\n").repeat(30))]);
    let found = run(ops::grep(&mem, asked_by("(a?){1300}b"))).unwrap();
    assert_eq!((found.left_out.len(), found.unfinished), (20, true));
}

/// It answers with what it has some time before its run is ended, and says that
/// this is not everything.
#[test]
fn a_search_whose_time_is_over_says_that_it_is_unfinished() {
    let files: Vec<_> = (0..10).map(|i| format!("data/{i}/f")).collect();
    let files: Vec<_> = files.iter().map(|path| (&**path, "x\nx\n")).collect();
    let after = |each| Mem {
        each,
        ..Mem::with(&files)
    };
    let mem = after(SEARCH_TIME / 8);
    let found = run(ops::grep(&mem, asked("x"))).unwrap();
    assert_eq!((found.matches.len(), mem.reads.get()), (6, 3));
    assert!(found.unfinished && !found.truncated && found.left_out.is_empty());
    // One that comes through in time says so, and one that is cut says that.
    let mem = after(SEARCH_TIME / 22);
    let found = run(ops::grep(&mem, asked("x"))).unwrap();
    assert_eq!((found.matches.len(), found.unfinished), (20, false));
    let cut = Asked {
        max_results: Some(3),
        ..asked("x")
    };
    let mem = after(Duration::ZERO);
    let found = run(ops::grep(&mem, cut)).unwrap();
    assert!(found.truncated && !found.unfinished);
}

/// A search by name ends as well, also where no name matches and each takes
/// long to be told apart.
#[test]
fn a_search_by_name_whose_time_is_over_says_that_it_is_unfinished() {
    let files: Vec<_> = (0..10)
        .map(|i| format!("data/{i}/f{}", "a".repeat(200)))
        .collect();
    let files: Vec<_> = files.iter().map(|path| (&**path, "")).collect();
    let nearly = format!("**/f{}b", "*a".repeat(200));
    for (pattern, each, found, unfinished, lists) in [
        ("**/f*", 8, 6, true, 8),
        (&*nearly, 8, 0, true, 8),
        ("**/f*", 22, 10, false, 11),
        (&*nearly, 22, 0, false, 11),
    ] {
        let mem = Mem {
            each: SEARCH_TIME / each,
            ..Mem::with(&files)
        };
        let answer = run(ops::search(&mem, Some(pattern), None)).unwrap();
        assert_eq!((answer.paths.len(), answer.unfinished), (found, unfinished));
        assert_eq!(mem.lists.get(), lists);
    }
}

/// What was left out of a search: the file, the line and the reason.
fn left(found: &Matches) -> Vec<(&str, Option<u32>, &str)> {
    let left = found.left_out.iter();
    left.map(|it| (&*it.file, it.line, &*it.reason)).collect()
}

/// A file that could not be read is not one without a match.
#[test]
fn a_file_that_could_not_be_read_is_named_with_the_reason() {
    let mem = Mem::with(&[("data/a.log", "x"), ("data/b", "x"), ("data/c", "x")]);
    mem.put("data/d.doc", &[0xff, b'x']);
    mem.put("data/e.png", &[0xff, b'x']);
    let mem = mem
        .failing(
            "read",
            "data/a.log",
            Error::Refused(refusal("response_too_large")),
        )
        .failing("read", "data/b", Error::Refused(refusal("line_denied")))
        .failing("read", "data/c", Error::Uncertain("read c".into()));
    let found = run(ops::grep(&mem, asked("x"))).unwrap();
    assert!(found.matches.is_empty() && found.unfinished && !found.truncated);
    assert_eq!(
        left(&found),
        [
            ("data/a.log", None, "response_too_large"),
            ("data/b", None, "line_denied"),
            ("data/c", None, "uncertain"),
            ("data/d.doc", None, "invalid_utf8"),
        ]
    );
    // The others are searched, and of many the first are named.
    let mut mem = Mem::with(&[("data/z", "x")]);
    for i in 0..30 {
        let path = format!("data/{i:02}");
        mem.put(&path, b"x");
        mem = mem.failing("read", &path, Error::Failed(refusal("storage_error")));
    }
    let found = run(ops::grep(&mem, asked("x"))).unwrap();
    assert_eq!((found.matches.len(), found.left_out.len()), (1, 20));
}

/// Where a match stands counts as what it says does, so an answer is known to
/// be too large before the next folder is asked for.
#[test]
fn the_path_of_each_match_counts() {
    let path = format!("data/a/{}", "p".repeat(232));
    let refused = Error::Refused(refusal("storage_denied"));
    let mem = Mem::with(&[(&path, &"a\n".repeat(1_200)), ("data/z/f", "a")]);
    let mem = mem.failing("list", "data/z/", refused);
    let all = Asked {
        max_results: Some(u32::MAX),
        context_lines: Some(0),
        ..asked("a")
    };
    let found = shown(run(ops::grep(&mem, all)));
    assert!(found.starts_with("Err(Failure::TooLarge("), "{found}");
    let mem = Mem::default();
    for i in 0..1_200 {
        mem.put(&format!("data/a/{i:04}{}", "p".repeat(230)), b"");
    }
    mem.put("data/z/f", b"");
    let mem = mem.failing("list", "data/z/", Error::Refused(refusal("storage_denied")));
    let found = shown(run(ops::search(&mem, None, None)));
    assert!(found.starts_with("Err(Failure::TooLarge("), "{found}");
}

/// Every line of it is a match and stands around the others: what is asked for
/// is many times the file, and is given up once it is past what an answer has.
#[test]
fn an_answer_that_grows_too_large_is_given_up_on_the_way() {
    let mem = Mem::with(&[("data/f", &"a\n".repeat(50_000))]);
    let all = Asked {
        max_results: Some(u32::MAX),
        context_lines: Some(u32::MAX),
        ..asked("a")
    };
    let Err(Failure::TooLarge(bytes)) = run(ops::grep(&mem, all)) else {
        panic!("not too large");
    };
    // The first match with its lines is past it already.
    let most = MAX_ANSWER_BYTES as u64;
    assert!((most + 1..most + 100).contains(&bytes), "{bytes}");
}

#[test]
fn glob_matches_as_before() {
    for (pattern, path, want) in [
        ("**/*", "a/b/c", true),
        ("*.rs", "lib.rs", true),
        ("*.rs", "src/lib.rs", false),
        ("src/**/*.rs", "src/lib.rs", true),
        ("src/**/*.rs", "src/a/b/lib.rs", true),
        ("?.txt", "a.txt", true),
        ("?.txt", "ab.txt", false),
        ("a/**", "a/b/c", true),
        ("a/**", "a", false),
        ("*", "a/b", false),
        ("a*c", "abbc", true),
        ("a?c", "a/c", false),
        ("**/a?*.md", "x/y/ab.md", true),
        ("**.md", "x/y.md", true),
        ("", "a", false),
        ("a", "ab", false),
    ] {
        assert_eq!(ops::glob_match(pattern, path), want, "{pattern} {path}");
    }
}
