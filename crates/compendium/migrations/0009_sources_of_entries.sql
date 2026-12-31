-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What a source, a build order and a version were made from, each as a JSON
-- list: every scope that a turn which wrote or ordered it had read by then. A
-- person's own writing has none, and neither has what a release shipped or a
-- registry gave. One that was here before counts as made from its person's own
-- athanor, which whoever finds it here has read by that.
ALTER TABLE compendium_sources ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE compendium_builds ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
ALTER TABLE compendium_versions ADD COLUMN source_scopes TEXT NOT NULL DEFAULT '[]';
