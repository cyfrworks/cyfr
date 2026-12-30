// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a card calls people, the threads they share and a person's own
//! credentials: by the words the pages have for them
//! (`web/prism/shared/src/names.ts`), so that whoever chose one there reads the
//! same on the card. `contracts/vectors/names.json` holds both to them. Nothing
//! is decided by any of it: a call names each by its id.

use prima::words::{time, titled};
use prima::{PersonId, SharedThreadId};

use crate::cards::Says;
use crate::rows::{EntryRow, Kept, ThreadKind, ThreadState};
use crate::tables::Rows;

/// The fewest letters of an id that tell apart two people nothing else does.
const TAIL: usize = 4;
/// How many of those who sit somewhere one line names before it counts the
/// rest.
const FEW: usize = 3;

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

/// What a thread is called whose others are `all`, the first of them called
/// `few`. A title stands between marks, and has none of them in it: whatever
/// somebody wrote there is taken for no person.
fn sitting(kind: ThreadKind, few: &[String], all: usize, title: &str) -> String {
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
    match titled(title) {
        None => sits,
        Some(title) => format!(
            "{sits}: “{}”",
            title.replace(['“', '”', '„', '‟', '"'], "'")
        ),
    }
}

/// What `person` is called to `reader`, who is taken for nobody else.
pub(crate) fn person(rows: &Rows<'_, '_>, person: PersonId, reader: PersonId) -> Kept<String> {
    let name = rows.name(person)?;
    let alike = rows.people_called(name.as_ref())?.into_iter();
    let alike = alike.filter(|other| *other != person && *other != reader);
    let alike: Vec<_> = alike.map(|other| other.to_string()).collect();
    let name = name.map(|name| name.to_string());
    Ok(whom(&person.to_string(), name.as_deref(), &alike))
}

/// The same of the thread `id` before what tells it from another.
fn sits(rows: &Rows<'_, '_>, id: SharedThreadId, reader: PersonId) -> Kept<Option<String>> {
    let open = |state| state == ThreadState::Open;
    let Some(row) = rows.thread(id)?.filter(|row| open(row.state)) else {
        return Ok(None);
    };
    let mut others = rows.seats(id)?;
    others.retain(|seat| seat.person != reader);
    let few = others.iter().take(FEW);
    let few = few.map(|seat| person(rows, seat.person, reader));
    let few = few.collect::<Kept<Vec<_>>>()?;
    Ok(Some(sitting(row.kind, &few, others.len(), &row.title)))
}

/// What the thread `id` is called to `reader`, who sits there. One that reads
/// as another of theirs does says when it was begun.
pub(crate) fn thread(rows: &Rows<'_, '_>, id: SharedThreadId, reader: PersonId) -> Kept<String> {
    let Some(words) = sits(rows, id, reader)? else {
        return Ok("A thread that is there no more".to_owned());
    };
    for seat in rows.seats_of(reader)? {
        if seat.thread != id && sits(rows, seat.thread, reader)?.as_ref() == Some(&words) {
            return Ok(format!("{words}, begun {}", time(id.minted_at())));
        }
    }
    Ok(words)
}

/// What the credential `entry` is called to whose it is. Its id says which it is
/// beside a name that another of theirs has as well.
pub(crate) fn credential(rows: &Rows<'_, '_>, entry: &EntryRow) -> Kept<Says> {
    let shown = |name: &str| titled(name).unwrap_or_else(|| "No name".to_owned());
    let name = shown(&entry.name);
    let entries = rows.entries(entry.athanor)?;
    let is_one = |other: &EntryRow| other.id == entry.id || shown(&other.name) != name;
    Ok(if entries.iter().all(is_one) {
        Says::Name(name)
    } else {
        Says::NameAndId(name)
    })
}

#[cfg(test)]
mod tests {
    use prima::testkit::{own_vectors, text};
    use serde_json::Value;

    use super::*;

    /// What `id` is called in `case`, as `person` finds it among the rows.
    fn called(case: &Value, id: &str) -> String {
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
            let says = called(case, text(&case["person"]));
            assert_eq!(says, text(&case["says"]), "{case}");
        }
        for case in vectors.cases("threads") {
            let others = case["others"].as_array().unwrap().iter();
            let few: Vec<_> = others.take(FEW).map(|id| called(case, text(id))).collect();
            let kind = match text(&case["kind"]) {
                "pair" => ThreadKind::Pair,
                _ => ThreadKind::Group,
            };
            let all = case["seated"].as_u64().unwrap() as usize - 1;
            let title = case["title"].as_str().unwrap_or_default();
            let says = sitting(kind, &few, all, title);
            assert_eq!(says, text(&case["says"]), "{case}");
        }
        vectors.assert_sections(&["people", "threads"], &["refused", "titles", "unseen"]);
    }
}
