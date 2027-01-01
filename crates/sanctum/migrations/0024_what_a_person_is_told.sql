-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A restore's list is one of the things that a person is only told, and puts
-- away: that a device of theirs was let in is another. Which device is told
-- nothing of a card, where there is one, is beside who alone is asked it.
CREATE TABLE sanctum_cards_next (
    card_id TEXT PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    kind TEXT NOT NULL CHECK (kind IN ('line', 'ask', 'fresh_confirmation', 'news')),
    asker TEXT NOT NULL,
    number INTEGER,
    digest TEXT NOT NULL,
    manifest TEXT,
    tool TEXT,
    line TEXT,
    entry TEXT,
    stood TEXT,
    shown TEXT NOT NULL,
    thread TEXT,
    audience_rev INTEGER,
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER,
    seq INTEGER NOT NULL UNIQUE,
    asked_of TEXT,
    kept_from TEXT,
    answered_on TEXT
) STRICT;

INSERT INTO sanctum_cards_next (
    card_id, athanor_id, kind, asker, number, digest, manifest, tool, line, entry, stood, shown,
    thread, audience_rev, revision, state, verdict, deadline, seq, asked_of, answered_on
)
SELECT card_id, athanor_id, iif(kind = 'restore_checklist', 'news', kind), asker, number, digest,
    manifest, tool, line, entry, stood, shown, thread, audience_rev, revision, state, verdict,
    deadline, seq, asked_of, answered_on
FROM sanctum_cards;

CREATE TABLE sanctum_card_events_next (
    seq INTEGER PRIMARY KEY,
    athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
    card_id TEXT NOT NULL REFERENCES sanctum_cards_next (card_id),
    revision INTEGER NOT NULL,
    state TEXT NOT NULL
        CHECK (state IN ('open', 'left', 'settled', 'spent', 'expired', 'withdrawn')),
    verdict TEXT,
    deadline INTEGER
) STRICT;

INSERT INTO sanctum_card_events_next (
    seq, athanor_id, card_id, revision, state, verdict, deadline
)
SELECT seq, athanor_id, card_id, revision, state, verdict, deadline FROM sanctum_card_events;

DROP TABLE sanctum_card_events;
DROP TABLE sanctum_cards;
ALTER TABLE sanctum_cards_next RENAME TO sanctum_cards;
ALTER TABLE sanctum_card_events_next RENAME TO sanctum_card_events;

CREATE INDEX sanctum_cards_by_athanor ON sanctum_cards (athanor_id, seq);
CREATE UNIQUE INDEX sanctum_cards_by_call ON sanctum_cards (athanor_id, asker, number)
    WHERE number IS NOT NULL;
CREATE INDEX sanctum_cards_by_entry ON sanctum_cards (entry)
    WHERE state IN ('open', 'left') AND entry IS NOT NULL;
CREATE INDEX sanctum_cards_by_end ON sanctum_cards (deadline)
    WHERE state = 'open' AND deadline IS NOT NULL;
CREATE INDEX sanctum_card_events_by_athanor ON sanctum_card_events (athanor_id, seq);
CREATE INDEX sanctum_card_events_by_card ON sanctum_card_events (card_id);

-- A device that ended with a key says that alone, and no more whose it was.
UPDATE sanctum_devices SET ended_by = '"key"' WHERE ended_by LIKE '{"key":%';
