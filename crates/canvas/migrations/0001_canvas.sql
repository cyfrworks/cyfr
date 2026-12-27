-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Each thread's canvas. `scope_id` is the athanor of an own thread's person,
-- or the shared thread itself, whose id is then `thread_id` too. A canvas
-- nobody has drawn on has no row anywhere.
CREATE TABLE canvas_scenes (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK (revision > 0),
    PRIMARY KEY (scope_id, thread_id)
) STRICT, WITHOUT ROWID;

CREATE TABLE canvas_nodes (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    node TEXT NOT NULL,
    kind TEXT NOT NULL,
    -- What it is inside. None on the board itself.
    inside TEXT,
    place INTEGER NOT NULL,
    -- Its properties, as JSON.
    props TEXT NOT NULL,
    -- When each was written last, by whom, and since when it is there.
    marks TEXT NOT NULL,
    -- The nodes it holds on to and the assets it names, each as a JSON list.
    holds TEXT NOT NULL,
    assets TEXT NOT NULL,
    -- Where the layout puts it. Nothing in a scene has a rectangle.
    x INTEGER,
    y INTEGER,
    w INTEGER,
    h INTEGER,
    made INTEGER NOT NULL,
    changed INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    by_hand INTEGER NOT NULL CHECK (by_hand IN (0, 1)),
    -- Of a control: how many people used it, who did last, and when.
    people INTEGER NOT NULL,
    used_at INTEGER,
    used_by TEXT,
    -- What it comes to among a canvas's bounds.
    bytes INTEGER NOT NULL,
    copies INTEGER NOT NULL,
    triangles INTEGER NOT NULL,
    memory INTEGER NOT NULL,
    -- Everything any write it took was made from, as JSON.
    source_scopes TEXT NOT NULL,
    PRIMARY KEY (scope_id, thread_id, node),
    CHECK ((x IS NULL) = (h IS NULL)),
    CHECK ((used_at IS NULL) = (used_by IS NULL)),
    CHECK ((used_at IS NULL) = (people = 0))
) STRICT;

-- What was removed, for as long as the revision that did is among those a
-- reader may still come back from.
CREATE TABLE canvas_gone (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    node TEXT NOT NULL,
    revision INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    by_hand INTEGER NOT NULL CHECK (by_hand IN (0, 1)),
    PRIMARY KEY (scope_id, thread_id, node)
) STRICT, WITHOUT ROWID;

-- What each revision touched, by the ids of the nodes: none where that is
-- more than one item of a stream holds.
CREATE TABLE canvas_log (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    by_hand INTEGER NOT NULL CHECK (by_hand IN (0, 1)),
    nodes TEXT,
    at INTEGER NOT NULL,
    PRIMARY KEY (scope_id, thread_id, revision)
) STRICT;

-- What undoes each revision, with what every value of it was written from.
CREATE TABLE canvas_history (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    by_hand INTEGER NOT NULL CHECK (by_hand IN (0, 1)),
    pieces TEXT NOT NULL,
    -- The assets it could bring back, as a JSON list.
    assets TEXT NOT NULL,
    size INTEGER NOT NULL,
    PRIMARY KEY (scope_id, thread_id, revision)
) STRICT;

-- The files a canvas holds copies of. None changes: another file is another
-- asset.
CREATE TABLE canvas_assets (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    asset TEXT NOT NULL,
    digest TEXT NOT NULL,
    -- Whose the bytes are, for the blob they are.
    holder TEXT NOT NULL,
    media TEXT NOT NULL,
    size INTEGER NOT NULL,
    texture_bytes INTEGER NOT NULL,
    width INTEGER,
    height INTEGER,
    -- Of a model: its facts, and which nodes of its file are parts, as JSON.
    model TEXT,
    -- Who brought it.
    person_id TEXT NOT NULL,
    source_scopes TEXT NOT NULL,
    at INTEGER NOT NULL,
    -- Of a model: what its file calls its parts and its movements, as JSON. It
    -- may be longer than all the rest, and is the last of a row, so that
    -- nobody who does not ask for it reads past anything of it.
    names TEXT,
    PRIMARY KEY (scope_id, thread_id, asset),
    UNIQUE (scope_id, holder),
    CHECK ((width IS NULL) = (height IS NULL)),
    CHECK ((model IS NULL) = (names IS NULL))
) STRICT;

CREATE INDEX canvas_assets_by_digest ON canvas_assets (scope_id, thread_id, digest);

-- What each person last did with each control.
CREATE TABLE canvas_acts (
    scope_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    node TEXT NOT NULL,
    made INTEGER NOT NULL,
    person_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    did TEXT NOT NULL,
    source_scopes TEXT NOT NULL,
    at INTEGER NOT NULL,
    -- The revision that removed the control, for as long as that can be undone.
    gone_at INTEGER,
    PRIMARY KEY (scope_id, thread_id, node, made, person_id)
) STRICT;

CREATE INDEX canvas_acts_by_revision ON canvas_acts (scope_id, thread_id, node, made, revision);

-- What each keyed call was answered, among its caller's own rows, for as long
-- as the Gate keeps its key.
CREATE TABLE canvas_answers (
    athanor_id TEXT NOT NULL,
    idem TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    answer TEXT NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, idem)
) STRICT;

CREATE INDEX canvas_answers_by_time ON canvas_answers (athanor_id, at);

-- What a person did that their Aqua has not been told yet, in the words they
-- had in front of them.
CREATE TABLE canvas_told (
    athanor_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    told TEXT NOT NULL,
    PRIMARY KEY (athanor_id, thread_id, revision)
) STRICT;

CREATE TABLE canvas_outbox_cursors (
    consumer TEXT NOT NULL PRIMARY KEY,
    seq INTEGER NOT NULL
) STRICT;

CREATE TABLE canvas_parked (
    consumer TEXT NOT NULL,
    seq INTEGER NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
