// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much one answer holds, by the bytes it is written in.

use serde::Serialize;

use crate::json::{self, Members, Value};

/// The most bytes of one result that a turn keeps and its brain is told.
pub const MAX_RESULT_BYTES: usize = 32 * 1024;
/// The most bytes of one answer to a turn, and of one to anybody else, which
/// one frame of their socket carries. What is said around what is listed or
/// read is well within what either leaves.
pub const TO_A_TURN: usize = MAX_RESULT_BYTES - 1024;
pub const TO_A_PERSON: usize = 240 * 1024;

/// The most bytes of one answer to a turn, or to anybody else.
pub const fn room(is_turn: bool) -> usize {
    if is_turn { TO_A_TURN } else { TO_A_PERSON }
}

/// The bytes `value` is written in.
pub fn bytes(value: &(impl Serialize + ?Sized)) -> usize {
    json::text(value).map_or(usize::MAX, |text| text.len())
}

/// The first of `rows` that one answer lists, as many as are written in `room`
/// bytes together and `most` at most, and whether there are more. The first is
/// listed however long it is, so that the next is reached.
pub fn page<T: Serialize>(mut rows: Vec<T>, most: usize, room: usize) -> (Vec<T>, bool) {
    let mut left = room;
    let fits = |row: &&T| {
        // With the comma after it.
        let rest = left.checked_sub(bytes(row).saturating_add(1));
        left = rest.unwrap_or_default();
        rest.is_some()
    };
    let held = rows.iter().take(most).take_while(fits).count().max(1);
    let more = rows.len() > held;
    rows.truncate(held);
    (rows, more)
}

/// The bytes an answer has for its list, or for the piece it holds, beside a head
/// of `head` bytes. A quarter of it all at the least: a head that leaves no more
/// is told a turn in short (`told`).
pub fn beside(head: usize, room: usize) -> usize {
    room.saturating_sub(head).max(room / 4)
}

/// What an answer says of what was left out of it: how many bytes each thing was
/// written in, by its name, in the place where it was.
const LEFT_OUT: &str = "left_out";
/// A text that is no longer names something, as a path does, and a list or an
/// object that is no longer is hardly worth leaving out. Neither goes.
const SHORT_TEXT: usize = 2_100;
const SHORT: usize = 256;

/// The answer of an operation as a turn is told it. Where it is longer than a turn
/// keeps, what is long in it is left out and named with its size, the longest
/// first and no more than has to be: a text, a list or an object, wherever it
/// is. The list that the answer is a page of stays, with all that leads to it, what
/// names each of its rows, and where the next page or piece begins. So does a
/// text that is the answer itself.
pub fn told(mut answer: Value) -> Value {
    loop {
        let excess = json::write(&answer).len().saturating_sub(MAX_RESULT_BYTES);
        if excess == 0 {
            return answer;
        }
        // What a person wrote may look like a page. Where all else is gone it is
        // no more than what it is, and longer than the page there is.
        let of = |keeps_pages| (sizes(&answer, keeps_pages), keeps_pages);
        let found = [true, false].into_iter().map(of);
        let Some((sizes, keeps_pages)) = found.into_iter().find(|(sizes, _)| !sizes.is_empty())
        else {
            return answer;
        };
        // All that are longer than the last that has to go, and as many of its
        // size as it takes. What is said in their place takes some room too.
        let (mut least, mut alike, mut saved) = (usize::MAX, 0, 0);
        for bytes in sizes {
            if saved >= excess {
                break;
            }
            alike = if bytes == least { alike + 1 } else { 1 };
            least = bytes;
            saved += bytes.saturating_sub(SHORT / 2);
        }
        let goes = &mut |bytes| {
            let goes = bytes > least || bytes == least && alike > 0;
            alike -= usize::from(goes && bytes == least);
            goes
        };
        answer = Shortening { keeps_pages, goes }.of(&answer, 0).value;
    }
}

