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
        compendium_entries: Athanor,
        compendium_versions: Athanor,
        compendium_activations: Athanor,
        compendium_chosen: Athanor,
        compendium_changes: Athanor,
        compendium_seeded: Athanor,
        compendium_shipped: Home,
        compendium_sources: Athanor,
        compendium_source_revisions: Athanor,
        compendium_builds: Athanor,
        compendium_orders: Home,
        compendium_registries: Athanor,
        compendium_registry_defaults: Home,
        compendium_outbox_cursors: Home,
        compendium_parked: Home,
    }
    blobs {
        compendium_versions.artifact_digest held_by artifact_holder,
        compendium_sources.files_digest held_by files_holder,
        compendium_builds.sources_digest held_by sources_holder,
        compendium_builds.log_digest held_by log_holder,
    }
    row_bytes {
        compendium_versions.stored_bytes,
        compendium_changes.stored_bytes,
    }
    sources {
        compendium_versions (entry, version, manifest, wit, functions, scroll_files) from source_scopes,
        compendium_changes (changes) from source_scopes,
        compendium_sources (entry, files_digest) from source_scopes,
        compendium_builds (version, sources_digest, libraries) from source_scopes,
    }
    sourceless {
        compendium_entries: "An entry's name is on each of its versions, which have them.",
        compendium_activations: "Which of its versions runs.",
        compendium_chosen: "Which of them ever did.",
        compendium_seeded: "What a release gave.",
        compendium_source_revisions: "A number.",
        compendium_registries: "A person alone sets them.",
    }
}

