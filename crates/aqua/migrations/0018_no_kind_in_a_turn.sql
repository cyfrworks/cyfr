-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A turn's state said of what kind its thread is, which the thread's own row
-- says and nobody asked of the turn. It is the third member of each, before any
-- that a word of somebody's is in.
UPDATE aqua_turns SET state = substr(state, 1, instr(state, '"thread_kind":') - 1)
    || substr(state, instr(state, '"thread_kind":')
        + length('"thread_kind":"' || json_extract(state, '$.thread_kind') || '",'))
WHERE json_extract(state, '$.thread_kind') IS NOT NULL;