/// How long each thing is that could be left out of `answer`, the longest first.
fn sizes(answer: &Value, keeps_pages: bool) -> Vec<usize> {
    let mut sizes = Vec::new();
    let goes = &mut |bytes| {
        sizes.push(bytes);
        false
    };
    Shortening { keeps_pages, goes }.of(answer, 0);
    sizes.sort_unstable_by(|one, other| other.cmp(one));
    sizes
}

/// Leaves out of an answer each thing that `goes`, which is asked by how many
/// bytes it is written in.
struct Shortening<'g> {
    keeps_pages: bool,
    goes: &'g mut dyn FnMut(usize) -> bool,
}

/// What became of a part of an answer.
struct Shorter {
    value: Value,
    /// Whether it is not to be left out itself: something in it could be, and as
    /// little goes as can, or it leads to the list of a page.
    stays: bool,
}

impl Shortening<'_> {
    /// `value` without what goes. `depth` is 1 for what an answer's one case
    /// holds.
    fn of(&mut self, value: &Value, depth: usize) -> Shorter {
        match value {
            Value::Object(members) => self.of_object(members, depth),
            Value::List(rows) => {
                let rows = rows.iter().map(|row| self.of(row, depth + 1));
                let rows: Vec<Shorter> = rows.collect();
                Shorter {
                    stays: rows.iter().any(|row| row.stays),
                    value: Value::List(rows.into_iter().map(|row| row.value).collect()),
                }
            }
            Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Text(_) => {
                Shorter {
                    value: value.clone(),
                    stays: false,
                }
            }
        }
    }

    fn of_object(&mut self, members: &Members, depth: usize) -> Shorter {
        let goes_on = members.contains_key("next") || members.contains_key("more");
        let is_page = self.keeps_pages && goes_on;
        let (mut kept, mut left_out) = (Members::new(), Members::new());
        let mut stays = is_page;
        for (name, value) in members.iter() {
            if let (LEFT_OUT, Some(said)) = (name, value.as_object()) {
                left_out = said.clone();
                continue;
            }
            let shorter = self.of(value, depth + 1);
            let never = match value {
                Value::Text(_) => depth == 1,
                Value::List(_) => is_page,
                Value::Object(_) => depth == 0,
                Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) => true,
            };
            let most = match value.as_text() {
                Some(_) => SHORT_TEXT,
                None => SHORT + name.len(),
            };
            let bytes = json::write(value).len();
            let can_go = !never && !shorter.stays && bytes > most;
            stays |= shorter.stays || can_go;
            if can_go && (self.goes)(bytes) {
                left_out.insert(name.to_owned(), (bytes as u64).into());
            } else {
                kept.insert(name.to_owned(), shorter.value);
            }
        }
        if !left_out.is_empty() {
            kept.insert(LEFT_OUT.to_owned(), Value::Object(left_out));
        }
        Shorter {
            value: Value::Object(kept),
            stays,
        }
    }
}

