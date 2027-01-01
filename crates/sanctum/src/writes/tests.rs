// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::*;

const OTHER: &str = "not text";
const OPEN: &str = "There is no line break at its end.";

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
    assert!(beside.is_none_or(|chars| (1..=MAX_BESIDE).contains(&chars)));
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
    // Whether its last line is ended is seen in none of it, and is said.
    let (shown, beside) = alone("# Notes\n\n  indented\tby a tab \nlast");
    assert_eq!((shown.len(), &*beside), (4, OPEN));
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

/// What is added is shown, and nothing of what it goes behind: that may be another by
/// then, and its person is told so.
#[test]
fn of_what_is_added_nothing_before_it_is_shown() {
    let added = |bytes: &[u8]| {
        let writes = Writes::added(bytes, OTHER);
        holds(&writes);
        read(&writes)
    };
    let says = "Added at the end of the file, whatever it holds by then.";
    let all = vec!["+6".to_owned(), "+7".to_owned()];
    assert_eq!(added(b"6\n7\n"), (all.clone(), says.to_owned()));
    assert_eq!(added(b"6\n7"), (all, format!("{says} {OPEN}")));
    let other = "What is added is not text. It is not shown here.";
    assert_eq!(added(b"\0"), (vec![], format!("{says} {other}")));
    // It says nothing of whether there is anything in the file.
    let nothing = "Nothing is added to the file.";
    assert_eq!(added(b""), (vec![], nothing.to_owned()));
}

#[test]
fn what_nobody_would_see_is_said_and_stands_as_its_code() {
    let (shown, beside) = alone("pay\u{202e}eve\u{200b}\n");
    assert_eq!(shown, ["+pay\\u{202e}eve\\u{200b}"]);
    assert_eq!(
        beside,
        "2 characters here are invisible. Their codes are shown instead."
    );
    let (_, beside) = alone("a\u{a0}b\n");
    assert_eq!(
        beside,
        "1 character here is invisible. Its code is shown instead."
    );
    // A letter that is put together from two looks as the one that is not.
    let (_, beside) = alone("e\u{301}\n");
    assert_eq!(
        beside,
        "Some letters here are stored in an unusual form, which looks the same."
    );
    // How a line ends is not seen, and none of it reads as a change.
    let (shown, beside) = over("a\nb\n", "a\r\nb\r\n");
    assert!(shown.is_empty());
    assert_eq!(beside, "Its line endings change to those of Windows.");
    let removed = "The line break at its end is removed.";
    for (old, new, says) in [
        ("a\nb\n", "a\nb", removed),
        ("a\nb", "a\nb\n", "A line break is added at its end."),
        (
            "a\nb",
            "a\nb",
            "Nothing in the file changes. There is no line break at its end.",
        ),
        // Of one line alone its end says nothing of how lines end there.
        ("a\r\n", "a", removed),
        (
            "a",
            "a\r\n",
            "It uses Windows line endings. A line break is added at its end.",
        ),
        (
            "a\r\nb\r\n",
            "a\nb",
            "Its line endings change from those of Windows. The line break at its end is removed.",
        ),
    ] {
        assert_eq!(over(old, new), (vec![], says.to_owned()), "{old:?} {new:?}");
    }
    assert_eq!(over("a\n", "b").1, removed);
    assert_eq!(alone("a\r\n").1, "It uses Windows line endings.");
    // One that ends so among others that do not is a character like any.
    assert_eq!(alone("a\r\nb\n").0, ["+a\\u{d}", "+b"]);
}

#[test]
fn what_is_no_text_is_said_and_not_shown() {
    let over = |bytes: &[u8], there| {
        let writes = Writes::all(bytes, there, "a picture of 3 by 4");
        holds(&writes);
        read(&writes)
    };
    for bytes in [&b"\xff\xd8\xff"[..], b"a\0b"] {
        let says = "What is written is a picture of 3 by 4. It is not shown here.";
        for there in [There::Nothing, There::Bytes(b"")] {
            assert_eq!(over(bytes, there), (vec![], says.to_owned()));
        }
        // How much of what could be read goes is said.
        for (was, goes) in [
            (&b"a t\xc3\xa9xt\r\n"[..], "7 characters"),
            (b"a", "1 character"),
        ] {
            let goes = format!("{says} It replaces a text of {goes}, which is not shown either.");
            assert_eq!(over(bytes, There::Bytes(was)), (vec![], goes));
        }
    }
}

