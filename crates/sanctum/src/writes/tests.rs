// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::*;

const OTHER: &str = "not text";

/// Its parts as a person reads them, each line with what becomes of it, and what
/// is said beside them.
fn read(writes: &Writes) -> (Vec<String>, String) {
    let mut all = Vec::new();
    for part in &writes.parts {
        let sign = match part.is {
            Is::New => "+",
            Is::Gone => "-",
            Is::Same => " ",
            Is::LeftOut => "=",
        };
        all.extend(part.text.split('\n').map(|line| format!("{sign}{line}")));
    }
    (all, writes.beside.clone().unwrap_or_default())
}

fn over(old: &str, new: &str) -> (Vec<String>, String) {
    let writes = Writes::all(new.as_bytes(), There::Bytes(old.as_bytes()), OTHER);
    holds(&writes);
    read(&writes)
}

fn alone(new: &str) -> (Vec<String>, String) {
    let writes = Writes::all(new.as_bytes(), There::Nothing, OTHER);
    holds(&writes);
    read(&writes)
}

/// The most bytes that the text of one part alone is written in.
const ONE: usize = MAX_BYTES - BESIDE - AROUND_A_PART;

/// Whatever it is of, it is in the bounds of the wire, and is read there as it was.
fn holds(writes: &Writes) {
    let wire = writes.wire().expect("it is a document");
    assert!(wire.bytes() <= MAX_BYTES, "{}", wire.bytes());
    assert!(writes.parts.len() <= MAX_PARTS);
    let beside = writes.beside.as_ref().map(|it| it.chars().count());
    assert!(beside.is_none_or(|chars| (1..=600).contains(&chars)));
    assert!(!writes.parts.is_empty() || beside.is_some());
    let text = serde_json::to_string(&wire).unwrap();
    assert!(serde_json::from_str::<Writes>(&text).unwrap() == *writes);
}

fn split(text: &str) -> impl Iterator<Item = &str> {
    let all = (!text.is_empty()).then(|| text.strip_suffix('\n').unwrap_or(text).split('\n'));
    all.into_iter().flatten()
}

/// What the new text is, by what is shown of it: the lines that stay and those
/// that come, where none is left out.
fn left_by(shown: &[String]) -> Vec<&str> {
    let stays = shown.iter().filter(|line| !line.starts_with('-'));
    stays.map(|line| &line[1..]).collect()
}

#[test]
fn a_new_file_is_shown_as_it_is() {
    let (shown, beside) = alone("# Notes\n\n  indented\tby a tab \nlast\n");
    assert_eq!(shown, ["+# Notes", "+", "+  indented\tby a tab ", "+last"]);
    assert_eq!(beside, "");
    assert_eq!(alone(""), (vec![], "The file is empty.".to_owned()));
    // What looks like markup is the letters it has.
    assert_eq!(alone("<b>\\u{41}</b>").0, ["+<b>\\\\u{41}</b>"]);
}

#[test]
fn of_a_file_that_is_there_what_changes_is_shown() {
    let old: String = (1..=40).map(|n| format!("line {n}\n")).collect();
    let new = old.replace("line 20\n", "line twenty\nand one more\n");
    let (shown, beside) = over(&old, &new);
    assert_eq!(
        shown,
        [
            "=16 unchanged lines",
            " line 17",
            " line 18",
            " line 19",
            "-line 20",
            "+line twenty",
            "+and one more",
            " line 21",
            " line 22",
            " line 23",
            "=17 unchanged lines",
        ]
    );
    assert_eq!(beside, "");
    // Emptied, all of it goes, and that is said too.
    let (shown, beside) = over("one\n", "");
    assert_eq!(
        (shown, &*beside),
        (vec!["-one".to_owned()], "The file is emptied.")
    );
}

#[test]
fn what_is_added_stands_behind_the_last_lines_there() {
    let there = There::Bytes(b"1\n2\n3\n4\n5\n");
    let (shown, beside) = read(&Writes::behind(b"6\n", there, OTHER));
    assert_eq!(shown, ["=2 unchanged lines", " 3", " 4", " 5", "+6"]);
    assert_eq!(beside, "");
    // On a line that is not ended it goes on from that one.
    let (shown, beside) = read(&Writes::behind(b" more\n", There::Bytes(b"one"), OTHER));
    assert_eq!(shown, [" one", "+ more"]);
    assert_eq!(beside, "It continues the last line of the file.");
    for there in [
        There::Nothing,
        There::TooLarge,
        There::Unread,
        There::Bytes(b"\0"),
    ] {
        assert_eq!(read(&Writes::behind(b"6\n", there, OTHER)).0, ["+6"]);
    }
}