/// As much of the beginning of `text` as is written in `room` bytes, without
/// the quotes around it.
pub fn begins(text: &str, room: usize) -> &str {
    let mut written = 0;
    let is_past = |c: char| {
        written += json::text_len(c.encode_utf8(&mut [0; 4])) - 2;
        written > room
    };
    text.find(is_past).map_or(text, |end| &text[..end])
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;
    use serde_json::json;

    use super::*;

    #[test]
    fn a_page_has_what_fits_and_always_one() {
        // Each is written in four bytes, with its comma in five.
        let items = ["ab"; 6];
        for (most, room, held) in [(9, 100, 6), (4, 100, 4), (9, 15, 3), (9, 14, 2), (9, 1, 1)] {
            let (rows, more) = page(items.to_vec(), most, room);
            assert_eq!((rows.len(), more), (held, held < 6), "{most} {room}");
        }
        assert_eq!(page(Vec::<&str>::new(), 9, 100), (vec![], false));
        // One that fits after one that does not is not listed before it.
        assert_eq!(
            page(vec!["a", "much too long", "b"], 9, 10),
            (vec!["a"], true)
        );
    }

    fn read(text: &str) -> Value {
        json::read(text.as_bytes()).unwrap()
    }

    /// `answer` as a turn is told it, which fits.
    fn in_short(answer: &serde_json::Value) -> serde_json::Value {
        let told = json::write(&told(read(&answer.to_string())));
        assert!(told.len() <= MAX_RESULT_BYTES, "{}", told.len());
        serde_json::from_str(&told).unwrap()
    }

    #[test]
    fn what_is_too_long_is_named_with_its_size_whatever_it_is() {
        let text = "x".repeat(40_000);
        let texts = vec!["x".repeat(38); 1_000];
        let few = vec!["a"; 10];
        let object: serde_json::Map<_, _> = (0..1_000)
            .map(|nth| (format!("a{nth}"), json!("x".repeat(40))))
            .collect();
        for long in [
            json!(text),
            json!(texts),
            json!(object),
            json!([text, text]),
        ] {
            let bytes = long.to_string().len();
            // In a head, beside what is read a piece at a time.
            let run = json!({ "run": {
                "changes": { "long": long, "tone": "calm" }, "next": 7, "output": "abc",
                "run": { "run": "r1" }, "uncertain": [],
            } });
            assert_eq!(
                in_short(&run),
                json!({ "run": {
                "changes": { "left_out": { "long": bytes }, "tone": "calm" }, "next": 7,
                "output": "abc", "run": { "run": "r1" }, "uncertain": [],
            } })
            );
            // In a row, and the rows beside it as they are.
            let rows = json!({ "rows": { "next": "b", "rows": [
                { "id": "a", "of": long }, { "id": "b", "of": few },
            ] } });
            assert_eq!(
                in_short(&rows),
                json!({ "rows": { "next": "b", "rows": [
                { "id": "a", "left_out": { "of": bytes } }, { "id": "b", "of": few },
            ] } })
            );
        }
    }

    #[test]
    fn a_page_stays_and_no_more_goes_than_has_to() {
        let row = |id: &str, bytes: usize| json!({ "id": id, "text": "x".repeat(bytes) });
        // Two of one size, of which one is enough.
        let rows =
            json!({ "rows": { "more": true, "rows": [row("a", 20_000), row("b", 20_000)] } });
        let told = in_short(&rows);
        assert_eq!(
            told["rows"]["rows"][0],
            json!({ "id": "a", "left_out": { "text": 20_002 } })
        );
        assert_eq!(told["rows"]["rows"][1], row("b", 20_000));
        assert_eq!(told["rows"]["more"], true);
        // A head of many short things goes whole, and a page beside it does not.
        let versions: Vec<_> = (0..200)
            .map(|nth| json!({ "at": nth, "of": "x".repeat(200) }))
            .collect();
        let files = json!({ "files": [{ "path": "p".repeat(2_000) }], "more": true });
        let whole = json!({ "entry": { "source": files, "versions": versions } });
        let told = in_short(&whole);
        assert_eq!(told["entry"]["source"], files);
        assert!(told["entry"]["left_out"]["versions"].is_u64());
        // What fits is as it was, and so is a text that is the answer itself.
        let short = json!({ "rows": { "rows": [row("a", 30_000)] } });
        assert_eq!(in_short(&short), short);
        let text = json!({ "returned": { "content": "x".repeat(40_000) } });
        let as_it_was = told_of(&text);
        assert_eq!(as_it_was, text);
    }

    #[test]
    fn what_leads_to_a_page_stays_with_it_however_long_it_is() {
        // Each shorter than what holds the page, and together too long.
        let fields: serde_json::Map<_, _> = (0..50)
            .map(|nth| (format!("{nth:02}"), json!("x".repeat(43))))
            .collect();
        let models: serde_json::Map<_, _> = (0..16)
            .map(|nth| (format!("m{nth}"), json!(fields)))
            .collect();
        let changes = json!({ "models": models });
        let files: Vec<_> = (0..64)
            .map(|nth| json!({ "bytes": 1, "path": format!("{nth:02}{}", "a".repeat(85)) }))
            .collect();
        let source = json!({ "files": files, "more": true, "revision": 1 });
        let told = in_short(&json!({ "entry": { "changes": changes, "source": source } }));
        assert_eq!(told["entry"]["source"], source);
        let told = in_short(&json!({ "entry": { "changes": changes, "of": { "of": source } } }));
        assert_eq!(told["entry"]["of"]["of"], source);
        // What a person wrote that looks like a page goes where nothing else is
        // left, and the page that is one stays.
        let alike = json!({ "models": { "next": "a", "all": vec!["x".repeat(100); 400] } });
        let told = in_short(&json!({ "entry": { "changes": alike, "source": source } }));
        assert_eq!(told["entry"]["source"], source);
        assert!(told["entry"]["changes"]["models"]["left_out"]["all"].is_u64());
    }

    /// Something of any shape, of up to about 60,000 bytes.
    fn anything() -> impl Strategy<Value = serde_json::Value> {
        let text = prop_oneof![0..40_usize, 200..2_200_usize, 2_000..60_000_usize]
            .prop_map(|bytes| json!("x".repeat(bytes)));
        let leaf = prop_oneof![
            Just(json!(null)),
            any::<u32>().prop_map(|it| json!(it)),
            text
        ];
        leaf.prop_recursive(3, 12, 4, |inner| {
            prop_oneof![
                (inner.clone(), 1..300_usize).prop_map(|(it, times)| {
                    let times = times.min(60_000 / it.to_string().len()).max(1);
                    json!(vec![it; times])
                }),
                prop::collection::vec(inner.clone(), 0..4).prop_map(|all| json!(all)),
                prop::collection::btree_map("[a-z]{1,8}", inner, 0..4).prop_map(|all| json!(all)),
            ]
        })
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(400))]

        /// A page beside a head, as every list is answered: whatever either
        /// holds, a turn is told which rows there are and that there are more.
        #[test]
        fn a_page_is_told_whole_whatever_it_and_its_head_hold(
            about in prop_oneof![
                anything(),
                // Many things, each of which is shorter than a page may be.
                (1..40_usize, 1..90_usize).prop_map(|(all, each)| {
                    let one = json!({ "of": vec!["x".repeat(40); each] });
                    let all = (0..all).map(|nth| (format!("m{nth}"), one.clone()));
                    json!(all.collect::<serde_json::Map<_, _>>())
                }),
            ],
            things in prop::collection::vec(anything(), 0..3),
            held in prop_oneof![
                prop::collection::vec(anything(), 1..12),
                // Many short rows, of which none could be told any shorter.
                prop::collection::vec("[a-z]{0,90}".prop_map(|it| json!(it)), 20..120),
            ],
            around in prop::collection::vec(anything(), 0..3),
        ) {
            // A text that is a thing of the answer's own is bound by its contract.
            let things: Vec<_> = things.into_iter().map(|it| json!({ "of": it })).collect();
            let mut answer = json!({ "about": { "of": about }, "things": things });
            let rows: Vec<_> = held.iter().enumerate()
                .map(|(nth, of)| json!({ "id": format!("row-{nth}"), "of": of })).collect();
            let all = rows.len();
            // The list is the answer's own, or one or two objects deep.
            let deep = around.len();
            let head = bytes(&answer) + bytes(&around);
            let (rows, more) = page(rows, all, beside(head, TO_A_TURN));
            let listed = rows.len();
            prop_assert_eq!(more, listed < all);
            let mut held = json!({ "more": more, "rows": rows });
            for beside in around {
                held = json!({ "beside": beside, "page": held });
            }
            answer["page"] = held;
            let told = in_short(&json!({ "case": answer }));
            let mut page = &told["case"]["page"];
            for _ in 0..deep {
                page = &page["page"];
            }
            prop_assert_eq!(&page["more"], &json!(more));
            let named: Vec<_> = page["rows"].as_array().unwrap().iter()
                .map(|row| row["id"].as_str().unwrap().to_owned()).collect();
            let rows: Vec<_> = (0..listed).map(|nth| format!("row-{nth}")).collect();
            prop_assert_eq!(named, rows);
        }
    }

    fn told_of(answer: &serde_json::Value) -> serde_json::Value {
        let told = told(read(&answer.to_string()));
        serde_json::from_str(&json::write(&told)).unwrap()
    }
}
