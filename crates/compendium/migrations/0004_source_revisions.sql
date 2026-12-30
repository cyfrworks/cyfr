-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The last revision an athanor gave a source of its own, which it gives none
-- again: a source that went and came back is at another than whoever was shown
-- the one before it read. An athanor that ever had a source has one row: the
-- next takes its place.
CREATE TABLE compendium_source_revisions (
    athanor_id TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, revision)
) STRICT;

INSERT INTO compendium_source_revisions (athanor_id, revision)
SELECT athanor_id, max(revision) FROM (
    SELECT athanor_id, revision FROM compendium_sources
    UNION ALL
    SELECT athanor_id, source_revision FROM compendium_builds
) GROUP BY athanor_id;
