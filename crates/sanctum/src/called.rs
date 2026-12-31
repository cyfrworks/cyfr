// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a card calls people, the threads they share and a person's own
//! credentials: by the words the pages have for them
//! (`web/prism/shared/src/names.ts`), so that whoever chose one there reads the
//! same on the card. `contracts/vectors/names.json` holds both to them. Nothing
//! is decided by any of it: a call names each by its id.

use std::collections::{BTreeMap, BTreeSet};

use icu_normalizer::ComposingNormalizerBorrowed;
use prima::identity::directory::Name;
use prima::words::{time, titled};
use prima::{PersonId, SharedThreadId};

use crate::deck::shortened;
use crate::rows::{EntryRow, Kept, ThreadKind, ThreadState};
use crate::shares::shareable;
use crate::tables::Rows;

/// The fewest letters of an id that tell apart two people nothing else does.
const TAIL: usize = 4;
/// How many of those who sit somewhere one line names before it counts the
/// rest.
const FEW: usize = 3;
/// The most of a title or a name that is said between marks, and compared, with a sign where it goes on:
/// as much as somebody may write, some of which takes more once it is composed.
const MOST_QUOTED_CHARS: usize = 120;

/// What reads as two marks, or more, wherever it stands, from the first to the
/// last of each run: the home's own, those of other hands and scripts, and
/// primes.
const DOUBLE: &[(char, char)] = &[
    ('\u{22}', '\u{22}'),
    ('\u{2ba}', '\u{2ba}'),
    ('\u{2dd}', '\u{2dd}'),
    ('\u{2ee}', '\u{2ee}'),
    ('\u{2f5}', '\u{2f6}'),
    ('\u{5f4}', '\u{5f4}'),
    ('\u{1cd3}', '\u{1cd3}'),
    ('\u{201c}', '\u{201f}'),
    ('\u{2033}', '\u{2034}'),
    ('\u{2036}', '\u{2037}'),
    ('\u{2057}', '\u{2057}'),
    ('\u{275d}', '\u{275e}'),
    ('\u{2760}', '\u{2760}'),
    ('\u{2e42}', '\u{2e42}'),
    ('\u{3003}', '\u{3003}'),
    ('\u{301d}', '\u{301f}'),
    ('\u{ff02}', '\u{ff02}'),
    ('\u{1f676}', '\u{1f678}'),
];
/// What reads as one mark by itself, as an apostrophe is in a name, and as the
/// home's own where it stands beside another.
const SINGLE: &[(char, char)] = &[
    ('\u{27}', '\u{27}'),
    ('\u{60}', '\u{60}'),
    ('\u{b4}', '\u{b4}'),
    ('\u{2b9}', '\u{2b9}'),
    ('\u{2bb}', '\u{2bf}'),
    ('\u{2c8}', '\u{2c8}'),
    ('\u{2ca}', '\u{2cb}'),
    ('\u{2f4}', '\u{2f4}'),
    ('\u{384}', '\u{384}'),
    ('\u{55a}', '\u{55b}'),
    ('\u{55d}', '\u{55d}'),
    ('\u{5f3}', '\u{5f3}'),
    ('\u{7f4}', '\u{7f5}'),
    ('\u{1fbd}', '\u{1fbd}'),
    ('\u{1fbf}', '\u{1fbf}'),
    ('\u{1ffe}', '\u{1ffe}'),
    ('\u{2018}', '\u{201b}'),
    ('\u{2032}', '\u{2032}'),
    ('\u{2035}', '\u{2035}'),
    ('\u{275b}', '\u{275c}'),
    ('\u{275f}', '\u{275f}'),
    ('\u{2cff}', '\u{2cff}'),
    ('\u{a78b}', '\u{a78c}'),
    ('\u{ff07}', '\u{ff07}'),
    ('\u{ff40}', '\u{ff40}'),
];

