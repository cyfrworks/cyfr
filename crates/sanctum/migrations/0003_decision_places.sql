-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A decision is kept as long as a call is answered again under its key, and
-- then it goes.

-- The last number a decision was given. No other is ever given it, also once
-- the decision it was given to is gone: an owner keeps what it answered a
-- call by the number of the decision that let the call in.
CREATE TABLE sanctum_decision_places (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last INTEGER NOT NULL
) STRICT;
INSERT INTO sanctum_decision_places (id, last)
    SELECT 1, coalesce(max(decision_id), 0) FROM sanctum_decisions;

CREATE INDEX sanctum_decisions_by_time ON sanctum_decisions (at);
