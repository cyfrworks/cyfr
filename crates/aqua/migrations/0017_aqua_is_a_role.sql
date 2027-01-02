-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A person's Aqua is a role that one of their crew has, and thinks with what
-- that one does. It has no model or program itself. Each of the crew is called in
-- its person's own words, and what one of them says keeps what they were called.
--
-- What goes: the model or program that was chosen for an Aqua, and the one it had
-- where nobody chose any. An Aqua is nobody after this until its person adds one
-- to their crew or makes one of them their Aqua, and what is said to it waits
-- for that. A release's words that were chosen to stay as they are follow the next
-- release again, where a model or a program was chosen beside them.
-- A turn of an Aqua's that waits at a card over this ends once that is answered,
-- whoever the Aqua is by then: what was allowed there is done, and the thread is
-- told that something went wrong.

ALTER TABLE aqua_crew ADD COLUMN is_aqua INTEGER NOT NULL DEFAULT 0;
CREATE UNIQUE INDEX aqua_crew_is_aqua ON aqua_crew (athanor_id) WHERE is_aqua = 1;

-- What one of the crew is called. Nobody was called anything but their name.
ALTER TABLE aqua_crew_revisions ADD COLUMN title TEXT;
UPDATE aqua_crew_revisions SET title = name WHERE (athanor_id, name) IN (
    SELECT athanor_id, name FROM aqua_crew WHERE kind = 'member'
);
-- Each of them has a model or a program: whoever had none thought with this one.
UPDATE aqua_crew_revisions
SET brain = '{"model":{"model":"gpt-5.2","reagent":"r:local.openai"}}'
WHERE brain IS NULL AND (athanor_id, name) IN (
    SELECT athanor_id, name FROM aqua_crew WHERE kind = 'member'
);
-- An Aqua of which nothing was chosen but that is as it came with its release.
UPDATE aqua_crew_revisions
SET content = (
    SELECT c.shipped FROM aqua_crew c
    WHERE c.athanor_id = aqua_crew_revisions.athanor_id AND c.name = aqua_crew_revisions.name
)
WHERE brain IS NOT NULL AND tools IS NULL AND EXISTS (
    SELECT 1 FROM aqua_crew c JOIN aqua_crew_revisions r
        ON r.athanor_id = c.athanor_id AND r.name = c.name AND r.content = c.shipped
    WHERE c.kind = 'soul' AND c.athanor_id = aqua_crew_revisions.athanor_id
        AND c.name = aqua_crew_revisions.name AND r.text = aqua_crew_revisions.text
);
UPDATE aqua_crew_revisions SET brain = NULL
WHERE brain IS NOT NULL AND (athanor_id, name) IN (
    SELECT athanor_id, name FROM aqua_crew WHERE kind = 'soul'
);

-- Who of the crew answers a turn (`member`), what they were called as it began, and
-- whether they do so as their person's Aqua. None of an Aqua's from before.
ALTER TABLE aqua_turns ADD COLUMN called TEXT;
ALTER TABLE aqua_turns ADD COLUMN as_aqua INTEGER NOT NULL DEFAULT 0;
UPDATE aqua_turns SET called = member WHERE member IS NOT NULL;

-- The same of what a turn said in its person's own thread.
ALTER TABLE aqua_messages ADD COLUMN called TEXT;
ALTER TABLE aqua_messages ADD COLUMN as_aqua INTEGER NOT NULL DEFAULT 0;
UPDATE aqua_messages SET called = member WHERE member IS NOT NULL;
-- Why no turn could begin that answers what was said, where the home says that in an
-- Aqua's place.
ALTER TABLE aqua_messages ADD COLUMN unbegun TEXT;
-- What was said in a thread that others read keeps nothing of whose crew said it.
UPDATE aqua_messages SET (member, called) = (NULL, NULL) WHERE thread_id LIKE 'sth\_%' ESCAPE '\';