/// `words` as whoever reads them sees them: a letter looks the same however its
/// accent is spelled.
fn composed(words: &str) -> String {
    let nfc = ComposingNormalizerBorrowed::new_nfc();
    nfc.normalize(words).into_owned()
}

/// `choices`, each an id and what it is called, with what each is called where
/// no two may read alike: those that still would are numbered, by their ids.
fn apart(choices: &[(String, String)]) -> BTreeMap<String, String> {
    let mut alike: BTreeMap<Vec<u16>, (String, BTreeSet<&str>)> = BTreeMap::new();
    for (id, words) in choices {
        let words = composed(words);
        let of = alike.entry(words.encode_utf16().collect());
        of.or_insert_with(|| (words, BTreeSet::new())).1.insert(id);
    }
    // A number is given only where nothing else is called just that.
    let mut taken: BTreeSet<_> = alike.values().map(|(words, _)| words.clone()).collect();
    let mut shown = BTreeMap::new();
    for (words, ids) in alike.values() {
        for (nth, id) in (1..).zip(ids) {
            let mut label = words.clone();
            if ids.len() > 1 {
                let numbered = format!("{words} ({nth} of {})", ids.len());
                let mut more = (2..).map(|more| format!("{numbered} ({more})"));
                label.clone_from(&numbered);
                while taken.contains(&label) {
                    label = more.next().unwrap_or_default();
                }
                taken.insert(label.clone());
            }
            shown.insert((*id).to_owned(), label);
        }
    }
    shown
}

/// The letters of an id, which are ASCII, without what every id of its kind
/// begins with.
fn letters(id: &str) -> String {
    let its = id.split_once('_').map_or(id, |(_, its)| its);
    its.replace('-', "")
}

/// The end of `id` that none of `others` ends with, of `TAIL` letters at the
/// least and never the whole of it.
fn tail(id: &str, others: &[String]) -> String {
    let (its, others) = (letters(id), others.iter().map(|other| letters(other)));
    let others: Vec<_> = others.collect();
    let ends = (TAIL..its.len()).map(|length| &its[its.len() - length..]);
    let mut own = ends.filter(|end| !others.iter().any(|other| other.ends_with(end)));
    own.next().unwrap_or(&its[1..]).to_owned()
}

/// What the person `id` is called who holds `name`, where whoever else reads
/// alike are `alike`.
fn whom(id: &str, name: Option<&str>, alike: &[String]) -> String {
    match name {
        Some(name) if alike.is_empty() => format!("@{name}"),
        Some(name) => format!("@{name} (…{})", tail(id, alike)),
        None => format!("Someone (…{})", tail(id, alike)),
    }
}

/// `text` with one apostrophe for each run of marks in it that reads as the
/// home's own. An apostrophe by itself stays as it is.
fn unmarked(text: &str) -> String {
    let is_in = |of: &[(char, char)], c: char| of.iter().any(|run| (run.0..=run.1).contains(&c));
    let is_mark = |c: char| is_in(DOUBLE, c) || is_in(SINGLE, c);
    let mut said = String::with_capacity(text.len());
    let mut letters = text.chars().peekable();
    while let Some(letter) = letters.next() {
        if !is_mark(letter) {
            said.push(letter);
            continue;
        }
        let mut is_alone = true;
        while letters.next_if(|next| is_mark(*next)).is_some() {
            is_alone = false;
        }
        said.push(if is_alone && is_in(SINGLE, letter) {
            letter
        } else {
            '\''
        });
    }
    said
}

/// `text` as it stands between marks, with nothing in it that reads as one of
/// them, so that whatever somebody wrote there is taken for no words of this
/// home's, and as far as a card has room for it. None where nothing of it is
/// seen.
fn within_marks(text: &str) -> Option<String> {
    let text = shortened(&composed(&titled(text)?), MOST_QUOTED_CHARS);
    Some(unmarked(&text))
}

/// What whoever reads is called themselves.
const YOU: &str = "You";