/// Where nothing is compared, it is said why, of the side that it is so of, whatever
/// is written there.
#[test]
fn why_nothing_is_compared_is_said_of_what_it_is_so_of() {
    for (there, why) in [
        (There::Bytes(b"\0"), "is not text"),
        (There::TooLarge, "is too large to be compared"),
        (There::Unread, "could not be read"),
        (There::Changes, "keeps changing"),
    ] {
        let why = format!("The file there now {why}, so it is not shown.");
        for (bytes, shown, says) in [
            (&b"new\n"[..], vec!["+new".to_owned()], why.clone()),
            (
                b"\0",
                vec![],
                format!("What is written is not text. It is not shown here. {why}"),
            ),
        ] {
            let writes = Writes::all(bytes, there, OTHER);
            holds(&writes);
            assert_eq!(read(&writes), (shown, says));
        }
    }
    let new = "n".repeat(MAX_COMPARED + 1);
    let (shown, beside) = over("short\n", &new);
    assert!(shown == [format!("+{}", "n".repeat(ONE))]);
    let says = format!(
        "The new text is too large to be compared with the file there now. \
         {} more characters of the new text are not shown here. \
         6 more characters of the old text are not shown here. \
         The line break at its end is removed.",
        grouped(MAX_COMPARED + 1 - ONE)
    );
    assert_eq!(beside, says);
}

