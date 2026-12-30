// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Deleting what an erased scope left here, without looking at it.

use arca::{Consumer, ConsumerSpec, Delivered, PurgeCap, Purged, Reaction, Value, WriteTx};
use prima::{Refusal, ScopeId};
use sanctum::{ATHANOR_PURGING, SHARED_THREAD_PURGING};

use crate::tables::{
    CURSORS, DROP_ATTACHED_OF, DROP_COUNTED_OF, DROP_DISK_OF, DROP_DUE_OF, DROP_FOLDERS_OF,
    DROP_LIVE_OF, DROP_SLUGS_OF, DROP_SWEEPS_OF, DROP_TOOL_ASKS_OF, DROP_TREES_OF, DROP_USE_OF,
    GIVEN_UP, OpusTables,
};
use crate::{Opus, loci};

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u32 = 500;

/// Deletes the rows and the blobs of an athanor or of a shared thread. The
/// capability it is handed deletes and does nothing else, so nothing of
/// what it deletes is read, and nobody need sit there any more. What Locus
/// has of an athanor is removed once its last row went.
pub(crate) struct Purge(pub(crate) Opus);

impl Consumer for Purge {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "The runs and the files of something that is being erased are still stored.",
    };
    /// It deletes what is being erased, which gives back what the disk has too
    /// little of.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let gone = opus.sanctum.reactions().purge(tx, record)?;
        let reaction = batch(tx, &gone, BATCH)?;
        if let (Reaction::Done, ScopeId::Athanor(athanor)) = (&reaction, gone.scope()) {
            let opus = opus.clone();
            tx.after_commit(move || opus.erased_disk(athanor));
        }
        Ok(reaction)
    }
}