/// What a credential is called whose name nobody sees.
const NO_NAME: &str = "No name";

/// The `name` of a credential as a card says it by itself.
pub(crate) fn name(name: &str) -> String {
    titled(name).map_or_else(|| NO_NAME.to_owned(), |name| composed(&name))
}

/// The same among other words: whatever it is, it is taken for none of them, nor
/// for where the credential goes.
pub(crate) fn quoted(name: &str) -> String {
    within_marks(name).map_or_else(|| NO_NAME.to_owned(), |name| format!("“{name}”"))
}

/// What a thread is called whose others are `all`, the first of them called
/// `few`.
fn sitting(kind: ThreadKind, few: &[String], all: usize, title: Option<&str>) -> String {
    let named = few.join(", ");
    let who = match all.saturating_sub(few.len()) {
        _ if few.is_empty() => None,
        0 => Some(named),
        more => Some(format!("{named} and {more} more")),
    };
    let sits = match kind {
        ThreadKind::Pair => format!("With {} alone", who.as_deref().unwrap_or("one person")),
        ThreadKind::Group => format!("Group with {}", who.as_deref().unwrap_or("nobody else")),
    };
    match title {
        None => sits,
        Some(title) => format!("{sits}: “{title}”"),
    }
}

/// Whether `words`, for whom something is shared with, have a title in them:
/// it is somebody's text, and nothing else that is said of anybody stands
/// between such marks.
pub(crate) fn has_title(words: &str) -> bool {
    words.contains('“')
}

/// What `person` is called to `reader`, who is taken for nobody else. The name
/// of somebody the home lets in no more is told to nobody here.
pub(crate) fn person(rows: &Rows<'_, '_>, person: PersonId, reader: PersonId) -> Kept<String> {
    let name = rows.named(person)?.and_then(|row| row.name);
    let all = rows.people_called(name.as_ref())?;
    Ok(one_of(&all, person, reader, name.as_ref()))
}

/// What `person`, who holds `name` as `all` do, is called to `reader`.
fn one_of(all: &[PersonId], person: PersonId, reader: PersonId, name: Option<&Name>) -> String {
    let alike = all.iter().filter(|it| **it != person && **it != reader);
    let alike: Vec<_> = alike.map(PersonId::to_string).collect();
    let name = name.map(Name::to_string);
    whom(&person.to_string(), name.as_deref(), &alike)
}

/// Everybody the home lets in by the name they hold, read once for whoever are
/// each told of many.
pub(crate) struct Everybody {
    named: BTreeMap<PersonId, Name>,
    holding: BTreeMap<Option<Name>, Vec<PersonId>>,
}

impl Everybody {
    pub(crate) fn of(rows: &Rows<'_, '_>) -> Kept<Self> {
        let (mut named, mut holding) = (BTreeMap::new(), BTreeMap::<_, Vec<_>>::new());
        let mut after = None;
        loop {
            let page = rows.named_after(after)?;
            let Some(last) = page.last() else {
                return Ok(Self { named, holding });
            };
            after = Some(last.person);
            for row in page {
                if let Some(name) = &row.name {
                    named.insert(row.person, name.clone());
                }
                holding.entry(row.name).or_default().push(row.person);
            }
        }
    }

    /// Each of `people` as `person` calls them to `reader`, whose own name is
    /// "You": they come first, and the others in the order of what they are
    /// called.
    pub(crate) fn called(&self, people: &[PersonId], reader: PersonId) -> Vec<String> {
        let others = people.iter().filter(|it| **it != reader).map(|it| {
            let name = self.named.get(it);
            let all = self.holding.get(&name.cloned());
            one_of(all.map_or(&[], Vec::as_slice), *it, reader, name)
        });
        let mut others: Vec<_> = others.collect();
        others.sort();
        let own = people.contains(&reader).then(|| YOU.to_owned());
        own.into_iter().chain(others).collect()
    }
}