#[test]
fn what_there_is_no_room_for_is_counted() {
    // In one line, and in many.
    let long = "é".repeat(ONE / 2 + 7);
    let (shown, beside) = alone(&long);
    assert_eq!(shown[0].chars().count(), ONE / 2 + 1);
    let says = format!("7 more characters are not shown here. {OPEN}");
    assert_eq!(beside, says);
    let (_, beside) = alone(&"a".repeat(ONE + 1));
    assert_eq!(
        beside,
        format!("1 more character is not shown here. {OPEN}")
    );

    // What is there and what is counted are together all of it, whether its last
    // line is ended or not.
    let many: String = (0..30_000).map(|n| format!("{n}\n")).collect();
    let blank = "\n".repeat(100_000);
    let just = |more: usize| format!("{}\n", "a".repeat(ONE + more));
    for text in [
        &*many,
        &blank,
        &just(0),
        &just(1),
        &format!("{}b\n", just(0)),
    ] {
        for text in [text, text.strip_suffix('\n').unwrap()] {
            let (shown, beside) = alone(text);
            let (last, whole) = shown.split_last().unwrap();
            let there: usize = whole.iter().map(|line| line.chars().count()).sum();
            let is_whole = text.split('\n').nth(whole.len()) == Some(&last[1..]);
            let there = there + last.chars().count() - 1;
            let all = text.chars().count();
            let ends = usize::from(is_whole && there < all);
            let says = match all - there - ends {
                0 => String::new(),
                1 => "1 more character is not shown here.".to_owned(),
                more => format!("{} more characters are not shown here.", grouped(more)),
            };
            let open = if text.ends_with('\n') { "" } else { OPEN };
            assert_eq!(beside, format!("{says} {open}").trim());
        }
    }

    // Where there is no room for both, what is written goes before what it replaces.
    let old: String = (0..5_000).map(|n| format!("old {n}\n")).collect();
    let new: String = (0..5_000).map(|n| format!("new {n}\n")).collect();
    let (shown, beside) = over(&old, &new);
    let (comes, goes) = shown.split_at(5_000);
    assert!(comes.iter().all(|line| line.starts_with("+new ")));
    assert!(
        goes.len() > 1_000
            && goes[..goes.len() - 1]
                .iter()
                .all(|it| it.starts_with("-old "))
    );
    assert!(beside.ends_with(" more characters of the old text are not shown here."));
    assert!(!beside.contains("new text"));
    // So many changes that stand apart are more parts than a card has: they are one.
    let spaced = |what: &str| -> String {
        (0..450)
            .map(|n| format!("same {n}\n{what} {n}\n"))
            .collect()
    };
    let (shown, beside) = over(&spaced("old"), &spaced("new"));
    assert_eq!(shown[..3], [" same 0", "+new 0", "+same 1"]);
    assert_eq!((shown.len(), &*beside), (1 + 899 + 899, ""));

    // Where what is new has no room alone, it has all there is, and both are counted.
    let stays: String = (0..9_000).map(|n| format!("same {n}\n")).collect();
    for (old, new) in [
        (format!("{stays}{old}"), format!("{stays}{}", new.repeat(3))),
        ("old ".repeat(20_000), "new ".repeat(20_000)),
    ] {
        let (shown, beside) = over(&old, &new);
        assert!(shown.iter().any(|line| line.starts_with("+new ")));
        assert!(!shown.iter().any(|line| line.starts_with('-')));
        let [of_new, of_old] = [" of the new text", " of the old text"]
            .map(|of| format!(" more characters{of} are not shown here."));
        assert!(
            beside.contains(&of_new) && beside.contains(&of_old),
            "{beside}"
        );
    }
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
    // Each as it is, and without what ends its last line.
    let texts = || {
        let open = texts().filter_map(|text| text.strip_suffix('\n').map(str::to_owned));
        texts().chain(open.filter(|text| !text.is_empty() && !text.ends_with('\n')))
    };
    for old in texts() {
        for new in texts() {
            let (shown, beside) = over(&old, &new);
            let is_open = !new.is_empty() && !new.ends_with('\n');
            let removed = "The line break at its end is removed.";
            assert_eq!(beside.contains(OPEN) || beside.contains(removed), is_open);
            if old.trim_end_matches('\n') == new.trim_end_matches('\n') && shown.is_empty() {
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
        assert_eq!(beside, format!("{says} {OPEN}"));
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

/// What changes comes before what surrounds it: of the lines that stay, one that has no
/// room beside all of that is folded to its count, wherever it stands.
#[test]
fn a_long_line_that_stays_takes_the_place_of_none_that_changes() {
    let long = "𝒜".repeat(MAX_BYTES / 4 + 1);
    for (old, new, says) in [
        (
            "L\nold\n",
            "L\nnew\n",
            vec!["=1 unchanged line", "-old", "+new"],
        ),
        (
            "old\nL\n",
            "new\nL\n",
            vec!["-old", "+new", "=1 unchanged line"],
        ),
        (
            "old\nL\nolder\n",
            "new\nL\nnewer\n",
            vec!["-old", "+new", "=1 unchanged line", "-older", "+newer"],
        ),
        // Those that fit stand where they are, next to one that does not.
        (
            "1\n2\nL\n3\nold\n4\nL\n",
            "1\n2\nL\n3\nnew\n4\nL\n",
            vec![
                "=1 unchanged line",
                " 2",
                "=1 unchanged line",
                " 3",
                "-old",
                "+new",
                " 4",
                "=1 unchanged line",
            ],
        ),
        ("L\n", "L\nnew\n", vec!["=1 unchanged line", "+new"]),
    ] {
        let [old, new] = [old, new].map(|text| text.replace('L', &long));
        assert_eq!(
            over(&old, &new),
            (
                says.iter().map(|it| (*it).to_owned()).collect(),
                String::new()
            )
        );
    }

    // The nearest goes first where there is room for one of them alone.
    let most = |letter: &str| letter.repeat(ROOM / 6);
    let (far, near) = (most("𝒜"), most("𝒞"));
    let texts = |line: &str| format!("{far}\n{near}\n{line}\n{near}\n{far}\n");
    let (shown, beside) = over(&texts("old"), &texts("new"));
    let near = format!(" {near}");
    let told = [
        "=1 unchanged line",
        &near,
        "-old",
        "+new",
        "=2 unchanged lines",
    ];
    assert!(shown == told && beside.is_empty(), "{beside}");

    // What changes has all the room there is, and what surrounds it none of it.
    let fills = "n".repeat(ROOM - 2 * AROUND_A_PART - "1 unchanged line".len());
    let stays = "it stays, and takes more than its count";
    let (shown, beside) = over(&format!("{stays}\n"), &format!("{stays}\n{fills}\n"));
    assert!(shown == ["=1 unchanged line", &format!("+{fills}")] && beside.is_empty());
    // One that takes less than its count makes room by standing there itself.
    let fills = "n".repeat(ROOM - 2 * AROUND_A_PART - "stays".len());
    let (shown, beside) = over("stays\n", &format!("stays\n{fills}\n"));
    assert!(shown == [" stays", &format!("+{fills}")] && beside.is_empty());
}

/// So it is of any lines in any order: some of what changes is there, and nothing that
/// stays is where not all of that is.
#[test]
fn no_order_of_long_lines_hides_what_changes() {
    // Of four bytes each, so that few of them are much.
    let words = [
        "a".to_owned(),
        "𝒜".repeat(ROOM / 8),
        "𝒞".repeat(ROOM / 4 + 9),
    ];
    let lines = |many: u32| {
        let words = &words;
        (0..3_usize.pow(many)).map(move |mut drawn| {
            let each = (0..many).map(|_| {
                let word = &words[drawn % 3];
                drawn /= 3;
                format!("{word}\n")
            });
            each.collect::<String>()
        })
    };
    let texts: Vec<String> = (1..=2).flat_map(lines).collect();
    for old in &texts {
        for new in &texts {
            let (shown, beside) = over(old, new);
            let signs: String = shown
                .iter()
                .filter_map(|line| line.chars().next())
                .collect();
            assert_eq!(signs.contains(['+', '-']), old != new, "{signs}");
            let is_short = beside.contains("not shown here");
            assert!(!is_short || !signs.contains(' '), "{signs} {beside}");
            // Where some of the new is missing, none of the old took its place.
            let is_new_short = beside.contains("of the new text");
            assert!(!is_new_short || !signs.contains('-'), "{signs} {beside}");
        }
    }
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
    let writes = Writes::all(b"a secret thing\n", There::Nothing, OTHER);
    assert_eq!(format!("{writes:?}"), "1 parts of a text");
}
