-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The process that goes on with the program of a thread, for as long as nobody
-- is known to have heard it out. It is written down with the session, before
-- it is asked for, and goes with an end that was heard once nothing of it was
-- left to hear. Any other end leaves it here: what another session of the
-- program's wrote to it last is not known, and the next of that thread is told
-- so (`BrainBegan::unheard`).
CREATE TABLE opus_unheard (
    athanor_id  TEXT NOT NULL,
    server_id   TEXT NOT NULL,
    process_key TEXT NOT NULL,
    session_id  TEXT NOT NULL,
    PRIMARY KEY (athanor_id, server_id, process_key)
) STRICT;
