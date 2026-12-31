// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::future::Future;
use std::pin::pin;
use std::task::{Context, Poll, Waker};

use crate::Storage;
use crate::cyfr::host::types::{Error, Refusal};
use crate::exports::api::{EditAction, Failure, LineEdit};
use crate::ops::{self, MAX_ANSWER_BYTES};

/// The store's futures are ready at once, so one poll answers.
fn run<F: Future>(f: F) -> F::Output {
    match pin!(f).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(v) => v,
        Poll::Pending => panic!("a store future was pending"),
    }
}

/// Files by path; a directory is any prefix ending in `/`. `fail` answers
/// an operation on a path with an error instead.
#[derive(Default)]
struct Mem {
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
        self.files
            .borrow()
            .get(path)
            .cloned()
            .ok_or_else(|| not_found(path))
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
    /// An empty path is in no folder the manifest names, so the home refuses it.
    async fn list(&self, prefix: &str) -> Result<Vec<String>, Error> {
        self.check("list", prefix)?;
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
fn edits_with_one_start_apply_in_the_order_given() {
    let mem = Mem::with(&[("f", "A\nB")]);
    let edits = vec![
        edit(Some(EditAction::Insert), Some(1), None, Some("first")),
        edit(Some(EditAction::Insert), Some(1), None, Some("second")),
    ];
    run(ops::edit(&mem, "f", edits)).unwrap();
    // Each insert goes after line 1 as it stands, so the later one lands
    // above the earlier.
    assert_eq!(mem.text("f"), "A\nsecond\nfirst\nB");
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
    let mem = Mem::with(&[("f", "A\n")]).failing("write", "f", Error::Uncertain("write f".into()));
    assert_eq!(
        shown(run(ops::edit(
            &mem,
            "f",
            vec![edit(None, None, None, Some("B"))]
        ))),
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
        run(ops::search(&mem, None, None)).unwrap(),
        [
            "data/README.md",
            "data/img/logo.png",
            "data/src/deep/x.rs",
            "data/src/deep/y.txt",
            "data/src/lib.rs"
        ]
    );
    assert_eq!(
        run(ops::search(&mem, Some("**/*.rs"), None)).unwrap(),
        ["data/src/deep/x.rs", "data/src/lib.rs"]
    );
    assert_eq!(
        run(ops::search(&mem, Some("*.rs"), Some("data/src"))).unwrap(),
        ["data/src/lib.rs"]
    );
    assert_eq!(
        run(ops::search(&mem, Some("deep/?.rs"), Some("data/src/"))).unwrap(),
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
    assert!(shown(run(ops::grep(&mem, "x", None, None, None, None))).contains("storage_denied"));
}

#[test]
fn grep_finds_lines_case_blind_with_context() {
    let mem = project();
    let r = run(ops::grep(&mem, "todo", None, None, None, None)).unwrap();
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
    let none = run(ops::grep(&mem, "todo", None, None, None, Some(0))).unwrap();
    assert!(none.matches[0].context.is_empty());
}

#[test]
fn grep_narrows_by_path_and_include_and_skips_unreadable_files() {
    let mem = project().failing(
        "read",
        "data/src/lib.rs",
        Error::Refused(refusal("storage_denied")),
    );
    mem.put("data/src/deep/z.rs", &[0xff, b'T', b'O', b'D', b'O']);
    let r = run(ops::grep(
        &mem,
        "TODO",
        Some("data/src"),
        Some("*.rs"),
        None,
        None,
    ))
    .unwrap();
    let files: Vec<&str> = r.matches.iter().map(|m| m.file.as_str()).collect();
    assert_eq!(files, ["data/src/deep/x.rs"]);
}

#[test]
fn grep_says_truncated_only_when_a_match_was_left_out() {
    let mem = Mem::with(&[("data/a", "x\nx\n"), ("data/b", "x\n")]);
    let exact = run(ops::grep(&mem, "x", None, None, Some(3), None)).unwrap();
    assert_eq!((exact.matches.len(), exact.truncated), (3, false));
    let cut = run(ops::grep(&mem, "x", None, None, Some(2), None)).unwrap();
    assert_eq!((cut.matches.len(), cut.truncated), (2, true));
    let zero = run(ops::grep(&mem, "x", None, None, Some(0), None)).unwrap();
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
    // A search answer is `["n",…]`: 1 byte plus each name's length and 3.
    // 15,058 names of 14 bytes and one of 10 make 256,000 exactly.
    let mem = Mem::default();
    for i in 0..15_058 {
        mem.put(&format!("data/f{i:08}"), b"");
    }
    mem.put("data/zzzzz", b"");
    let names = run(ops::search(&mem, None, None)).unwrap();
    assert_eq!(
        serde_json::to_string(&names).unwrap().len(),
        MAX_ANSWER_BYTES
    );
    mem.files.borrow_mut().remove("data/zzzzz");
    mem.put("data/zzzzzz", b"");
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
    assert!(
        shown(run(ops::grep(
            &mem,
            "needle",
            None,
            None,
            Some(20_000),
            None
        )))
        .starts_with("Err(Failure::TooLarge(")
    );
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
    ] {
        assert_eq!(ops::glob_match(pattern, path), want, "{pattern} {path}");
    }
}
