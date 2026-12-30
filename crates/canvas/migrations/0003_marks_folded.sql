-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Up to which revision anything may have been taken out of a node that has no
-- mark of it.
ALTER TABLE canvas_nodes ADD COLUMN folded INTEGER NOT NULL DEFAULT 0;
