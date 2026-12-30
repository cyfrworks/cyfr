-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What was changed of an entry's defaults, which whichever version its person
-- chooses has, whether one runs or none does. `source_scopes` is what it was
-- written from, as a JSON list: every scope that the turn which wrote it had
-- read by then, and none for what a person wrote themselves.
CREATE TABLE compendium_changes (
    athanor_id    TEXT NOT NULL,
    entry         TEXT NOT NULL,
    changes       TEXT NOT NULL,
    source_scopes TEXT NOT NULL,
    PRIMARY KEY (athanor_id, entry),
    FOREIGN KEY (athanor_id, entry) REFERENCES compendium_entries (athanor_id, entry)
) STRICT;

INSERT INTO compendium_changes (athanor_id, entry, changes, source_scopes)
SELECT athanor_id, entry, changes, '[]' FROM compendium_activations
    WHERE changes IS NOT NULL
UNION ALL
SELECT e.athanor_id, e.entry, e.changes, '[]' FROM compendium_entries e
    WHERE e.changes IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM compendium_activations a
        WHERE a.athanor_id = e.athanor_id AND a.entry = e.entry);

ALTER TABLE compendium_activations DROP COLUMN changes;
ALTER TABLE compendium_entries DROP COLUMN changes;
