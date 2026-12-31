-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The records that a consumer is owed though its cursor is past them: one it
-- gave up on is here from when whoever looks after the home has it tried
-- again until that consumer is through with it, or gives up once more.
CREATE TABLE outbox_again (
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    PRIMARY KEY (consumer, seq)
) STRICT, WITHOUT ROWID;

-- What became of each record that a consumer gave up on, and what whoever
-- looks after the home had done about it. It says which record it is and
-- nothing that the record carries.
--   parked     the consumer gave up on it. `reason` is the home's own name for
--              why
--   retried    it is to be tried again
--   passed     the consumer is through with it after all
--   dismissed  it is let go of, and what the consumer had to do is not done
CREATE TABLE outbox_log (
    id       INTEGER NOT NULL PRIMARY KEY,
    consumer TEXT    NOT NULL,
    seq      INTEGER NOT NULL,
    kind     TEXT    NOT NULL,
    scope_id TEXT,
    what     TEXT    NOT NULL CHECK (what IN ('parked', 'retried', 'passed', 'dismissed')),
    reason   TEXT,
    at       INTEGER NOT NULL
) STRICT;
CREATE INDEX outbox_log_of ON outbox_log (consumer, seq, id);
CREATE INDEX outbox_log_age ON outbox_log (at);