/// Deletes up to `most` rows of the scope `gone` names. The record comes
/// again until none is left. What the home's own lists have of it goes with
/// the first of them, but for what was counted for it and the trees of its
/// runs, of which there is more with each day: up to `most` rows of those go
/// at a time, before its own do.
/// Where an athanor's disk is goes with the last.
pub(crate) fn batch<'x>(
    tx: &WriteTx<'x>,
    gone: &PurgeCap<'x>,
    most: u32,
) -> Result<Reaction, Refusal> {
    let scope = gone.scope().to_string();
    let home = tx.home::<OpusTables>();
    for lists in [
        DROP_LIVE_OF,
        DROP_DUE_OF,
        DROP_SLUGS_OF,
        DROP_ATTACHED_OF,
        DROP_FOLDERS_OF,
        DROP_COUNTED_OF,
        DROP_TOOL_ASKS_OF,
        DROP_SWEEPS_OF,
    ] {
        home.run(lists, [("scope", Value::Text(&scope))])?;
    }
    let counted = [
        ("scope", Value::Text(&scope)),
        ("most", Value::Integer(most.into())),
    ];
    for many in [DROP_USE_OF, DROP_TREES_OF] {
        if home.run(many, counted)?.0 == u64::from(most) {
            return Ok(Reaction::More);
        }
    }
    if let Purged::More = tx.purge(gone).rows::<OpusTables>(most)? {
        return Ok(Reaction::More);
    }
    // Where its disk is goes last, as its node is told whose that was: whoever
    // has nodes be rid of what is nobody's knows both, or neither.
    if let ScopeId::Athanor(athanor) = gone.scope() {
        loci::rows::leaves(&home, athanor)?;
        home.run(DROP_DISK_OF, [("scope", Value::Text(&scope))])?;
    }
    Ok(Reaction::Done)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::os::unix::fs::DirBuilderExt;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    use arca::testkit::{by_hand, clock, opening_in, read_by_hand};
    use arca::{Lane, TableScope};
    use prima::ScopeId;
    use sanctum::testing::{athanor_of, people};

    use super::*;

    /// The home's own lists that are of nobody: where each consumer stands,
    /// what it gave up on, how far each role's report was read, and which nodes
    /// may have what is nobody's.
    const NOBODYS: [&str; 4] = [
        "opus_cursors",
        "opus_parked",
        "opus_usage_reports",
        "opus_disks_left",
    ];

    /// A home's folder, which goes with the test however it ends.
    struct Folder(PathBuf);

    impl Folder {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let next = NEXT.fetch_add(1, Ordering::Relaxed);
            let name = format!("opus-purge-{}-{next}", std::process::id());
            let folder = std::env::temp_dir().join(name);
            let made = std::fs::DirBuilder::new().mode(0o700).create(&folder);
            made.unwrap();
            Self(folder)
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The one value each row of `sql` has.
    fn asked(folder: &Path, sql: &str) -> Vec<String> {
        let rows = read_by_hand(folder, sql).into_iter();
        rows.map(|mut row| row.remove(0).1).collect()
    }

    /// Every list of the home's own that names whose a row is, with the
    /// column that says so.
    fn lists(folder: &Path) -> Vec<(&'static str, String)> {
        let own = crate::DOMAIN.tables.iter();
        let own = own.filter(|table| table.scope == TableScope::Home);
        let named = own.filter_map(|table| {
            let columns = format!(
                "SELECT name FROM pragma_table_info('{}')
                 WHERE name IN ('athanor_id', 'scope_id')",
                table.name
            );
            let mut column = asked(folder, &columns);
            if column.is_empty() {
                assert!(NOBODYS.contains(&table.name), "{} is whose?", table.name);
                return None;
            }
            Some((table.name, column.remove(0)))
        });
        named.collect()
    }

    /// Writes a row of `table` that is `scope`'s, whatever else it says.
    fn write(folder: &Path, table: &str, column: &str, scope: &str) {
        let of = format!("SELECT name, type FROM pragma_table_info('{table}')");
        let (names, values): (Vec<_>, Vec<_>) = read_by_hand(folder, &of)
            .into_iter()
            .map(|mut row| {
                let (kind, name) = (row.remove(1).1, row.remove(0).1);
                let value = match (name == column, kind == "INTEGER") {
                    (true, _) => format!("'{scope}'"),
                    (_, true) => "1".to_owned(),
                    // One row of each scope: no two are alike.
                    _ => format!("'of {scope}'"),
                };
                (name, value)
            })
            .unzip();
        let (names, values) = (names.join(", "), values.join(", "));
        by_hand(
            folder,
            &format!(
                "PRAGMA ignore_check_constraints = ON;
                 INSERT INTO {table} ({names}) VALUES ({values})"
            ),
        );
    }

    /// What the home's own lists have of an erased scope goes with it, and
    /// what they have of any other stays, in each of them there is.
    #[tokio::test]
    async fn no_list_of_the_homes_own_keeps_anything_of_an_erased_scope() {
        let held = Folder::new();
        let folder = held.0.as_path();
        let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
        let opening = opening_in(folder, None, &domains, &clock()).unwrap();
        let [gone, stays] = [0, 1].map(|n| ScopeId::Athanor(athanor_of(people().seated[n])));
        let lists = lists(folder);
        assert!(lists.len() >= 6, "{lists:?}");
        for (table, column) in &lists {
            for scope in [gone, stays] {
                write(folder, table, column, &scope.to_string());
            }
        }

        let (store, cap) = (opening.store, opening.cap);
        let went = store.write(Lane::Normal, move |tx| {
            batch(tx, &PurgeCap::mint(&cap, tx, gone), BATCH)
        });
        assert_eq!(went.await.unwrap(), Reaction::Done);

        let mut kept = BTreeSet::new();
        for (table, column) in &lists {
            let whose = asked(folder, &format!("SELECT {column} FROM {table}"));
            assert_eq!(whose, [stays.to_string()], "{table}");
            kept.insert(*table);
        }
        assert_eq!(kept.len(), lists.len());
    }

    /// What was counted for an athanor goes so many rows at a time, as its own
    /// rows do, and another's stays.
    #[tokio::test]
    async fn what_was_counted_for_an_erased_athanor_goes_in_batches() {
        let held = Folder::new();
        let folder = held.0.as_path();
        let domains = [sanctum::DOMAIN, compendium::DOMAIN, crate::DOMAIN];
        let opening = opening_in(folder, None, &domains, &clock()).unwrap();
        let [gone, stays] = [0, 1].map(|n| ScopeId::Athanor(athanor_of(people().seated[n])));
        for scope in [gone, stays] {
            let counted = format!(
                "INSERT INTO opus_usage (athanor_id, day, role, boot, kind, subject, amount)
                 SELECT '{scope}', value, 'runtime', 'a', 'run', '', 1
                 FROM json_each('[1, 2, 3, 4, 5]')"
            );
            by_hand(folder, &counted);
        }

        let mut cap = opening.cap;
        for left in [3, 1, 0] {
            let went = opening.store.write(Lane::Normal, move |tx| {
                let reaction = batch(tx, &PurgeCap::mint(&cap, tx, gone), 2)?;
                Ok::<_, Refusal>((reaction, cap))
            });
            let (reaction, back) = went.await.unwrap();
            cap = back;
            assert_eq!(reaction == Reaction::Done, left == 0);
            let rows = "SELECT count(*) FROM opus_usage GROUP BY athanor_id ORDER BY count(*)";
            let rows = asked(folder, rows);
            let left = (left > 0).then(|| left.to_string());
            let kept: Vec<_> = left.into_iter().chain(["5".to_owned()]).collect();
            assert_eq!(rows, kept);
        }
    }
}
