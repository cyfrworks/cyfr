-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What its person points at with a message, as `prima::canvas::Pointing` in
-- JSON: on the canvas of the thread they named, which is the one in `beside`
-- where they said it aside.
ALTER TABLE aqua_messages ADD COLUMN pointing TEXT;

-- The picture a step looked at, as `aqua_core::Picture` in JSON: where it is
-- and which it was, and none of its bytes.
ALTER TABLE aqua_steps ADD COLUMN picture TEXT;

-- A turn's state says which thread it is of.
UPDATE aqua_turns SET state = '{"thread":"' || thread_id || '",' || substr(state, 2);
