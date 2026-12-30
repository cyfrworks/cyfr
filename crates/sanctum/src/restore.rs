// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A declared restore: a home that was put back from a snapshot takes away
//! everything in it that acts by itself and everything that was allowed and
//! not done, and asks each person what of theirs to give back.
//!
//! It is one transaction, whose last statement clears what declared it. So
//! the home either has all of it or none, and in that case still declares
//! the restore.

use std::time::Duration;

use arca::{Lane, ReserveState, StoreError, WriteTx};
use prima::device::wire::is_name;
use prima::digest::Digest;
use prima::{CardId, RestoreId};

use crate::authority::StandingKind;
use crate::channels::CHANNELS;
use crate::deck::{self, MAX_FACTS, MAX_VALUE_CHARS, Shown, ShownFact};
use crate::devices::may_return;
use crate::events::{self, StandingChange, StandingChanged};
use crate::rows::{
    AthanorRow, AthanorState, Bridged, CardKind, CardRow, CardState, Carried, DeviceRow,
    EntryState, Kept, PersonRow, StandingRow, StandingState,
};
use crate::tables::RowsMut;
use crate::{Foundation, RestoreError, Restored, entropy};

/// How long it may take: the most any transaction has. It changes whole
/// tables, and nothing but the renewal of the lease waits for it.
const WITHIN: Duration = Duration::from_secs(2);

const TITLE: &str = "This CYFR was restored";

/// Room at the end of a fact for how many names it leaves out.
const LEFT_OUT_CHARS: usize = 48;
/// The most characters of one name.
const NAME_CHARS: usize = 255;

pub(crate) async fn restore(base: &Foundation, id: RestoreId) -> Result<Restored, RestoreError> {
    let cap = base.cap.clone();
    let restored = base.store.write_within(Lane::Control, WITHIN, move |tx| {
        let rows = RowsMut::of(tx.security(&cap));
        let checklists = take_away(tx, &rows)?;
        rows.restored(id)?;
        Ok::<_, StoreError>(Restored { checklists })
    });
    let full = |why: &StoreError| {
        *why == StoreError::Unavailable && base.store.reserve() == ReserveState::Depleted
    };
    restored.await.map_err(|why| {
        if full(&why) {
            let needs_bytes = base.store.room();
            RestoreError::Full { needs_bytes }
        } else {
            RestoreError::Failed(why)
        }
    })
}

/// Takes it all away, and says how many people were given a checklist.
fn take_away(tx: &WriteTx<'_>, rows: &RowsMut<'_, '_>) -> Kept<u32> {
    rows.reduces()?;
    rows.take_away()?;
    // No chat acts any more: whoever carries one lets go of it now.
    rows.signal(CHANNELS);
    rows.spend_setup(tx.now().0)?;
    let people = everyone(rows)?;
    let let_in = people.iter().filter(|person| person.admitted);
    let let_in: Vec<_> = let_in.map(|person| person.account.clone()).collect();
    let mut checklists = 0;
    for person in &people {
        let Some(athanor) = rows.athanor_of(person.id)? else {
            continue;
        };
        for mut card in rows.cards_waiting(athanor.id)? {
            card.state = CardState::Withdrawn;
            deck::close(rows, &mut card)?;
        }
        // What was allowed and not done is allowed no more. A card says yes
        // for good by the answer it left, which is gone.
        for mut card in rows.cards_allowed(athanor.id)? {
            deck::lapse(rows, &mut card)?;
        }
        let mut groups = suspended(rows, person, &athanor)?;
        // Whoever left after the snapshot was taken is let in again, and
        // nobody but an administrator can see to that.
        let administers = person.administrator && person.admitted;
        if administers && (!groups.is_empty() || let_in.len() > 1) {
            groups.insert(0, Group::of("People let in", let_in.clone()));
        }
        // Nobody comes back to an athanor that is being erased.
        if groups.is_empty() || athanor.state == AthanorState::Purging {
            continue;
        }
        let card = CardId::mint(tx.now().0, drawn()?);
        deck::raise(rows, &mut checklist(card, &athanor, &groups)?)?;
        checklists += 1;
    }
    Ok(checklists)
}

fn drawn() -> Kept<[u8; 10]> {
    entropy::bytes().map_err(|_| StoreError::Internal)
}