arca::statements! { CompendiumTables;
    // An entry's versions, by the one named or by the one that runs.
    VERSION = query "SELECT v.entry, v.version, v.manifest, v.artifact_digest, v.artifact_bytes,
            v.wit, v.functions, v.libraries, v.scroll_files, v.provenance, v.source_scopes,
            EXISTS (SELECT 1 FROM own_compendium_chosen c WHERE c.entry = v.entry AND c.version = v.version) AS chosen
        FROM own_compendium_versions v WHERE v.entry = :entry AND v.version = :version";
    DIGESTS = query "SELECT v.manifest_digest, v.artifact_digest, v.wit_digest, v.provenance
        FROM own_compendium_versions v WHERE v.entry = :entry AND v.version = :version";
    ACTIVE_VERSION = query "SELECT v.entry, v.version, v.manifest, v.artifact_digest, v.artifact_bytes,
            v.wit, v.functions, v.libraries, v.scroll_files, v.provenance, v.source_scopes,
            EXISTS (SELECT 1 FROM own_compendium_chosen c WHERE c.entry = v.entry AND c.version = v.version) AS chosen
        FROM own_compendium_activations a JOIN own_compendium_versions v
            ON v.entry = a.entry AND v.version = a.version
        WHERE a.entry = :entry";
    MANIFESTS = query "SELECT v.entry, v.version, v.manifest
        FROM own_compendium_versions v WHERE v.entry = :entry ORDER BY v.version";
    // Of the scrolls alone, whose references all begin so.
    ACTIVE_SCROLLS = query "SELECT v.entry, v.version, v.artifact_digest, v.artifact_bytes, v.scroll_files,
            v.source_scopes
        FROM own_compendium_activations a JOIN own_compendium_versions v
            ON v.entry = a.entry AND v.version = a.version
        WHERE a.entry >= 's:' AND a.entry < 's;' ORDER BY a.entry";
    VERSIONS = query "SELECT v.entry, v.version, v.manifest_digest, v.provenance, v.stored_at, v.source_scopes,
            EXISTS (SELECT 1 FROM own_compendium_chosen c WHERE c.entry = v.entry AND c.version = v.version) AS chosen
        FROM own_compendium_versions v WHERE v.entry = :entry ORDER BY v.version";
    // One of its versions says what an entry is and where it came from: the
    // one that runs, or the last that was stored where none does.
    ENTRIES = query "SELECT e.entry AS entry, a.version AS active, a.follows, v.version, v.manifest,
            v.provenance, v.source_scopes
        FROM own_compendium_entries e
        LEFT JOIN own_compendium_activations a ON a.entry = e.entry
        JOIN own_compendium_versions v ON v.entry = e.entry
        WHERE e.entry > :after AND v.version = coalesce(a.version, (SELECT w.version
            FROM own_compendium_versions w WHERE w.entry = e.entry
            ORDER BY w.stored_at DESC, w.version DESC LIMIT 1))
        UNION ALL SELECT s.entry AS entry, NULL, NULL, NULL, NULL, NULL, s.source_scopes FROM own_compendium_sources s
        WHERE s.entry > :after AND NOT EXISTS (SELECT 1 FROM own_compendium_entries o WHERE o.entry = s.entry)
        ORDER BY entry LIMIT :most";
    ENTRY = query "SELECT e.origin, e.revision FROM own_compendium_entries e WHERE e.entry = :entry";
    ADD_ENTRY = insert compendium_entries (entry, origin, revision, forked_from);
    TOUCH_ENTRY = update compendium_entries set "revision = revision + 1" where "entry = :entry";
    DROP_ENTRY = delete compendium_entries where "entry = :entry";
    ADD_VERSION = insert compendium_versions (entry, version, manifest, manifest_digest,
        artifact_digest, artifact_holder, artifact_bytes, wit, wit_digest, functions, libraries, scroll_files,
        provenance, source_scopes, stored_bytes, stored_at);
    DROP_VERSIONS = delete compendium_versions where "entry = :entry";

    ACTIVATION = query "SELECT a.version, a.follows, c.changes, c.source_scopes, c.used_addresses, c.told_addresses, a.revision
        FROM own_compendium_activations a LEFT JOIN own_compendium_changes c ON c.entry = a.entry
        WHERE a.entry = :entry";
    ADD_ACTIVATION = insert compendium_activations (entry, version, follows, revision);
    SET_ACTIVATION = update compendium_activations
        set "version = :version, follows = :follows, revision = :revision"
        where "entry = :entry";
    // What the last activation of an entry left, of one that runs no version.
    SET_ASIDE = query "SELECT c.changes, c.source_scopes, c.used_addresses, c.told_addresses, coalesce(e.activation_revision, 0) AS activation_revision
        FROM own_compendium_entries e LEFT JOIN own_compendium_changes c ON c.entry = e.entry
        WHERE e.entry = :entry";
    SETS_ASIDE = update compendium_entries
        set "activation_revision = :activation_revision, revision = revision + 1"
        where "entry = :entry";
    DROP_ACTIVATION = delete compendium_activations where "entry = :entry";
    ADD_CHOSEN = insert compendium_chosen (entry, version);
    DROP_CHOSEN = delete compendium_chosen where "entry = :entry";
    DROP_CHOSEN_VERSION = delete compendium_chosen where "entry = :entry AND version = :version";
    ADD_CHANGES = insert compendium_changes (entry, changes, source_scopes, used_addresses, told_addresses, stored_bytes);
    SET_CHANGES = update compendium_changes
        set "changes = :changes, source_scopes = :source_scopes, used_addresses = :used_addresses, told_addresses = :told_addresses, stored_bytes = :stored_bytes"
        where "entry = :entry";
    DROP_CHANGES = delete compendium_changes where "entry = :entry";

    SEEDED = query "SELECT count(*) AS n FROM own_compendium_seeded s WHERE s.entry = :entry";
    ADD_SEEDED = insert compendium_seeded (entry);
    SHIPPED = query "SELECT s.manifest_digest, s.artifact_digest, s.wit_digest
        FROM compendium_shipped s WHERE s.entry = :entry";
    ADD_SHIPPED = insert compendium_shipped (entry, manifest_digest, artifact_digest, wit_digest);

    SOURCE = query "SELECT s.revision, s.files_digest, s.files_bytes, s.forked_from, s.source_scopes
        FROM own_compendium_sources s WHERE s.entry = :entry";
    FORKS = query "SELECT count(*) AS n FROM own_compendium_entries e
        WHERE e.forked_from >= :from AND e.forked_from < :until";
    ADD_SOURCE = insert compendium_sources (entry, revision, files_digest, files_holder,
        files_bytes, forked_from, source_scopes);
    SET_SOURCE = update compendium_sources
        set "revision = :revision, files_digest = :files_digest, files_holder = :files_holder, files_bytes = :files_bytes,
            source_scopes = :source_scopes"
        where "entry = :entry";
    LAST_REVISION = query "SELECT r.revision AS n FROM own_compendium_source_revisions r";
    ADD_REVISION = insert compendium_source_revisions (revision);
    DROP_REVISIONS = delete compendium_source_revisions where "revision < :revision";
    DROP_SOURCE = delete compendium_sources where "entry = :entry";

    BUILD = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by,
            b.source_scopes
        FROM own_compendium_builds b WHERE b.build = :build";
    BUILD_CALLED = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by,
            b.source_scopes
        FROM own_compendium_builds b WHERE b.call_key = :call_key";
    LAST_BUILD = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by,
            b.source_scopes
        FROM own_compendium_builds b WHERE b.entry = :entry ORDER BY b.ordered_at DESC, b.build DESC LIMIT 1";
    ENDED_BUILDS = query "SELECT b.build FROM own_compendium_builds b
        WHERE b.entry = :entry AND b.state = 'ended' ORDER BY b.ordered_at DESC, b.build DESC";
    OPEN_BUILDS = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by,
            b.source_scopes
        FROM own_compendium_builds b WHERE b.state <> 'ended' ORDER BY b.build";
    HOLDS_BUILD = query "SELECT count(*) AS n FROM own_compendium_builds b
        WHERE b.build = :build AND b.generation = :generation AND b.state <> 'ended'";
    ADD_BUILD = insert compendium_builds (build, entry, version, source_revision, sources_digest,
        sources_holder, sources_bytes, toolchain, libraries, state, generation, ordered_by, call_key, ordered_at,
        source_scopes);
    RUN_BUILD = update compendium_builds set "state = 'running', generation = :generation"
        where "build = :build AND state <> 'ended'";
    END_BUILD = update compendium_builds
        set "state = 'ended', outcome = :outcome, artifact_digest = :artifact_digest, log_digest = :log_digest, log_holder = :log_holder, log_bytes = :log_bytes, ended_at = :ended_at"
        where "build = :build AND state <> 'ended'";
    DROP_BUILD = delete compendium_builds where "build = :build";

    ORDERS = query "SELECT o.build, o.person, o.standing, o.generation, o.lapsed FROM compendium_orders o ORDER BY o.build";
    ORDER = query "SELECT o.build, o.person, o.standing, o.generation, o.lapsed FROM compendium_orders o WHERE o.build = :build";
    ADD_ORDER = insert compendium_orders (build, person, standing, generation, scope, record);
    // What ordered a build, by its place among the home's records.
    ASKED_BY = query "SELECT o.record AS n FROM compendium_orders o WHERE o.build = :build";
    SET_ORDER = update compendium_orders set "generation = :generation" where "build = :build";
    LAPSE_ORDER = update compendium_orders set "lapsed = 1" where "build = :build";
    DROP_ORDER = delete compendium_orders where "build = :build";
    DROP_ORDERS_OF = delete compendium_orders where "scope = :scope";

    REGISTRIES = query "SELECT r.document, r.revision FROM own_compendium_registries r";
    ADD_REGISTRIES = insert compendium_registries (document, revision);
    DROP_REGISTRIES = delete compendium_registries where "revision < :revision";
    DEFAULTS = query "SELECT d.document, d.revision FROM compendium_registry_defaults d";
    ADD_DEFAULTS = insert compendium_registry_defaults (document, revision);
    DROP_DEFAULTS = delete compendium_registry_defaults where "revision < :revision";
}

#[cfg(test)]
mod tests {
    use super::CompendiumTables;
    use crate::purge::Purge;
    use crate::seed::Fill;

    #[test]
    fn no_statement_can_tell_whether_anyone_else_is_in_the_home() {
        arca::testkit::check::<CompendiumTables>();
    }

    #[test]
    fn each_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<Fill>();
        arca::testkit::check_consumer::<Purge>();
    }
}
