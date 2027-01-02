-- SPDX-License-Identifier: Apache-2.0
-- Copyright 2026 CYFR Works Inc.

-- A home keeps the key of each device that it lets in, and the passkey that let it
-- in. What it knew before were devices that an account listed, by the name of their
-- key alone. None of them comes along: what they opened ends, and their people sign
-- in at a browser and let them in anew.
UPDATE sanctum_sessions SET ended = 1 WHERE device_kid IS NOT NULL;

-- What was still told of one of them is withdrawn.
INSERT INTO sanctum_card_events (seq, athanor_id, card_id, revision, state, verdict, deadline)
    SELECT (SELECT last FROM sanctum_card_places) + (SELECT count(*) FROM sanctum_cards b
            WHERE b.state = 'open' AND b.kept_from IS NOT NULL AND b.seq <= c.seq),
        c.athanor_id, c.card_id, c.revision + 1, 'withdrawn', c.verdict, c.deadline
    FROM sanctum_cards c WHERE c.state = 'open' AND c.kept_from IS NOT NULL;
UPDATE sanctum_cards SET state = 'withdrawn', revision = revision + 1,
    seq = (SELECT max(e.seq) FROM sanctum_card_events e WHERE e.card_id = sanctum_cards.card_id)
    WHERE state = 'open' AND kept_from IS NOT NULL;
UPDATE sanctum_card_places SET last = (SELECT max(seq) FROM sanctum_card_events)
    WHERE last < (SELECT max(seq) FROM sanctum_card_events);

DROP TABLE sanctum_link_peers;
DROP TABLE sanctum_devices;

CREATE TABLE sanctum_devices (
    -- The digest of its public key, which is beside it.
    device_kid TEXT PRIMARY KEY,
    device_key TEXT NOT NULL,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    name TEXT NOT NULL,
    calls_itself TEXT,
    certificate TEXT,
    -- The passkey that let it in last.
    signing_kid TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('admitted', 'suspended', 'removed')),
    at INTEGER NOT NULL,
    here_at INTEGER NOT NULL
) STRICT;
CREATE INDEX sanctum_devices_by_person ON sanctum_devices (person_id);

-- An installation that came in through the link: the tunnel key it made for this
-- home, whose it is, and the device that came by it. It stands for as long as that
-- device is let in, and may say that device's hello after that.
CREATE TABLE sanctum_link_peers (
    tunnel_key TEXT PRIMARY KEY,
    person_id TEXT NOT NULL REFERENCES sanctum_people (person_id),
    device_kid TEXT NOT NULL REFERENCES sanctum_devices (device_kid),
    at INTEGER NOT NULL
) STRICT;
CREATE INDEX sanctum_link_peers_by_person ON sanctum_link_peers (person_id);
CREATE INDEX sanctum_link_peers_by_device ON sanctum_link_peers (device_kid);

-- The key that signed a confirmation. It is asked about again as what was signed is
-- done. One that was signed before says none, and is asked for anew.
ALTER TABLE sanctum_cards ADD COLUMN signed_by TEXT;