/// Everyone the home knows, in the order of their accounts.
fn everyone(rows: &RowsMut<'_, '_>) -> Kept<Vec<PersonRow>> {
    let mut known: Vec<PersonRow> = Vec::new();
    loop {
        let after = known.last().map_or("", |person| person.account.as_str());
        let page = rows.people_after(after)?;
        if page.is_empty() {
            return Ok(known);
        }
        known.extend(page);
    }
}

/// Things of one kind, by their names.
struct Group {
    label: &'static str,
    names: Vec<String>,
    /// Whether an outsider named them.
    untrusted: bool,
    /// The page that lists all of them, for a kind whose person is to answer
    /// for each.
    page: Option<&'static str>,
}

impl Group {
    fn of(label: &'static str, names: Vec<String>) -> Self {
        Self {
            label,
            names,
            untrusted: false,
            page: None,
        }
    }
}

/// What `device` calls itself, or the id of its key for one whose name
/// cannot be shown.
fn called(device: DeviceRow) -> String {
    if is_name(&device.name) {
        device.name
    } else {
        device.kid.to_string()
    }
}

/// What of `person`'s is suspended, by its kind and its name.
fn suspended(rows: &RowsMut<'_, '_>, person: &PersonRow, athanor: &AthanorRow) -> Kept<Vec<Group>> {
    let entries = rows.entries(athanor.id)?.into_iter();
    let entries = entries.filter(|entry| entry.state == EntryState::Suspended);
    let entries = entries.map(|entry| entry.name).collect();
    let mut groups = vec![Group::of("Suspended credentials", entries)];

    let mut devices = Vec::new();
    for device in rows.devices_of(person.id)? {
        if may_return(rows, &device)? {
            devices.push(called(device));
        }
    }
    groups.push(Group {
        untrusted: true,
        page: Some("Settings → Devices"),
        ..Group::of("Devices that may come back", devices)
    });

    let of_a_kind = |kind| match kind {
        StandingKind::Channel => Group {
            untrusted: true,
            ..Group::of("Suspended chats", Vec::new())
        },
        StandingKind::Schedule => Group::of("Suspended schedules", Vec::new()),
        StandingKind::Webhook => Group::of("Suspended webhooks", Vec::new()),
        StandingKind::Feed => Group::of("Suspended feeds", Vec::new()),
    };
    let kinds = [
        StandingKind::Channel,
        StandingKind::Schedule,
        StandingKind::Webhook,
        StandingKind::Feed,
    ];
    let mut standings = kinds.map(|kind| (kind, of_a_kind(kind)));
    for standing in rows.standings_of(athanor.id)? {
        if !matches!(standing.state, StandingState::Suspended(_)) {
            continue;
        }
        let changed = StandingChanged {
            person: person.id,
            standing: Some(standing.id),
            change: StandingChange::Suspended,
        };
        events::standing_changed(rows, athanor.id, changed, standing.rev)?;
        let group = standings
            .iter_mut()
            .find(|(kind, _)| *kind == standing.kind);
        if let (Some((_, group)), Some(name)) = (group, name(rows, &standing)?) {
            group.names.push(name);
        }
    }
    groups.extend(standings.map(|(_, group)| group));
    groups.retain(|group| !group.names.is_empty());
    Ok(groups)
}

/// What `standing` is called. A schedule, a webhook and a feed have their
/// names in rows of their owner's, and only their ids here. A chat that never
/// sent its code has none: there is nothing of it to give back.
fn name(rows: &RowsMut<'_, '_>, standing: &StandingRow) -> Kept<Option<String>> {
    Ok(match standing.kind {
        StandingKind::Channel => rows.channel(standing.id)?.and_then(|row| match row.by {
            Carried::Token { label, .. } => Some(label),
            Carried::Bridge(Bridged { platform, chat, .. }) => {
                Some(format!("{} {}", platform.name(), chat?))
            }
        }),
        StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => {
            Some(standing.id.to_string())
        }
    })
}

