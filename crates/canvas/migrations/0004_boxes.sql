-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- The plain frame on a canvas is a box, and what it shows of the thread a
-- tile. A card is what the home asks its person on.
UPDATE canvas_nodes
SET kind = 'box', props = replace(props, '"shows":"tcd_', '"shows":"til_')
WHERE kind = 'card';

-- What undoes a revision has the removed ones as they stood, and what any of
-- them showed before. A quote within a text is written with a stroke before
-- it, so that none of these is part of one.
UPDATE canvas_history
SET pieces = replace(replace(replace(pieces,
    '"kind":"card"', '"kind":"box"'),
    '"shows":"tcd_', '"shows":"til_'),
    '"what":"shows","value":"tcd_', '"what":"shows","value":"til_');
UPDATE canvas_history SET size = length(CAST(pieces AS BLOB));
