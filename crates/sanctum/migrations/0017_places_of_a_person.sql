-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person is told their decisions by a number of their own. The home's runs
-- through for everyone, so whoever saw it rise between two of theirs would
-- know that somebody else had done something, and when.
ALTER TABLE sanctum_decisions ADD COLUMN place INTEGER NOT NULL DEFAULT 0;
-- In the order they stand in: one after the other for everyone, and from there
-- by where each person's begin.
CREATE TABLE sanctum_ordered_decisions (
    nth INTEGER PRIMARY KEY,
    decision_id INTEGER NOT NULL UNIQUE,
    person_id TEXT NOT NULL
) STRICT;
INSERT INTO sanctum_ordered_decisions (decision_id, person_id)
    SELECT decision_id, person_id FROM sanctum_decisions ORDER BY person_id, decision_id;
CREATE TABLE sanctum_first_decisions (
    person_id TEXT NOT NULL PRIMARY KEY,
    nth INTEGER NOT NULL
) STRICT, WITHOUT ROWID;
INSERT INTO sanctum_first_decisions (person_id, nth)
    SELECT person_id, min(nth) FROM sanctum_ordered_decisions GROUP BY person_id;
UPDATE sanctum_decisions SET place = (
    SELECT o.nth - f.nth + 1 FROM sanctum_ordered_decisions o
    JOIN sanctum_first_decisions f ON f.person_id = o.person_id
    WHERE o.decision_id = sanctum_decisions.decision_id
);
DROP TABLE sanctum_ordered_decisions;
DROP TABLE sanctum_first_decisions;
DROP INDEX sanctum_decisions_by_person;
CREATE INDEX sanctum_decisions_by_person ON sanctum_decisions (person_id, place);

-- The last number that was given: the home's own under no name, and each
-- person's under theirs.
CREATE TABLE sanctum_last_places (
    person_id TEXT NOT NULL PRIMARY KEY,
    last INTEGER NOT NULL
) STRICT, WITHOUT ROWID;
INSERT INTO sanctum_last_places (person_id, last)
    SELECT '', last FROM sanctum_decision_places;
INSERT INTO sanctum_last_places (person_id, last)
    SELECT person_id, max(place) FROM sanctum_decisions
    WHERE person_id <> '' GROUP BY person_id;
DROP TABLE sanctum_decision_places;
ALTER TABLE sanctum_last_places RENAME TO sanctum_decision_places;
