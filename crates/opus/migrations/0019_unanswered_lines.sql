-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The guarded calls of a run again, with a state for one that nobody answered:
-- `unanswered` is neither the yes nor the no of its person.
CREATE TABLE opus_lines_next (
    athanor_id TEXT    NOT NULL,
    run_id     TEXT    NOT NULL,
    ask_no     INTEGER NOT NULL,
    digest     TEXT    NOT NULL,
    state      TEXT    NOT NULL CHECK (state IN (
        'open', 'yes', 'no', 'unanswered', 'allowed', 'spent', 'denied'
    )),
    card_id    TEXT,
    pin_id     TEXT,
    PRIMARY KEY (athanor_id, run_id, ask_no)
) STRICT;

INSERT INTO opus_lines_next (athanor_id, run_id, ask_no, digest, state, card_id, pin_id)
SELECT athanor_id, run_id, ask_no, digest, state, card_id, pin_id FROM opus_lines;

DROP TABLE opus_lines;
ALTER TABLE opus_lines_next RENAME TO opus_lines;
CREATE INDEX opus_lines_at_a_card ON opus_lines (athanor_id, card_id, run_id);

-- What the last guarded call of a run came to that returned nothing it was
-- asked for, where its person did not allow that call: what a run worked with
-- goes before whoever waits for it may have looked. It is `no` or `unanswered`.
ALTER TABLE opus_runs ADD COLUMN not_allowed TEXT;
