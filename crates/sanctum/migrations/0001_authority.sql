-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Who the home knows, whose each athanor is, and what stands on them:
-- sessions, standings, channels, credentials, cards and their journal,
-- frames and decisions.
-- Every table is Sanctum's alone.

CREATE TABLE sanctum_people (
    person_id TEXT PRIMARY KEY,
    account TEXT NOT NULL UNIQUE,
    administrator INTEGER NOT NULL CHECK (administrator IN (0, 1)),
    state TEXT NOT NULL CHECK (state IN ('admitted', 'denied')),
    security_rev INTEGER NOT NULL,
    account_log TEXT NOT NULL,
    read_at INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_athanors (
    athanor_id TEXT PRIMARY KEY,
    person_id TEXT NOT NULL UNIQUE REFERENCES sanctum_people (person_id),
    name TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('live', 'archived', 'purging')),
    security_rev INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_sessions (
    session_id TEXT PRIMARY KEY,
    token_hash TEXT NOT NULL UNIQUE,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    address TEXT NOT NULL,
    signing_kid TEXT NOT NULL,
    ingress TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    ended INTEGER NOT NULL CHECK (ended IN (0, 1))
) STRICT;

CREATE TABLE sanctum_standings (
    standing_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    kind TEXT NOT NULL CHECK (kind IN ('channel')),
    state TEXT NOT NULL CHECK (state IN ('active', 'suspended', 'revoked')),
    reason TEXT,
    ceiling TEXT NOT NULL,
    security_rev INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_channels (
    standing_id TEXT PRIMARY KEY REFERENCES sanctum_standings (standing_id),
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    platform TEXT NOT NULL,
    bot TEXT NOT NULL,
    chat TEXT,
    external_user TEXT,
    paired_by TEXT,
    allow_once INTEGER NOT NULL CHECK (allow_once IN (0, 1)),
    code_hash TEXT,
    code_expires_at INTEGER,
    code_tries INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_vault_entries (
    entry_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    destination TEXT NOT NULL,
    disclosable INTEGER NOT NULL CHECK (disclosable IN (0, 1)),
    state TEXT NOT NULL CHECK (state IN ('live', 'suspended', 'revoked')),
    revision INTEGER NOT NULL,
    UNIQUE (athanor_id, name)
) STRICT;

CREATE TABLE sanctum_vault_envelopes (
    entry_id TEXT NOT NULL REFERENCES sanctum_vault_entries (entry_id),
    revision INTEGER NOT NULL,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    sealed TEXT NOT NULL,
    PRIMARY KEY (entry_id, revision)
) STRICT;

CREATE TABLE sanctum_cards (
    card_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    kind TEXT NOT NULL CHECK (kind IN ('line', 'fresh_confirmation')),
    asker TEXT NOT NULL,
    number INTEGER,
    digest TEXT NOT NULL,
    manifest TEXT,
    line TEXT,
    entry TEXT,
    shown TEXT NOT NULL,
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER,
    seq INTEGER NOT NULL UNIQUE
) STRICT;

CREATE INDEX sanctum_cards_by_athanor ON sanctum_cards (athanor_id, seq);
CREATE UNIQUE INDEX sanctum_cards_by_call ON sanctum_cards (athanor_id, asker, number)
    WHERE number IS NOT NULL;

-- Every change to a card, in order: what `system.cards` is read from.
CREATE TABLE sanctum_card_events (
    seq INTEGER PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    card_id TEXT NOT NULL REFERENCES sanctum_cards (card_id),
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER
) STRICT;

CREATE INDEX sanctum_card_events_by_athanor ON sanctum_card_events (athanor_id, seq);

CREATE TABLE sanctum_answers (
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    caller TEXT NOT NULL,
    line TEXT NOT NULL,
    verdict TEXT NOT NULL CHECK (verdict IN ('allow', 'deny')),
    entry TEXT,
    until INTEGER,
    PRIMARY KEY (athanor_id, caller, line)
) STRICT;

CREATE TABLE sanctum_frames (
    frame_id TEXT PRIMARY KEY,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    session_id TEXT NOT NULL REFERENCES sanctum_sessions (session_id),
    entry TEXT NOT NULL,
    manifest TEXT NOT NULL,
    binding TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('open', 'ended'))
) STRICT;

CREATE INDEX sanctum_frames_by_session ON sanctum_frames (session_id);

CREATE TABLE sanctum_decisions (
    decision_id INTEGER PRIMARY KEY,
    person_id TEXT,
    actor TEXT,
    named TEXT NOT NULL,
    stream INTEGER NOT NULL CHECK (stream IN (0, 1)),
    scope TEXT,
    digest TEXT NOT NULL,
    bytes INTEGER NOT NULL,
    idem TEXT,
    keyed INTEGER NOT NULL CHECK (keyed IN (0, 1)),
    admitted INTEGER NOT NULL CHECK (admitted IN (0, 1)),
    refusal TEXT,
    at INTEGER NOT NULL,
    ended_at INTEGER,
    answer_bytes INTEGER NOT NULL
) STRICT;

CREATE UNIQUE INDEX sanctum_decisions_by_key ON sanctum_decisions (person_id, idem)
    WHERE keyed = 1;

-- Where each of Sanctum's consumers of records stands, and what it gave up
-- on. The store writes both.
CREATE TABLE sanctum_cursors (
    consumer TEXT NOT NULL PRIMARY KEY,
    seq INTEGER NOT NULL
) STRICT;

CREATE TABLE sanctum_parked (
    consumer TEXT NOT NULL,
    seq INTEGER NOT NULL,
    at INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT;