/// Everybody who reads what is said in the thread `id`, by what each is called to
/// `reader`, who is asked about it: "You" first, and the others in the order of
/// their ids.
pub(crate) fn readers(
    rows: &Rows<'_, '_>,
    id: SharedThreadId,
    reader: PersonId,
) -> Kept<Vec<String>> {
    let seats = rows.seats(id)?.into_iter().map(|seat| seat.person);
    let (own, others): (Vec<_>, Vec<_>) = seats.partition(|other| *other == reader);
    let own = own.iter().map(|_| Ok(YOU.to_owned()));
    own.chain(others.into_iter().map(|other| person(rows, other, reader)))
        .collect()
}

/// What a thread is told from another by: what it is, its title as it is read,
/// and whoever else sits there, the first few of them and how many.
type Sits = (ThreadKind, Option<String>, Vec<PersonId>, usize);

/// The thread `id` as `reader`, who sits there, tells it from another. None of
/// one that is closed.
fn sits(rows: &Rows<'_, '_>, id: SharedThreadId, reader: PersonId) -> Kept<Option<Sits>> {
    let open = |state| state == ThreadState::Open;
    let Some(row) = rows.thread(id)?.filter(|row| open(row.state)) else {
        return Ok(None);
    };
    let others = rows.seats(id)?.into_iter().map(|seat| seat.person);
    let others: Vec<_> = others.filter(|other| *other != reader).collect();
    let few = others.iter().take(FEW).copied().collect();
    Ok(Some((
        row.kind,
        within_marks(&row.title),
        few,
        others.len(),
    )))
}

/// What the thread `id` is called to `reader`, who sits there. Those of theirs
/// that read alike say when they were begun, and are numbered where that is the
/// same too.
pub(crate) fn thread(rows: &Rows<'_, '_>, id: SharedThreadId, reader: PersonId) -> Kept<String> {
    let seats = rows.seats_of(reader)?.into_iter().map(|seat| seat.thread);
    let mut alike: Vec<_> = seats.collect();
    let Some(this) = sits(rows, id, reader)?.filter(|_| alike.contains(&id)) else {
        return Ok("A thread you are not in".to_owned());
    };
    let (kind, title, few, all) = &this;
    let few = few.iter().map(|other| person(rows, *other, reader));
    let words = sitting(
        *kind,
        &few.collect::<Kept<Vec<_>>>()?,
        *all,
        title.as_deref(),
    );
    let mut others = Vec::new();
    for thread in alike.drain(..).filter(|thread| *thread != id) {
        if sits(rows, thread, reader)?.as_ref() == Some(&this) {
            others.push(thread);
        }
    }
    if others.is_empty() {
        return Ok(words);
    }
    others.push(id);
    let told = others.iter().map(|thread| {
        let begun = time(thread.minted_at());
        (thread.to_string(), format!("{words}, begun {begun}"))
    });
    let shown = apart(&told.collect::<Vec<_>>()).remove(&id.to_string());
    Ok(shown.unwrap_or(words))
}

/// What each of `credentials`, an id and a name, is called where one is chosen
/// to be shared: by its name between marks, with a number behind them where
/// another reads alike. Where it may be sent is said beside that.
fn lendable(credentials: &[(String, String)]) -> BTreeMap<String, String> {
    let choices = credentials.iter();
    let choices = choices.map(|(id, name)| (id.clone(), quoted(name)));
    apart(&choices.collect::<Vec<_>>())
}

