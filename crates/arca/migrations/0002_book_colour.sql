-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

ALTER TABLE note_books ADD COLUMN colour TEXT;
CREATE INDEX note_books_title ON note_books (athanor_id, title);
UPDATE note_books SET colour = lower(title) WHERE colour IS NULL;
