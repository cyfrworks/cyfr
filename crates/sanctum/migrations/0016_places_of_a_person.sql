-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person is told their decisions by a number of their own. The home's runs
-- through for everyone, so whoever saw it rise between two of theirs would
-- know that somebody else had done something, and when.
ALTER TABLE sanctum_decisions ADD COLUMN place INTEGER NOT NULL DEFAULT 0;
UPDATE sanctum_decisions SET place = counted.place
FROM (
    SELECT decision_id, row_number() OVER (PARTITION BY person_id ORDER BY decision_id) AS place
    FROM sanctum_decisions
) AS counted
WHERE counted.decision_id = sanctum_decisions.decision_id;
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
