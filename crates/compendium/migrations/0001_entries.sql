-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The entries each athanor holds, their versions and which one runs; what
-- its person writes entries from and what is built of it; and what its
-- frames keep.

-- An entry, by its reference without a version. `forked_from` is the version
-- its person made it from, where they did.
CREATE TABLE compendium_entries (
    athanor_id  TEXT    NOT NULL,
    entry       TEXT    NOT NULL,
    origin      TEXT    NOT NULL CHECK (origin IN ('seed', 'built', 'pulled', 'forked')),
    revision    INTEGER NOT NULL,
    forked_from TEXT,
    PRIMARY KEY (athanor_id, entry)
) STRICT;

-- One version. Its row is written once and never changed. `wit` and
-- `functions` are a reagent's: its WIT by path, and its functions document.
CREATE TABLE compendium_versions (
    athanor_id      TEXT    NOT NULL,
    entry           TEXT    NOT NULL,
    version         TEXT    NOT NULL,
    manifest        TEXT    NOT NULL,
    manifest_digest TEXT    NOT NULL,
    artifact_digest TEXT    NOT NULL,
    artifact_holder TEXT    NOT NULL,
    artifact_bytes  INTEGER NOT NULL,
    wit             TEXT,
    wit_digest      TEXT,
    functions       TEXT,
    provenance      TEXT    NOT NULL,
    stored_at       INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, entry, version),
    FOREIGN KEY (athanor_id, entry) REFERENCES compendium_entries (athanor_id, entry)
) STRICT;

-- The one version of an entry the athanor runs. `changes` is what its person
-- changed of the defaults, which every later version keeps.
CREATE TABLE compendium_activations (
    athanor_id TEXT    NOT NULL,
    entry      TEXT    NOT NULL,
    version    TEXT    NOT NULL,
    follows    TEXT    NOT NULL CHECK (follows IN ('release', 'pinned')),
    changes    TEXT,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, entry),
    FOREIGN KEY (athanor_id, entry, version)
        REFERENCES compendium_versions (athanor_id, entry, version)
) STRICT;

-- Every entry a release ever gave the athanor. An entry that is removed goes
-- with all its versions, and its row here stays: what its person removed is
-- told by it from what they never had.
CREATE TABLE compendium_seeded (
    athanor_id TEXT NOT NULL,
    entry      TEXT NOT NULL,
    PRIMARY KEY (athanor_id, entry)
) STRICT;

-- What each version that any athanor was given of a release came to, by the
-- reference that names it: a later release that ships other bytes under the
-- same version is found by these before anyone's rows are looked at. What a
-- reagent says of itself in its WIT is one of them. It does not say whose they
-- are.
CREATE TABLE compendium_shipped (
    entry           TEXT NOT NULL PRIMARY KEY,
    manifest_digest TEXT NOT NULL,
    artifact_digest TEXT NOT NULL,
    wit_digest      TEXT
) STRICT;

-- A source tree its person edits. `forked_from` is the version it began as.
CREATE TABLE compendium_sources (
    athanor_id   TEXT    NOT NULL,
    entry        TEXT    NOT NULL,
    revision     INTEGER NOT NULL,
    files_digest TEXT    NOT NULL,
    files_holder TEXT    NOT NULL,
    files_bytes  INTEGER NOT NULL,
    forked_from  TEXT,
    PRIMARY KEY (athanor_id, entry)
) STRICT;

-- One build order. It keeps its own copy of the sources it is of, so the
-- same order can be run again, and `generation` is the opening that runs it.
CREATE TABLE compendium_builds (
    athanor_id      TEXT    NOT NULL,
    build           TEXT    NOT NULL,
    entry           TEXT    NOT NULL,
    version         TEXT    NOT NULL,
    source_revision INTEGER NOT NULL,
    sources_digest  TEXT    NOT NULL,
    sources_holder  TEXT    NOT NULL,
    sources_bytes   INTEGER NOT NULL,
    toolchain       TEXT    NOT NULL,
    libraries       TEXT    NOT NULL,
    state           TEXT    NOT NULL CHECK (state IN ('queued', 'running', 'ended')),
    generation      INTEGER NOT NULL,
    outcome         TEXT,
    artifact_digest TEXT,
    log_digest      TEXT,
    log_holder      TEXT,
    log_bytes       INTEGER,
    ordered_by      TEXT    NOT NULL,
    call_key        TEXT,
    ordered_at      INTEGER NOT NULL,
    ended_at        INTEGER,
    PRIMARY KEY (athanor_id, build)
) STRICT;