#[test]
fn what_nobody_would_see_is_said_and_stands_as_its_code() {
    let (shown, beside) = alone("pay\u{202e}eve\u{200b}\n");
    assert_eq!(shown, ["+pay\\u{202e}eve\\u{200b}"]);
    assert_eq!(
        beside,
        "2 characters here are invisible. Their codes are shown instead."
    );
    let (_, beside) = alone("a\u{a0}b");
    assert_eq!(
        beside,
        "1 character here is invisible. Its code is shown instead."
    );
    // A letter that is put together from two looks as the one that is not.
    let (_, beside) = alone("e\u{301}");
    assert_eq!(
        beside,
        "Some letters here are stored in an unusual form, which looks the same."
    );
    // How a line ends is not seen, and none of it reads as a change.
    let (shown, beside) = over("a\nb\n", "a\r\nb\r\n");
    assert_eq!(shown, [" a", " b"].map(|_| String::new())[..0]);
    assert_eq!(beside, "Its line endings change to those of Windows.");
    let (shown, beside) = over("a\nb\n", "a\nb");
    assert!(shown.is_empty());
    assert_eq!(beside, "The line break at its end is removed.");
    assert_eq!(alone("a\r\n").1, "It uses Windows line endings.");
    // One that ends so among others that do not is a character like any.
    assert_eq!(alone("a\r\nb\n").0, ["+a\\u{d}", "+b"]);
}

#[test]
fn what_is_no_text_is_said_and_not_shown() {
    for bytes in [&b"\xff\xd8\xff"[..], b"a\0b"] {
        let writes = Writes::all(bytes, There::Bytes(b"a text\n"), "a picture of 3 by 4");
        holds(&writes);
        let says = "What is written is a picture of 3 by 4. It is not shown here.";
        assert_eq!(read(&writes), (vec![], says.to_owned()));
        assert_eq!(
            read(&Writes::behind(
                bytes,
                There::Nothing,
                "a picture of 3 by 4"
            )),
            (vec![], says.to_owned())
        );
    }
    let writes = Writes::all(b"new\n", There::Bytes(b"\0"), OTHER);
    let says = "The file there now is not text, so it is not shown.";
    assert_eq!(read(&writes), (vec!["+new".to_owned()], says.to_owned()));
    let writes = Writes::all(b"new\n", There::Unread, OTHER);
    let says = "The file there now could not be read, so it is not shown.";
    assert_eq!(read(&writes), (vec!["+new".to_owned()], says.to_owned()));
    let writes = Writes::all(b"new\n", There::TooLarge, OTHER);
    let says = "The file there now is too large to compare, so it is not shown.";
    assert_eq!(read(&writes), (vec!["+new".to_owned()], says.to_owned()));
}

#[test]
fn what_there_is_no_room_for_is_counted() {
    // In one line, and in many.
    let long = "é".repeat(ONE / 2 + 7);
    let (shown, beside) = alone(&long);
    assert_eq!(shown[0].chars().count(), ONE / 2 + 1);
    assert_eq!(beside, "7 more characters are not shown here.");
    let (_, beside) = alone(&"a".repeat(ONE + 1));
    assert_eq!(beside, "1 more character is not shown here.");

    let many: String = (0..30_000).map(|n| format!("{n}\n")).collect();
    let (shown, beside) = alone(&many);
    let left: usize = (shown.len()..30_000).map(|n| n.to_string().len() + 1).sum();
    let cut = (shown.len() - 1).to_string().len() + 1 - shown.last().unwrap().len();
    let says = format!(
        "{} more characters are not shown here.",
        grouped(left + cut)
    );
    assert_eq!(beside, says);

    // A line with nothing in it takes room as any does.
    let (shown, beside) = alone(&"\n".repeat(100_000));
    assert_eq!(shown.len(), ONE / 2 + 1);
    let says = format!(
        "{} more characters are not shown here.",
        grouped(99_999 - ONE / 2)
    );
    assert_eq!(beside, says);

    // What is written goes before what it replaces, where there is no room for both.
    let only = "Only the new text is shown. There is no room here for the old one too.";
    let old: String = (0..5_000).map(|n| format!("old {n}\n")).collect();
    let new: String = (0..5_000).map(|n| format!("new {n}\n")).collect();
    let (shown, beside) = over(&old, &new);
    assert!(shown.iter().all(|line| line.starts_with('+')));
    assert_eq!(left_by(&shown), split(&new).collect::<Vec<_>>());
    assert_eq!(beside, only);
    // So many changes that stand apart are more parts than a card has.
    let spaced = |what: &str| -> String {
        (0..450)
            .map(|n| format!("same {n}\n{what} {n}\n"))
            .collect()
    };
    let (shown, beside) = over(&spaced("old"), &spaced("new"));
    assert_eq!((shown.len(), &*beside), (900, only));

    // Where neither has it, what changes stands there as far as there is, and not
    // what stays.
    let stays: String = (0..9_000).map(|n| format!("same {n}\n")).collect();
    let (shown, beside) = over(
        &format!("{stays}{old}"),
        &format!("{stays}{}", new.repeat(3)),
    );
    let begins = [
        "=8,997 unchanged lines",
        " same 8997",
        " same 8998",
        " same 8999",
        "-old 0",
    ];
    assert_eq!(shown[..5], begins);
    assert!(shown[shown.len() - 2].starts_with("+new "));
    assert!(beside.ends_with(" more characters of what changes are not shown here."));
}

