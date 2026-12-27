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
        compendium_seeded: Athanor,
        compendium_shipped: Home,
        compendium_sources: Athanor,
        compendium_builds: Athanor,
        compendium_orders: Home,
        compendium_registries: Athanor,
        compendium_registry_defaults: Home,
        compendium_frame_state: Either,
        compendium_frame_sent: Athanor,
        compendium_pages: Shared,
        compendium_layouts: Athanor,
        compendium_canvas_prefs: Athanor,
        compendium_opened: Either,
        compendium_served: Home,
        compendium_outbox_cursors: Home,
        compendium_parked: Home,
    }
    blobs {
        compendium_versions.artifact_digest held_by artifact_holder,
        compendium_sources.files_digest held_by files_holder,
        compendium_builds.sources_digest held_by sources_holder,
        compendium_builds.log_digest held_by log_holder,
        compendium_pages.files_digest held_by files_holder,
    }
}

arca::statements! { CompendiumTables;
    // An entry's versions, by the one named or by the one that runs.
    VERSION = query "SELECT v.entry, v.version, v.manifest, v.artifact_digest, v.artifact_bytes,
            v.wit, v.functions, v.provenance
        FROM own_compendium_versions v WHERE v.entry = :entry AND v.version = :version";
    DIGESTS = query "SELECT v.manifest_digest, v.artifact_digest, v.wit_digest, v.provenance
        FROM own_compendium_versions v WHERE v.entry = :entry AND v.version = :version";
    ACTIVE_VERSION = query "SELECT v.entry, v.version, v.manifest, v.artifact_digest, v.artifact_bytes,
            v.wit, v.functions, v.provenance
        FROM own_compendium_activations a JOIN own_compendium_versions v
            ON v.entry = a.entry AND v.version = a.version
        WHERE a.entry = :entry";
    VERSIONS = query "SELECT v.version, v.manifest_digest, v.provenance, v.stored_at
        FROM own_compendium_versions v WHERE v.entry = :entry ORDER BY v.version";
    // One of its versions says what an entry is: the one that runs, or the
    // last that was stored where none does.
    ENTRIES = query "SELECT e.entry, e.origin, e.revision, a.version AS active, a.follows, v.version, v.manifest
        FROM own_compendium_entries e
        LEFT JOIN own_compendium_activations a ON a.entry = e.entry
        JOIN own_compendium_versions v ON v.entry = e.entry
        WHERE e.entry > :after AND v.version = coalesce(a.version, (SELECT w.version
            FROM own_compendium_versions w WHERE w.entry = e.entry
            ORDER BY w.stored_at DESC, w.version DESC LIMIT 1))
        ORDER BY e.entry LIMIT :most";
    ENTRY = query "SELECT e.origin, e.revision FROM own_compendium_entries e WHERE e.entry = :entry";
    ADD_ENTRY = insert compendium_entries (entry, origin, revision, forked_from);
    TOUCH_ENTRY = update compendium_entries set "revision = revision + 1" where "entry = :entry";
    DROP_ENTRY = delete compendium_entries where "entry = :entry";
    ADD_VERSION = insert compendium_versions (entry, version, manifest, manifest_digest,
        artifact_digest, artifact_holder, artifact_bytes, wit, wit_digest, functions, provenance,
        stored_at);
    DROP_VERSIONS = delete compendium_versions where "entry = :entry";

    ACTIVATION = query "SELECT a.version, a.follows, a.changes, a.revision
        FROM own_compendium_activations a WHERE a.entry = :entry";
    ADD_ACTIVATION = insert compendium_activations (entry, version, follows, changes, revision);
    SET_ACTIVATION = update compendium_activations
        set "version = :version, follows = :follows, changes = :changes, revision = :revision"
        where "entry = :entry";
    DROP_ACTIVATION = delete compendium_activations where "entry = :entry";

    SEEDED = query "SELECT count(*) AS n FROM own_compendium_seeded s WHERE s.entry = :entry";
    ADD_SEEDED = insert compendium_seeded (entry);
    SHIPPED = query "SELECT s.manifest_digest, s.artifact_digest, s.wit_digest
        FROM compendium_shipped s WHERE s.entry = :entry";
    ADD_SHIPPED = insert compendium_shipped (entry, manifest_digest, artifact_digest, wit_digest);

    SOURCE = query "SELECT s.revision, s.files_digest, s.files_bytes, s.forked_from
        FROM own_compendium_sources s WHERE s.entry = :entry";
    FORKS = query "SELECT count(*) AS n FROM own_compendium_entries e
        WHERE e.forked_from >= :from AND e.forked_from < :until";
    ADD_SOURCE = insert compendium_sources (entry, revision, files_digest, files_holder,
        files_bytes, forked_from);
    SET_SOURCE = update compendium_sources
        set "revision = :revision, files_digest = :files_digest, files_holder = :files_holder, files_bytes = :files_bytes"
        where "entry = :entry";
    DROP_SOURCE = delete compendium_sources where "entry = :entry";

    BUILD = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by
        FROM own_compendium_builds b WHERE b.build = :build";
    BUILD_CALLED = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by
        FROM own_compendium_builds b WHERE b.call_key = :call_key";
    LAST_BUILD = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by
        FROM own_compendium_builds b WHERE b.entry = :entry ORDER BY b.ordered_at DESC, b.build DESC LIMIT 1";
    ENDED_BUILDS = query "SELECT b.build FROM own_compendium_builds b
        WHERE b.entry = :entry AND b.state = 'ended' ORDER BY b.ordered_at DESC, b.build DESC";
    OPEN_BUILDS = query "SELECT b.build, b.entry, b.version, b.source_revision, b.sources_digest, b.sources_bytes,
            b.toolchain, b.libraries, b.state, b.generation, b.outcome, b.log_digest, b.log_bytes, b.ordered_by
        FROM own_compendium_builds b WHERE b.state <> 'ended' ORDER BY b.build";
    HOLDS_BUILD = query "SELECT count(*) AS n FROM own_compendium_builds b
        WHERE b.build = :build AND b.generation = :generation AND b.state <> 'ended'";
    ADD_BUILD = insert compendium_builds (build, entry, version, source_revision, sources_digest,
        sources_holder, sources_bytes, toolchain, libraries, state, generation, ordered_by, call_key, ordered_at);
    RUN_BUILD = update compendium_builds set "state = 'running', generation = :generation"
        where "build = :build AND state <> 'ended'";
    END_BUILD = update compendium_builds
        set "state = 'ended', outcome = :outcome, artifact_digest = :artifact_digest, log_digest = :log_digest, log_holder = :log_holder, log_bytes = :log_bytes, ended_at = :ended_at"
        where "build = :build AND state <> 'ended'";
    DROP_BUILD = delete compendium_builds where "build = :build";

    ORDERS = query "SELECT o.build, o.person, o.standing, o.generation, o.lapsed FROM compendium_orders o ORDER BY o.build";
    ORDER = query "SELECT o.build, o.person, o.standing, o.generation, o.lapsed FROM compendium_orders o WHERE o.build = :build";
    ADD_ORDER = insert compendium_orders (build, person, standing, generation, scope);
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

    STATE = query "SELECT s.key, s.value, s.revision, s.source_scopes, s.at
        FROM own_compendium_frame_state s WHERE s.binding = :binding AND s.key = :key";
    STATE_AFTER = query "SELECT s.key, s.value, s.revision, s.source_scopes, s.at
        FROM own_compendium_frame_state s
        WHERE s.binding = :binding AND s.key <> '' AND s.revision > :after ORDER BY s.revision";
    STATE_KEPT = query "SELECT count(s.value) AS keys, coalesce(sum(length(s.key) + length(CAST(s.value AS BLOB))), 0) AS bytes
        FROM own_compendium_frame_state s
        WHERE s.binding = :binding AND s.key <> '' AND s.key <> :key AND s.value IS NOT NULL";
    STATE_GONE = query "SELECT s.key, s.revision FROM own_compendium_frame_state s
        WHERE s.binding = :binding AND s.key <> '' AND s.value IS NULL ORDER BY s.revision DESC LIMIT 1 OFFSET :most";
    ADD_STATE = insert compendium_frame_state (binding, key, value, revision, source_scopes, at);
    SET_STATE = update compendium_frame_state
        set "value = :value, revision = :revision, source_scopes = :source_scopes, at = :at"
        where "binding = :binding AND key = :key";
    DROP_STATE = delete compendium_frame_state
        where "binding = :binding AND key <> '' AND value IS NULL AND revision <= :through";
    DROP_BINDING = delete compendium_frame_state where "binding = :binding";

    SENT_KEYS = query "SELECT s.key FROM own_compendium_frame_sent s
        WHERE s.thread_id = :thread ORDER BY s.key";
    ADD_SENT = insert compendium_frame_sent (thread_id, key);
    DROP_SENT = delete compendium_frame_sent where "thread_id = :thread";

    PAGE = query "SELECT p.entry, p.manifest, p.files_digest, p.files_bytes, p.revision
        FROM own_compendium_pages p";
    ADD_PAGE = insert compendium_pages (entry, manifest, manifest_digest, files_digest,
        files_holder, files_bytes, revision);
    DROP_PAGE = delete compendium_pages where "revision < :revision";

    LAYOUT = query "SELECT l.document, l.revision FROM own_compendium_layouts l";
    ADD_LAYOUT = insert compendium_layouts (document, revision);
    DROP_LAYOUT = delete compendium_layouts where "revision < :revision";

    PREFS = query "SELECT p.document, p.revision FROM own_compendium_canvas_prefs p
        WHERE p.entry = :entry";
    ADD_PREFS = insert compendium_canvas_prefs (entry, document, revision);
    SET_PREFS = update compendium_canvas_prefs set "document = :document, revision = :revision"
        where "entry = :entry";
    DROP_PREFS = delete compendium_canvas_prefs where "entry = :entry";

    OPENED = insert compendium_opened (call_key, frame_id);
    OPENED_BY = query "SELECT o.frame_id FROM own_compendium_opened o WHERE o.call_key = :call_key";
    SERVES = insert compendium_served (frame_id, entry, manifest, files_scope, files_digest,
        files_bytes, subject);
    SERVED = query "SELECT s.entry, s.manifest, s.files_scope, s.files_digest, s.files_bytes
        FROM compendium_served s WHERE s.frame_id = :frame_id";
    OPENED_ON = query "SELECT s.subject FROM compendium_served s WHERE s.frame_id = :frame_id";
    FIRST_SERVED = query "SELECT s.frame_id FROM compendium_served s ORDER BY s.frame_id LIMIT 8";
    SERVES_NO_MORE = delete compendium_served where "frame_id = :frame_id";
    SERVES_NONE_OF = delete compendium_served where "files_scope = :files_scope";
    SERVED_OF = query "SELECT s.frame_id FROM compendium_served s
        WHERE s.files_scope = :files_scope AND s.entry >= :from AND s.entry < :until";
    OPENED_NO_MORE = delete compendium_opened where "frame_id = :frame_id";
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
