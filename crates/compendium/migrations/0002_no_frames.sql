-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- No entry ships a page: what a thread shows is its canvas. What frames kept
-- and were served, a shared thread's own page, how a screen was arranged and
-- what a canvas kept for its person are read by nobody. A page's files go
-- with the row that held them.
DROP TABLE IF EXISTS compendium_frame_state;
DROP TABLE IF EXISTS compendium_frame_sent;
DROP TABLE IF EXISTS compendium_pages;
DROP TABLE IF EXISTS compendium_layouts;
DROP TABLE IF EXISTS compendium_canvas_prefs;
DROP TABLE IF EXISTS compendium_opened;
DROP TABLE IF EXISTS compendium_served;