-- The build orders that have not ended, whoever's they are: what the next
-- opening goes on with. Its athanor's own rows say the rest: `scope` is that
-- athanor, by which its orders go when it is erased. One that `lapsed` is not
-- run again: its build ends once its person is let in.
CREATE TABLE compendium_orders (
    build      TEXT    NOT NULL PRIMARY KEY,
    person     TEXT    NOT NULL,
    standing   TEXT,
    generation INTEGER NOT NULL,
    lapsed     INTEGER NOT NULL DEFAULT 0 CHECK (lapsed IN (0, 1)),
    scope      TEXT    NOT NULL
) STRICT;

-- The registries an athanor uses and which of its namespaces come from
-- where: a document, with the id of the credential for each and no
-- credential. An athanor has one row, at the revision it stands at.
CREATE TABLE compendium_registries (
    athanor_id TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    document   TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, revision)
) STRICT;

-- The same for whoever chose nothing, as the home's administrator set it:
-- one row for the home.
CREATE TABLE compendium_registry_defaults (
    revision INTEGER NOT NULL PRIMARY KEY,
    document TEXT    NOT NULL
) STRICT;

-- What frames keep, a key at a time. `scope_id` is an athanor, for its
-- person's own threads and its tinctures, or a shared thread. `revision` is
-- the binding's, risen with each write, and a key that was removed keeps its
-- row without a value for as long as somebody may have to hear of it. The key
-- of no name is the binding's own row: its revision, and as its value the one
-- up to which keys that were removed are forgotten.
-- `source_scopes` is what a run or a turn drew the value from.
CREATE TABLE compendium_frame_state (
    scope_id      TEXT    NOT NULL,
    binding       TEXT    NOT NULL,
    key           TEXT    NOT NULL,
    value         TEXT,
    revision      INTEGER NOT NULL,
    source_scopes TEXT    NOT NULL,
    at            INTEGER NOT NULL,
    PRIMARY KEY (scope_id, binding, key)
) STRICT;

-- The keys a page said to its person's Aqua, in the thread of theirs it
-- draws, that the Aqua was not told of yet. A thread that has any is owed one
-- record, however many it has.
CREATE TABLE compendium_frame_sent (
    athanor_id TEXT NOT NULL,
    thread_id  TEXT NOT NULL,
    key        TEXT NOT NULL,
    PRIMARY KEY (athanor_id, thread_id, key)
) STRICT;

-- A shared thread's own copy of the canvas that draws it: one row, at the
-- revision it stands at.
CREATE TABLE compendium_pages (
    shared_thread_id TEXT    NOT NULL,
    revision         INTEGER NOT NULL,
    entry            TEXT    NOT NULL,
    manifest         TEXT    NOT NULL,
    manifest_digest  TEXT    NOT NULL,
    files_digest     TEXT    NOT NULL,
    files_holder     TEXT    NOT NULL,
    files_bytes      INTEGER NOT NULL,
    PRIMARY KEY (shared_thread_id, revision)
) STRICT;

-- A person's layout: one row, at the revision it stands at.
CREATE TABLE compendium_layouts (
    athanor_id TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    document   TEXT    NOT NULL,
    PRIMARY KEY (athanor_id, revision)
) STRICT;

-- What a canvas keeps for its person: one document for each canvas, whichever
-- version of it is open, at the revision it stands at.
CREATE TABLE compendium_canvas_prefs (
    athanor_id TEXT    NOT NULL,
    entry      TEXT    NOT NULL,
    document   TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, entry)
) STRICT;

-- The frame a keyed call opened, for the same call made again. `call_key` is
-- of the person who called and their own key.
CREATE TABLE compendium_opened (
    scope_id TEXT NOT NULL,
    call_key TEXT NOT NULL,
    frame_id TEXT NOT NULL,
    PRIMARY KEY (scope_id, call_key)
) STRICT;

-- What each open frame is served: a frame's address is all that asks for its
-- files, and says nothing of whose athanor they are in. `subject` is what it
-- was opened on, as whoever opened it said: a kind and an id, which let it
-- read nothing.
CREATE TABLE compendium_served (
    frame_id     TEXT    NOT NULL PRIMARY KEY,
    entry        TEXT    NOT NULL,
    manifest     TEXT    NOT NULL,
    files_scope  TEXT    NOT NULL,
    files_digest TEXT    NOT NULL,
    files_bytes  INTEGER NOT NULL,
    subject      TEXT
) STRICT;

-- Where Compendium's consumers of records stand, and what they gave up on.
-- The store writes both.
CREATE TABLE compendium_outbox_cursors (
    consumer TEXT    NOT NULL PRIMARY KEY,
    seq      INTEGER NOT NULL
) STRICT;

CREATE TABLE compendium_parked (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    at       INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