#[test]
fn whatever_changes_the_lines_that_stay_and_come_are_the_text() {
    // By no more than four lines each, every pair of texts of three words.
    let texts = || {
        (0..=4_u32).flat_map(|lines| {
            (0..3_u32.pow(lines)).map(move |mut drawn| {
                let each = (0..lines).map(|_| {
                    let word = ["a\n", "b\n", "\n"][(drawn % 3) as usize];
                    drawn /= 3;
                    word
                });
                each.collect::<String>()
            })
        })
    };
    for old in texts() {
        for new in texts() {
            let (shown, beside) = over(&old, &new);
            if old == new {
                let says = ["The file is empty.", "Nothing in the file changes."];
                assert_eq!(beside, says[usize::from(!new.is_empty())]);
                assert!(shown.is_empty());
                continue;
            }
            assert_eq!(
                left_by(&shown),
                split(&new).collect::<Vec<_>>(),
                "{old:?} {new:?}"
            );
            let was = shown.iter().filter(|line| !line.starts_with('+'));
            let was: Vec<&str> = was.map(|line| &line[1..]).collect();
            assert_eq!(was, split(&old).collect::<Vec<_>>(), "{old:?} {new:?}");
        }
    }
}

/// What is spelled out takes more than it has, and none of that is cut in two.
#[test]
fn a_line_is_cut_between_what_is_spelled_out() {
    // Each of them takes nine bytes, and a character before them one.
    let codes = ONE / 9;
    let fills = "a".repeat(ONE % 9);
    let over = "a".repeat(ONE % 9 + 1);
    for (ahead, whole, many) in [
        (&*fills, codes, codes + 5),
        (&*over, codes - 1, codes + 5),
        ("", codes, MAX_BYTES),
    ] {
        let text = format!("{ahead}{}", "\u{200b}".repeat(many));
        let (shown, beside) = alone(&text);
        assert!(shown == [format!("+{ahead}{}", "\\u{200b}".repeat(whole))]);
        let says = format!(
            "{} more characters are not shown here. \
             {} characters here are invisible. Their codes are shown instead.",
            grouped(many - whole),
            grouped(whole)
        );
        assert_eq!(beside, says);
    }
}

/// Two lines that read alike are said to be two, and why.
#[test]
fn a_line_that_changes_in_its_spaces_alone_is_said_to() {
    let says = "Some lines change only in their spaces or tabs.";
    for (was, is) in [("a b", "a b  "), ("\ta b", "    a b"), ("a b", "a  b")] {
        let (shown, beside) = over(&format!("{was}\nc\n"), &format!("{is}\nc\n"));
        let all = [format!("-{was}"), format!("+{is}"), " c".to_owned()];
        assert_eq!((shown, &*beside), (all.to_vec(), says));
    }
    assert_eq!(over("a b\n\n", "a c\n \n").1, "");
}

/// So is that there was no room for all that stays beside what changes.
#[test]
fn what_stays_is_not_cut_in_silence() {
    let long = "a".repeat(MAX_BYTES);
    let (shown, beside) = over(&format!("old\n{long}\n"), &format!("new\n{long}\n"));
    assert_eq!(shown[..2], ["-old", "+new"]);
    assert_eq!(beside, "Not all of the unchanged text around it is shown.");
}

/// What is said of its characters is of those on the card.
#[test]
fn nothing_is_said_of_what_stays_out_of_sight() {
    let old = format!("\u{200b}\ne\u{301}\n{}last\n", "same\n".repeat(9));
    let (shown, beside) = over(&old, &old.replace("last", "new"));
    assert_eq!(shown[0], "=8 unchanged lines");
    assert_eq!(beside, "");
    let (_, beside) = over(&old, &old.replacen("\u{200b}", "", 1));
    assert!(beside.starts_with("1 character here is invisible."));
    assert!(beside.ends_with("in an unusual form, which looks the same."));
}

#[test]
fn nothing_of_it_is_in_its_debug_text() {
    let writes = Writes::all(b"a secret thing", There::Nothing, OTHER);
    assert_eq!(format!("{writes:?}"), "1 parts of a text");
}
