// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach, and
//! every statement that reads or writes them.

/// Marks a statement as this crate's.
pub(crate) enum CompendiumTables {}

arca::domain! {
    CompendiumTables, prefix = "compendium_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        compendium_versions: Home,
        compendium_files: Home,
        compendium_athanor_entries: Athanor,
        compendium_opened: Athanor,
        compendium_cursors: Home,
        compendium_parked: Home,
    }
}

arca::statements! { CompendiumTables;
    // What a version was stored as, whoever holds it.
    VERSION = query "SELECT v.manifest, v.manifest_digest, v.artifact_digest
        FROM compendium_versions v WHERE v.entry = :entry";
    STORE = insert compendium_versions (entry, manifest, manifest_digest, artifact_digest, reagent);
    STORE_FILE = insert compendium_files (entry, path, content_type, bytes);
    FILE = query "SELECT f.content_type, f.bytes FROM compendium_files f
        WHERE f.entry = :entry AND f.path = :path";
    // A version this athanor holds, by its version or as the one it runs.
    HELD = query "SELECT e.entry, v.manifest, v.artifact_digest, coalesce(length(v.reagent), 0) AS size
        FROM own_compendium_athanor_entries e JOIN compendium_versions v ON v.entry = e.entry
        WHERE e.entry = :entry";
    ACTIVE = query "SELECT e.entry, v.manifest, v.artifact_digest, coalesce(length(v.reagent), 0) AS size
        FROM own_compendium_athanor_entries e JOIN compendium_versions v ON v.entry = e.entry
        WHERE e.name = :name AND e.active = 1";
    REAGENTS = query "SELECT v.reagent FROM own_compendium_athanor_entries e
        JOIN compendium_versions v ON v.entry = e.entry
        WHERE v.artifact_digest = :artifact_digest AND v.reagent IS NOT NULL ORDER BY e.entry";
    RUNS = query "SELECT count(*) AS n FROM own_compendium_athanor_entries e
        WHERE e.name = :name AND e.active = 1";
    HOLDS = query "SELECT count(*) AS n FROM own_compendium_athanor_entries e WHERE e.entry = :entry";
    HOLD = insert compendium_athanor_entries (entry, name, active);
    OPENED = insert compendium_opened (call_key, entry, frame_id);
    OPENED_BY = query "SELECT o.frame_id FROM own_compendium_opened o
        WHERE o.call_key = :call_key AND o.entry = :entry";
}

#[cfg(test)]
mod tests {
    use super::CompendiumTables;
    use crate::seed::Fill;

    #[test]
    fn no_statement_can_tell_whether_anyone_else_is_in_the_home() {
        arca::testkit::check::<CompendiumTables>();
    }

    #[test]
    fn the_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<Fill>();
    }
}
