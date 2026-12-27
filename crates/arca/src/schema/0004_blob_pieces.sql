-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- What each piece of 131,072 bytes hashes to, in their order: 32 bytes of
-- SHA-256 for each, the last piece being what is left. So one piece is read
-- and held to its own hash, and none of the rest. A row that lists too few
-- for its size has its bytes read whole alone.
ALTER TABLE blobs ADD COLUMN pieces BLOB NOT NULL DEFAULT x'';
