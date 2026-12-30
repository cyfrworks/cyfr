-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- Whoever changed a word of theirs had the model a release began with written
-- beside it, as if they had chosen it. What is word for word that was chosen
-- by nobody: it is the release's again, at whichever version of the reagent
-- its person uses. `content` is of what was written then: the next change
-- makes a revision, also one that says the same.
UPDATE aqua_crew_revisions SET brain = NULL
WHERE brain = '{"model":{"model":"gpt-5.2","reagent":"r:local.openai:2.0.3"}}';
