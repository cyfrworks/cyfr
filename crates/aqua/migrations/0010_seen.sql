-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- How far a person has seen a thread, their own or one they sit in: the place
-- of the last thing of it that was in their view. It is theirs alone, and
-- nothing of a shared thread says it.
CREATE TABLE aqua_seen (
    athanor_id TEXT NOT NULL,
    thread_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, thread_id)
) STRICT, WITHOUT ROWID;

-- A person's own threads are seen as they stand here. Of a shared one nothing
-- is known, since who sits there is Sanctum's.
INSERT INTO aqua_seen (athanor_id, thread_id, seq)
SELECT t.athanor_id, t.thread_id, max(
    coalesce((SELECT max(m.seq) FROM aqua_messages m
        WHERE m.scope_id = t.athanor_id AND m.thread_id = t.thread_id), 0),
    coalesce((SELECT max(c.seq) FROM aqua_cards c
        WHERE c.scope_id = t.athanor_id AND c.thread_id = t.thread_id), 0),
    coalesce((SELECT max(u.seq) FROM aqua_turns u
        WHERE u.athanor_id = t.athanor_id AND u.thread_id = t.thread_id), 0)
)
FROM aqua_threads t;
