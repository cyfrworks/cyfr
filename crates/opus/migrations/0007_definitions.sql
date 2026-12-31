-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The last revision an athanor gave to something its person defined, a
-- program or a server of tools. It gives none twice, whatever was removed
-- since and is called the same now. An athanor has one row.
CREATE TABLE opus_definitions (
    athanor_id TEXT    NOT NULL,
    revision   INTEGER NOT NULL,
    PRIMARY KEY (athanor_id, revision)
) STRICT;

INSERT INTO opus_definitions (athanor_id, revision)
SELECT athanor_id, max(revision) FROM (
    SELECT athanor_id, revision FROM opus_programs
    UNION ALL
    SELECT athanor_id, revision FROM opus_tool_servers
) GROUP BY athanor_id;
