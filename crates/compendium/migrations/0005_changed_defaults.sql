-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What an entry's person changed of its defaults, which whichever version they
-- choose has, whether one runs or none does. They are charged for it.
CREATE TABLE compendium_changes (
    athanor_id   TEXT    NOT NULL,
    entry        TEXT    NOT NULL,
    changes      TEXT    NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
    PRIMARY KEY (athanor_id, entry),
    FOREIGN KEY (athanor_id, entry) REFERENCES compendium_entries (athanor_id, entry)
) STRICT;

INSERT INTO compendium_changes (athanor_id, entry, changes, stored_bytes)
SELECT athanor_id, entry, changes, length(CAST(changes AS BLOB)) FROM compendium_activations
    WHERE changes IS NOT NULL
UNION ALL
SELECT e.athanor_id, e.entry, e.changes, length(CAST(e.changes AS BLOB)) FROM compendium_entries e
    WHERE e.changes IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM compendium_activations a
        WHERE a.athanor_id = e.athanor_id AND a.entry = e.entry);

ALTER TABLE compendium_activations DROP COLUMN changes;
ALTER TABLE compendium_entries DROP COLUMN changes;