/// `names` in as few lines as hold them, and in `most` at most: the last
/// then says how many it leaves out, and the `page` that has them all.
fn lines(names: &[String], most: usize, page: Option<&str>) -> Vec<String> {
    let mut lines = vec![String::new()];
    for (at, name) in names.iter().enumerate() {
        let name: String = name.chars().take(NAME_CHARS).collect();
        let full = lines.len() == most;
        let Some(line) = lines.last_mut() else {
            break;
        };
        let longer = if line.is_empty() {
            name.clone()
        } else {
            format!("{line}, {name}")
        };
        if longer.chars().count() <= MAX_VALUE_CHARS - LEFT_OUT_CHARS {
            *line = longer;
        } else if full {
            line.push_str(&format!(" and {} more", names.len() - at));
            if let Some(page) = page {
                line.push_str(&format!(", in {page}"));
            }
            break;
        } else {
            lines.push(name);
        }
    }
    lines
}

/// Every group as a card shows it: one fact each at least, and all together
/// no more than a card holds.
fn facts(groups: &[Group]) -> Vec<ShownFact> {
    let mut facts = Vec::new();
    for (at, group) in groups.iter().enumerate() {
        let after = groups.len() - at - 1;
        let lines = lines(&group.names, MAX_FACTS - facts.len() - after, group.page);
        facts.extend(lines.into_iter().map(|value| ShownFact {
            label: group.label.to_owned(),
            value,
            untrusted: group.untrusted,
        }));
    }
    facts
}

fn checklist(id: CardId, athanor: &AthanorRow, groups: &[Group]) -> Kept<CardRow> {
    let shown = Shown::of(TITLE.to_owned(), facts(groups));
    let shown = serde_json::to_string(&shown).map_err(|_| StoreError::Internal)?;
    Ok(CardRow {
        id,
        athanor: athanor.id,
        kind: CardKind::RestoreChecklist,
        asker: "restore".to_owned(),
        number: None,
        digest: Digest::of(shown.as_bytes()),
        manifest: None,
        line: None,
        entry: None,
        shown,
        thread: None,
        audience_rev: None,
        revision: 0,
        state: CardState::Open,
        verdict: None,
        deadline: None,
        seq: 0,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn named(count: usize, chars: usize) -> Vec<String> {
        (0..count).map(|at| format!("{at:0chars$}")).collect()
    }

    fn group(label: &'static str, count: usize, chars: usize) -> Group {
        Group::of(label, named(count, chars))
    }

    /// Every name is there or is counted among those left out, whatever there
    /// is of each kind, and the card holds it.
    #[test]
    fn a_checklist_names_or_counts_everything_and_is_never_more_than_a_card_holds() {
        for (few, many, chars) in [(1, 1, 1), (3, 40, 80), (3, 5_000, 80), (5_000, 5_000, 400)] {
            let groups = [
                group("one", many, chars),
                group("two", few, chars),
                group("three", many, chars),
            ];
            let facts = facts(&groups);
            assert!(facts.len() <= MAX_FACTS, "{}", facts.len());
            for group in &groups {
                let own: Vec<_> = facts
                    .iter()
                    .filter(|fact| fact.label == group.label)
                    .collect();
                let mut told = 0;
                for fact in &own {
                    assert!(fact.value.chars().count() <= MAX_VALUE_CHARS);
                    let (names, left) = match fact.value.split_once(" and ") {
                        Some((names, left)) => (names, left.strip_suffix(" more").unwrap()),
                        None => (fact.value.as_str(), "0"),
                    };
                    told += names.split(", ").count() + left.parse::<usize>().unwrap();
                }
                assert_eq!(told, group.names.len(), "{}", group.label);
            }
        }
    }

    #[test]
    fn names_are_told_in_their_order_and_the_last_line_says_how_many_are_left() {
        let names = named(12, 100);
        let whole = lines(&names, 9, None);
        assert_eq!(
            whole,
            [&names[..4], &names[4..8], &names[8..]].map(|it| it.join(", "))
        );
        let cut = lines(&names, 2, None);
        let last = format!("{} and 4 more", names[4..8].join(", "));
        assert_eq!(cut, [names[..4].join(", "), last.clone()]);
        // Where each is to be answered for, it says where they all are.
        let cut = lines(&names, 2, Some("Settings → Devices"));
        assert_eq!(cut[1], format!("{last}, in Settings → Devices"));
        assert!(cut[1].chars().count() <= MAX_VALUE_CHARS);
    }
}