/// What the credential `entry`, which can be shared, is called to whose it is.
pub(crate) fn credential(rows: &Rows<'_, '_>, entry: &EntryRow) -> Kept<String> {
    let entries = rows.entries(entry.athanor)?.into_iter();
    let entries = entries.filter(|row| shareable(row).is_some());
    let credentials = entries.map(|row| (row.id.to_string(), row.name));
    let mut shown = lendable(&credentials.collect::<Vec<_>>());
    Ok(shown.remove(&entry.id.to_string()).unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use prima::testkit::{own_vectors, text};
    use serde_json::Value;

    use super::*;

    /// What `id` is called in `case`, as `person` finds it among the rows.
    fn called_in(case: &Value, id: &str) -> String {
        let everyone = case["everyone"].as_array().unwrap();
        let name = |of: &str| {
            let found = everyone.iter().find(|one| text(&one[0]) == of);
            found.and_then(|one| one[1].as_str())
        };
        let others = everyone.iter().map(|one| text(&one[0]));
        let alike = others.filter(|other| {
            *other != id && *other != text(&case["reader"]) && name(other) == name(id)
        });
        let alike: Vec<_> = alike.map(str::to_owned).collect();
        whom(id, name(id), &alike)
    }

    #[test]
    fn people_and_threads_are_called_as_the_pages_call_them() {
        let vectors = own_vectors("names");
        for case in vectors.cases("people") {
            let says = called_in(case, text(&case["person"]));
            assert_eq!(says, text(&case["says"]), "{case}");
        }
        for case in vectors.cases("threads") {
            let others = case["others"].as_array().unwrap().iter();
            let few: Vec<_> = others
                .take(FEW)
                .map(|id| called_in(case, text(id)))
                .collect();
            let kind = match text(&case["kind"]) {
                "pair" => ThreadKind::Pair,
                _ => ThreadKind::Group,
            };
            let all = case["seated"].as_u64().unwrap() as usize - 1;
            let title = case["title"].as_str().and_then(within_marks);
            let says = sitting(kind, &few, all, title.as_deref());
            assert_eq!(says, text(&case["says"]), "{case}");
        }
        let pairs = |of: &Value| -> Vec<(String, String)> {
            let pairs = of.as_array().unwrap().iter();
            let pair = |it: &Value| (text(&it[0]).to_owned(), text(&it[1]).to_owned());
            pairs.map(pair).collect()
        };
        for case in vectors.cases("credentials") {
            let shown = pairs(&case["shown"]).into_iter().collect();
            assert_eq!(lendable(&pairs(&case["all"])), shown, "{case}");
        }
        for case in vectors.cases("choices") {
            let shown = pairs(&case["shown"]).into_iter().collect();
            assert_eq!(apart(&pairs(&case["all"])), shown, "{case}");
        }
        for case in vectors.cases("quoted") {
            let says = quoted(text(&case["written"]));
            assert_eq!(says, text(&case["says"]), "{case}");
        }
        vectors.assert_sections(
            &["choices", "credentials", "people", "quoted", "threads"],
            &["marks", "refused", "titles", "unseen"],
        );
    }

    #[test]
    fn nothing_between_marks_reads_as_one_of_them() {
        let vectors = own_vectors("names");
        let runs = |of: &str| -> Vec<(u32, u32)> {
            let code = |it: &Value| u32::from_str_radix(text(it), 16).unwrap();
            let runs = vectors.section("marks")[of].as_array().unwrap().iter();
            runs.map(|run| (code(&run[0]), code(&run[1]))).collect()
        };
        let (double, single) = (runs("double"), runs("single"));
        let is_in = |of: &[(u32, u32)], c: char| {
            of.iter().any(|run| (run.0..=run.1).contains(&u32::from(c)))
        };
        for c in '\0'..=char::MAX {
            let (alone, beside) = (unmarked(&c.to_string()), unmarked(&format!("{c}{c}")));
            if is_in(&double, c) {
                assert_eq!((&*alone, &*beside), ("'", "'"), "{c:?}");
            } else if is_in(&single, c) {
                assert_eq!((alone, &*beside), (c.to_string(), "'"), "{c:?}");
            } else {
                assert_eq!((alone, beside), (c.to_string(), format!("{c}{c}")), "{c:?}");
            }
        }
    }
}
